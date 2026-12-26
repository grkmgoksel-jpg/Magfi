-- =====================================================================
-- 695 · Raporun "ülke bazında" ve "parametre" dediği, kodda sabit kalmış değerler
--   · FR-35: KYC çekim eşiği ülke bazında tanımlanabilir (kyc_country_threshold). Ülkenin eşiği yoksa para birimi bazındaki
--     genel eşik (kyc_withdrawal_threshold) geçerlidir. Eşik başka para birimindeyse güncel kurla cüzdanın parasına çevrilir.
--   · FR-29: doğrulanmış vergi numarasının geçerli sayıldığı süre (jurisdiction.tax_id_valid_days, önceden sabit 30 gün).
--   · FR-50: stopaj belgesinin beklendiği süre (jurisdiction.wht_certificate_days, önceden sabit ertesi ayın 26'sı) ve
--     süre aşılınca uyarının uyum sorumlusuna da gitmesi.
-- =====================================================================
SET search_path = magfi, public;

-- ---------- FR-35 ----------
CREATE TABLE kyc_country_threshold (
    jurisdiction_id BIGINT        PRIMARY KEY REFERENCES jurisdiction(jurisdiction_id),
    currency_code   CHAR(3)       NOT NULL REFERENCES currency(currency_code),
    amount          NUMERIC(19,4) NOT NULL CHECK (amount > 0),
    window_days     INT           NOT NULL DEFAULT 30 CHECK (window_days BETWEEN 1 AND 366)
);
COMMENT ON TABLE kyc_country_threshold IS 'FR-35: ülkeye özel KYC çekim eşiği; satırı olmayan ülkede kyc_withdrawal_threshold geçerlidir';
CREATE TRIGGER kyc_country_threshold_reason BEFORE INSERT OR UPDATE OR DELETE ON kyc_country_threshold
    FOR EACH STATEMENT EXECUTE FUNCTION fn_reason_guard();
CREATE TRIGGER kyc_country_threshold_audit AFTER INSERT OR UPDATE OR DELETE ON kyc_country_threshold
    FOR EACH ROW EXECUTE FUNCTION fn_audit_row('jurisdiction_id');

-- Cüzdana uygulanan eşik, cüzdanın para biriminde: ülkenin kuralı, yoksa para biriminin genel kuralı, o da yoksa USD kuralının karşılığı
CREATE FUNCTION fn_kyc_threshold(p_wallet BIGINT, OUT amount NUMERIC, OUT window_days INT) LANGUAGE plpgsql STABLE SET search_path = magfi, public AS $$
#variable_conflict use_column
DECLARE v_w RECORD; v_cur CHAR(3);
BEGIN
    SELECT w.currency_code, c.country_id INTO v_w FROM wallet w JOIN crm_account c USING (crm_account_id) WHERE w.wallet_id = p_wallet;
    SELECT t.amount, t.window_days, t.currency_code INTO amount, window_days, v_cur FROM kyc_country_threshold t WHERE t.jurisdiction_id = v_w.country_id;
    IF NOT FOUND THEN
        SELECT t.amount, t.window_days, t.currency_code INTO amount, window_days, v_cur FROM kyc_withdrawal_threshold t
         WHERE t.currency_code IN (v_w.currency_code, 'USD') ORDER BY (t.currency_code = v_w.currency_code) DESC LIMIT 1;
    END IF;
    IF v_cur <> v_w.currency_code THEN
        BEGIN
            SELECT fn_round_money(amount * r.rate, v_w.currency_code) INTO amount FROM fn_fx_rate(v_cur, v_w.currency_code) r;
        EXCEPTION WHEN OTHERS THEN amount := 0;   -- kur yoksa ihtiyatlı davran: belge iste
        END;
    END IF;
    amount := COALESCE(amount, 0);
    window_days := COALESCE(window_days, 30);
END $$;

CREATE OR REPLACE FUNCTION fn_kyc_required(p_wallet BIGINT, p_amount NUMERIC) RETURNS BOOLEAN
LANGUAGE plpgsql STABLE SET search_path = magfi, public AS $$
DECLARE v_limit RECORD; v_sum NUMERIC;
BEGIN
    IF (SELECT c.kyc_status FROM wallet w JOIN crm_account c USING (crm_account_id) WHERE w.wallet_id = p_wallet) = 'VERIFIED' THEN RETURN FALSE; END IF;
    SELECT * INTO v_limit FROM fn_kyc_threshold(p_wallet);
    SELECT COALESCE(sum(amount), 0) INTO v_sum FROM withdrawal
     WHERE wallet_id = p_wallet AND status NOT IN ('CANCELLED','FAILED') AND created_at > now() - make_interval(days => v_limit.window_days);
    RETURN v_sum + p_amount > v_limit.amount;
END $$;

-- Tutar boşsa ülkenin özel eşiği kalkar, genel eşik geçerli olur
CREATE FUNCTION fn_kyc_country_threshold_set(p_jurisdiction BIGINT, p_currency TEXT, p_amount NUMERIC, p_days INT, p_actor BIGINT) RETURNS VOID
LANGUAGE plpgsql SECURITY DEFINER SET search_path = magfi, public AS $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM crm_account WHERE crm_account_id = p_actor AND role IN ('PLATFORM_ADMIN','COMPLIANCE')) THEN
        RAISE EXCEPTION 'KYC eşiğini yalnız yönetici veya uyum ekibi değiştirir' USING ERRCODE = '42501';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM jurisdiction WHERE jurisdiction_id = p_jurisdiction AND level = 'COUNTRY') THEN
        RAISE EXCEPTION 'Ülke bulunamadı' USING ERRCODE = 'P0002';
    END IF;
    PERFORM set_config('magfi.actor_id', p_actor::TEXT, true);
    IF p_amount IS NULL THEN
        DELETE FROM kyc_country_threshold WHERE jurisdiction_id = p_jurisdiction;
        RETURN;
    END IF;
    INSERT INTO kyc_country_threshold AS k (jurisdiction_id, currency_code, amount, window_days) VALUES (p_jurisdiction, p_currency, p_amount, COALESCE(p_days, 30))
    ON CONFLICT (jurisdiction_id) DO UPDATE SET currency_code = EXCLUDED.currency_code, amount = EXCLUDED.amount, window_days = EXCLUDED.window_days;
