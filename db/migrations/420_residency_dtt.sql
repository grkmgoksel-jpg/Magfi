-- =====================================================================
-- 420 · Mukimlik belgesi süre takibi (FR-51) ve anlaşma (DTT) oranı (FR-30); S18, S23(c,d)
--   · residency_certificate (020) artık yazılıyor; her kayıt ve değişiklik residency_certificate_history'ye düşer.
--   · dtt_rate: (kaynak ülke = stopajı kesen, mukimlik ülkesi) çifti için geçerlilik tarihli anlaşma oranı.
--     Oranlar ÖRNEKTİR; gerçek anlaşma metniyle doğrulanmalıdır.
--   · Ödeme günü geçerli belge ve anlaşma oranı iç orandan düşükse stopaj satırı DTT_REDUCED; yoksa iç mevzuat oranı.
--     fn_applicable_taxes'in son tanımı 475'te (bu dosyadan sonra) olduğu için kanca fn_payout_quote'tadır (410'daki
--     tanım + tek satır). Vergi satırının tax_rule_id'si iç mevzuat kuralıdır.
--   · Bitişe warn_days (varsayılan 30) gün kala belge sahibine RESIDENCY_EXPIRING bildirimi (bir kez).
-- =====================================================================
SET search_path = magfi, public;

INSERT INTO error_code (sqlstate, name, category, http_status, is_retryable, message_tr, message_en) VALUES
 ('MG050','RESIDENCY_INVALID','VALIDATION',422,FALSE,
  'Mukimlik belgesi geçersiz: ülke, geçerlilik aralığı, alındığı tarih ve belge numarasını kontrol edin.',
  'Invalid residency certificate: check the country, validity range, receipt date and document number.'),
 ('MG051','RESIDENCY_OVERLAP','BUSINESS',409,FALSE,
  'Bu ülke için geçerlilik aralığı çakışan bir mukimlik belgesi zaten kayıtlı.',
  'A residency certificate with an overlapping validity range already exists for this country.');

ALTER TABLE residency_certificate
    ADD COLUMN warn_days SMALLINT NOT NULL DEFAULT 30 CHECK (warn_days BETWEEN 1 AND 365);

-- ---------- Değişiklik tarihçesi (değiştirilemez) ----------
CREATE TABLE residency_certificate_history (
    residency_history_id     BIGINT      GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    residency_certificate_id BIGINT      NOT NULL REFERENCES residency_certificate(residency_certificate_id),
    crm_account_id           BIGINT      NOT NULL REFERENCES crm_account(crm_account_id),
    country_id               BIGINT      NOT NULL REFERENCES jurisdiction(jurisdiction_id),
    valid_period             DATERANGE   NOT NULL,
    received_on              DATE        NOT NULL,
    document_ref             TEXT        NOT NULL,
    changed_by               BIGINT      REFERENCES crm_account(crm_account_id),
    changed_at               TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp()
);
CREATE INDEX residency_history_ix ON residency_certificate_history (crm_account_id, residency_certificate_id);
CREATE TRIGGER residency_history_append_only BEFORE UPDATE OR DELETE ON residency_certificate_history
    FOR EACH ROW EXECUTE FUNCTION fn_append_only();
CREATE TRIGGER residency_history_no_truncate BEFORE TRUNCATE ON residency_certificate_history
    FOR EACH STATEMENT EXECUTE FUNCTION fn_append_only();

CREATE FUNCTION fn_residency_history() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = magfi, public AS $$
BEGIN
    INSERT INTO residency_certificate_history (residency_certificate_id, crm_account_id, country_id, valid_period,
        received_on, document_ref, changed_by)
    VALUES (NEW.residency_certificate_id, NEW.crm_account_id, NEW.country_id, NEW.valid_period, NEW.received_on,
        NEW.document_ref, NULLIF(current_setting('magfi.actor_id', true), '')::BIGINT);
    RETURN NULL;
END $$;
CREATE TRIGGER residency_certificate_history_row AFTER INSERT OR UPDATE ON residency_certificate
    FOR EACH ROW EXECUTE FUNCTION fn_residency_history();

