-- =====================================================================
-- 630 · Para birimi yönetimi, dönem açma, bölüm bakımı ve değişiklik gerekçesi
--   · FR-01, FR-14: para birimi veriyle eklenir ve pasife alınır; pasif para biriminde yeni yükleme, kampanya ve
--     topluluk açılmaz. Var olan bakiye çekilebilir, açık ödemeler tamamlanır.
--   · FR-47, DR-26: muhasebe ve vergi dönemleri uygulamadan açılır; içinde bulunulan ve izleyen ay kendiliğinden açılır.
--   · DR-17: aylık bölümler bir yıl ileriye kadar kendiliğinden açılır.
--   · NFR-05: oran, komisyon, kural ve yetki değişikliği gerekçesiz yapılamaz.
-- =====================================================================
SET search_path = magfi, public;

INSERT INTO error_code (sqlstate, name, category, http_status, is_retryable, message_tr, message_en) VALUES
 ('MG081','CURRENCY_INACTIVE','BUSINESS',409,FALSE,
  'Bu para birimi kullanıma kapalı; yeni işlem açılamaz.', 'This currency is inactive; new transactions cannot be opened.'),
 ('MG082','CURRENCY_INVALID','VALIDATION',400,FALSE,
  'Para birimi geçersiz: ISO 4217 kodu (3 harf), sayısal kod (3 rakam), ad ve 0-4 arası ondalık basamak gerekir; kullanılmış para biriminin basamağı değişmez, şirketin ve ülkelerin beyan para birimi kapatılamaz.',
  'The currency is invalid or cannot be changed.'),
 ('MG083','PERIOD_INVALID','VALIDATION',400,FALSE,
  'Dönem geçersiz: başlangıç bitişten önce olmalı ve aynı türde başka bir dönemle çakışmamalı.',
  'The period is invalid or overlaps an existing one.'),
 ('MG084','REASON_REQUIRED','VALIDATION',400,FALSE,
  'Değişikliğin gerekçesini yazın (en az 3 karakter); denetim izine kaydedilir.',
  'Enter the reason for the change (at least 3 characters).');

-- ---------------------------------------------------------------------
-- 1. Para birimi (FR-01, FR-14)
-- ---------------------------------------------------------------------
CREATE TRIGGER currency_audit AFTER INSERT OR DELETE OR UPDATE ON currency
    FOR EACH ROW EXECUTE FUNCTION fn_audit_row('currency_code');

CREATE FUNCTION fn_currency_set(p_code TEXT, p_numeric TEXT, p_name TEXT, p_minor_unit INT, p_active BOOLEAN, p_actor BIGINT)
RETURNS VOID LANGUAGE plpgsql SECURITY DEFINER SET search_path = magfi, public AS $$
DECLARE v_code TEXT := upper(btrim(COALESCE(p_code, ''))); v_num TEXT := btrim(COALESCE(p_numeric, ''));
        v_name TEXT := btrim(COALESCE(p_name, '')); c currency;
BEGIN
    IF NOT fn_is_finance(p_actor) THEN RAISE EXCEPTION 'Para birimi yetkisi yok' USING ERRCODE = '42501'; END IF;
    IF v_code !~ '^[A-Z]{3}$' OR v_num !~ '^[0-9]{3}$' OR length(v_name) NOT BETWEEN 2 AND 60 OR p_minor_unit IS NULL OR p_minor_unit NOT BETWEEN 0 AND 4
       OR p_active IS NULL OR EXISTS (SELECT 1 FROM currency WHERE btrim(numeric_code::text) = v_num AND currency_code <> v_code) THEN
        RAISE EXCEPTION 'Para birimi geçersiz: %', v_code USING ERRCODE = 'MG082';
    END IF;
    PERFORM set_config('magfi.actor_id', p_actor::TEXT, true);
    SELECT * INTO c FROM currency WHERE currency_code = v_code FOR UPDATE;
    IF NOT FOUND THEN
        INSERT INTO currency (currency_code, numeric_code, name, minor_unit, is_active) VALUES (v_code, v_num, v_name, p_minor_unit, p_active);
        RETURN;
    END IF;
    -- Basamak değişirse eski tutarların yuvarlaması tutmaz: hesabı olan para biriminde sabittir
    IF c.minor_unit <> p_minor_unit AND EXISTS (SELECT 1 FROM account WHERE currency_code = v_code) THEN
        RAISE EXCEPTION 'Kullanılmış para biriminin basamağı değişmez: %', v_code USING ERRCODE = 'MG082';
    END IF;
    IF NOT p_active AND (EXISTS (SELECT 1 FROM legal_entity WHERE functional_currency = v_code AND is_active)
                      OR EXISTS (SELECT 1 FROM jurisdiction WHERE reporting_currency = v_code AND level = 'COUNTRY' AND is_active)) THEN
        RAISE EXCEPTION 'Beyan ya da fonksiyonel para birimi kapatılamaz: %', v_code USING ERRCODE = 'MG082';
    END IF;
    UPDATE currency SET numeric_code = v_num, name = v_name, minor_unit = p_minor_unit, is_active = p_active WHERE currency_code = v_code;
