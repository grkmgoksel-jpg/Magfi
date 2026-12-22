-- FR-10, FR-49 iadenin düzeltme belgesiyle belgelenmesi (migration 470). 00_fixture.sql sonrası; her şey geri alınır.
-- Elle hesap: 200,00 USD yükleme, hizmet bedeli %2 = 4,00 USD → cüzdana 196,00 USD; bakiye yükleme belgesi 200,00 USD
-- (satır 1: 196,00 bakiye, satır 2: 4,00 hizmet bedeli). 50,00 + 146,00 USD iade → iki düzeltme belgesi, toplam 196,00 USD.
SET search_path = magfi, public;
SET TIME ZONE 'Europe/Istanbul';   -- current_date tüzel kişiliğin günüyle aynı olsun (CI UTC gece yarısı çalışabilir)
SET magfi.audit_key = 'dev-only-audit-key';
SET magfi.data_key = 'dev-only-data-key';
\set ON_ERROR_STOP 1

BEGIN;
DO $$ DECLARE k TEXT := encode(gen_random_bytes(5), 'hex'); v_adv BIGINT; v_w BIGINT; v_t BIGINT; d RECORD; c RECORD;
              v_r1 BIGINT; v_r2 BIGINT; v_n INT; BEGIN
  IF fn_default_entity() IS NULL THEN
    INSERT INTO legal_entity (legal_name, tax_number, registration_country_id, functional_currency) VALUES ('Test A.Ş.', '1', 1, 'TRY');
  END IF;
  v_adv := fn_register_user('ADVERTISER', 'ra_' || k, 'demo1234', 'İade belgesi reklamveren', 'TR', 'B2B', NULL);
  v_w := fn_open_wallet(v_adv, 'EUR');
  INSERT INTO limit_fee_rule (operation_type, currency_code, min_amount, max_amount, fee_rate, fee_min, valid_period)
  VALUES ('TOPUP', 'EUR', 1, NULL, 0.02, 0, daterange(current_date - 1, NULL));

  -- (a) onaylanan yüklemeye bakiye yükleme belgesi
  v_t := fn_topup_create('T', 'rt' || k, v_w, 200, 'CARD', v_adv);
  PERFORM fn_topup_confirm(v_t, 'PSP-' || k, v_adv);
  SELECT i.*, s.document_kind, s.prefix INTO d FROM invoice i JOIN invoice_series s USING (invoice_series_id) WHERE i.topup_id = v_t;
  ASSERT FOUND, 'bakiye yükleme belgesi düzenlendi';
  ASSERT d.document_type = 'PREPAYMENT' AND d.direction = 'ISSUED_BY_MAGFI' AND d.counterparty_id = v_adv
     AND d.document_kind = 'PREPAYMENT' AND d.invoice_number LIKE d.prefix || '%', 'kendi serisinden, Magfi düzenler';
  ASSERT d.net_amount = 200 AND d.tax_amount = 0 AND d.currency_code = 'EUR', format('200 EUR (%s)', d.net_amount);
  ASSERT (SELECT array_agg(net_amount ORDER BY line_no) FROM invoice_line WHERE invoice_id = d.invoice_id) = ARRAY[196, 4]::NUMERIC[],
         'satırlar: 196 bakiye + 4 hizmet bedeli';
  ASSERT NOT EXISTS (SELECT 1 FROM external_compliance_queue WHERE reference_type = 'INVOICE' AND reference_id = d.invoice_id),
         'e-Fatura kuyruğuna girmez';
  RAISE NOTICE 'PASS 470-a onaylanan yüklemeye 200,00 EUR bakiye yükleme belgesi (196 bakiye + 4 hizmet bedeli), kendi serisinden';

  -- (b) kısmi ve tam iade: her biri belgeye bağlı düzeltme belgesi
  v_r1 := fn_topup_refund('T', 'r1' || k, v_t, 50, 'kısmi', v_adv);
  SELECT * INTO c FROM credit_note WHERE refund_transaction_id = v_r1;
  ASSERT FOUND AND c.original_invoice_id = d.invoice_id AND c.reason = 'REFUND' AND c.net_amount = 50 AND c.tax_amount = 0,
         'kısmi iade düzeltmesi 50 EUR';
  ASSERT c.journal_entry_id = (SELECT journal_entry_id FROM journal_entry WHERE source_transaction_id = v_r1), 'iade kaydına bağlı';
  v_r2 := fn_topup_refund('T', 'r2' || k, v_t, 146, 'kalan', v_adv);
  ASSERT (SELECT status FROM topup WHERE topup_id = v_t) = 'REFUNDED_FULL', 'tam iade';
  SELECT count(*) INTO v_n FROM credit_note WHERE original_invoice_id = d.invoice_id AND reason = 'REFUND';
  ASSERT v_n = 2 AND (SELECT sum(net_amount) FROM credit_note WHERE original_invoice_id = d.invoice_id) = 196,
         'iki düzeltme, toplam 196 EUR (hizmet bedeli iade edilmez)';
  ASSERT (SELECT credit_note_no FROM credit_note WHERE refund_transaction_id = v_r2)
       = (SELECT credit_note_no FROM credit_note WHERE refund_transaction_id = v_r1) + 1, 'düzeltme numaraları boşluksuz';
  ASSERT fn_topup_refund('T', 'r2' || k, v_t, 146, 'kalan', v_adv) = v_r2
     AND (SELECT count(*) FROM credit_note WHERE original_invoice_id = d.invoice_id) = 2, 'tekrar istek ikinci belge üretmez';
  RAISE NOTICE 'PASS 470-b kısmi (50) ve kalan (146) iade belgeye bağlı iki düzeltme belgesiyle; numaralar boşluksuz, tekrar istek tek belge';

  -- (c) düzeltmeler belgeyi aşamaz (savunma: doğrudan iade kaydı)
  BEGIN
    INSERT INTO financial_transaction (occurred_at, transaction_type, advertiser_id, topup_id, amount, currency_code)
    VALUES (now(), 'REFUND', v_adv, v_t, 10, 'EUR') RETURNING transaction_id INTO v_r1;
    INSERT INTO journal_entry (legal_entity_id, entry_date, entry_type, source_transaction_id, source_transaction_at)
    VALUES (fn_default_entity(), current_date, 'REFUND', v_r1, (SELECT occurred_at FROM financial_transaction WHERE transaction_id = v_r1));
    RAISE EXCEPTION 'belgeyi aşan düzeltme';
  EXCEPTION WHEN SQLSTATE 'MG033' THEN NULL; END;
  RAISE NOTICE 'PASS 470-c iade düzeltmelerinin toplamı belgedeki bakiyeyi aşamaz (MG033)';
END $$;
ROLLBACK;
