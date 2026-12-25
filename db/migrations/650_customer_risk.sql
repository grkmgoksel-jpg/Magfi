-- FR-34, DR-14: müşteri risk puanı. Etkenler ve puanları veridir (risk_rule); puan 0–100 arasıdır, saatlik işle ve
-- müşteri ekranı açılınca güncellenir. Değişiklik denetim izine girer (crm_account_profile_audit).
SET search_path = magfi, public;

CREATE TABLE risk_rule (
    factor      TEXT PRIMARY KEY CHECK (factor IN ('KYC_NONE','KYC_REJECTED','NEW_ACCOUNT','AML_OPEN','AML_REPORTED','SANCTIONS','CHARGEBACK','DEBT')),
    points      NUMERIC(5,2) NOT NULL CHECK (points BETWEEN 0 AND 100),
    max_points  NUMERIC(5,2) NOT NULL CHECK (max_points BETWEEN 0 AND 100),
    CHECK (max_points >= points)
);
COMMENT ON TABLE risk_rule IS 'FR-34: risk etkeni başına puan ve üst sınır; toplam 100 ile sınırlanır';
INSERT INTO risk_rule (factor, points, max_points) VALUES
 ('KYC_NONE', 10, 10), ('KYC_REJECTED', 25, 25), ('NEW_ACCOUNT', 5, 5), ('AML_OPEN', 25, 50), ('AML_REPORTED', 40, 60),
 ('SANCTIONS', 100, 100), ('CHARGEBACK', 15, 45), ('DEBT', 15, 15);
CREATE TRIGGER risk_rule_audit AFTER INSERT OR UPDATE OR DELETE ON risk_rule FOR EACH ROW EXECUTE FUNCTION fn_audit_row('factor');
CREATE TRIGGER risk_rule_reason BEFORE INSERT OR UPDATE OR DELETE ON risk_rule FOR EACH STATEMENT EXECUTE FUNCTION fn_reason_guard();

-- Hesabın puanını oluşturan etkenler
CREATE FUNCTION fn_risk_factors(p_account BIGINT) RETURNS TABLE (factor TEXT, occurrences INT, points NUMERIC)
LANGUAGE sql STABLE SET search_path = magfi, public AS $$
    SELECT r.factor, f.n::INT, least(f.n * r.points, r.max_points)
      FROM crm_account a
     CROSS JOIN LATERAL (VALUES
        ('KYC_NONE',     (a.role = 'COMMUNITY_OWNER' AND a.kyc_status IN ('NONE','PENDING'))::INT::BIGINT),
        ('KYC_REJECTED', (a.kyc_status = 'REJECTED')::INT::BIGINT),
        ('NEW_ACCOUNT',  (a.created_at > now() - INTERVAL '30 days')::INT::BIGINT),
        ('AML_OPEN',     (SELECT count(*) FROM aml_case c WHERE c.crm_account_id = a.crm_account_id AND c.rule_code <> 'SANCTIONS_MATCH' AND c.status IN ('OPEN','UNDER_REVIEW'))),
        ('AML_REPORTED', (SELECT count(*) FROM aml_case c WHERE c.crm_account_id = a.crm_account_id AND c.rule_code <> 'SANCTIONS_MATCH' AND c.status = 'REPORTED')),
        ('SANCTIONS',    (SELECT count(*) FROM aml_case c WHERE c.crm_account_id = a.crm_account_id AND c.rule_code = 'SANCTIONS_MATCH' AND c.status <> 'CLOSED_NO_ACTION')),
        ('CHARGEBACK',   (SELECT count(*) FROM chargeback b JOIN topup t USING (topup_id) JOIN wallet w USING (wallet_id)
                           WHERE w.crm_account_id = a.crm_account_id AND b.status <> 'WON' AND b.opened_at > now() - INTERVAL '365 days')),
        ('DEBT',         (SELECT count(*) FROM wallet w WHERE w.crm_account_id = a.crm_account_id AND w.receivable_balance > 0))
     ) AS f(factor, n) JOIN risk_rule r USING (factor)
     WHERE a.crm_account_id = p_account AND f.n > 0 AND r.points > 0
     ORDER BY 3 DESC, 1;
