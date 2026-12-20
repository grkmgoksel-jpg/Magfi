-- Stopaj belgeleri (FR-64 "eksik stopaj belgesi"): Magfi'nin topluluk sahibine yaptığı ödemeden kestiği her stopaj
-- satırı için bir belge beklenir (muhtasar beyanının tahakkuku). Belge, vergi döneminin ertesi ayının 26'sına kadar
-- finans ekibince işlenir; gelmezse kayıt OVERDUE olur, sahibe ve finans ekibine bildirim gider. Ödeme ters
-- çevrilirse beklenen belge iptal edilir.
SET search_path = magfi, public;

INSERT INTO error_code (sqlstate, name, category, http_status, is_retryable, message_tr, message_en) VALUES
 ('MG041','WHT_CERT_NOTHING_PENDING','BUSINESS',409,FALSE,
  'Bu topluluk sahibi ve dönem için bekleyen stopaj belgesi yok.',
  'There is no pending withholding certificate for this owner and period.');

ALTER TABLE notification DROP CONSTRAINT notification_template_code_check;
ALTER TABLE notification ADD CONSTRAINT notification_template_code_check CHECK (template_code IN (
    'OTP_WITHDRAWAL','OTP_CONTACT_VERIFY','WITHDRAWAL_STATUS','CHARGEBACK_NOTICE','WHT_CERT_OVERDUE',
    'RESIDENCY_EXPIRING','REGISTRATION_DEADLINE','PERIOD_CLOSE_REMINDER','EXPORT_READY',
    'TOPUP_CONFIRMED','CAMPAIGN_FUNDED','PAYOUT_RECEIVED','TELEGRAM_LINKED','WELCOME',
    'OFFER_RECEIVED','OFFER_ACCEPTED','OFFER_REJECTED','OFFER_CANCELLED','OFFER_PUBLISHED',
    'COMMUNITY_APPROVED','COMMUNITY_REJECTED','REFUND_COMPLETED',
    'CHARGEBACK_HOLD','CHARGEBACK_RELEASED','CHARGEBACK_COLLECTED','CHARGEBACK_WON','CHARGEBACK_LOST',
    'KYC_APPROVED','KYC_REJECTED','FRAUD_ALERT','WHT_CERT_READY'));

ALTER TABLE withholding_certificate DROP CONSTRAINT withholding_certificate_status_check;
ALTER TABLE withholding_certificate ADD CONSTRAINT withholding_certificate_status_check
    CHECK (status IN ('EXPECTED','RECEIVED','OVERDUE','CANCELLED'));
ALTER TABLE withholding_certificate
    ADD COLUMN community_owner_id BIGINT REFERENCES crm_account(crm_account_id),
    ADD COLUMN period_month       DATE,
    ADD COLUMN taxable_base       NUMERIC(20,4),
    ADD COLUMN tax_amount         NUMERIC(20,4),
    ADD COLUMN currency_code      CHAR(3),
    ADD COLUMN recorded_by        BIGINT REFERENCES crm_account(crm_account_id),
    ADD COLUMN notified_at        TIMESTAMPTZ;
CREATE UNIQUE INDEX withholding_certificate_line_uq ON withholding_certificate (tax_line_id, tax_line_occurred_at);
CREATE INDEX withholding_certificate_owner_idx ON withholding_certificate (community_owner_id, period_month);
CREATE INDEX withholding_certificate_open_idx ON withholding_certificate (expected_by) WHERE status IN ('EXPECTED','OVERDUE');

