-- =====================================================================
-- 480 · Sahtekârlık kuralı tetiklenince yüklemenin Beklemede tutulması (FR-38)
--   · Yeni yükleme durumu ON_HOLD (Beklemede): PENDING → ON_HOLD → CONFIRMED | FAILED.
--   · fn_card_attempt (290) kural tetiklenince vaka açar ve o hesabın penceredeki sonuçlanmamış yüklemelerini
--     Beklemede'ye alır (topup.hold_case_id); reklamverene TOPUP_HELD bildirimi gider.
--   · Beklemedeki ödemenin PSP onayı yalnız referansı kaydeder, bakiye yüklenmez (fn_topup_confirm).
--   · Vaka kararı: CLOSED_NO_ACTION → PSP onayı gelmiş beklemedeki yüklemeler onaylanır (bakiye yüklenir);
--     REPORTED (STR) → reddedilir (FAILED, bakiye yansımaz). Karar aml_case tetikleyicisiyle uygulanır.
-- =====================================================================
SET search_path = magfi, public;

ALTER TABLE topup DROP CONSTRAINT topup_status_check;
ALTER TABLE topup ADD CONSTRAINT topup_status_check CHECK (status IN (
    'PENDING','ON_HOLD','CONFIRMED','FAILED','REFUNDED_PARTIAL','REFUNDED_FULL','CHARGEBACK','CHARGEBACK_DISPUTE','CHARGEBACK_WON',
    'CHARGEBACK_LOST'));
ALTER TABLE topup ADD COLUMN hold_case_id BIGINT REFERENCES aml_case(aml_case_id);
CREATE INDEX topup_hold_case_ix ON topup (hold_case_id) WHERE hold_case_id IS NOT NULL;
GRANT UPDATE (hold_case_id) ON topup TO magfi_app;

INSERT INTO state_transition_rule (entity_type, from_state, to_state) VALUES
 ('TOPUP','PENDING','ON_HOLD'), ('TOPUP','ON_HOLD','CONFIRMED'), ('TOPUP','ON_HOLD','FAILED')
ON CONFLICT DO NOTHING;

INSERT INTO notification_template (template_code, description) VALUES
 ('TOPUP_HELD', 'Bakiye yükleme güvenlik incelemesine alındı')
ON CONFLICT DO NOTHING;

-- 290'daki tanım + bekletme
CREATE OR REPLACE FUNCTION fn_card_attempt(p_topup BIGINT, p_card_country TEXT, p_ip INET, p_actor BIGINT)
RETURNS INT LANGUAGE plpgsql SET search_path = magfi, public AS $$
DECLARE v_t RECORD; v_rule fraud_rule; v_countries TEXT[]; v_acc RECORD; v_case BIGINT; v_new INT := 0; v_staff RECORD;
        v_details JSONB; v_hold RECORD;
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
        -- FR-38: hesabın penceredeki henüz sonuçlanmamış yüklemeleri vaka kararına kadar Beklemede tutulur
        FOR v_hold IN SELECT t.topup_id, t.amount, t.currency_code FROM topup t
                       WHERE t.topup_id = ANY (v_acc.topups) AND t.status = 'PENDING' ORDER BY t.topup_id LOOP
            PERFORM fn_transition_state('TOPUP', v_hold.topup_id, 'ON_HOLD', p_actor, format('Sahtekârlık kuralı %s, vaka #%s', v_rule.rule_code, v_case));
            UPDATE topup SET hold_case_id = v_case WHERE topup_id = v_hold.topup_id;
            PERFORM fn_notify(v_acc.crm_account_id, 'TOPUP_HELD',
                jsonb_build_object('amount', v_hold.amount, 'currency', v_hold.currency_code, 'topup', v_hold.topup_id), 'TOPUP', v_hold.topup_id);
        END LOOP;
    END LOOP;
    RETURN v_new;
END $$;

