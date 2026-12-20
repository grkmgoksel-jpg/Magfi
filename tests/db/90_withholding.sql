-- Stopaj belgeleri (migration 300). 00_fixture.sql sonrası çalışır; her şey geri alınır.
-- Topluluk sahibi 4'e yapılan bir GBP ödemeden kesilen stopaj satırları doğrudan yazılır (diğer testlerin
-- kayıtlarıyla karışmasın diye GBP); tetikleyici belge bekler.
SET search_path = magfi, public;
SET magfi.audit_key = 'dev-only-audit-key';
SET magfi.data_key = 'dev-only-data-key';
\set ON_ERROR_STOP 1

BEGIN;
DO $$ DECLARE v_now TIMESTAMPTZ := now(); v_txn BIGINT; v_rule BIGINT; v_jur BIGINT; v_c RECORD; v_n INT; v_month DATE;
BEGIN
  SELECT tax_rule_id, jurisdiction_id INTO v_rule, v_jur FROM tax_rule WHERE rule_code = 'TR-STOPAJ' LIMIT 1;
  INSERT INTO financial_transaction (occurred_at, transaction_type, advertiser_id, community_owner_id, amount, currency_code, commission_rate)
  VALUES (v_now, 'PAYOUT', 3, 4, 100, 'GBP', 0.15) RETURNING transaction_id INTO v_txn;
  INSERT INTO tax_line (transaction_occurred_at, transaction_id, legal_entity_id, jurisdiction_id, tax_rule_id, tax_type, tax_class,
                        tax_point_date, taxable_base, rate, tax_amount, currency_code, liable_party, reason_code)
  VALUES (v_now, v_txn, 1, v_jur, v_rule, 'WHT', 'LINE', current_date, 100, 0.15, 15, 'GBP', 'MAGFI', 'STANDARD'),
         (v_now, v_txn, 1, v_jur, v_rule, 'VAT', 'LINE', current_date, 100, 0.20, 20, 'GBP', 'MAGFI', 'STANDARD');
  CREATE TEMP VIEW mine AS SELECT w.* FROM withholding_certificate w WHERE w.currency_code = 'GBP' AND w.community_owner_id = 4;
  SELECT * INTO v_c FROM mine;
  v_month := date_trunc('month', current_date)::DATE;
  ASSERT v_c.status = 'EXPECTED' AND v_c.tax_amount = 15 AND v_c.period_month = v_month
     AND v_c.expected_by = (v_month + INTERVAL '1 month 25 days')::DATE, 'stopaj satırı belge beklentisi açmalı (ertesi ayın 26sı)';
  ASSERT (SELECT count(*) FROM mine) = 1, 'KDV satırı belge beklememeli';
  RAISE NOTICE 'PASS 300-a stopaj satırı yazılınca ertesi ayın 26sına kadar belge beklenir; KDV beklenmez';

  INSERT INTO tax_line (transaction_occurred_at, transaction_id, legal_entity_id, jurisdiction_id, tax_rule_id, tax_type, tax_class,
                        tax_point_date, taxable_base, rate, tax_amount, currency_code, liable_party, reason_code)
  VALUES (v_now, v_txn, 1, v_jur, v_rule, 'WHT', 'LINE', current_date, -100, 0.15, -15, 'GBP', 'MAGFI', 'STANDARD');
  ASSERT (SELECT status FROM withholding_certificate WHERE withholding_certificate_id = v_c.withholding_certificate_id) = 'CANCELLED',
         'ters kayıt beklentiyi iptal etmeli';
  RAISE NOTICE 'PASS 300-b ödeme ters çevrilince beklenen belge iptal olur';

  INSERT INTO tax_line (transaction_occurred_at, transaction_id, legal_entity_id, jurisdiction_id, tax_rule_id, tax_type, tax_class,
                        tax_point_date, taxable_base, rate, tax_amount, currency_code, liable_party, reason_code)
  VALUES (v_now, v_txn, 1, v_jur, v_rule, 'WHT', 'LINE', current_date, 40, 0.15, 6, 'GBP', 'MAGFI', 'STANDARD');
  UPDATE withholding_certificate SET expected_by = current_date - 1 WHERE status = 'EXPECTED' AND currency_code = 'GBP';
  v_n := fn_wht_mark_overdue();
  ASSERT v_n >= 1 AND (SELECT status FROM mine WHERE status <> 'CANCELLED') = 'OVERDUE', 'gecikmeli olmalı';
  ASSERT EXISTS (SELECT 1 FROM notification WHERE crm_account_id = 4 AND template_code = 'WHT_CERT_OVERDUE'), 'sahibe bildirim';
  PERFORM fn_wht_mark_overdue();
  ASSERT (SELECT count(*) FROM notification WHERE crm_account_id = 4 AND template_code = 'WHT_CERT_OVERDUE'
            AND template_params ->> 'currency' = 'GBP') = 1, 'aynı grup ikinci kez bildirilmemeli';
  RAISE NOTICE 'PASS 300-c süresi geçen belge OVERDUE olur, sahibe "eksik stopaj belgesi" bir kez gider';

  BEGIN
    PERFORM fn_wht_record_certificate(4, v_month, 'GBP', 'TAH-1', current_date, 3);
    RAISE EXCEPTION 'beklenen 42501 gelmedi';
  EXCEPTION WHEN insufficient_privilege THEN NULL;
  END;
  BEGIN
    PERFORM fn_wht_record_certificate(4, v_month, 'GBP', 'x', current_date, 2);
    RAISE EXCEPTION 'beklenen 23514 gelmedi';
  EXCEPTION WHEN check_violation THEN NULL;
  END;
  BEGIN
    PERFORM fn_wht_record_certificate(4, v_month, 'GBP', 'TAH-1', current_date + 1, 2);
    RAISE EXCEPTION 'beklenen 23514 gelmedi';
  EXCEPTION WHEN check_violation THEN NULL;
  END;
  v_n := fn_wht_record_certificate(4, v_month, 'GBP', 'TAH-2026-12-001', current_date, 2);
  ASSERT v_n = 1 AND (SELECT status = 'RECEIVED' AND document_ref = 'TAH-2026-12-001' FROM mine
                       WHERE status <> 'CANCELLED'), 'belge işlenmeli';
  ASSERT EXISTS (SELECT 1 FROM notification WHERE crm_account_id = 4 AND template_code = 'WHT_CERT_READY'), 'hazır bildirimi';
  BEGIN
    PERFORM fn_wht_record_certificate(4, v_month, 'GBP', 'TAH-2', current_date, 2);
    RAISE EXCEPTION 'beklenen MG041 gelmedi';
  EXCEPTION WHEN SQLSTATE 'MG041' THEN NULL;
  END;
  RAISE NOTICE 'PASS 300-d yalnız finans işler (42501), belge no ve tarih denetlenir, işlenince sahibe bildirilir, ikinci kez → MG041';
END $$;
ROLLBACK;
