-- S26 (PSP Mutabakatı, Limit ve Ücret) ücret bacağı; mutabakat ve limit bacağı tests/smoke_test.py'de.
-- FR-55 PSP ücretleri ayrı gider kalemi (migration 485). 00_fixture.sql sonrası; her şey geri alınır.
-- Elle hesap: işlem ücreti %2,5 + 0,30 EUR → 200 EUR kart yüklemesinde 200 × 0,025 + 0,30 = 5,30 EUR;
-- ters ibraz ücreti sabit 15 EUR. İkisi de PSP ücret gideri (B) / PSP takas (A); reklamveren cüzdanı ve hizmet bedeli değişmez.
SET search_path = magfi, public;
SET TIME ZONE 'Europe/Istanbul';   -- current_date tüzel kişiliğin günüyle aynı olsun (CI UTC gece yarısı çalışabilir)
SET magfi.audit_key = 'dev-only-audit-key';
SET magfi.data_key = 'dev-only-data-key';
\set ON_ERROR_STOP 1

BEGIN;
DO $$ DECLARE k TEXT := encode(gen_random_bytes(5), 'hex'); v_adv BIGINT; v_w BIGINT; v_t BIGINT; v_t2 BIGINT; v_cb BIGINT;
              f RECORD; v_bal NUMERIC; v_exp NUMERIC; BEGIN
  v_adv := fn_register_user('ADVERTISER', 'pf_' || k, 'demo1234', 'FR-55 reklamveren', 'TR', 'B2B', NULL);
  v_w := fn_open_wallet(v_adv, 'EUR');

  -- (a) kural: yetki ve doğrulama
  BEGIN PERFORM fn_psp_fee_rule_set('TRANSACTION', 'EUR', 0.025, 0.30, current_date, v_adv); RAISE EXCEPTION 'yetkisiz';
  EXCEPTION WHEN insufficient_privilege THEN NULL; END;
  BEGIN PERFORM fn_psp_fee_rule_set('TRANSACTION', 'EUR', 0.5, 0, current_date, 2); RAISE EXCEPTION 'oran sınırı';
  EXCEPTION WHEN SQLSTATE 'MG062' THEN NULL; END;
  BEGIN PERFORM fn_psp_fee_rule_set('CHARGEBACK', 'EUR', 0, 15, current_date - 1, 2); RAISE EXCEPTION 'geçmiş tarih';
  EXCEPTION WHEN SQLSTATE 'MG062' THEN NULL; END;
  PERFORM fn_psp_fee_rule_set('TRANSACTION', 'EUR', 0.025, 0.30, current_date, 2);
  PERFORM fn_psp_fee_rule_set('CHARGEBACK', 'EUR', 0, 15, current_date, 2);
  RAISE NOTICE 'PASS 485-a PSP ücret kuralını yalnız finans tanımlar (42501); %%20 üstü oran ve geçmiş tarih MG062';

  -- (b) onaylanan kart yüklemesinde işlem ücreti ayrı gider kaydı
  v_t := fn_topup_create('T', 'p1' || k, v_w, 200, 'CARD', v_adv);
  PERFORM fn_topup_confirm(v_t, 'PSP-' || k, v_adv);
  SELECT * INTO f FROM psp_fee WHERE topup_id = v_t AND fee_type = 'TRANSACTION';
  v_exp := round(200 * 0.025 + 0.30, 2);
  ASSERT FOUND AND f.amount = v_exp AND v_exp = 5.30, format('işlem ücreti 5,30 EUR (%s)', f.amount);
  ASSERT (SELECT entry_type FROM journal_entry WHERE journal_entry_id = f.journal_entry_id) = 'FEE', 'ayrı FEE kaydı';
  ASSERT (SELECT array_agg(a.account_type || ':' || trim_scale(l.debit) || ':' || trim_scale(l.credit) ORDER BY l.line_no)
            FROM ledger_line l JOIN account a USING (account_id) WHERE l.journal_entry_id = f.journal_entry_id)
       = ARRAY['FEE_EXPENSE:5.3:0', 'PSP_CLEARING:0:5.3'], 'gider (B) / PSP takas (A)';
  SELECT available_balance INTO v_bal FROM wallet WHERE wallet_id = v_w;
  ASSERT v_bal = 200, format('cüzdan 200 (hizmet bedeli kuralı yok, PSP ücreti cüzdana yansımaz): %s', v_bal);
  v_t2 := fn_topup_create('T', 'p2' || k, v_w, 50, 'BANK_TRANSFER', v_adv);
  PERFORM fn_topup_confirm(v_t2, 'EFT-' || k, v_adv);
  ASSERT NOT EXISTS (SELECT 1 FROM psp_fee WHERE topup_id = v_t2), 'havalede kart işlem ücreti yok';
  RAISE NOTICE 'PASS 485-b 200 EUR kart yüklemesinde 5,30 EUR PSP işlem ücreti ayrı FEE kaydıyla; cüzdan 200, havalede ücret yok';

  -- (c) ters ibrazda sabit ücret; cüzdan = defter korunur, ücret kaydı değiştirilemez
  v_cb := fn_topup_chargeback(v_t, NULL, 'banka itirazı', 2);
  ASSERT (SELECT amount FROM psp_fee WHERE chargeback_id = v_cb AND fee_type = 'CHARGEBACK') = 15, 'ters ibraz ücreti 15 EUR';
  ASSERT (SELECT fee_total FROM v_psp_fees WHERE currency_code = 'EUR' AND fee_type = 'CHARGEBACK' AND month = date_trunc('month', now())::DATE) >= 15,
         'aylık raporda';
  ASSERT (SELECT count(*) FROM v_recon_wallet_ledger) = 0, 'cüzdan = defter';
  BEGIN UPDATE psp_fee SET amount = 1 WHERE chargeback_id = v_cb; RAISE EXCEPTION 'ücret değişti';
  EXCEPTION WHEN OTHERS THEN IF SQLERRM = 'ücret değişti' THEN RAISE; END IF; END;
  RAISE NOTICE 'PASS 485-c ters ibrazda 15 EUR PSP ücreti ayrı gider; aylık raporda; cüzdan = defter; ücret kaydı değiştirilemez';
END $$;
ROLLBACK;
