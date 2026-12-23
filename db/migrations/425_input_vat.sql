-- =====================================================================
-- 425 · İndirilecek KDV (FR-58, S18)
--   Alınan hizmette ödenen ya da sorumlu sıfatıyla beyan edilen KDV ayrı bir vergi satırıdır (tax_line.is_input_vat):
--   indirilebilirlik işareti ve gerekçe kodu, alış belgesi no ve tarihi, tedarikçi vergi no (şifreli).
--   Defter: indirilebilirse İndirilecek KDV (TAX_RECEIVABLE), değilse gider (FEE_EXPENSE) borçlanır;
--   sorumlu sıfatıyla → Ödenecek vergi (TAX_PAYABLE) alacak, tedarikçiye ödenen → kasa (CASH) alacak.
--   Yalnız KDV tutarı deftere yazılır; hizmet bedelinin kendisi bu fonksiyonun konusu değildir.
--   Oranlar ÖRNEKTİR. Alış kuralları service_type ile ayrıdır, satış vergisi seçimine (fn_applicable_taxes) girmez.
--   Ters kayıt: sp_reverse_journal_entry (150'deki tanım + iki yeni sütun).
-- =====================================================================
SET search_path = magfi, public;

INSERT INTO error_code (sqlstate, name, category, http_status, is_retryable, message_tr, message_en) VALUES
 ('MG052','INPUT_VAT_INVALID','VALIDATION',422,FALSE,
  'Alış KDV kaydı geçersiz: belge numarası ve tarihi, tedarikçi vergi numarası, tutar, gerekçe kodu ve KDV kuralını kontrol edin.',
  'Invalid input VAT record: check the document number and date, supplier tax number, amount, reason code and VAT rule.');

-- supplier_tax_no (040, açık metin) kullanılmaz; numara yalnız şifreli sütunda durur
ALTER TABLE tax_line
    ADD COLUMN supplier_tax_no_enc   BYTEA,
    ADD COLUMN deduction_reason_code TEXT CHECK (deduction_reason_code IN
        ('BUSINESS_USE','NON_BUSINESS','NON_DEDUCTIBLE_EXPENSE','EXEMPT_ACTIVITY','INVALID_DOCUMENT'));
ALTER TABLE tax_line ADD CONSTRAINT tax_line_input_vat_fields CHECK (NOT is_input_vat OR
    (supplier_tax_no_enc IS NOT NULL AND supplier_tax_no IS NULL AND deduction_reason_code IS NOT NULL
     AND (deduction_reason_code = 'BUSINESS_USE') = is_deductible));

INSERT INTO tax_rule (rule_code, version, jurisdiction_id, tax_type, tax_class, service_type, place_of_supply_basis,
                      rate, liable_party, reason_code, valid_period)
SELECT v.code, 1, j.jurisdiction_id, 'VAT', 'LINE', v.service, 'ENTITY_COUNTRY', 0.20, v.liable, v.reason,
       daterange('2023-07-10', NULL)
  FROM (VALUES ('TR-KDV-SORUMLU', 'PURCHASE_IMPORT',   'MAGFI', 'REVERSE_CHARGE'),
               ('TR-KDV-ALIS',    'PURCHASE_DOMESTIC', 'NONE',  'STANDARD')) AS v(code, service, liable, reason)
  JOIN jurisdiction j ON j.iso_country_code = 'TR' AND j.level = 'COUNTRY';

-- ---------- Girdi KDV satırı ----------
-- p_reverse_charge TRUE: yurt dışından alınan hizmet, KDV sorumlu sıfatıyla beyan edilir; FALSE: tedarikçiye ödenen KDV.
-- p_base: KDV hariç hizmet bedeli. Dönüş: işlem numarası.
CREATE FUNCTION fn_input_vat_record(p_source TEXT, p_key TEXT, p_base NUMERIC, p_currency CHAR(3), p_reverse_charge BOOLEAN,
    p_deductible BOOLEAN, p_reason_code TEXT, p_doc_no TEXT, p_doc_date DATE, p_supplier_tax_no TEXT, p_actor BIGINT)
RETURNS BIGINT LANGUAGE plpgsql SET search_path = magfi, public AS $$
DECLARE
    v_idem RECORD; v_rule RECORD; v_ent RECORD; v_now TIMESTAMPTZ := now(); v_today DATE; v_tax NUMERIC;
    v_fx BIGINT; v_rate NUMERIC; v_txn BIGINT; v_je BIGINT;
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
    v_tax := fn_round_money(p_base * v_rule.rate, p_currency);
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
END $$;
GRANT EXECUTE ON FUNCTION fn_input_vat_record(TEXT, TEXT, NUMERIC, CHAR, BOOLEAN, BOOLEAN, TEXT, TEXT, DATE, TEXT, BIGINT)
    TO magfi_app;

-- ---------- Ters kayıt (150'deki tanım; vergi satırı kopyasına iki yeni sütun eklendi) ----------
CREATE OR REPLACE PROCEDURE sp_reverse_journal_entry(p_entry BIGINT, p_actor BIGINT, p_reason TEXT, INOUT p_reversal_id BIGINT DEFAULT NULL)
LANGUAGE plpgsql SET search_path = magfi, public AS $$
DECLARE v_je RECORD; v_now TIMESTAMPTZ := now(); v_today DATE;
BEGIN
    IF NOT fn_is_finance(p_actor) THEN
        RAISE EXCEPTION 'Ters kayıt yetkisi yok' USING ERRCODE = '42501';
    END IF;
    IF NULLIF(trim(p_reason), '') IS NULL THEN
        RAISE EXCEPTION 'Ters kayıt gerekçesi zorunludur' USING ERRCODE = '22023';
    END IF;
    SELECT * INTO v_je FROM journal_entry WHERE journal_entry_id = p_entry;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Yevmiye kaydı bulunamadı: %', p_entry USING ERRCODE = 'P0002';
    END IF;
    -- Çekimin kendi durum makinesi ve iptal akışı var; para bankaya gittikten sonra defteri geri almak bakiyeyi bozar.
    IF v_je.entry_type IN ('REVERSAL','WITHDRAWAL') THEN
        RAISE EXCEPTION 'Ters çevrilemeyen kayıt türü: %', v_je.entry_type USING ERRCODE = 'MG025';
    END IF;

    v_today := fn_entity_today(v_je.legal_entity_id);
    BEGIN   -- aynı kaydı iki kişi aynı anda ters çevirirse reverses_entry_id UNIQUE kısıtı ikincisini durdurur
        INSERT INTO journal_entry (legal_entity_id, entry_date, posted_at, entry_type, description, reverses_entry_id,
                                   source_transaction_id, source_transaction_at, created_by)
        VALUES (v_je.legal_entity_id, v_today, v_now, 'REVERSAL', format('Ters kayıt #%s: %s', p_entry, trim(p_reason)), p_entry,
                v_je.source_transaction_id, v_je.source_transaction_at, p_actor)
        RETURNING journal_entry_id INTO p_reversal_id;
    EXCEPTION WHEN unique_violation THEN
        RAISE EXCEPTION 'Kayıt zaten ters çevrilmiş: %', p_entry USING ERRCODE = 'MG024';
    END;

    INSERT INTO ledger_line (posted_at, journal_entry_id, line_no, account_id, currency_code, debit, credit,
                             amount_local, local_currency_code, fx_rate_id, tax_rule_id)
    SELECT v_now, p_reversal_id, line_no, account_id, currency_code, credit, debit,
           amount_local, local_currency_code, fx_rate_id, tax_rule_id
      FROM ledger_line WHERE journal_entry_id = p_entry;
    PERFORM fn_apply_entry_to_balances(p_reversal_id);

    IF v_je.source_transaction_id IS NOT NULL THEN
        INSERT INTO tax_line (transaction_occurred_at, transaction_id, legal_entity_id, jurisdiction_id, tax_rule_id, tax_type,
            tax_class, tax_point_date, taxable_base, rate, tax_amount, currency_code, tax_amount_local, local_currency_code,
            fx_rate_id, liable_party, reason_code, is_input_vat, is_deductible, purchase_doc_no, purchase_doc_date,
            supplier_tax_no, supplier_tax_no_enc, deduction_reason_code, reverses_tax_line_id)
        SELECT transaction_occurred_at, transaction_id, legal_entity_id, jurisdiction_id, tax_rule_id, tax_type,
            tax_class, v_today, -taxable_base, rate, -tax_amount, currency_code, -tax_amount_local, local_currency_code,
            fx_rate_id, liable_party, reason_code, is_input_vat, is_deductible, purchase_doc_no, purchase_doc_date,
            supplier_tax_no, supplier_tax_no_enc, deduction_reason_code, tax_line_id
          FROM tax_line
         WHERE transaction_id = v_je.source_transaction_id AND transaction_occurred_at = v_je.source_transaction_at
           AND reverses_tax_line_id IS NULL;
        UPDATE financial_transaction SET status = 'REVERSED'
         WHERE transaction_id = v_je.source_transaction_id AND occurred_at = v_je.source_transaction_at;
    END IF;
END $$;
