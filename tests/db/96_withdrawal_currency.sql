-- S6 (kısmen): kazancın başka para biriminde çekilmesi, tek bacak (USD → CHF); beş ülkeli çoklu bacak burada yok.
-- FR-07 kazancı seçilen para biriminde çekme (migration 330). 00_fixture.sql sonrası çalışır; her şey geri alınır.
-- Topluluk sahibi 4'ün USD cüzdanından (2) CHF ile ödeme; CHF başka testte kullanılmaz.
SET search_path = magfi, public;
SET magfi.audit_key = 'dev-only-audit-key';
SET magfi.data_key = 'dev-only-data-key';
\set ON_ERROR_STOP 1

BEGIN;
DO $$ DECLARE v_je BIGINT; v_now TIMESTAMPTZ := now(); v_w BIGINT; v_t NUMERIC; v_fx BIGINT; v_ft RECORD;
              v_iban TEXT := 'TR330006100519786457841326'; f BIGINT; BEGIN
  SELECT fx_provider_id INTO f FROM fx_provider WHERE provider_code = 'TCMB';
  INSERT INTO fx_rate (base_currency, quote_currency, rate, rate_type, fx_provider_id, valid_from, is_fallback)
  VALUES ('USD','CHF',0.9,'BUY',f,now() - INTERVAL '1 hour',FALSE) RETURNING fx_rate_id INTO v_fx;
  -- Sahibe dengeli kayıtla 100 USD yazılır
  INSERT INTO journal_entry (legal_entity_id, entry_date, entry_type, description) VALUES (1, current_date, 'TOPUP', 'test hazırlık')
  RETURNING journal_entry_id INTO v_je;
  PERFORM fn_line(v_je, (SELECT available_account_id FROM wallet WHERE wallet_id = 2), 'USD', 0, 100, v_now);
  PERFORM fn_line(v_je, fn_sys_account('PSP_CLEARING', 'USD'), 'USD', 100, 0, v_now);
  UPDATE wallet SET available_balance = available_balance + 100 WHERE wallet_id = 2;
  UPDATE crm_account SET kyc_status = 'VERIFIED' WHERE crm_account_id = 4;

  v_w := fn_withdrawal_request('T', 'cur-1', 2, 50, v_iban, 4);
  v_t := fn_withdrawal_set_target(v_w, 'CHF', 4);
  ASSERT v_t = 45, 'hedef tutar talep anındaki kurla: 50 × 0,9 = 45';
  ASSERT (SELECT fx_rate_id = v_fx AND target_currency = 'CHF' FROM withdrawal WHERE withdrawal_id = v_w), 'kur kimliği saklanmalı';
  BEGIN PERFORM fn_withdrawal_set_target(v_w, 'CHF', 5); RAISE EXCEPTION 'başkasının çekimi değiştirildi';
  EXCEPTION WHEN SQLSTATE 'MG018' THEN NULL; END;
  RAISE NOTICE 'PASS 330-a hedef para birimi ve tutarı talep anındaki kurla sabitlenir (FR-14 kur kimliği)';

  UPDATE withdrawal SET two_factor_verified_at = now() WHERE withdrawal_id = v_w;
  PERFORM fn_withdrawal_complete(v_w, 4);
  SELECT * INTO v_ft FROM financial_transaction WHERE withdrawal_id = v_w;
  ASSERT v_ft.amount = 50 AND v_ft.currency_code = 'USD' AND v_ft.amount_local = 45 AND v_ft.local_currency_code = 'CHF'
         AND v_ft.fx_rate_id = v_fx, 'işlem iki para biriminde kaydedilmeli';
  ASSERT (SELECT credit FROM ledger_line l JOIN journal_entry e USING (journal_entry_id)
           WHERE e.source_transaction_id = v_ft.transaction_id AND l.account_id = fn_sys_account('PSP_CLEARING', 'CHF')) = 45,
         'bankaya CHF gider';
  BEGIN PERFORM fn_withdrawal_set_target(v_w, 'USD', 4); RAISE EXCEPTION 'ödenmiş çekim değiştirildi';
  EXCEPTION WHEN SQLSTATE 'MG003' THEN NULL; END;
  ASSERT NOT EXISTS (SELECT 1 FROM v_recon_wallet_ledger WHERE wallet_id = 2), 'cüzdan defterle tutmalı';
  ASSERT NOT EXISTS (SELECT 1 FROM v_recon_journal_balance), 'her para birimi kendi içinde dengeli olmalı';
  RAISE NOTICE 'PASS 330-b ödeme her para biriminde dengeli kayıtla yapılır; ödenen çekimin para birimi değişmez';
END $$;
ROLLBACK;
