-- S14 ve S20 (İade, Çekim İptali ve Düzeltme Belgesi) iade bacağı; belge bacağı 99_2_credit_note.sql'de.
-- FR-10 iade (migration 260). 00_fixture.sql sonrası çalışır; her şey geri alınır.
SET search_path = magfi, public;
SET magfi.audit_key = 'dev-only-audit-key';
\set ON_ERROR_STOP 1

BEGIN;
DO $$ DECLARE v_bal NUMERIC; v_txn BIGINT; v_txn2 BIGINT; v_je BIGINT; BEGIN
  -- Fikstürdeki 100 USD'lik onaylı yükleme (bedelsiz), cüzdan 1, sahibi hesap 3.
  -- Cüzdan 100 USD'ye dengeli bir kayıtla tamamlanır; böylece testin sonunda cüzdan = defter beklenebilir.
  SELECT 100 - available_balance INTO v_bal FROM wallet WHERE wallet_id = 1;
  INSERT INTO journal_entry (legal_entity_id, entry_date, entry_type, description) VALUES (1, current_date, 'TOPUP', 'test hazırlık')
  RETURNING journal_entry_id INTO v_je;
  PERFORM fn_line(v_je, (SELECT available_account_id FROM wallet WHERE wallet_id = 1), 'USD', 0, v_bal, now());
  PERFORM fn_line(v_je, fn_sys_account('PSP_CLEARING', 'USD'), 'USD', v_bal, 0, now());
  UPDATE wallet SET available_balance = 100 WHERE wallet_id = 1 RETURNING available_balance INTO v_bal;

  BEGIN
    PERFORM fn_topup_refund('T', 'x1', 1, 10, '', 4);
    RAISE EXCEPTION 'beklenen MG018 gelmedi';
  EXCEPTION WHEN SQLSTATE 'MG018' THEN RAISE NOTICE 'PASS 260-a başkasının ödemesi iade edilemez → MG018';
  END;

  v_txn := fn_topup_refund('T', 'r1', 1, 40, 'kısmi', 3);
  v_txn2 := fn_topup_refund('T', 'r1', 1, 40, 'kısmi', 3);
  ASSERT v_txn = v_txn2, 'aynı anahtar ikinci kez işlendi';
  ASSERT (SELECT status FROM topup WHERE topup_id = 1) = 'REFUNDED_PARTIAL', 'durum kısmi değil';
  ASSERT (SELECT available_balance FROM wallet WHERE wallet_id = 1) = 60, 'cüzdan 60 olmalı';
  RAISE NOTICE 'PASS 260-b kısmi iade: cüzdan 100 → 60, durum REFUNDED_PARTIAL, tekrar istek tek işlem';

  BEGIN
    PERFORM fn_topup_refund('T', 'r2', 1, 60.01, '', 3);
    RAISE EXCEPTION 'beklenen MG033 gelmedi';
  EXCEPTION WHEN SQLSTATE 'MG033' THEN RAISE NOTICE 'PASS 260-c iade edilebilirden fazlası → MG033';
  END;

  PERFORM fn_topup_refund('T', 'r3', 1, 60, 'kalan', 3);
  ASSERT (SELECT status FROM topup WHERE topup_id = 1) = 'REFUNDED_FULL', 'durum tam değil';
  ASSERT fn_topup_refunded(1) = 100, 'iade toplamı 100 olmalı';
  BEGIN
    PERFORM fn_topup_refund('T', 'r4', 1, 1, '', 3);
    RAISE EXCEPTION 'beklenen MG034 gelmedi';
  EXCEPTION WHEN SQLSTATE 'MG034' THEN RAISE NOTICE 'PASS 260-d tamamı iade edilen ödeme → MG034';
  END;

  ASSERT (SELECT count(*) FROM v_recon_wallet_ledger) = 0, 'cüzdan ≠ defter';
  ASSERT (SELECT count(*) FROM v_recon_journal_balance) = 0, 'dengesiz kayıt';
  RAISE NOTICE 'PASS 260-e iadeden sonra cüzdan = defter, borç = alacak';
END $$;
ROLLBACK;
