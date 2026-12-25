-- =====================================================================
-- 605 · Aynı alış belgesi ikinci kez kaydedilemez (FR-58, S18 düzeltmesi)
--   425 yalnız aynı isteğin yinelenmesini (idempotency anahtarı) engelliyordu: aynı tedarikçi faturası formdan
--   ikinci kez girilince KDV iki kez indirilebiliyordu.
--   Tanım, 425'teki fonksiyonun 575'teki yuvarlama değişikliğiyle güncel hâlidir; yalnız mükerrer denetimi eklendi.
-- =====================================================================
SET search_path = magfi, public;

INSERT INTO error_code (sqlstate, name, category, http_status, is_retryable, message_tr, message_en) VALUES
 ('MG076','INPUT_VAT_DUPLICATE','BUSINESS',409,FALSE,
  'Bu alış belgesi zaten kayıtlı: aynı tedarikçi ve belge numarası. Yanlış girildiyse önce o kaydın ters kaydını alın.',
  'This purchase document is already recorded for this supplier. If it was entered by mistake, reverse that entry first.');

CREATE OR REPLACE FUNCTION fn_input_vat_record(p_source text, p_key text, p_base numeric, p_currency character, p_reverse_charge boolean, p_deductible boolean, p_reason_code text, p_doc_no text, p_doc_date date, p_supplier_tax_no text, p_actor bigint)
 RETURNS bigint
 LANGUAGE plpgsql
 SET search_path TO 'magfi', 'public'
AS $function$
DECLARE
    v_idem RECORD; v_rule RECORD; v_ent RECORD; v_now TIMESTAMPTZ := now(); v_today DATE; v_tax NUMERIC;
    v_fx BIGINT; v_rate NUMERIC; v_txn BIGINT; v_je BIGINT; v_key TEXT;
    v_doc TEXT := trim(coalesce(p_doc_no, '')); v_no TEXT := upper(regexp_replace(coalesce(p_supplier_tax_no, ''), '[\s.-]', '', 'g'));
