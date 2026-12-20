-- NFR-12: Aynı IP adresinden kısa süre içinde farklı ülkelerin kartlarıyla bakiye yükleme denemesi otomatik
-- fraud uyarısı (aml_case) üretir; yöneticilere bildirim gider. Uyum incelemesi vakayı kapatır ya da
-- şüpheli işlem bildirimi (STR) kuyruğuna alır.
SET search_path = magfi, public;

INSERT INTO error_code (sqlstate, name, category, http_status, is_retryable, message_tr, message_en) VALUES
 ('MG040','AML_CASE_NOT_ALLOWED','BUSINESS',409,FALSE,
  'Bu vaka için bu işlem yapılamaz: vaka kapanmış ya da bildirilmiş.',
  'This action is not allowed for this case: it is already closed or reported.');

ALTER TABLE notification DROP CONSTRAINT notification_template_code_check;
ALTER TABLE notification ADD CONSTRAINT notification_template_code_check CHECK (template_code IN (
    'OTP_WITHDRAWAL','OTP_CONTACT_VERIFY','WITHDRAWAL_STATUS','CHARGEBACK_NOTICE','WHT_CERT_OVERDUE',
    'RESIDENCY_EXPIRING','REGISTRATION_DEADLINE','PERIOD_CLOSE_REMINDER','EXPORT_READY',
    'TOPUP_CONFIRMED','CAMPAIGN_FUNDED','PAYOUT_RECEIVED','TELEGRAM_LINKED','WELCOME',
    'OFFER_RECEIVED','OFFER_ACCEPTED','OFFER_REJECTED','OFFER_CANCELLED','OFFER_PUBLISHED',
    'COMMUNITY_APPROVED','COMMUNITY_REJECTED','REFUND_COMPLETED',
    'CHARGEBACK_HOLD','CHARGEBACK_RELEASED','CHARGEBACK_COLLECTED','CHARGEBACK_WON','CHARGEBACK_LOST',
    'KYC_APPROVED','KYC_REJECTED','FRAUD_ALERT'));

-- Ödeme sağlayıcısının kartın BIN'inden bildirdiği ülke ve isteğin geldiği IP
ALTER TABLE topup ADD COLUMN card_country    CHAR(2) CHECK (card_country ~ '^[A-Z]{2}$'),
                  ADD COLUMN client_ip       INET,
                  ADD COLUMN card_attempt_at TIMESTAMPTZ;
CREATE INDEX topup_client_ip_idx ON topup (client_ip, card_attempt_at) WHERE client_ip IS NOT NULL;
GRANT UPDATE (card_country, client_ip, card_attempt_at) ON topup TO magfi_app;

ALTER TABLE aml_case ADD COLUMN client_ip   INET,
                     ADD COLUMN details     JSONB NOT NULL DEFAULT '{}'::jsonb,
                     ADD COLUMN reviewed_at TIMESTAMPTZ;
CREATE INDEX aml_case_open_idx ON aml_case (crm_account_id, rule_code) WHERE status IN ('OPEN','UNDER_REVIEW');
GRANT UPDATE (details, reviewed_at) ON aml_case TO magfi_app;

-- Kural parametreleri yapılandırılabilir
CREATE TABLE fraud_rule (
    rule_code       TEXT     PRIMARY KEY,
    description     TEXT     NOT NULL,
    window_minutes  INT      NOT NULL CHECK (window_minutes BETWEEN 1 AND 10080),
    min_countries   INT      NOT NULL CHECK (min_countries >= 2),
    is_active       BOOLEAN  NOT NULL DEFAULT TRUE
);
INSERT INTO fraud_rule VALUES
 ('IP_MULTI_COUNTRY_CARD', 'Aynı IP adresinden kısa sürede farklı ülkelerin kartlarıyla bakiye yükleme denemesi', 60, 2, TRUE);
GRANT SELECT ON fraud_rule TO magfi_app, magfi_auditor, magfi_reporting;

-- Kart denemesini kaydeder ve kuralı değerlendirir. Ödeme sonucu ne olursa olsun (onay/ret) çağrılır:
-- kural "yüklemeye çalışılmasını" yakalar. Tetiklenirse o IP'den deneme yapan her hesap için açık vaka
-- açılır (açık vaka varsa ayrıntısı güncellenir) ve yönetici/uyum hesaplarına bildirim gider.
CREATE FUNCTION fn_card_attempt(p_topup BIGINT, p_card_country TEXT, p_ip INET, p_actor BIGINT)
RETURNS INT LANGUAGE plpgsql SET search_path = magfi, public AS $$
DECLARE v_t RECORD; v_rule fraud_rule; v_countries TEXT[]; v_acc RECORD; v_case BIGINT; v_new INT := 0; v_staff RECORD;
        v_details JSONB;