-- ---------- Anlaşma oranları ----------
CREATE TABLE dtt_rate (
    dtt_rate_id          BIGINT       GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    source_country_id    BIGINT       NOT NULL REFERENCES jurisdiction(jurisdiction_id),
    residence_country_id BIGINT       NOT NULL REFERENCES jurisdiction(jurisdiction_id),
    rate                 NUMERIC(9,6) NOT NULL CHECK (rate BETWEEN 0 AND 1),
    valid_period         DATERANGE    NOT NULL,
    CONSTRAINT dtt_rate_pair CHECK (source_country_id <> residence_country_id),
    CONSTRAINT dtt_rate_no_overlap EXCLUDE USING gist (
        source_country_id WITH =, residence_country_id WITH =, valid_period WITH &&)
);
CREATE TRIGGER dtt_rate_audit AFTER INSERT OR UPDATE OR DELETE ON dtt_rate
    FOR EACH ROW EXECUTE FUNCTION fn_audit_row('dtt_rate_id');

-- ÖRNEK oranlar (S18: Türkiye'de iç oran %15, anlaşma oranı %10)
INSERT INTO dtt_rate (source_country_id, residence_country_id, rate, valid_period)
SELECT s.jurisdiction_id, r.jurisdiction_id, 0.10, daterange('2019-01-01', NULL)
  FROM jurisdiction s, jurisdiction r
 WHERE s.level = 'COUNTRY' AND s.iso_country_code = 'TR' AND r.level = 'COUNTRY' AND r.iso_country_code IN ('RO','KZ','SA');

-- Geçerli belgeye dayanan en düşük anlaşma oranı; yoksa NULL
CREATE FUNCTION fn_dtt_rate(p_account BIGINT, p_source BIGINT, p_on DATE) RETURNS NUMERIC
LANGUAGE sql STABLE SET search_path = magfi, public AS $$
    SELECT min(d.rate)
      FROM residency_certificate c
      JOIN dtt_rate d ON d.residence_country_id = c.country_id AND d.source_country_id = p_source AND d.valid_period @> p_on
     WHERE c.crm_account_id = p_account AND c.valid_period @> p_on;
$$;

-- İç mevzuat stopaj kuralını, anlaşma daha düşükse DTT oranı ve gerekçesiyle döndürür
CREATE FUNCTION fn_dtt_apply(p_rule tax_rule, p_account BIGINT, p_on DATE) RETURNS tax_rule
LANGUAGE plpgsql STABLE SET search_path = magfi, public AS $$
DECLARE v_rate NUMERIC := fn_dtt_rate(p_account, p_rule.jurisdiction_id, p_on);
BEGIN
    IF p_rule.tax_type = 'WHT' AND v_rate IS NOT NULL AND v_rate < p_rule.rate THEN
        p_rule.rate := v_rate;
        p_rule.reason_code := 'DTT_REDUCED';
    END IF;
    RETURN p_rule;
END $$;

-- ---------- Belge kaydı ve düzeltme ----------
-- p_id NULL: yeni belge. p_from ve p_to geçerliliğin ilk ve son günüdür (ikisi de dahil).
CREATE FUNCTION fn_residency_save(p_account BIGINT, p_id BIGINT, p_country BIGINT, p_from DATE, p_to DATE,
                                  p_received DATE, p_ref TEXT, p_actor BIGINT) RETURNS BIGINT
LANGUAGE plpgsql SET search_path = magfi, public AS $$
DECLARE v_id BIGINT; v_ref TEXT := trim(coalesce(p_ref, ''));
BEGIN
    IF p_actor IS DISTINCT FROM p_account AND NOT EXISTS (
         SELECT 1 FROM crm_account WHERE crm_account_id = p_actor AND role IN ('PLATFORM_ADMIN','FINANCE','COMPLIANCE')) THEN
        RAISE EXCEPTION 'Belge size ait değil' USING ERRCODE = 'MG018';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM jurisdiction WHERE jurisdiction_id = p_country AND level = 'COUNTRY')
       OR p_from IS NULL OR p_to IS NULL OR p_to < p_from
       OR p_received IS NULL OR p_received > fn_entity_today(fn_default_entity())
       OR length(v_ref) < 3 OR length(v_ref) > 100 THEN
        RAISE EXCEPTION 'Mukimlik belgesi geçersiz' USING ERRCODE = 'MG050';
    END IF;
    PERFORM set_config('magfi.actor_id', p_actor::TEXT, true);
    BEGIN
        IF p_id IS NULL THEN
            INSERT INTO residency_certificate (crm_account_id, country_id, valid_period, received_on, document_ref)
            VALUES (p_account, p_country, daterange(p_from, p_to, '[]'), p_received, v_ref)
            RETURNING residency_certificate_id INTO v_id;
        ELSE
            UPDATE residency_certificate SET country_id = p_country, valid_period = daterange(p_from, p_to, '[]'),
                   received_on = p_received, document_ref = v_ref
             WHERE residency_certificate_id = p_id AND crm_account_id = p_account
            RETURNING residency_certificate_id INTO v_id;
            IF v_id IS NULL THEN RAISE EXCEPTION 'Belge bulunamadı' USING ERRCODE = 'P0002'; END IF;
        END IF;
    EXCEPTION WHEN exclusion_violation THEN
        RAISE EXCEPTION 'Geçerlilik aralığı çakışıyor' USING ERRCODE = 'MG051';
    END;
    RETURN v_id;