BEGIN
    IF NOT fn_is_finance(p_actor) THEN
        RAISE EXCEPTION 'Alış KDV kaydını yalnız finans girer' USING ERRCODE = '42501';
    END IF;
    SELECT * INTO v_idem FROM fn_idem_begin(p_source, p_key, encode(digest(concat_ws('|', p_base, p_currency,
        p_reverse_charge, p_deductible, p_reason_code, v_doc, p_doc_date, v_no), 'sha256'), 'hex'));
    IF v_idem.key_id IS NULL THEN RETURN (v_idem.prev ->> 'transaction_id')::BIGINT; END IF;

    SELECT * INTO v_ent FROM legal_entity WHERE legal_entity_id = fn_default_entity();
    v_today := fn_entity_today(v_ent.legal_entity_id);
    IF p_base IS NULL OR p_base <= 0 OR p_reverse_charge IS NULL OR p_deductible IS NULL
       OR p_reason_code IS NULL OR p_reason_code NOT IN ('BUSINESS_USE','NON_BUSINESS','NON_DEDUCTIBLE_EXPENSE','EXEMPT_ACTIVITY','INVALID_DOCUMENT')
       OR (p_reason_code = 'BUSINESS_USE') <> p_deductible
       OR v_doc = '' OR p_doc_date IS NULL OR p_doc_date > v_today OR v_no !~ '^[A-Z0-9]{4,20}$' THEN
        RAISE EXCEPTION 'Alış KDV kaydı geçersiz' USING ERRCODE = 'MG052';
    END IF;
    SELECT * INTO v_rule FROM tax_rule
     WHERE jurisdiction_id = v_ent.registration_country_id AND tax_type = 'VAT' AND valid_period @> p_doc_date
       AND service_type = CASE WHEN p_reverse_charge THEN 'PURCHASE_IMPORT' ELSE 'PURCHASE_DOMESTIC' END;
    IF NOT FOUND THEN RAISE EXCEPTION 'Belge tarihinde geçerli alış KDV kuralı yok' USING ERRCODE = 'MG052'; END IF;
    -- Aynı tedarikçi faturası ikinci kez indirilemez. Belge no büyük/küçük harf ve boşluk farkı gözetmeden, belge
    -- tarihinin yılıyla birlikte karşılaştırılır; ters kaydı yapılmış belge yeniden girilebilir. Kilit, aynı belgeyi
    -- aynı anda giren iki oturumu sıraya sokar. Vergi numarası bölge düğümünde olabileceği için fn_pii ile okunur.
    v_key := upper(regexp_replace(v_doc, '\s', '', 'g'));
    PERFORM pg_advisory_xact_lock(hashtextextended('input_vat|' || v_no || '|' || v_key, 0));
    IF EXISTS (SELECT 1 FROM tax_line t
                WHERE t.is_input_vat AND t.reverses_tax_line_id IS NULL AND t.legal_entity_id = v_ent.legal_entity_id
                  AND upper(regexp_replace(t.purchase_doc_no, '\s', '', 'g')) = v_key
                  AND extract(year FROM t.purchase_doc_date) = extract(year FROM p_doc_date)
                  AND pgp_sym_decrypt(fn_pii(t.supplier_tax_no_enc), fn_data_key()) = v_no
                  AND NOT EXISTS (SELECT 1 FROM tax_line x WHERE x.reverses_tax_line_id = t.tax_line_id)) THEN
        RAISE EXCEPTION 'Bu alış belgesi zaten kayıtlı: %', v_doc USING ERRCODE = 'MG076';
    END IF;
    v_tax := fn_round_money(p_base * v_rule.rate, p_currency, v_ent.registration_country_id);
    IF v_tax <= 0 THEN RAISE EXCEPTION 'KDV tutarı sıfır' USING ERRCODE = 'MG052'; END IF;
    IF p_currency <> v_ent.functional_currency THEN
        SELECT r.rate_id, r.rate INTO v_fx, v_rate FROM fn_fx_rate(p_currency, v_ent.functional_currency) r;
    END IF;

    INSERT INTO financial_transaction (occurred_at, transaction_type, idempotency_key_id, tax_point_date, billing_entity_id,
        amount, currency_code, amount_local, local_currency_code, fx_rate_id)
    VALUES (v_now, 'FEE', v_idem.key_id, p_doc_date, v_ent.legal_entity_id, p_base, p_currency,
        CASE WHEN v_fx IS NOT NULL THEN fn_round_money(p_base * v_rate, v_ent.functional_currency) END,
        CASE WHEN v_fx IS NOT NULL THEN v_ent.functional_currency END, v_fx)
    RETURNING transaction_id INTO v_txn;

    INSERT INTO journal_entry (legal_entity_id, entry_date, entry_type, description, source_transaction_id, source_transaction_at, created_by)
    VALUES (v_ent.legal_entity_id, v_today, 'TAX', format('Alış KDV: belge %s', v_doc), v_txn, v_now, p_actor)
    RETURNING journal_entry_id INTO v_je;
    PERFORM fn_line(v_je, fn_sys_account(CASE WHEN p_deductible THEN 'TAX_RECEIVABLE' ELSE 'FEE_EXPENSE' END, p_currency),
                    p_currency, v_tax, 0, v_now, NULL, v_rule.tax_rule_id);
    PERFORM fn_line(v_je, fn_sys_account(CASE WHEN p_reverse_charge THEN 'TAX_PAYABLE' ELSE 'CASH' END, p_currency),
                    p_currency, 0, v_tax, v_now, NULL, v_rule.tax_rule_id);

    INSERT INTO tax_line (transaction_occurred_at, transaction_id, legal_entity_id, jurisdiction_id, tax_rule_id, tax_type,
        tax_class, tax_point_date, taxable_base, rate, tax_amount, currency_code, tax_amount_local, local_currency_code,
        fx_rate_id, liable_party, reason_code, is_input_vat, is_deductible, deduction_reason_code, purchase_doc_no,
        purchase_doc_date, supplier_tax_no_enc)
    VALUES (v_now, v_txn, v_ent.legal_entity_id, v_ent.registration_country_id, v_rule.tax_rule_id, 'VAT', 'LINE', p_doc_date,
        p_base, v_rule.rate, v_tax, p_currency, fn_round_money(v_tax * COALESCE(v_rate, 1), v_ent.functional_currency),
        v_ent.functional_currency, v_fx, v_rule.liable_party, v_rule.reason_code, TRUE, p_deductible, p_reason_code, v_doc,
        p_doc_date, pgp_sym_encrypt(v_no, fn_data_key()));

    UPDATE idempotency_key SET status = 'COMPLETED', response = jsonb_build_object('transaction_id', v_txn)
     WHERE idempotency_key_id = v_idem.key_id;
    RETURN v_txn;
END $function$;