END $$;

CREATE FUNCTION fn_currency_active_guard() RETURNS TRIGGER
LANGUAGE plpgsql SET search_path = magfi, public AS $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM currency WHERE currency_code = NEW.currency_code AND is_active) THEN
        RAISE EXCEPTION 'Para birimi kullanıma kapalı: %', NEW.currency_code USING ERRCODE = 'MG081';
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER topup_currency_active     BEFORE INSERT ON topup     FOR EACH ROW EXECUTE FUNCTION fn_currency_active_guard();
CREATE TRIGGER campaign_currency_active  BEFORE INSERT ON campaign  FOR EACH ROW EXECUTE FUNCTION fn_currency_active_guard();
CREATE TRIGGER community_currency_active BEFORE INSERT OR UPDATE OF currency_code ON community
    FOR EACH ROW EXECUTE FUNCTION fn_currency_active_guard();

-- ---------------------------------------------------------------------
-- 2. Muhasebe ve vergi dönemleri (FR-47, DR-26)
-- ---------------------------------------------------------------------
CREATE FUNCTION fn_period_open(p_entity BIGINT, p_type TEXT, p_from DATE, p_to DATE, p_actor BIGINT)
RETURNS BIGINT LANGUAGE plpgsql SECURITY DEFINER SET search_path = magfi, public AS $$
DECLARE v_id BIGINT;
BEGIN
    IF NOT fn_is_finance(p_actor) THEN RAISE EXCEPTION 'Dönem açma yetkisi yok' USING ERRCODE = '42501'; END IF;
    IF p_type NOT IN ('ACCOUNTING','TAX') OR p_type IS NULL OR p_from IS NULL OR p_to IS NULL OR p_to < p_from
       OR NOT EXISTS (SELECT 1 FROM legal_entity WHERE legal_entity_id = p_entity AND is_active) THEN
        RAISE EXCEPTION 'Dönem geçersiz' USING ERRCODE = 'MG083';
    END IF;
    PERFORM set_config('magfi.actor_id', p_actor::TEXT, true);
    PERFORM set_config('magfi.reason', COALESCE(NULLIF(current_setting('magfi.reason', true), ''), 'Dönem açılışı'), true);
    INSERT INTO accounting_period (legal_entity_id, period_type, period) VALUES (p_entity, p_type, daterange(p_from, p_to, '[]'))
    RETURNING accounting_period_id INTO v_id;
    RETURN v_id;
EXCEPTION WHEN exclusion_violation THEN
    RAISE EXCEPTION 'Dönem çakışıyor: % - %', p_from, p_to USING ERRCODE = 'MG083';
END $$;

-- İçinde bulunulan ve izleyen aylar: finansın açtığı dönemle (ör. üç aylık vergi dönemi) çakışan ay atlanır
CREATE FUNCTION fn_periods_ensure(p_months_ahead INT DEFAULT 1) RETURNS INT
LANGUAGE plpgsql SECURITY DEFINER SET search_path = magfi, public AS $$
DECLARE v_n INT; v_reason TEXT := current_setting('magfi.reason', true);
BEGIN
    PERFORM set_config('magfi.reason', 'Zamanlanmış dönem açılışı', true);
    INSERT INTO accounting_period (legal_entity_id, period_type, period)
    SELECT e.legal_entity_id, t.kind, m.r
      FROM legal_entity e CROSS JOIN (VALUES ('ACCOUNTING'), ('TAX')) t(kind)
      CROSS JOIN LATERAL (SELECT daterange(g::date, (g + INTERVAL '1 month')::date) AS r
                            FROM generate_series(date_trunc('month', fn_entity_today(e.legal_entity_id)::timestamp),
                                                 date_trunc('month', fn_entity_today(e.legal_entity_id)::timestamp) + make_interval(months => LEAST(GREATEST(p_months_ahead, 0), 24)),
                                                 INTERVAL '1 month') g) m
     WHERE e.is_active AND NOT EXISTS (SELECT 1 FROM accounting_period p
             WHERE p.legal_entity_id = e.legal_entity_id AND p.period_type = t.kind AND p.period && m.r)
    ON CONFLICT DO NOTHING;
    GET DIAGNOSTICS v_n = ROW_COUNT;
    PERFORM set_config('magfi.reason', COALESCE(v_reason, ''), true);
    RETURN v_n;