END $$;

-- ---------- Bitiş uyarısı ----------
-- Son geçerlilik gününe warn_days ya da daha az gün kalan belgeler. Aynı belge ve bitiş tarihi için bir kez bildirilir;
-- aynı ülkede devamı kayıtlıysa uyarılmaz. Dönüş: üretilen bildirim sayısı.
CREATE FUNCTION fn_residency_reminders(p_today DATE DEFAULT fn_entity_today(fn_default_entity())) RETURNS INT
LANGUAGE plpgsql SET search_path = magfi, public AS $$
DECLARE c RECORD; v_n INT := 0;
BEGIN
    FOR c IN SELECT r.*, upper(r.valid_period) - 1 AS last_day, j.iso_country_code
               FROM residency_certificate r JOIN jurisdiction j ON j.jurisdiction_id = r.country_id
              WHERE upper(r.valid_period) - 1 BETWEEN p_today AND p_today + r.warn_days
                AND NOT EXISTS (SELECT 1 FROM residency_certificate x
                                 WHERE x.crm_account_id = r.crm_account_id AND x.country_id = r.country_id
                                   AND x.valid_period @> upper(r.valid_period)) LOOP
        CONTINUE WHEN EXISTS (SELECT 1 FROM notification n WHERE n.template_code = 'RESIDENCY_EXPIRING'
                                 AND n.related_type = 'RESIDENCY' AND n.related_id = c.residency_certificate_id
                                 AND n.template_params ->> 'valid_until' = c.last_day::TEXT);
        IF fn_notify(c.crm_account_id, 'RESIDENCY_EXPIRING',
                     jsonb_build_object('country', c.iso_country_code, 'valid_until', c.last_day::TEXT),
                     'RESIDENCY', c.residency_certificate_id) IS NOT NULL THEN
            v_n := v_n + 1;
        END IF;
    END LOOP;
    RETURN v_n;
END $$;

