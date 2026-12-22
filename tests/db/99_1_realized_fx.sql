-- FR-18, DR-13 gerçekleşen kur farkı (migration 370). 00_fixture.sql sonrası çalışır; her şey geri alınır.
-- Elle hesaplanmış örnek (NFR-11): SEK ve NOK başka testte kullanılmaz, hesaplar testin kendi açtığı hesaplardır.
--   SEK/TRY: 3 gün önce 3,0 · 2 gün önce 3,5 · 1 saat önce 3,3 (sonra 2,8)    SEK/NOK: 1,0    NOK/TRY: 3,2
SET search_path = magfi, public;
SET magfi.audit_key = 'dev-only-audit-key';
SET magfi.data_key = 'dev-only-data-key';
\set ON_ERROR_STOP 1

BEGIN;
DO $$ DECLARE f BIGINT; v_now TIMESTAMPTZ := now(); t0 TIMESTAMPTZ := now() - INTERVAL '3 days';
              t1 TIMESTAMPTZ := now() - INTERVAL '2 days'; v_owner BIGINT; v_adv BIGINT; v_ow RECORD; v_aw RECORD;
              v_je BIGINT; v_w BIGINT; v_txn BIGINT; v_wje BIGINT; v_rev BIGINT; v_camp BIGINT; v_esc BIGINT; v_pje BIGINT;
              v_id BIGINT; v_iban TEXT := 'TR330006100519786457841326'; v_before RECORD; v_after RECORD; v_fx RECORD; BEGIN
  IF fn_default_entity() IS NULL THEN
    INSERT INTO legal_entity (legal_name, tax_number, registration_country_id, functional_currency) VALUES ('Test A.Ş.', '1', 1, 'TRY');
  END IF;
  ASSERT (SELECT functional_currency FROM legal_entity WHERE legal_entity_id = fn_default_entity()) = 'TRY', 'fonksiyonel para TRY';
  SELECT fx_provider_id INTO f FROM fx_provider WHERE provider_code = 'TCMB';
  INSERT INTO fx_rate (base_currency, quote_currency, rate, rate_type, fx_provider_id, valid_from, is_fallback) VALUES
    ('SEK','TRY',3.0,'BUY',f,t0,FALSE), ('SEK','TRY',3.5,'BUY',f,t1,FALSE), ('SEK','TRY',3.3,'BUY',f,v_now - INTERVAL '1 hour',FALSE),
    ('SEK','NOK',1.0,'BUY',f,v_now - INTERVAL '1 hour',FALSE), ('NOK','TRY',3.2,'BUY',f,v_now - INTERVAL '1 hour',FALSE);
  SELECT * INTO v_before FROM v_fx_result WHERE period_month = date_trunc('month', current_date) AND functional_currency = 'TRY';

  -- Topluluk sahibine 3 gün önce (kur 3,0) 1000 SEK kazanç yazılmış
  INSERT INTO crm_account (role, party_type, b2b_status, country_id, residency_region, display_name, kyc_status)
  VALUES ('COMMUNITY_OWNER', 'INDIVIDUAL', 'B2C', 1, 'TR', 'Kur farkı sahibi', 'VERIFIED') RETURNING crm_account_id INTO v_owner;
  v_id := fn_open_wallet(v_owner, 'SEK'); SELECT * INTO v_ow FROM wallet WHERE wallet_id = v_id;
  INSERT INTO journal_entry (legal_entity_id, entry_date, entry_type, description) VALUES (fn_default_entity(), current_date, 'TOPUP', 'test hazırlık')
  RETURNING journal_entry_id INTO v_je;
  PERFORM fn_line(v_je, v_ow.available_account_id, 'SEK', 0, 1000, t0);
  PERFORM fn_line(v_je, fn_sys_account('PSP_CLEARING', 'SEK'), 'SEK', 1000, 0, t0);
  UPDATE wallet SET available_balance = 1000 WHERE wallet_id = v_ow.wallet_id;
  ASSERT fn_fx_carrying_rate(v_ow.available_account_id, 'TRY') = 3.0, 'taşıma kuru paranın geldiği günün kuru';

  -- (a) çekim: 400 SEK, NOK olarak ödenir; kur 3,0 → 3,3: 400 × 0,3 = 120 TRY kâr
  v_w := fn_withdrawal_request('T', 'fx-1', v_ow.wallet_id, 400, v_iban, v_owner);
  PERFORM fn_withdrawal_set_target(v_w, 'NOK', v_owner);
  UPDATE withdrawal SET two_factor_verified_at = now() WHERE withdrawal_id = v_w;
  v_txn := fn_withdrawal_complete(v_w, v_owner);
  SELECT journal_entry_id INTO v_wje FROM journal_entry WHERE source_transaction_id = v_txn;
  SELECT * INTO v_fx FROM fx_ledger WHERE journal_entry_id = v_wje;
  ASSERT v_fx.kind = 'REALIZED' AND v_fx.amount = 120 AND v_fx.functional_currency = 'TRY' AND v_fx.source_currency = 'SEK'
         AND v_fx.source_amount = 400 AND v_fx.carrying_rate = 3.0 AND v_fx.settlement_rate = 3.3
         AND v_fx.period_month = date_trunc('month', current_date) AND v_fx.legal_entity_id = fn_default_entity(),
         format('gerçekleşen fark 120 TRY olmalı: %s', row_to_json(v_fx));
  ASSERT (SELECT debit FROM ledger_line WHERE journal_entry_id = v_wje AND account_id = fn_sys_account('FX_REVALUATION', 'TRY')) = 120
     AND (SELECT credit FROM ledger_line WHERE journal_entry_id = v_wje AND account_id = fn_sys_account('FX_GAIN_LOSS', 'TRY')) = 120,
         'kâr: B FX_REVALUATION / A FX_GAIN_LOSS, aynı yevmiye kaydında';
  ASSERT NOT EXISTS (SELECT 1 FROM v_recon_journal_balance), 'her para birimi kendi içinde dengeli';
  ASSERT NOT EXISTS (SELECT 1 FROM v_recon_wallet_ledger WHERE wallet_id = v_ow.wallet_id), 'cüzdan defterle tutmalı';
  RAISE NOTICE 'PASS 370-a çapraz kurlu çekimde gerçekleşen fark fonksiyonel para biriminde (400 × (3,3 − 3,0) = 120 TRY) deftere ve fx_ledger''a yazılır';

  -- (b) mevcut gerçekleşmemiş fark raporu değişmez: aynı dönüşüm v_fx_difference'ta 400 × 3,3 − 400 × 3,2 = 40
  ASSERT (SELECT fx_difference FROM v_fx_difference WHERE source_currency = 'SEK' AND target_currency = 'NOK'
           AND period_month = date_trunc('month', current_date)) = 40, 'v_fx_difference yalnız FX_CLEARING açık pozisyonunu değerler';
  SELECT * INTO v_after FROM v_fx_result WHERE period_month = date_trunc('month', current_date) AND functional_currency = 'TRY';
  ASSERT v_after.realized - COALESCE(v_before.realized, 0) = 120
     AND v_after.unrealized - COALESCE(v_before.unrealized, 0) = 40, 'kambiyo sonucu: gerçekleşen 120 + gerçekleşmemiş 40';
  RAISE NOTICE 'PASS 370-b v_fx_difference aynen kalır; v_fx_result gerçekleşen ve gerçekleşmemiş farkı birlikte verir';

  -- (c) kur düşünce zarar: 100 SEK, kur 2,8: 100 × (2,8 − 3,0) = −20
  INSERT INTO fx_rate (base_currency, quote_currency, rate, rate_type, fx_provider_id, valid_from, is_fallback)
  VALUES ('SEK','TRY',2.8,'BUY',f,v_now - INTERVAL '30 minutes',FALSE);
  v_w := fn_withdrawal_request('T', 'fx-2', v_ow.wallet_id, 100, v_iban, v_owner);
  PERFORM fn_withdrawal_set_target(v_w, 'NOK', v_owner);
  UPDATE withdrawal SET two_factor_verified_at = now() WHERE withdrawal_id = v_w;
  v_txn := fn_withdrawal_complete(v_w, v_owner);
  SELECT journal_entry_id INTO v_je FROM journal_entry WHERE source_transaction_id = v_txn;
  ASSERT (SELECT amount FROM fx_ledger WHERE journal_entry_id = v_je) = -20, 'zarar eksi işaretli';
  ASSERT (SELECT debit FROM ledger_line WHERE journal_entry_id = v_je AND account_id = fn_sys_account('FX_GAIN_LOSS', 'TRY')) = 20,
         'zarar: B FX_GAIN_LOSS / A FX_REVALUATION';
  RAISE NOTICE 'PASS 370-c kur düşünce zarar yazılır (100 × (2,8 − 3,0) = −20 TRY)';

  -- (d) yayın ödemesi (harcama) bacağı: reklamverenin yüklemeleri 600 SEK × 3,0 + 400 SEK × 3,5 → taşıma kuru 3,2
  INSERT INTO crm_account (role, party_type, b2b_status, country_id, residency_region, display_name)
  VALUES ('ADVERTISER', 'COMPANY', 'B2B', 1, 'TR', 'Kur farkı reklamvereni') RETURNING crm_account_id INTO v_adv;
  v_id := fn_open_wallet(v_adv, 'SEK'); SELECT * INTO v_aw FROM wallet WHERE wallet_id = v_id;
  INSERT INTO journal_entry (legal_entity_id, entry_date, entry_type, description) VALUES (fn_default_entity(), current_date, 'TOPUP', 'test hazırlık')
  RETURNING journal_entry_id INTO v_je;
  PERFORM fn_line(v_je, v_aw.available_account_id, 'SEK', 0, 600, t0);
  PERFORM fn_line(v_je, v_aw.available_account_id, 'SEK', 0, 400, t1);
  PERFORM fn_line(v_je, fn_sys_account('PSP_CLEARING', 'SEK'), 'SEK', 1000, 0, t0);
  ASSERT fn_fx_carrying_rate(v_aw.available_account_id, 'TRY') = 3.2, 'ağırlıklı ortalama (600 × 3,0 + 400 × 3,5) / 1000';
  INSERT INTO campaign (advertiser_id, title, budget_amount, currency_code, status) VALUES (v_adv, 'Kur testi', 250, 'SEK', 'ACTIVE')
  RETURNING campaign_id INTO v_camp;
  INSERT INTO account (account_code, account_type, normal_side, owner_legal_entity_id, currency_code)
  VALUES ('TEST-ESCROW-SEK-' || v_camp, 'ESCROW', 'CREDIT', fn_default_entity(), 'SEK') RETURNING account_id INTO v_esc;
  INSERT INTO escrow_account (campaign_id, account_id, currency_code, balance) VALUES (v_camp, v_esc, 'SEK', 0);
  -- ödeme anında kur yeniden 3,3 (kur kaydı değiştirilmez, yenisi eklenir)
  INSERT INTO fx_rate (base_currency, quote_currency, rate, rate_type, fx_provider_id, valid_from, is_fallback)
  VALUES ('SEK','TRY',3.3,'BUY',f,v_now - INTERVAL '10 minutes',FALSE);
  INSERT INTO journal_entry (legal_entity_id, entry_date, entry_type, description) VALUES (fn_default_entity(), current_date, 'PAYOUT', 'test ödeme')
  RETURNING journal_entry_id INTO v_pje;
  PERFORM fn_line(v_pje, v_esc, 'SEK', 250, 0, v_now);
  PERFORM fn_line(v_pje, fn_sys_account('FX_CLEARING', 'SEK'), 'SEK', 0, 250, v_now);
  PERFORM fn_line(v_pje, fn_sys_account('FX_CLEARING', 'NOK'), 'NOK', 250, 0, v_now);
  v_id := fn_open_wallet(v_owner, 'NOK');
  PERFORM fn_line(v_pje, (SELECT available_account_id FROM wallet WHERE wallet_id = v_id), 'NOK', 0, 250, v_now);
  UPDATE wallet SET available_balance = available_balance + 250 WHERE wallet_id = v_id;
  ASSERT fn_fx_realize(v_pje) = 1, 'bir kaynak bacak';
  ASSERT (SELECT amount FROM fx_ledger WHERE journal_entry_id = v_pje) = 25, 'harcamada 250 × (3,3 − 3,2) = 25 TRY';
  RAISE NOTICE 'PASS 370-d emanetten ödemede taşıma kuru reklamverenin yükleme kurlarının ağırlıklı ortalamasıdır (250 × (3,3 − 3,2) = 25)';

  -- (e) ters kayıt: satırlar ters çevrilir, fx_ledger'a eksi kayıt düşer; aynı para biriminde çekimde fark yazılmaz
  -- (çekim kaydı tasarım gereği ters çevrilmez, MG025; ters çevrilen yayın ödemesidir)
  CALL sp_reverse_journal_entry(v_pje, 2, 'Test: yayın ödemesi geri alındı', v_rev);
  ASSERT (SELECT amount = -25 AND reverses_fx_ledger_id = (SELECT fx_ledger_id FROM fx_ledger WHERE journal_entry_id = v_pje)
            FROM fx_ledger WHERE journal_entry_id = v_rev), 'ters kayıtta -25';
  ASSERT (SELECT sum(amount) FROM fx_ledger WHERE journal_entry_id IN (v_pje, v_rev)) = 0, 'ödeme ve tersi toplamı sıfır';
  ASSERT (SELECT sum(credit) - sum(debit) FROM ledger_line WHERE journal_entry_id IN (v_pje, v_rev)
           AND account_id = fn_sys_account('FX_GAIN_LOSS', 'TRY')) = 0, 'kur farkı geliri de geri alınır';
  BEGIN UPDATE fx_ledger SET amount = 0 WHERE journal_entry_id = v_wje; RAISE EXCEPTION 'fx_ledger değişti';
  EXCEPTION WHEN SQLSTATE 'MG005' THEN NULL; END;
  v_id := fn_open_wallet(v_owner, 'TRY'); SELECT * INTO v_ow FROM wallet WHERE wallet_id = v_id;
  INSERT INTO journal_entry (legal_entity_id, entry_date, entry_type, description) VALUES (fn_default_entity(), current_date, 'TOPUP', 'test hazırlık')
  RETURNING journal_entry_id INTO v_je;
  PERFORM fn_line(v_je, v_ow.available_account_id, 'TRY', 0, 500, t0);
  PERFORM fn_line(v_je, fn_sys_account('PSP_CLEARING', 'TRY'), 'TRY', 500, 0, t0);
  UPDATE wallet SET available_balance = 500 WHERE wallet_id = v_ow.wallet_id;
  v_w := fn_withdrawal_request('T', 'fx-3', v_ow.wallet_id, 200, v_iban, v_owner);
  UPDATE withdrawal SET two_factor_verified_at = now() WHERE withdrawal_id = v_w;
  v_txn := fn_withdrawal_complete(v_w, v_owner);
  ASSERT NOT EXISTS (SELECT 1 FROM fx_ledger x JOIN journal_entry e USING (journal_entry_id) WHERE e.source_transaction_id = v_txn),
         'dönüşümsüz çekimde kur farkı yok';
  RAISE NOTICE 'PASS 370-e ters kayıt farkı eksiyle geri alır; fx_ledger değiştirilemez (MG005); dönüşümsüz işlemde fark yazılmaz';
END $$;
ROLLBACK;