END $$;

-- Dönem kapatma da yetkiyle yapılır (yeniden açma zaten öyleydi); denetim izindeki gerekçesi boş kalmaz
DO $do$
DECLARE v_def TEXT;
BEGIN
    SELECT pg_get_functiondef('fn_close_period'::regproc) INTO v_def;
    IF position($a$    PERFORM set_config('magfi.actor_id', p_actor::text, true);$a$ IN v_def) = 0 THEN
        RAISE EXCEPTION 'fn_close_period beklenen biçimde değil';
    END IF;
    EXECUTE replace(v_def, $a$    PERFORM set_config('magfi.actor_id', p_actor::text, true);$a$,
$b$    IF NOT fn_is_finance(p_actor) THEN
        RAISE EXCEPTION 'Dönem kapatma yetkisi yok' USING ERRCODE = '42501';
    END IF;
    PERFORM set_config('magfi.actor_id', p_actor::text, true);
    PERFORM set_config('magfi.reason', COALESCE(NULLIF(current_setting('magfi.reason', true), ''), 'Dönem kapanışı'), true);$b$);
END $do$;

-- ---------------------------------------------------------------------
-- 3. Aylık bölümler (DR-17): bu aydan p_months sonrasına kadar eksik olanlar açılır
-- ---------------------------------------------------------------------
CREATE FUNCTION fn_create_partitions(p_months INT DEFAULT 12) RETURNS INT
LANGUAGE plpgsql SECURITY DEFINER SET search_path = magfi, public AS $$
DECLARE t RECORD; m DATE; v_name TEXT; v_n INT := 0; v_busy BOOLEAN;
BEGIN
    IF NOT pg_try_advisory_xact_lock(hashtext('magfi_partitions')) THEN RETURN 0; END IF;
    FOR t IN SELECT * FROM (VALUES ('financial_transaction', 'occurred_at'), ('ledger_line', 'posted_at'), ('tax_line', 'transaction_occurred_at')) v(tab, col) LOOP
        FOR m IN SELECT g::date FROM generate_series(date_trunc('month', current_date::timestamp),
                        date_trunc('month', current_date::timestamp) + make_interval(months => LEAST(GREATEST(p_months, 0), 60)), INTERVAL '1 month') g LOOP
            v_name := t.tab || '_' || to_char(m, 'YYYYMM');
            CONTINUE WHEN to_regclass('magfi.' || v_name) IS NOT NULL;
            -- Defter satırı taşınmaz (NFR-04): varsayılan bölümde bu aya ait kayıt varsa ay orada kalır
            EXECUTE format('SELECT EXISTS (SELECT 1 FROM %I WHERE %I >= %L AND %I < %L)', t.tab || '_default', t.col, m, t.col, (m + INTERVAL '1 month')::date) INTO v_busy;
            CONTINUE WHEN v_busy;
            EXECUTE format('CREATE TABLE %I PARTITION OF %I FOR VALUES FROM (%L) TO (%L)', v_name, t.tab, m, (m + INTERVAL '1 month')::date);
            v_n := v_n + 1;
        END LOOP;
    END LOOP;
    RETURN v_n;
END $$;

-- ---------------------------------------------------------------------
-- 4. Değişiklik gerekçesi (NFR-05): uygulama kullanıcısı kural tablolarını gerekçesiz değiştiremez
-- ---------------------------------------------------------------------
CREATE FUNCTION fn_reason_guard() RETURNS TRIGGER
LANGUAGE plpgsql SET search_path = magfi, public AS $$
BEGIN
    -- Kurulum, göç ve bakım (yönetici bağlantısı) kapsam dışıdır; uygulama her zaman magfi_app üyesiyle bağlanır
    IF length(btrim(COALESCE(current_setting('magfi.reason', true), ''))) < 3
       AND (current_setting('magfi.require_reason', true) = 'on'
            OR (pg_has_role(session_user, 'magfi_app', 'MEMBER') AND NOT (SELECT rolsuper FROM pg_roles WHERE rolname = session_user))) THEN
        RAISE EXCEPTION 'Değişiklik gerekçesi zorunlu: %', TG_TABLE_NAME USING ERRCODE = 'MG084';
    END IF;
    RETURN NULL;
