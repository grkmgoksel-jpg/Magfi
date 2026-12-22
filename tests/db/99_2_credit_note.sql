-- S20 (İade, Çekim İptali ve Düzeltme Belgesi) belge bacağı; iade bacağı 50_refunds.sql'de.
-- FR-49, DR-25 düzeltme belgesi (credit note) (migration 380). 00_fixture.sql sonrası çalışır; her şey geri alınır.
-- Ödeme işlemi, komisyon faturası ve yevmiye kaydı burada elle kurulur; ters çevirme gerçek yordamla yapılır.
SET search_path = magfi, public;
SET magfi.audit_key = 'dev-only-audit-key';
SET magfi.data_key = 'dev-only-data-key';
\set ON_ERROR_STOP 1

BEGIN;
CREATE TEMP TABLE t_case (k TEXT PRIMARY KEY, txn BIGINT, at TIMESTAMPTZ, je BIGINT, inv BIGINT);

-- Kesilmiş komisyon faturası olan bir yayın ödemesi kurar: işlem + dengeli yevmiye + fatura (net, vergi) + fatura satırı
CREATE FUNCTION pg_temp.payout_with_invoice(p_k TEXT, p_owner BIGINT, p_net NUMERIC, p_tax NUMERIC) RETURNS VOID
LANGUAGE plpgsql SET search_path = magfi, public AS $$
DECLARE v_at TIMESTAMPTZ := clock_timestamp(); v_txn BIGINT; v_je BIGINT; s RECORD; v_no BIGINT; v_inv BIGINT;
BEGIN
  SELECT * INTO s FROM invoice_series WHERE document_kind = 'INVOICE' ORDER BY invoice_series_id LIMIT 1;
  INSERT INTO financial_transaction (occurred_at, transaction_type, community_owner_id, amount, currency_code, billing_entity_id)
  VALUES (v_at, 'PAYOUT', p_owner, 100, 'TRY', s.legal_entity_id) RETURNING transaction_id INTO v_txn;
  INSERT INTO journal_entry (legal_entity_id, entry_date, entry_type, description, source_transaction_id, source_transaction_at)
  VALUES (s.legal_entity_id, current_date, 'PAYOUT', 'test ödeme ' || p_k, v_txn, v_at) RETURNING journal_entry_id INTO v_je;
  PERFORM fn_line(v_je, fn_sys_account('PSP_CLEARING', 'TRY'), 'TRY', 100, 0, v_at);
  PERFORM fn_line(v_je, fn_sys_account('COMMISSION_INCOME', 'TRY'), 'TRY', 0, 100, v_at);
  v_no := fn_next_document_number(s.invoice_series_id);
  INSERT INTO invoice (invoice_series_id, invoice_no, invoice_number, legal_entity_id, jurisdiction_id, counterparty_id, document_type,
                       direction, issue_date, currency_code, net_amount, tax_amount, gross_amount, residency_region)
  VALUES (s.invoice_series_id, v_no, s.prefix || lpad(v_no::TEXT, 9, '0'), s.legal_entity_id, s.jurisdiction_id, p_owner, 'INVOICE',
          'ISSUED_BY_MAGFI', current_date, 'TRY', p_net, p_tax, p_net + p_tax, 'TR') RETURNING invoice_id INTO v_inv;
  INSERT INTO invoice_line (invoice_id, line_no, transaction_id, transaction_occurred_at, description, net_amount, tax_amount)
  VALUES (v_inv, 1, v_txn, v_at, 'Reklam aracılık komisyonu', p_net, p_tax);
  INSERT INTO t_case VALUES (p_k, v_txn, v_at, v_je, v_inv);
END $$;