-- 110'daki tanım + Beklemede kontrolü
CREATE OR REPLACE FUNCTION fn_topup_confirm(p_topup BIGINT, p_psp_ref TEXT, p_actor BIGINT) RETURNS BIGINT LANGUAGE plpgsql AS $$
DECLARE v_t RECORD; v_w RECORD; v_now TIMESTAMPTZ := now(); v_txn BIGINT; v_je BIGINT; v_ent BIGINT := fn_default_entity();
BEGIN
    -- FR-38: Beklemedeki ödemenin PSP onayı yalnız kaydedilir; bakiye uyum kararıyla yüklenir
    IF (SELECT status FROM topup WHERE topup_id = p_topup) = 'ON_HOLD'
       AND NOT EXISTS (SELECT 1 FROM crm_account WHERE crm_account_id = p_actor AND role IN ('PLATFORM_ADMIN','COMPLIANCE')) THEN
        UPDATE topup SET psp_reference = p_psp_ref WHERE topup_id = p_topup;
        RETURN NULL;
    END IF;
    PERFORM fn_transition_state('TOPUP', p_topup, 'CONFIRMED', p_actor,
        CASE WHEN (SELECT status FROM topup WHERE topup_id = p_topup) = 'ON_HOLD' THEN 'Uyum incelemesi: serbest bırakıldı' ELSE 'PSP onayı' END);
    SELECT * INTO v_t FROM topup WHERE topup_id = p_topup;
    UPDATE topup SET psp_reference = COALESCE(p_psp_ref, psp_reference) WHERE topup_id = p_topup;
    SELECT * INTO v_w FROM wallet WHERE wallet_id = v_t.wallet_id FOR UPDATE;
    INSERT INTO financial_transaction (occurred_at, transaction_type, idempotency_key_id, advertiser_id, topup_id,
                                       amount, currency_code, billing_entity_id, limit_fee_rule_id)
    VALUES (v_now, 'TOPUP', v_t.idempotency_key_id, v_w.crm_account_id, p_topup, v_t.amount, v_t.currency_code, v_ent, v_t.limit_fee_rule_id)
    RETURNING transaction_id INTO v_txn;
    INSERT INTO journal_entry (legal_entity_id, entry_date, entry_type, description, source_transaction_id, source_transaction_at, created_by)
    VALUES (v_ent, fn_entity_today(v_ent), 'TOPUP', format('Bakiye yükleme #%s (%s)', p_topup, COALESCE(p_psp_ref, v_t.psp_reference)), v_txn, v_now, p_actor)
    RETURNING journal_entry_id INTO v_je;
    PERFORM fn_line(v_je, fn_sys_account('PSP_CLEARING', v_t.currency_code), v_t.currency_code, v_t.amount, 0, v_now);
    PERFORM fn_line(v_je, v_w.available_account_id, v_t.currency_code, 0, v_t.amount - v_t.fee_amount, v_now);
    PERFORM fn_line(v_je, fn_sys_account('FEE_INCOME', v_t.currency_code), v_t.currency_code, 0, v_t.fee_amount, v_now);
    UPDATE wallet SET available_balance = available_balance + v_t.amount - v_t.fee_amount WHERE wallet_id = v_w.wallet_id;
    PERFORM fn_notify(v_w.crm_account_id, 'TOPUP_CONFIRMED',
        jsonb_build_object('amount', v_t.amount - v_t.fee_amount, 'currency', v_t.currency_code, 'fee', v_t.fee_amount), 'TOPUP', p_topup);
    RETURN v_txn;
END $$;

-- Vaka kararı beklemedeki yüklemelere uygulanır
CREATE FUNCTION fn_aml_case_hold_decision() RETURNS TRIGGER LANGUAGE plpgsql SET search_path = magfi, public AS $$
DECLARE t RECORD;
BEGIN
    FOR t IN SELECT topup_id, psp_reference FROM topup WHERE hold_case_id = NEW.aml_case_id AND status = 'ON_HOLD' ORDER BY topup_id LOOP
        IF NEW.status = 'CLOSED_NO_ACTION' AND t.psp_reference IS NOT NULL THEN
            PERFORM fn_topup_confirm(t.topup_id, NULL, NEW.reviewed_by);
        ELSE
            PERFORM fn_transition_state('TOPUP', t.topup_id, 'FAILED', NEW.reviewed_by,
                CASE WHEN NEW.status = 'REPORTED' THEN format('Uyum incelemesi: reddedildi (vaka #%s)', NEW.aml_case_id)
                     ELSE 'Uyum incelemesi kapandı; ödeme sağlayıcısı onayı gelmemişti' END);
        END IF;
    END LOOP;
    RETURN NULL;
END $$;
CREATE TRIGGER aml_case_hold_decision AFTER UPDATE OF status ON aml_case
    FOR EACH ROW WHEN (NEW.status IN ('CLOSED_NO_ACTION','REPORTED') AND OLD.status IS DISTINCT FROM NEW.status)
    EXECUTE FUNCTION fn_aml_case_hold_decision();