BEGIN
    SELECT t.topup_id, t.payment_method, w.crm_account_id INTO v_t
      FROM topup t JOIN wallet w USING (wallet_id) WHERE t.topup_id = p_topup FOR UPDATE OF t;
    IF NOT FOUND THEN RAISE EXCEPTION 'Ödeme bulunamadı' USING ERRCODE = 'P0002'; END IF;
    IF v_t.crm_account_id <> p_actor THEN RAISE EXCEPTION 'Ödeme size ait değil' USING ERRCODE = 'MG018'; END IF;
    IF v_t.payment_method <> 'CARD' OR p_ip IS NULL OR p_card_country IS NULL THEN RETURN 0; END IF;
    UPDATE topup SET card_country = upper(p_card_country), client_ip = p_ip, card_attempt_at = now() WHERE topup_id = p_topup;

    SELECT * INTO v_rule FROM fraud_rule WHERE rule_code = 'IP_MULTI_COUNTRY_CARD' AND is_active;
    IF NOT FOUND THEN RETURN 0; END IF;
    SELECT array_agg(DISTINCT card_country ORDER BY card_country) INTO v_countries
      FROM topup WHERE client_ip = p_ip AND card_attempt_at > now() - make_interval(mins => v_rule.window_minutes);
    IF cardinality(v_countries) < v_rule.min_countries THEN RETURN 0; END IF;

    FOR v_acc IN
        SELECT w.crm_account_id, array_agg(t.topup_id ORDER BY t.topup_id) AS topups
          FROM topup t JOIN wallet w USING (wallet_id)
         WHERE t.client_ip = p_ip AND t.card_attempt_at > now() - make_interval(mins => v_rule.window_minutes)
         GROUP BY w.crm_account_id
    LOOP
        v_details := jsonb_build_object('countries', to_jsonb(v_countries), 'topups', to_jsonb(v_acc.topups),
                                        'window_minutes', v_rule.window_minutes);
        SELECT aml_case_id INTO v_case FROM aml_case
         WHERE crm_account_id = v_acc.crm_account_id AND rule_code = v_rule.rule_code AND client_ip = p_ip
           AND status IN ('OPEN','UNDER_REVIEW') FOR UPDATE;
        IF FOUND THEN
            UPDATE aml_case SET details = v_details WHERE aml_case_id = v_case;
        ELSE
            INSERT INTO aml_case (rule_code, crm_account_id, client_ip, details)
            VALUES (v_rule.rule_code, v_acc.crm_account_id, p_ip, v_details) RETURNING aml_case_id INTO v_case;
            v_new := v_new + 1;
            FOR v_staff IN SELECT crm_account_id FROM crm_account WHERE role IN ('PLATFORM_ADMIN','COMPLIANCE') LOOP
                PERFORM fn_notify(v_staff.crm_account_id, 'FRAUD_ALERT',
                                  jsonb_build_object('case', v_case, 'ip', host(p_ip), 'countries', array_to_string(v_countries, ', ')),
                                  'AML_CASE', v_case);
            END LOOP;
        END IF;
    END LOOP;
    RETURN v_new;
END $$;
GRANT EXECUTE ON FUNCTION fn_card_attempt(BIGINT, TEXT, INET, BIGINT) TO magfi_app;

-- Uyum incelemesi: REVIEW (incelemeye al), CLOSE (gerekçeyle kapat), REPORT (STR kuyruğuna al)
CREATE FUNCTION fn_aml_case_review(p_case BIGINT, p_action TEXT, p_note TEXT, p_actor BIGINT)
RETURNS VOID LANGUAGE plpgsql SET search_path = magfi, public AS $$
DECLARE v_c RECORD; v_q BIGINT; v_payload TEXT;
BEGIN
    IF NOT EXISTS (SELECT 1 FROM crm_account WHERE crm_account_id = p_actor AND role IN ('PLATFORM_ADMIN','COMPLIANCE')) THEN
        RAISE EXCEPTION 'Şüpheli işlem vakalarını yalnız yönetici veya uyum ekibi inceler' USING ERRCODE = '42501';
    END IF;
    SELECT a.*, c.residency_region INTO v_c FROM aml_case a JOIN crm_account c USING (crm_account_id)
     WHERE a.aml_case_id = p_case FOR UPDATE OF a;
    IF NOT FOUND THEN RAISE EXCEPTION 'Vaka bulunamadı' USING ERRCODE = 'P0002'; END IF;
    IF v_c.status NOT IN ('OPEN','UNDER_REVIEW') OR (p_action = 'REVIEW' AND v_c.status <> 'OPEN') THEN
        RAISE EXCEPTION 'Vaka % durumunda: %', v_c.status, p_action USING ERRCODE = 'MG040';
    END IF;
    IF p_action IN ('CLOSE','REPORT') AND length(trim(coalesce(p_note, ''))) < 3 THEN
        RAISE EXCEPTION 'Karar gerekçesi zorunlu' USING ERRCODE = '23514';
    END IF;
    IF p_action = 'REVIEW' THEN
        UPDATE aml_case SET status = 'UNDER_REVIEW', reviewed_by = p_actor WHERE aml_case_id = p_case;
    ELSIF p_action = 'CLOSE' THEN
        UPDATE aml_case SET status = 'CLOSED_NO_ACTION', reviewed_by = p_actor, reviewed_at = now(), review_result = trim(p_note)
         WHERE aml_case_id = p_case;
    ELSIF p_action = 'REPORT' THEN
        v_payload := jsonb_build_object('case', p_case, 'rule', v_c.rule_code, 'account', v_c.crm_account_id,
                                        'ip', host(v_c.client_ip), 'details', v_c.details, 'note', trim(p_note))::TEXT;
        INSERT INTO external_compliance_queue (target_system, reference_type, reference_id, payload_hash, payload_enc, residency_region)
        VALUES ('STR', 'AML_CASE', p_case, encode(digest(v_payload, 'sha256'), 'hex'), pgp_sym_encrypt(v_payload, fn_data_key()),
                v_c.residency_region)
        RETURNING queue_id INTO v_q;
        UPDATE aml_case SET status = 'REPORTED', str_queue_id = v_q, reviewed_by = p_actor, reviewed_at = now(),
               review_result = trim(p_note) WHERE aml_case_id = p_case;
    ELSE
        RAISE EXCEPTION 'Geçersiz işlem: %', p_action USING ERRCODE = '22023';
    END IF;
END $$;
GRANT EXECUTE ON FUNCTION fn_aml_case_review(BIGINT, TEXT, TEXT, BIGINT) TO magfi_app;