END $$;
DO $do$
DECLARE t TEXT;
BEGIN
    FOREACH t IN ARRAY ARRAY['tax_rule','commission_rule','limit_fee_rule','fx_spread_rule','fx_quote_policy','fx_source_assignment','payout_hold_rule',
        'payout_document_rule','psp_fee_rule','entity_selection_rule','transfer_pricing_rule','dtt_rate','entity_jurisdiction_obligation','jurisdiction',
        'alarm_threshold','currency','retention_policy','kyc_withdrawal_threshold','fraud_rule','state_transition_rule'] LOOP
        EXECUTE format('CREATE TRIGGER %I BEFORE INSERT OR UPDATE OR DELETE ON %I FOR EACH STATEMENT EXECUTE FUNCTION fn_reason_guard()', t || '_reason', t);
    END LOOP;
END $do$;
-- Bu üç kural tablosunun değişikliği denetim izine yazılmıyordu
CREATE TRIGGER kyc_withdrawal_threshold_audit AFTER INSERT OR DELETE OR UPDATE ON kyc_withdrawal_threshold
    FOR EACH ROW EXECUTE FUNCTION fn_audit_row('currency_code');
CREATE TRIGGER fraud_rule_audit AFTER INSERT OR DELETE OR UPDATE ON fraud_rule FOR EACH ROW EXECUTE FUNCTION fn_audit_row('rule_code');

-- Kayıt eşiği aşıldığında yükümlülüğü sistemin kendisi günceller: ödeme gerekçe sorusuna takılmaz
DO $do$
DECLARE v_def TEXT; v_old TEXT := '    UPDATE entity_jurisdiction_obligation SET threshold_reached_on';
BEGIN
    SELECT pg_get_functiondef('fn_registration_threshold_check'::regproc) INTO v_def;
    IF position(v_old IN v_def) = 0 THEN RAISE EXCEPTION 'fn_registration_threshold_check beklenen biçimde değil'; END IF;
    EXECUTE replace(v_def, v_old, $b$    PERFORM set_config('magfi.reason', COALESCE(NULLIF(current_setting('magfi.reason', true), ''), 'Kayıt eşiği aşıldı (otomatik)'), true);
$b$ || v_old);
END $do$;

-- Rol, segment, statü, kimlik durumu ve risk puanı değişikliği (yetki ve profil tarihçesi: NFR-05, FR-34). Kişisel alanlar yazılmaz.
CREATE FUNCTION fn_audit_account_profile() RETURNS TRIGGER
LANGUAGE plpgsql SECURITY DEFINER SET search_path = magfi, public AS $$
DECLARE v_key TEXT := current_setting('magfi.audit_key', true); v_old JSONB; v_new JSONB;
BEGIN
    v_old := jsonb_build_object('role', OLD.role, 'segment', OLD.segment, 'b2b_status', OLD.b2b_status, 'kyc_status', OLD.kyc_status,
                                'risk_score', OLD.risk_score, 'country_id', OLD.country_id, 'tax_residence_country_id', OLD.tax_residence_country_id);
    v_new := jsonb_build_object('role', NEW.role, 'segment', NEW.segment, 'b2b_status', NEW.b2b_status, 'kyc_status', NEW.kyc_status,
                                'risk_score', NEW.risk_score, 'country_id', NEW.country_id, 'tax_residence_country_id', NEW.tax_residence_country_id);
    IF v_old = v_new THEN RETURN NULL; END IF;
    IF COALESCE(v_key, '') = '' THEN RAISE EXCEPTION 'Denetim anahtarı tanımlı değil (magfi.audit_key)' USING ERRCODE = 'MG012'; END IF;
    INSERT INTO audit_log (table_name, record_id, action, old_value_enc, new_value_enc, changed_by, reason)
    VALUES ('crm_account', NEW.crm_account_id::text, 'UPDATE', pgp_sym_encrypt(v_old::text, v_key), pgp_sym_encrypt(v_new::text, v_key),
            NULLIF(current_setting('magfi.actor_id', true), '')::BIGINT, NULLIF(current_setting('magfi.reason', true), ''));
    RETURN NULL;
END $$;
CREATE TRIGGER crm_account_profile_audit AFTER UPDATE ON crm_account FOR EACH ROW EXECUTE FUNCTION fn_audit_account_profile();

REVOKE ALL ON FUNCTION fn_currency_set(TEXT, TEXT, TEXT, INT, BOOLEAN, BIGINT), fn_period_open(BIGINT, TEXT, DATE, DATE, BIGINT),
    fn_periods_ensure(INT), fn_create_partitions(INT), fn_audit_account_profile() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION fn_currency_set(TEXT, TEXT, TEXT, INT, BOOLEAN, BIGINT), fn_period_open(BIGINT, TEXT, DATE, DATE, BIGINT),
    fn_periods_ensure(INT), fn_create_partitions(INT) TO magfi_app;