DO $$ DECLARE c RECORD; v_rev BIGINT; n RECORD; v_n1 BIGINT; v_cs RECORD; BEGIN
  PERFORM pg_temp.payout_with_invoice('a', 4, 15, 3);
  PERFORM pg_temp.payout_with_invoice('b', 4, 20, 4);
  PERFORM pg_temp.payout_with_invoice('zero', 4, 0, 0);

  -- (a) ödeme ters çevrilince faturaya bağlı düzeltme belgesi kendiliğinden düzenlenir
  SELECT * INTO c FROM t_case WHERE k = 'a';
  CALL sp_reverse_journal_entry(c.je, 2, 'Test: yayın kaldırıldı, ödeme geri alındı', v_rev);
  SELECT cn.*, s.document_kind, s.prefix INTO n FROM credit_note cn JOIN invoice_series s USING (invoice_series_id)
   WHERE cn.original_invoice_id = c.inv;
  ASSERT FOUND, 'düzeltme belgesi düzenlenmeli';
  ASSERT n.journal_entry_id = v_rev AND n.reason = 'CANCELLATION' AND n.status = 'ISSUED' AND n.document_kind = 'CREDIT_NOTE'
         AND n.net_amount = 15 AND n.tax_amount = 3 AND n.issue_date = fn_entity_today(1)
         AND n.credit_note_number = n.prefix || to_char(n.issue_date, 'YYYY') || lpad(n.credit_note_no::TEXT, 9, '0'),
         format('belge faturaya ve ters kayda bağlı, tutarlar faturayla aynı: %s', row_to_json(n));
  ASSERT (SELECT status FROM invoice WHERE invoice_id = c.inv) = 'ISSUED', 'özgün fatura silinmez, durumu değişmez';
  v_n1 := n.credit_note_no;
  RAISE NOTICE 'PASS 380-a ödeme ters çevrilince düzeltme belgesi faturaya ve ters kayda bağlı olarak düzenlenir';

  -- (b) numara boşluksuz: geri alınan bir deneme numara tüketmez, sonraki belge n + 1 olur
  SELECT * INTO c FROM t_case WHERE k = 'b';
  BEGIN
    PERFORM fn_credit_note_issue(c.inv, 'REFUND', v_rev);
    RAISE EXCEPTION 'geri al';
  EXCEPTION WHEN raise_exception THEN NULL; END;
  ASSERT NOT EXISTS (SELECT 1 FROM credit_note WHERE original_invoice_id = c.inv), 'geri alınan belge kalmamalı';
  CALL sp_reverse_journal_entry(c.je, 2, 'Test: ikinci ödeme geri alındı', v_rev);
  ASSERT (SELECT credit_note_no FROM credit_note WHERE original_invoice_id = c.inv) = v_n1 + 1, 'numara boşluksuz: n + 1';
  RAISE NOTICE 'PASS 380-b düzeltme belgesi numarası fn_next_document_number ile boşluksuz verilir (geri alınan deneme numara tüketmez)';

  -- (c) aynı fatura için ikinci belge yok; ikinci ters çevirme reddedilir; tutarı sıfır fatura belge almaz
  SELECT * INTO c FROM t_case WHERE k = 'a';
  ASSERT fn_credit_note_issue(c.inv, 'REFUND', v_rev) IS NULL, 'karşılanmış faturaya ikinci belge düzenlenmez';
  BEGIN CALL sp_reverse_journal_entry(c.je, 2, 'tekrar', v_rev); RAISE EXCEPTION 'ikinci ters çevirme kabul edildi';
  EXCEPTION WHEN SQLSTATE 'MG024' THEN NULL; END;
  ASSERT (SELECT count(*) FROM credit_note WHERE original_invoice_id = c.inv) = 1, 'tek düzeltme belgesi';
  SELECT * INTO c FROM t_case WHERE k = 'zero';
  CALL sp_reverse_journal_entry(c.je, 2, 'Test: tutarı sıfır fatura', v_rev);
  ASSERT NOT EXISTS (SELECT 1 FROM credit_note WHERE original_invoice_id = c.inv), 'tutarı sıfır faturaya belge yok';
  RAISE NOTICE 'PASS 380-c bir faturaya tek düzeltme belgesi; ikinci ters çevirme MG024; tutarsız faturaya belge düzenlenmez';

  -- (d) belge silinemez; faturasız işlemin ters kaydı belge üretmez
  BEGIN DELETE FROM credit_note WHERE original_invoice_id = (SELECT inv FROM t_case WHERE k = 'a');
        RAISE EXCEPTION 'düzeltme belgesi silindi';
  EXCEPTION WHEN SQLSTATE 'MG005' THEN NULL; END;
  SELECT count(*) AS n INTO v_cs FROM credit_note;
  INSERT INTO financial_transaction (occurred_at, transaction_type, advertiser_id, amount, currency_code)
  VALUES (now(), 'TOPUP', 3, 10, 'TRY') RETURNING transaction_id, occurred_at INTO c.txn, c.at;
  INSERT INTO journal_entry (legal_entity_id, entry_date, entry_type, description, source_transaction_id, source_transaction_at)
  VALUES (1, current_date, 'TOPUP', 'faturasız', c.txn, c.at) RETURNING journal_entry_id INTO c.je;
  PERFORM fn_line(c.je, fn_sys_account('PSP_CLEARING', 'TRY'), 'TRY', 10, 0, c.at);
  PERFORM fn_line(c.je, fn_sys_account('FEE_INCOME', 'TRY'), 'TRY', 0, 10, c.at);
  CALL sp_reverse_journal_entry(c.je, 2, 'Test: faturasız işlem', v_rev);
  ASSERT (SELECT count(*) FROM credit_note) = v_cs.n, 'faturasız işlemde belge yok';
  RAISE NOTICE 'PASS 380-d düzeltme belgesi silinemez (MG005); faturası olmayan işlemin ters kaydı belge üretmez';
END $$;
ROLLBACK;