-- ---------- Ödeme hesabı (410'daki tanım; yalnız stopajda fn_dtt_apply satırı eklendi) ----------
CREATE OR REPLACE FUNCTION fn_payout_quote(p_campaign BIGINT, p_community BIGINT, p_gross NUMERIC,
    OUT cur CHAR(3), OUT local_cur CHAR(3), OUT commission_rule_id BIGINT, OUT commission_rate NUMERIC,
    OUT commission NUMERIC, OUT tax NUMERIC, OUT net_commission NUMERIC,
    OUT share_gross NUMERIC, OUT withholding NUMERIC, OUT share NUMERIC, OUT taxes JSONB,
    OUT fx_rate_id BIGINT, OUT fx_rate NUMERIC, OUT share_local NUMERIC,
    OUT spread_rule_id BIGINT, OUT spread_rate NUMERIC, OUT customer_rate NUMERIC, OUT spread_local NUMERIC)
LANGUAGE plpgsql SET search_path = magfi, public AS $$
#variable_conflict use_column
DECLARE
    v_c RECORD; v_cm RECORD; v_owner RECORD; v_cr RECORD; r tax_rule; v_rules tax_rule[];
    v_today DATE := fn_entity_today(fn_default_entity()); v_net NUMERIC; v_base NUMERIC; v_tax NUMERIC;
BEGIN
    IF p_gross IS NULL OR p_gross <= 0 THEN RAISE EXCEPTION 'Tutar pozitif olmalı' USING ERRCODE = '22023'; END IF;
    SELECT * INTO v_c FROM campaign c WHERE c.campaign_id = p_campaign;
    IF NOT FOUND THEN RAISE EXCEPTION 'Kampanya bulunamadı' USING ERRCODE = 'P0002'; END IF;
    SELECT * INTO v_cm FROM community cm WHERE cm.community_id = p_community AND cm.is_active;
    IF NOT FOUND THEN RAISE EXCEPTION 'Topluluk bulunamadı' USING ERRCODE = 'P0002'; END IF;
    SELECT * INTO v_owner FROM crm_account a WHERE a.crm_account_id = v_cm.owner_id;
    cur := v_c.currency_code;
    local_cur := v_cm.currency_code;

    -- komisyon kuralı (FR-06): topluluk ülkesine özel kural genel kurala tercih edilir
    commission := 0;
    SELECT * INTO v_cr FROM commission_rule r
     WHERE r.applies_to = 'COMMUNITY_OWNER' AND r.segment = v_owner.segment AND r.valid_period @> v_today
       AND r.volume_range @> p_gross AND (r.jurisdiction_id IS NULL OR r.jurisdiction_id = v_cm.country_id)
     ORDER BY r.jurisdiction_id NULLS LAST LIMIT 1;
    IF FOUND THEN
        commission_rule_id := v_cr.commission_rule_id;
        commission_rate := v_cr.rate;
        commission := fn_round_money(p_gross * v_cr.rate, cur);
    END IF;

    v_rules := ARRAY(SELECT t FROM fn_applicable_taxes(v_owner.crm_account_id, v_cm.country_id, v_today) t);
    -- Komisyonun içindeki vergiler aynı net tutar üzerinden hesaplanır: net = komisyon ÷ (1 + oranlar toplamı)
    SELECT commission / (1 + COALESCE(sum(t.rate), 0)) INTO v_net FROM unnest(v_rules) t WHERE t.tax_type <> 'WHT';
    SELECT COALESCE(sum(fn_round_money(v_net * t.rate, cur)), 0) INTO tax FROM unnest(v_rules) t WHERE t.tax_type <> 'WHT';
    net_commission := commission - tax;
    share_gross := p_gross - commission;
    withholding := 0;
    taxes := '[]'::jsonb;
    FOREACH r IN ARRAY v_rules LOOP
        IF r.tax_type = 'WHT' THEN
            r := fn_dtt_apply(r, v_owner.crm_account_id, v_today);   -- FR-30/FR-51: geçerli mukimlik belgesi → anlaşma oranı
            v_base := share_gross;
            v_tax := fn_round_money(share_gross * r.rate, cur);
            withholding := withholding + v_tax;
        ELSE
            CONTINUE WHEN commission = 0;
            v_base := net_commission;
            v_tax := fn_round_money(v_net * r.rate, cur);
        END IF;
        taxes := taxes || jsonb_build_object('tax_rule_id', r.tax_rule_id, 'tax_type', r.tax_type, 'base', v_base, 'rate', r.rate,
                                             'amount', v_tax, 'liable_party', r.liable_party, 'reason_code', r.reason_code);
    END LOOP;
    share := share_gross - withholding;

    -- topluluk para birimine dönüşüm (FR-15–17)
    IF v_cm.currency_code <> v_c.currency_code THEN
        SELECT r.rate_id, r.rate INTO fx_rate_id, fx_rate FROM fn_fx_rate(v_c.currency_code, v_cm.currency_code) r;
        -- FR-19: referans kurun üzerine makas; topluluk sahibi müşteri kuruyla alır, fark kambiyo geliridir
        SELECT s.spread_rule_id, s.rate INTO spread_rule_id, spread_rate FROM fn_fx_spread(v_cm.country_id, v_owner.segment, v_today) s;
        spread_rate := COALESCE(spread_rate, 0);
        customer_rate := round(fx_rate * (1 - spread_rate), 10);
        share_local := fn_round_money(share * fx_rate * (1 - spread_rate), local_cur);
        spread_local := fn_round_money(share * fx_rate, local_cur) - share_local;
    ELSE
        share_local := share;
        spread_rate := 0;
        spread_local := 0;
    END IF;
END $$;

GRANT SELECT ON residency_certificate_history, dtt_rate TO magfi_app, magfi_auditor, magfi_reporting;
GRANT EXECUTE ON FUNCTION fn_dtt_rate(BIGINT, BIGINT, DATE), fn_dtt_apply(tax_rule, BIGINT, DATE),
    fn_residency_save(BIGINT, BIGINT, BIGINT, DATE, DATE, DATE, TEXT, BIGINT), fn_residency_reminders(DATE) TO magfi_app;