-- Stopaj satırı yazılınca belge beklentisi açılır; ters kayıt (eksi tutar) beklentiyi iptal eder.
CREATE FUNCTION fn_wht_certificate_track() RETURNS TRIGGER LANGUAGE plpgsql SET search_path = magfi, public AS $$
DECLARE v_owner RECORD;
BEGIN
    IF NEW.tax_amount > 0 THEN
        SELECT c.crm_account_id, c.residency_region INTO v_owner
          FROM financial_transaction f JOIN crm_account c ON c.crm_account_id = f.community_owner_id
         WHERE f.transaction_id = NEW.transaction_id AND f.occurred_at = NEW.transaction_occurred_at;
        IF NOT FOUND THEN RETURN NULL; END IF;
        INSERT INTO withholding_certificate (tax_line_id, tax_line_occurred_at, legal_entity_id, expected_by, residency_region,
                                             community_owner_id, period_month, taxable_base, tax_amount, currency_code)
        VALUES (NEW.tax_line_id, NEW.transaction_occurred_at, NEW.legal_entity_id,
                (date_trunc('month', NEW.tax_point_date) + INTERVAL '1 month 25 days')::DATE, v_owner.residency_region,
                v_owner.crm_account_id, date_trunc('month', NEW.tax_point_date)::DATE, NEW.taxable_base, NEW.tax_amount,
                NEW.currency_code);
    ELSIF NEW.tax_amount < 0 THEN
        UPDATE withholding_certificate SET status = 'CANCELLED'
         WHERE withholding_certificate_id = (
               SELECT w.withholding_certificate_id FROM withholding_certificate w
                 JOIN tax_line t ON t.tax_line_id = w.tax_line_id AND t.transaction_occurred_at = w.tax_line_occurred_at
                WHERE t.transaction_id = NEW.transaction_id AND t.transaction_occurred_at = NEW.transaction_occurred_at
                  AND w.tax_amount = -NEW.tax_amount AND w.status IN ('EXPECTED','OVERDUE')
                ORDER BY w.withholding_certificate_id LIMIT 1);
    END IF;
    RETURN NULL;
END $$;
CREATE TRIGGER tax_line_wht_certificate AFTER INSERT ON tax_line
    FOR EACH ROW WHEN (NEW.tax_type = 'WHT') EXECUTE FUNCTION fn_wht_certificate_track();

-- Var olan stopaj satırları için beklentiler (ters çevrilmiş olanlar iptal)
INSERT INTO withholding_certificate (tax_line_id, tax_line_occurred_at, legal_entity_id, expected_by, residency_region,
                                     community_owner_id, period_month, taxable_base, tax_amount, currency_code, status)
SELECT t.tax_line_id, t.transaction_occurred_at, t.legal_entity_id,
       (date_trunc('month', t.tax_point_date) + INTERVAL '1 month 25 days')::DATE, c.residency_region, c.crm_account_id,
       date_trunc('month', t.tax_point_date)::DATE, t.taxable_base, t.tax_amount, t.currency_code,
       CASE WHEN EXISTS (SELECT 1 FROM tax_line r WHERE r.transaction_id = t.transaction_id
                           AND r.transaction_occurred_at = t.transaction_occurred_at AND r.tax_type = 'WHT'
                           AND r.tax_amount = -t.tax_amount) THEN 'CANCELLED'
            WHEN (date_trunc('month', t.tax_point_date) + INTERVAL '1 month 25 days')::DATE < current_date THEN 'OVERDUE'
            ELSE 'EXPECTED' END
  FROM tax_line t
  JOIN financial_transaction f ON f.transaction_id = t.transaction_id AND f.occurred_at = t.transaction_occurred_at
  JOIN crm_account c ON c.crm_account_id = f.community_owner_id
 WHERE t.tax_type = 'WHT' AND t.tax_amount > 0
   AND NOT EXISTS (SELECT 1 FROM withholding_certificate w WHERE w.tax_line_id = t.tax_line_id);

-- Finans bir sahibin bir aylık stopaj belgesini (tahakkuk / belge no) işler
CREATE FUNCTION fn_wht_record_certificate(p_owner BIGINT, p_month DATE, p_currency CHAR(3), p_document_ref TEXT,
                                          p_received_on DATE, p_actor BIGINT)