END $$;

-- ---------- FR-29, FR-50 ----------
ALTER TABLE jurisdiction
    ADD COLUMN tax_id_valid_days    SMALLINT NOT NULL DEFAULT 30 CHECK (tax_id_valid_days BETWEEN 7 AND 366),
    ADD COLUMN wht_certificate_days SMALLINT NOT NULL DEFAULT 26 CHECK (wht_certificate_days BETWEEN 1 AND 366);
COMMENT ON COLUMN jurisdiction.tax_id_valid_days IS 'FR-29: servis yanıt vermezse son geçerli doğrulamanın kullanılabildiği gün sayısı';
COMMENT ON COLUMN jurisdiction.wht_certificate_days IS 'FR-50: stopaj belgesinin beklendiği süre, stopaj ayının sonundan itibaren gün (26 = ertesi ayın 26''sı)';

CREATE FUNCTION fn_country_period_set(p_jurisdiction BIGINT, p_tax_id_days INT, p_certificate_days INT, p_actor BIGINT) RETURNS VOID
LANGUAGE plpgsql SECURITY DEFINER SET search_path = magfi, public AS $$
BEGIN
    IF NOT fn_is_finance(p_actor) THEN RAISE EXCEPTION 'Ülkenin sürelerini finans tanımlar' USING ERRCODE = '42501'; END IF;
    UPDATE jurisdiction SET tax_id_valid_days = p_tax_id_days, wht_certificate_days = p_certificate_days WHERE jurisdiction_id = p_jurisdiction;
    IF NOT FOUND THEN RAISE EXCEPTION 'Yargı alanı bulunamadı' USING ERRCODE = 'P0002'; END IF;
END $$;

DO $do$
DECLARE p RECORD; v_def TEXT; v_a TEXT;
BEGIN
    FOR p IN SELECT * FROM (VALUES
        ('fn_tax_id_record', $a$now() + INTERVAL '30 days'$a$,
            $b$now() + make_interval(days => (SELECT j.tax_id_valid_days FROM crm_account a JOIN jurisdiction j ON j.jurisdiction_id = a.country_id
                                                                     WHERE a.crm_account_id = p_account))$b$),
        ('fn_wht_certificate_track', $a$(date_trunc('month', NEW.tax_point_date) + INTERVAL '1 month 25 days')::DATE$a$,
            $b$(date_trunc('month', NEW.tax_point_date) + INTERVAL '1 month - 1 day')::DATE
                    + (SELECT wht_certificate_days FROM jurisdiction WHERE jurisdiction_id = NEW.jurisdiction_id)$b$),
        ('fn_wht_mark_overdue', $a$FROM crm_account WHERE role = 'FINANCE'$a$, $b$FROM crm_account WHERE role IN ('FINANCE','COMPLIANCE')$b$)
      ) AS x(fn, a, b) LOOP
        SELECT pg_get_functiondef(f.oid) INTO STRICT v_def FROM pg_proc f WHERE f.proname = p.fn AND f.pronamespace = 'magfi'::regnamespace;
        v_def := replace(v_def, chr(13), '');
        v_a := replace(p.a, chr(13), '');
        IF (length(v_def) - length(replace(v_def, v_a, ''))) / length(v_a) <> 1 THEN
            RAISE EXCEPTION '695: % içinde beklenen parça bulunamadı: %', p.fn, p.a;
        END IF;
        EXECUTE replace(v_def, v_a, replace(p.b, chr(13), ''));
    END LOOP;
END $do$;

-- ---------- Yetkiler ----------
REVOKE ALL ON kyc_country_threshold FROM PUBLIC, magfi_app;
GRANT SELECT ON kyc_country_threshold TO magfi_app, magfi_auditor, magfi_reporting;
REVOKE ALL ON FUNCTION fn_kyc_threshold(BIGINT), fn_kyc_country_threshold_set(BIGINT, TEXT, NUMERIC, INT, BIGINT), fn_country_period_set(BIGINT, INT, INT, BIGINT) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION fn_kyc_threshold(BIGINT), fn_kyc_country_threshold_set(BIGINT, TEXT, NUMERIC, INT, BIGINT), fn_country_period_set(BIGINT, INT, INT, BIGINT) TO magfi_app;
