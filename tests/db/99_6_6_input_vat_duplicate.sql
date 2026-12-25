-- FR-58, S18
-- Aynı alış belgesi ikinci kez kaydedilemez (migration 605). 00_fixture sonrası çalışır; her şey geri alınır.
SET search_path = magfi, public;
SET magfi.audit_key = 'dev-only-audit-key';
SET magfi.data_key = 'dev';
\set ON_ERROR_STOP 1

BEGIN;
DO $$
DECLARE k TEXT := encode(gen_random_bytes(5), 'hex'); v_fin BIGINT := 2; t BIGINT; je BIGINT; r BIGINT;
        v_today DATE := fn_entity_today(fn_default_entity()); d TEXT;
BEGIN
  d := 'DUP-' || k;
  t := fn_input_vat_record('TEST', 'a' || k, 1000, 'TRY', TRUE, TRUE, 'BUSINESS_USE', d, v_today, 'DE 123456789', v_fin);
  BEGIN
    PERFORM fn_input_vat_record('TEST', 'b' || k, 1000, 'TRY', TRUE, TRUE, 'BUSINESS_USE', ' ' || lower(d), v_today, 'de-123456789', v_fin);
    RAISE EXCEPTION 'mükerrer kabul edildi';
  EXCEPTION WHEN SQLSTATE 'MG076' THEN NULL;
  END;
  ASSERT (SELECT count(*) FROM tax_line WHERE is_input_vat AND upper(purchase_doc_no) = upper(d)) = 1, 'tek satır';
  RAISE NOTICE 'PASS 605-a aynı tedarikçinin aynı belgesi ikinci kez kaydedilmez';

  ASSERT fn_input_vat_record('TEST', 'a' || k, 1000, 'TRY', TRUE, TRUE, 'BUSINESS_USE', d, v_today, 'DE 123456789', v_fin) = t, 'idempotent';
  RAISE NOTICE 'PASS 605-b aynı isteğin yinelenmesi hata vermez, ilk işlemi döndürür';

  PERFORM fn_input_vat_record('TEST', 'c' || k, 500, 'TRY', TRUE, TRUE, 'BUSINESS_USE', d, v_today, 'RO99887766', v_fin);
  PERFORM fn_input_vat_record('TEST', 'd' || k, 500, 'TRY', TRUE, TRUE, 'BUSINESS_USE', d || '-2', v_today, 'DE123456789', v_fin);
  RAISE NOTICE 'PASS 605-c başka tedarikçinin aynı numarası ve aynı tedarikçinin başka belgesi kaydedilir';

  SELECT journal_entry_id INTO je FROM journal_entry WHERE source_transaction_id = t;
  CALL sp_reverse_journal_entry(je, v_fin, 'yanlış tutar', r);
  PERFORM fn_input_vat_record('TEST', 'e' || k, 900, 'TRY', TRUE, TRUE, 'BUSINESS_USE', d, v_today, 'DE123456789', v_fin);
  RAISE NOTICE 'PASS 605-d ters kaydı yapılan belge doğru tutarla yeniden girilebilir';
END $$;
ROLLBACK;