RETURNS INT LANGUAGE plpgsql SET search_path = magfi, public AS $$
DECLARE v_n INT; v_sum NUMERIC; v_ref TEXT := trim(coalesce(p_document_ref, ''));
BEGIN
    IF NOT fn_is_finance(p_actor) THEN RAISE EXCEPTION 'Stopaj belgesini yalnız finans ekibi işler' USING ERRCODE = '42501'; END IF;
    IF length(v_ref) NOT BETWEEN 3 AND 100 THEN RAISE EXCEPTION 'Belge numarası 3-100 karakter olmalı' USING ERRCODE = '23514'; END IF;
    IF p_received_on IS NULL OR p_received_on > current_date THEN
        RAISE EXCEPTION 'Belge tarihi bugünden ileri olamaz' USING ERRCODE = '23514';
    END IF;
    WITH u AS (
        UPDATE withholding_certificate w
           SET status = 'RECEIVED', received_on = p_received_on, document_ref = v_ref, recorded_by = p_actor,
               offset_period_id = (SELECT p.accounting_period_id FROM accounting_period p
                                    WHERE p.legal_entity_id = w.legal_entity_id AND p.period @> w.period_month LIMIT 1)
         WHERE w.community_owner_id = p_owner AND w.period_month = date_trunc('month', p_month)::DATE
           AND w.currency_code = p_currency AND w.status IN ('EXPECTED','OVERDUE')
        RETURNING w.tax_amount)
    SELECT count(*), sum(tax_amount) INTO v_n, v_sum FROM u;
    IF v_n = 0 THEN RAISE EXCEPTION 'Bekleyen belge yok' USING ERRCODE = 'MG041'; END IF;
    PERFORM fn_notify(p_owner, 'WHT_CERT_READY',
                      jsonb_build_object('period', to_char(p_month, 'MM.YYYY'), 'amount', v_sum, 'currency', p_currency,
                                         'document', v_ref), 'CRM_ACCOUNT', p_owner);
    RETURN v_n;
END $$;
GRANT EXECUTE ON FUNCTION fn_wht_record_certificate(BIGINT, DATE, CHAR, TEXT, DATE, BIGINT) TO magfi_app;

-- Süresi geçen beklentileri OVERDUE yapar; her (sahip, ay, para birimi) için bir kez sahibe ve finans ekibine
-- "eksik stopaj belgesi" bildirimi gönderir. Bildirim işçisi saatte bir çağırır. Bildirilen grup sayısını döner.
CREATE FUNCTION fn_wht_mark_overdue() RETURNS INT LANGUAGE plpgsql SET search_path = magfi, public AS $$
DECLARE v_g RECORD; v_staff RECORD; v_n INT := 0; v_params JSONB;
BEGIN
    UPDATE withholding_certificate SET status = 'OVERDUE' WHERE status = 'EXPECTED' AND expected_by < current_date;
    FOR v_g IN
        SELECT community_owner_id, period_month, currency_code, min(expected_by) AS expected_by, sum(tax_amount) AS amount,
               array_agg(withholding_certificate_id) AS ids
          FROM withholding_certificate WHERE status = 'OVERDUE' AND notified_at IS NULL
         GROUP BY community_owner_id, period_month, currency_code
    LOOP
        v_params := jsonb_build_object('period', to_char(v_g.period_month, 'MM.YYYY'), 'amount', v_g.amount,
                                       'currency', v_g.currency_code, 'expected_by', to_char(v_g.expected_by, 'DD.MM.YYYY'));
        PERFORM fn_notify(v_g.community_owner_id, 'WHT_CERT_OVERDUE', v_params, 'CRM_ACCOUNT', v_g.community_owner_id);
        FOR v_staff IN SELECT crm_account_id FROM crm_account WHERE role = 'FINANCE' LOOP
            PERFORM fn_notify(v_staff.crm_account_id, 'WHT_CERT_OVERDUE', v_params, 'CRM_ACCOUNT', v_g.community_owner_id);
        END LOOP;
        UPDATE withholding_certificate SET notified_at = now() WHERE withholding_certificate_id = ANY(v_g.ids);
        v_n := v_n + 1;
    END LOOP;
    RETURN v_n;
END $$;
GRANT EXECUTE ON FUNCTION fn_wht_mark_overdue() TO magfi_app;
