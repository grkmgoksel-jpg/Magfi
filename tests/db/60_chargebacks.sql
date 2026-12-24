-- FR-11 ters ibraz ve bloke (migration 270). 00_fixture.sql sonrası çalışır; her şey geri alınır.
-- Senaryo: reklamveren (3) 100 USD yükledi, 80 USD'yi topluluk sahibine (4) ödedi (%15 komisyon → sahibe 68 USD),
-- cüzdanında 30 USD kaldı (hazırlık dengeli kayıtla yapılır); sahip 68 USD'nin 48'ini çekti, 20 USD'si kaldı. Sonra 100 USD'lik ters ibraz geliyor.
SET search_path = magfi, public;
SET magfi.audit_key = 'dev-only-audit-key';
\set ON_ERROR_STOP 1

BEGIN;
DO $$ DECLARE v_ow BIGINT; v_je BIGINT; v_now TIMESTAMPTZ := now(); v_cb BIGINT; v_txn BIGINT; r RECORD; BEGIN
  v_ow := fn_open_wallet(4, 'USD');
  -- Reklamverenin 70 USD'si çıkmış (30 kaldı), sahibin cüzdanına 20 USD kalmış; hepsi dengeli kayıtla
  INSERT INTO journal_entry (legal_entity_id, entry_date, entry_type, description) VALUES (1, current_date, 'TOPUP', 'test hazırlık')
  RETURNING journal_entry_id INTO v_je;
  -- Fikstürde cüzdan 1'de 10 USD var: +20 ile 30'a çıkar; sahibe 20 USD yazılır; karşılığı takas hesabı
  PERFORM fn_line(v_je, (SELECT available_account_id FROM wallet WHERE wallet_id = 1), 'USD', 0, 30 - (SELECT available_balance FROM wallet WHERE wallet_id = 1), v_now);
  PERFORM fn_line(v_je, (SELECT available_account_id FROM wallet WHERE wallet_id = v_ow), 'USD', 0, 20, v_now);
  PERFORM fn_line(v_je, fn_sys_account('PSP_CLEARING', 'USD'), 'USD', 50 - (SELECT available_balance FROM wallet WHERE wallet_id = 1), 0, v_now);
  UPDATE wallet SET available_balance = 30 WHERE wallet_id = 1;
  UPDATE wallet SET available_balance = 20 WHERE wallet_id = v_ow;
  INSERT INTO financial_transaction (occurred_at, transaction_type, advertiser_id, community_owner_id, amount, currency_code, commission_rate)
  VALUES (v_now, 'PAYOUT', 3, 4, 80, 'USD', 0.15) RETURNING transaction_id INTO v_txn;
  INSERT INTO journal_entry (legal_entity_id, entry_date, entry_type, description, source_transaction_id, source_transaction_at)
  VALUES (1, current_date, 'PAYOUT', 'test yayın ödemesi: komisyon', v_txn, v_now) RETURNING journal_entry_id INTO v_je;
  PERFORM fn_line(v_je, fn_sys_account('PSP_CLEARING', 'USD'), 'USD', 12, 0, v_now);
  PERFORM fn_line(v_je, fn_sys_account('COMMISSION_INCOME', 'USD'), 'USD', 0, 12, v_now);

  BEGIN
    PERFORM fn_topup_chargeback(1, NULL, '', 3);
    RAISE EXCEPTION 'beklenen 42501 gelmedi';
  EXCEPTION WHEN insufficient_privilege THEN RAISE NOTICE 'PASS 270-a ters ibrazı yalnız finans işler → 42501';
  END;

  v_cb := fn_topup_chargeback(1, NULL, 'banka itirazı', 2);
  SELECT * INTO r FROM chargeback WHERE chargeback_id = v_cb;
  ASSERT r.amount = 100 AND r.from_wallet = 30 AND r.advertiser_debt = 70, 'bölüşüm 30 + 70 olmalı';
  ASSERT (SELECT available_balance = 0 AND receivable_balance = 70 FROM wallet WHERE wallet_id = 1), 'reklamveren 0 / borç 70';
  -- 80 USD'lik ödemenin 70'i karşılık: sahibin payı 68 × 70/80 = 59,50; 20'si bakiyeden bloke, 39,50 borç
  ASSERT (SELECT share_amount = 59.50 AND debt_amount = 39.50 FROM chargeback_hold WHERE chargeback_id = v_cb), 'bloke 59,50 / borç 39,50';
  ASSERT (SELECT available_balance = 0 AND held_balance = 59.50 AND receivable_balance = 39.50 FROM wallet WHERE wallet_id = v_ow),
         'sahip 0 / bloke 59,50 / borç 39,50';
  ASSERT (SELECT status FROM topup WHERE topup_id = 1) = 'CHARGEBACK', 'yükleme CHARGEBACK olmalı';
  ASSERT (SELECT count(*) FROM v_recon_wallet_ledger) = 0 AND (SELECT count(*) FROM v_recon_journal_balance) = 0, 'mutabakat';
  RAISE NOTICE 'PASS 270-b bakiye yetmedi: reklamverene 70 borç, sahibin 59,50 payı bloke (20 bakiyeden, 39,50 eksi bakiye)';

  BEGIN
    PERFORM fn_topup_chargeback(1, NULL, '', 2);
    RAISE EXCEPTION 'beklenen MG035 gelmedi';
  EXCEPTION WHEN SQLSTATE 'MG035' THEN RAISE NOTICE 'PASS 270-c aynı ödemeye ikinci ters ibraz → MG035';
  END;

  -- Kazanıldı: her şey geri açılır (iç blok: sonradan geri alınır)
  BEGIN
    PERFORM fn_chargeback_resolve(v_cb, TRUE, 'PSP kabul etti', 2);
    ASSERT (SELECT available_balance = 30 AND receivable_balance = 0 FROM wallet WHERE wallet_id = 1), 'reklamveren geri açılmadı';
    ASSERT (SELECT available_balance = 20 AND held_balance = 0 AND receivable_balance = 0 FROM wallet WHERE wallet_id = v_ow), 'sahip geri açılmadı';
    ASSERT (SELECT status FROM topup WHERE topup_id = 1) = 'CHARGEBACK_WON', 'yükleme CHARGEBACK_WON olmalı';
    ASSERT (SELECT count(*) FROM v_recon_wallet_ledger) = 0 AND (SELECT count(*) FROM v_recon_journal_balance) = 0, 'mutabakat';
    RAISE NOTICE 'PASS 270-d kazanıldı: bakiye, borç ve bloke geri açıldı; cüzdan = defter';
    RAISE EXCEPTION 'geri al' USING ERRCODE = 'P0001';
  EXCEPTION WHEN raise_exception THEN NULL;
  END;

  PERFORM fn_chargeback_resolve(v_cb, FALSE, '', 2);
  ASSERT (SELECT available_balance = 0 AND receivable_balance = 0 FROM wallet WHERE wallet_id = 1), 'reklamveren borcu silinmeli';
  ASSERT (SELECT available_balance = 0 AND held_balance = 0 AND receivable_balance = 39.50 FROM wallet WHERE wallet_id = v_ow),
         'sahibin blokesi alınır, borcu kalır';
  ASSERT (SELECT status FROM chargeback_hold WHERE chargeback_id = v_cb) = 'COLLECTED', 'bloke COLLECTED olmalı';
  ASSERT (SELECT count(*) FROM v_recon_wallet_ledger) = 0 AND (SELECT count(*) FROM v_recon_journal_balance) = 0, 'mutabakat';
  -- 565, FR-11: ödemenin 70/80'i düzeltilir, komisyonun 10,50'si geri alınır
  ASSERT (SELECT corrected_amount = 70 AND status = 'POSTED' FROM financial_transaction WHERE transaction_id = v_txn), 'ödemenin 70''i düzeltildi';
  ASSERT (SELECT sum(l.debit) FROM payout_correction p JOIN ledger_line l USING (journal_entry_id) JOIN account a USING (account_id)
           WHERE p.transaction_id = v_txn AND a.account_type = 'COMMISSION_INCOME') = 10.50, 'komisyon 10,50 geri alınır';
  RAISE NOTICE 'PASS 270-e kaybedildi: bloke platforma geçti, reklamveren borcu silindi, sahibin 39,50 borcu kaldı';
  BEGIN
    PERFORM fn_chargeback_resolve(v_cb, TRUE, '', 2);
    RAISE EXCEPTION 'beklenen MG035 gelmedi';
  EXCEPTION WHEN SQLSTATE 'MG035' THEN RAISE NOTICE 'PASS 270-f sonuçlanmış ters ibraz yeniden sonuçlandırılamaz → MG035';
  END;
END $$;
ROLLBACK;