$$;

-- Puanı değişen hesapları günceller; kaç hesabın değiştiğini döner
CREATE FUNCTION fn_risk_refresh(p_account BIGINT DEFAULT NULL) RETURNS INT
LANGUAGE plpgsql SECURITY DEFINER SET search_path = magfi, public AS $$
DECLARE v_n INT;
BEGIN
    IF COALESCE(current_setting('magfi.reason', TRUE), '') = '' THEN
        PERFORM set_config('magfi.reason', 'Risk puanı kurallardan hesaplandı', TRUE);
    END IF;
    WITH s AS (
        SELECT a.crm_account_id, least(COALESCE((SELECT sum(f.points) FROM fn_risk_factors(a.crm_account_id) f), 0), 100) AS score
          FROM crm_account a WHERE a.role IN ('ADVERTISER','COMMUNITY_OWNER') AND a.anonymized_at IS NULL
           AND (p_account IS NULL OR a.crm_account_id = p_account))
    UPDATE crm_account a SET risk_score = s.score FROM s
     WHERE a.crm_account_id = s.crm_account_id AND a.risk_score IS DISTINCT FROM s.score;
    GET DIAGNOSTICS v_n = ROW_COUNT;
    RETURN v_n;
END $$;

CREATE FUNCTION fn_risk_rule_set(p_factor TEXT, p_points NUMERIC, p_max NUMERIC, p_actor BIGINT) RETURNS VOID
LANGUAGE plpgsql SECURITY DEFINER SET search_path = magfi, public AS $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM crm_account WHERE crm_account_id = p_actor AND role IN ('PLATFORM_ADMIN','COMPLIANCE')) THEN
        RAISE EXCEPTION 'Risk kuralını yalnız yönetici veya uyum ekibi değiştirir' USING ERRCODE = '42501';
    END IF;
    UPDATE risk_rule SET points = p_points, max_points = p_max WHERE factor = p_factor;
    IF NOT FOUND THEN RAISE EXCEPTION 'Risk etkeni bulunamadı: %', p_factor USING ERRCODE = 'P0002'; END IF;
END $$;

-- Müşterinin profil değişiklikleri tek zaman çizgisinde: segment, KYC, vergi numarası doğrulaması, mukimlik belgesi
CREATE VIEW v_customer_history AS
SELECT crm_account_id, lower(valid_period) AS changed_at, 'SEGMENT' AS kind, NULL::TEXT AS old_value, segment AS new_value, changed_by, NULL::TEXT AS reason FROM segment_history
UNION ALL
SELECT crm_account_id, changed_at, 'KYC', old_status, new_status, changed_by, reason FROM kyc_status_history
UNION ALL
SELECT crm_account_id, checked_at, 'TAX_ID', service, result, NULL, response_ref FROM tax_id_validation_history
UNION ALL
SELECT h.crm_account_id, h.changed_at, 'RESIDENCY', NULL, j.iso_country_code || ' ' || lower(h.valid_period) || ' – ' || upper(h.valid_period) - 1, h.changed_by, h.document_ref
  FROM residency_certificate_history h JOIN jurisdiction j ON j.jurisdiction_id = h.country_id;

REVOKE ALL ON risk_rule, v_customer_history FROM PUBLIC, magfi_app;
GRANT SELECT ON risk_rule, v_customer_history TO magfi_app, magfi_auditor, magfi_reporting;
REVOKE ALL ON FUNCTION fn_risk_factors(BIGINT), fn_risk_refresh(BIGINT), fn_risk_rule_set(TEXT, NUMERIC, NUMERIC, BIGINT) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION fn_risk_factors(BIGINT), fn_risk_refresh(BIGINT), fn_risk_rule_set(TEXT, NUMERIC, NUMERIC, BIGINT) TO magfi_app;
