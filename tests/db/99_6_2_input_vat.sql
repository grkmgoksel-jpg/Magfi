-- FR-58, S18
-- İndirilecek KDV (migration 425). 00_fixture sonrası çalışır; her şey geri alınır.
SET search_path = magfi, public;
SET magfi.audit_key = 'dev-only-audit-key';
SET magfi.data_key = 'dev';
\set ON_ERROR_STOP 1

BEGIN;
DO $$
DECLARE k TEXT := encode(gen_random_bytes(5), 'hex'); v_fin BIGINT := 2; t BIGINT; t2 BIGINT; l RECORD; je BIGINT; r BIGINT;
        v_today DATE := fn_entity_today(fn_default_entity());
BEGIN
  t := fn_input_vat_record('TEST', 'v' || k, 1000, 'TRY', TRUE, TRUE, 'BUSINESS_USE', 'INV-2026-77', v_today, 'DE 123456789', v_fin);
  SELECT * INTO l FROM tax_line WHERE transaction_id = t;
  ASSERT l.is_input_vat AND l.tax_type = 'VAT' AND l.rate = 0.20 AND l.taxable_base = 1000 AND l.tax_amount = 200
     AND l.currency_code = 'TRY' AND l.liable_party = 'MAGFI' AND l.reason_code = 'REVERSE_CHARGE', 'KDV 200,00 TRY';
  ASSERT l.is_deductible AND l.deduction_reason_code = 'BUSINESS_USE' AND l.purchase_doc_no = 'INV-2026-77'
     AND l.purchase_doc_date = v_today AND l.tax_point_date = v_today, 'alanlar dolu';
  ASSERT l.supplier_tax_no IS NULL AND pgp_sym_decrypt(l.supplier_tax_no_enc, fn_data_key()) = 'DE123456789', 'şifreli';
  RAISE NOTICE 'PASS 425-a S18 sorumlu sıfatıyla %%20 KDV 200,00 TRY ayrı girdi satırı; bütün alanlar dolu, vergi no şifreli';

  ASSERT (SELECT string_agg(a.account_type || ':' || trim_scale(g.debit) || ':' || trim_scale(g.credit), ' ' ORDER BY g.line_no)
            FROM journal_entry e JOIN ledger_line g USING (journal_entry_id) JOIN account a USING (account_id)
           WHERE e.source_transaction_id = t) = 'TAX_RECEIVABLE:200:0 TAX_PAYABLE:0:200', 'yevmiye';
  ASSERT fn_input_vat_record('TEST', 'v' || k, 1000, 'TRY', TRUE, TRUE, 'BUSINESS_USE', 'INV-2026-77', v_today, 'DE 123456789', v_fin) = t
     AND (SELECT count(*) FROM tax_line WHERE transaction_id = t) = 1, 'idempotent';
  t2 := fn_input_vat_record('TEST', 'w' || k, 500, 'TRY', FALSE, FALSE, 'NON_BUSINESS', 'F-9', v_today, '1234567890', v_fin);
  ASSERT (SELECT string_agg(a.account_type, ' ' ORDER BY g.line_no) FROM journal_entry e JOIN ledger_line g USING (journal_entry_id)
            JOIN account a USING (account_id) WHERE e.source_transaction_id = t2) = 'FEE_EXPENSE CASH', 'indirilemez';
  ASSERT (SELECT NOT is_deductible AND liable_party = 'NONE' AND tax_amount = 100 FROM tax_line WHERE transaction_id = t2);
  RAISE NOTICE 'PASS 425-b dengeli kayıt; indirilemeyen ödenen KDV gidere; tekrar istek ikinci satır yazmaz';

  BEGIN
    PERFORM fn_input_vat_record('TEST', 'x' || k, 100, 'TRY', TRUE, TRUE, 'NON_BUSINESS', 'A', v_today, '1234567890', v_fin);
    RAISE EXCEPTION 'çelişen gerekçe kabul edildi';
  EXCEPTION WHEN SQLSTATE 'MG052' THEN NULL;
  END;
  BEGIN
    PERFORM fn_input_vat_record('TEST', 'y' || k, 100, 'TRY', TRUE, TRUE, 'BUSINESS_USE', ' ', v_today, '1234567890', v_fin);
    RAISE EXCEPTION 'belgesiz kayıt kabul edildi';
  EXCEPTION WHEN SQLSTATE 'MG052' THEN NULL;
  END;
  BEGIN
    PERFORM fn_input_vat_record('TEST', 'z' || k, 100, 'TRY', TRUE, TRUE, 'BUSINESS_USE', 'A', v_today, '1234567890', 3);
    RAISE EXCEPTION 'reklamveren kayıt girdi';
  EXCEPTION WHEN insufficient_privilege THEN NULL;
  END;
  RAISE NOTICE 'PASS 425-c eksik ya da çelişen kayıt ve yetkisiz giriş reddedilir';

  SELECT journal_entry_id INTO je FROM journal_entry WHERE source_transaction_id = t;
  CALL sp_reverse_journal_entry(je, v_fin, 'yanlış belge', r);
  ASSERT (SELECT count(*) = 2 AND sum(tax_amount) = 0 AND count(supplier_tax_no_enc) = 2 AND count(deduction_reason_code) = 2
            FROM tax_line WHERE transaction_id = t), 'ters kayıt';
  ASSERT (SELECT count(*) FROM v_recon_journal_balance) = 0, 'mutabakat';
  RAISE NOTICE 'PASS 425-d ters kayıt girdi KDV satırını alanlarıyla eksiye çevirir';
END $$;
ROLLBACK;
