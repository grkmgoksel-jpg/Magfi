-- FR-54, S25(a) hakediş bekleme süresi, itiraz ve geri alma (migration 415). 00_fixture.sql sonrası çalışır; her şey geri alınır.
-- Elle hesaplanmış örnek (S25 ön koşulu): bekleme süresi 7 gün; 300 USD yayın, %20 komisyon → 240,00 USD hakediş, 60,00 USD komisyon.
--   (a) süre içinde 40,00 USD geçersiz trafik itirazı → ters kayıtla emanete döner, gerekçe kaydedilir; kalan 200,00 USD
--       süre dolunca kullanılabilir bakiyeye geçer.
-- Kazakistan'da Magfi stopaj sorumlusu değil, komisyonun içindeki vergi sahibin payını değiştirmez: pay = brüt − komisyon.
SET search_path = magfi, public;
SET magfi.audit_key = 'dev-only-audit-key';
SET magfi.data_key = 'dev-only-data-key';
\set ON_ERROR_STOP 1

BEGIN;
DO $$ DECLARE f BIGINT; k TEXT := encode(gen_random_bytes(5), 'hex'); v_fin BIGINT; v_adv BIGINT; v_owner BIGINT; v_aw RECORD;
              v_je BIGINT; v_camp BIGINT; v_cm BIGINT; v_cm2 BIGINT; v_cm3 BIGINT; v_txn BIGINT; v_rule BIGINT; h RECORD; w RECORD;
              v_esc NUMERIC; v_d BIGINT; v_id BIGINT; v_n INT; BEGIN
  IF fn_default_entity() IS NULL THEN
    INSERT INTO legal_entity (legal_name, tax_number, registration_country_id, functional_currency) VALUES ('Test A.Ş.', '1', 1, 'TRY');
  END IF;
  INSERT INTO crm_account (role, party_type, b2b_status, country_id, residency_region, display_name)
  VALUES ('FINANCE', 'INDIVIDUAL', 'B2C', 1, 'TR', 'Hakediş finans') RETURNING crm_account_id INTO v_fin;
  v_adv := fn_register_user('ADVERTISER', 'ha_' || k, 'demo1234', 'S25 reklamveren', 'KZ', 'B2B', NULL);
  v_owner := fn_register_user('COMMUNITY_OWNER', 'ho_' || k, 'demo1234', 'S25 sahibi', 'KZ', 'B2C', NULL);
  UPDATE crm_account SET segment = 'S25TEST', kyc_status = 'VERIFIED' WHERE crm_account_id = v_owner;
  INSERT INTO commission_rule (segment, applies_to, rate, valid_period) VALUES ('S25TEST', 'COMMUNITY_OWNER', 0.20, daterange(current_date - 1, NULL));
  ASSERT NOT (SELECT is_withholding_agent FROM entity_jurisdiction_obligation WHERE jurisdiction_id = 4 AND valid_period @> current_date),
         'KZ stopaj sorumlusu değil';

  -- (a) bekleme süresi veri olarak, geçerlilik tarihli; en özel kural seçilir; hatalı süre reddedilir
  v_rule := fn_payout_hold_rule_set(4, NULL, 7, current_date, v_fin);
  INSERT INTO payout_hold_rule (jurisdiction_id, segment, hold_days, valid_period) VALUES
    (NULL, NULL, 30, daterange(current_date, NULL)), (4, 'VIP', 2, daterange(current_date, NULL));
  ASSERT (SELECT hold_days FROM fn_payout_hold_rule(4, 'S25TEST', current_date)) = 7, 'KZ: 7 gün';
  ASSERT (SELECT hold_days FROM fn_payout_hold_rule(4, 'VIP', current_date)) = 2, 'KZ + VIP: 2 gün';
  ASSERT (SELECT hold_days FROM fn_payout_hold_rule(2, 'S25TEST', current_date)) = 30, 'genel: 30 gün';
  DELETE FROM payout_hold_rule WHERE jurisdiction_id IS NULL;   -- genel kural testin geri kalanını etkilemesin
  BEGIN PERFORM fn_payout_hold_rule_set(4, NULL, 365, current_date, v_fin); RAISE EXCEPTION '365 gün kabul edildi';
  EXCEPTION WHEN SQLSTATE 'MG048' THEN NULL; END;
  BEGIN PERFORM fn_payout_hold_rule_set(4, NULL, 5, current_date - 1, v_fin); RAISE EXCEPTION 'geçmişe süre yazıldı';
  EXCEPTION WHEN SQLSTATE 'MG048' THEN NULL; END;
  BEGIN PERFORM fn_payout_hold_rule_set(4, NULL, 5, current_date, v_owner); RAISE EXCEPTION 'yetkisiz kural';
  EXCEPTION WHEN insufficient_privilege THEN NULL; END;
  BEGIN INSERT INTO payout_hold_rule (jurisdiction_id, hold_days, valid_period) VALUES (4, 3, daterange(current_date + 3, NULL));
        RAISE EXCEPTION 'çakışan kural eklendi';
  EXCEPTION WHEN exclusion_violation THEN NULL; END;
  RAISE NOTICE 'PASS 415-a bekleme süresi yargı alanı/segment bazında geçerlilik tarihli veridir; en özel kural seçilir; hatalı süre reddedilir (MG048)';

  -- (b) 300 USD yayın: 240,00 USD hakediş bloke bakiyeye, serbest kalma tarihi 7 gün sonra
  v_id := fn_open_wallet(v_adv, 'USD'); SELECT * INTO v_aw FROM wallet WHERE wallet_id = v_id;
  INSERT INTO journal_entry (legal_entity_id, entry_date, entry_type, description) VALUES (fn_default_entity(), current_date, 'TOPUP', 'test hazırlık')
  RETURNING journal_entry_id INTO v_je;
  PERFORM fn_line(v_je, v_aw.available_account_id, 'USD', 0, 1000, now());
  PERFORM fn_line(v_je, fn_sys_account('PSP_CLEARING', 'USD'), 'USD', 1000, 0, now());
  UPDATE wallet SET available_balance = available_balance + 1000 WHERE wallet_id = v_aw.wallet_id;
  v_camp := fn_campaign_create(v_adv, 'S25 kampanyası', 'USD', 1000, now(), now() + INTERVAL '5 days');
  PERFORM fn_campaign_fund('TEST', 'hf' || k, v_camp, 1000, v_adv);
  INSERT INTO community (owner_id, external_id, title, country_id, currency_code)
  VALUES (v_owner, '-96' || v_owner, 'S25 topluluğu', 4, 'USD') RETURNING community_id INTO v_cm;
  v_txn := fn_campaign_payout('TEST', 'hp' || k, v_camp, v_cm, 300, v_adv);
  ASSERT (SELECT commission_rate = 0.20 FROM financial_transaction WHERE transaction_id = v_txn), 'komisyon %20';
  SELECT * INTO h FROM payout_hold WHERE transaction_id = v_txn;
  SELECT * INTO w FROM wallet WHERE crm_account_id = v_owner AND currency_code = 'USD';
  ASSERT h.amount = 240 AND h.remaining = 240 AND h.status = 'HELD' AND h.hold_rule_id = v_rule
     AND h.release_at = h.held_at + INTERVAL '7 days', format('hakediş beklemede: %s', row_to_json(h));
  ASSERT w.held_balance = 240 AND w.available_balance = 0, 'bloke 240, kullanılabilir 0';
  ASSERT (SELECT credit FROM ledger_line WHERE journal_entry_id = h.journal_entry_id AND account_id = w.held_account_id) = 240,
         'ödeme kaydı sahibin bloke hesabına';
  ASSERT (SELECT balance FROM escrow_account WHERE campaign_id = v_camp) = 700, 'emanette 700';
  BEGIN PERFORM fn_withdrawal_request('T', 'hw' || k, w.wallet_id, 50, 'KZ86125KZT5004100100', v_owner);
        RAISE EXCEPTION 'bloke hakediş çekildi';
  EXCEPTION WHEN SQLSTATE 'MG001' THEN NULL; END;
  RAISE NOTICE 'PASS 415-b hakediş bekleme süresince bloke bakiyede tutulur ve çekilemez (240,00 USD, 7 gün)';

  -- (c) S25(a): süre içinde 40,00 USD geçersiz trafik itirazı → ters kayıt, gerekçe kaydı; kalan 200,00 USD
  BEGIN PERFORM fn_payout_dispute(h.payout_hold_id, 40, 'INVALID_TRAFFIC', 'Bot trafiği tespit edildi', v_owner);
        RAISE EXCEPTION 'sahip kendi hakedişine itiraz etti';
  EXCEPTION WHEN SQLSTATE 'MG018' THEN NULL; END;
  BEGIN PERFORM fn_payout_dispute(h.payout_hold_id, 40, 'INVALID_TRAFFIC', 'kısa', v_fin); RAISE EXCEPTION 'gerekçesiz itiraz';
  EXCEPTION WHEN check_violation THEN NULL; END;
  BEGIN PERFORM fn_payout_dispute(h.payout_hold_id, 241, 'INVALID_TRAFFIC', 'Bot trafiği tespit edildi', v_fin); RAISE EXCEPTION 'fazla tutar';
  EXCEPTION WHEN SQLSTATE 'MG049' THEN NULL; END;
  v_d := fn_payout_dispute(h.payout_hold_id, 40, 'INVALID_TRAFFIC', 'Gösterimlerin bir kısmı bot trafiği', v_adv);
  SELECT * INTO h FROM payout_hold WHERE payout_hold_id = h.payout_hold_id;
  SELECT * INTO w FROM wallet WHERE wallet_id = w.wallet_id;
  ASSERT h.remaining = 200 AND h.status = 'HELD' AND w.held_balance = 200, 'kalan 200,00 USD bloke';
  ASSERT (SELECT balance FROM escrow_account WHERE campaign_id = v_camp) = 740, '40 USD emanete döndü';
  ASSERT (SELECT amount = 40 AND reason_code = 'INVALID_TRAFFIC' AND reason_text LIKE '%bot trafiği' AND created_by = v_adv
            FROM payout_dispute WHERE payout_dispute_id = v_d), 'gerekçe kaydedildi';
  ASSERT (SELECT debit FROM ledger_line l JOIN payout_dispute d USING (journal_entry_id)
           WHERE d.payout_dispute_id = v_d AND l.account_id = w.held_account_id) = 40, 'ters yönlü yeni kayıt';
  BEGIN UPDATE payout_dispute SET amount = 1 WHERE payout_dispute_id = v_d; RAISE EXCEPTION 'itiraz kaydı değişti';
  EXCEPTION WHEN SQLSTATE 'MG005' THEN NULL; END;
  ASSERT NOT EXISTS (SELECT 1 FROM v_recon_journal_balance), 'kayıtlar dengeli';
  ASSERT NOT EXISTS (SELECT 1 FROM v_recon_wallet_ledger WHERE wallet_id = w.wallet_id), 'cüzdan defterle tutar';
  RAISE NOTICE 'PASS 415-c S25(a): 40,00 USD itirazla ters kayıtla geri alınır, gerekçe değiştirilemez kayıtta; kalan 200,00 USD bloke';

  -- (d) süre dolmadan serbest bırakılmaz; süre dolunca itiraz edilemez ve iş kalanı kullanılabilir bakiyeye geçirir
  BEGIN PERFORM fn_payout_release(h.payout_hold_id, NULL); RAISE EXCEPTION 'erken serbest bırakıldı';
  EXCEPTION WHEN SQLSTATE 'MG049' THEN NULL; END;
  ASSERT fn_payout_release_due() = 0, 'süresi dolan yok';
  UPDATE payout_hold SET held_at = held_at - INTERVAL '7 days', release_at = release_at - INTERVAL '7 days'
   WHERE payout_hold_id = h.payout_hold_id;   -- 7 gün geçmiş gibi
  BEGIN PERFORM fn_payout_dispute(h.payout_hold_id, 10, 'INVALID_TRAFFIC', 'Geç gelen itiraz denemesi', v_fin);
        RAISE EXCEPTION 'süre sonrası itiraz';
  EXCEPTION WHEN SQLSTATE 'MG049' THEN NULL; END;
  ASSERT fn_payout_release_due() = 1, 'bir hakediş serbest';
  SELECT * INTO h FROM payout_hold WHERE payout_hold_id = h.payout_hold_id;
  SELECT * INTO w FROM wallet WHERE wallet_id = w.wallet_id;
  ASSERT h.status = 'RELEASED' AND h.release_entry_id IS NOT NULL AND w.held_balance = 0 AND w.available_balance = 200,
         'kalan 200,00 USD kullanılabilir';
  ASSERT fn_payout_release_due() = 0, 'ikinci çalıştırma bir şey yapmaz';
  ASSERT NOT EXISTS (SELECT 1 FROM v_recon_wallet_ledger WHERE wallet_id = w.wallet_id), 'cüzdan defterle tutar';
  RAISE NOTICE 'PASS 415-d süre dolunca itiraz reddedilir (MG049); kalan 200,00 USD kullanılabilir bakiyeye geçer';

  -- (e) farklı para birimi: 100 USD × %80 × 35,00 = 2.800,00 TRY bloke; tamamı geri alınınca emanete tam 80,00 USD döner
  SELECT fx_provider_id INTO f FROM fx_provider WHERE provider_code = 'TCMB';
  INSERT INTO fx_rate (base_currency, quote_currency, rate, rate_type, fx_provider_id, valid_from, is_fallback)
  VALUES ('USD','TRY',35.00,'BUY',f,now() - INTERVAL '1 minute',FALSE);
  INSERT INTO community (owner_id, external_id, title, country_id, currency_code)
  VALUES (v_owner, '-97' || v_owner, 'S25 TRY topluluğu', 4, 'TRY') RETURNING community_id INTO v_cm2;
  v_esc := (SELECT balance FROM escrow_account WHERE campaign_id = v_camp);
  v_txn := fn_campaign_payout('TEST', 'hq' || k, v_camp, v_cm2, 100, v_adv);
  SELECT * INTO h FROM payout_hold WHERE transaction_id = v_txn;
  ASSERT h.amount = 2800 AND h.currency_code = 'TRY' AND h.escrow_amount = 80 AND h.escrow_currency = 'USD', 'TRY hakediş beklemede';
  PERFORM fn_payout_dispute(h.payout_hold_id, 1000, 'CAMPAIGN_CANCELLED', 'Kampanya reklamveren tarafından iptal edildi', v_fin);
  PERFORM fn_payout_dispute(h.payout_hold_id, 1800, 'CAMPAIGN_CANCELLED', 'Kampanya reklamveren tarafından iptal edildi', v_fin);
  SELECT * INTO h FROM payout_hold WHERE payout_hold_id = h.payout_hold_id;
  ASSERT h.status = 'REVERSED' AND h.remaining = 0, 'tamamı geri alındı';
  ASSERT (SELECT sum(escrow_amount) FROM payout_dispute WHERE payout_hold_id = h.payout_hold_id) = 80
     AND (SELECT balance FROM escrow_account WHERE campaign_id = v_camp) = v_esc - 100 + 80, 'emanete payın tamamı (80 USD) döner';
  ASSERT NOT EXISTS (SELECT 1 FROM v_recon_journal_balance), 'her para birimi kendi içinde dengeli';
  RAISE NOTICE 'PASS 415-e farklı para biriminde geri alma ödemedeki dönüşümle orantılıdır; tam geri almada yuvarlama artığı kalmaz';

  -- (f) kural yoksa (Brezilya) hakediş eskisi gibi doğrudan kullanılabilir
  INSERT INTO community (owner_id, external_id, title, country_id, currency_code)
  VALUES (v_owner, '-98' || v_owner, 'S25 BR topluluğu', 2, 'USD') RETURNING community_id INTO v_cm3;
  v_n := (SELECT available_balance FROM wallet WHERE wallet_id = w.wallet_id);
  v_txn := fn_campaign_payout('TEST', 'hr' || k, v_camp, v_cm3, 10, v_adv);
  ASSERT NOT EXISTS (SELECT 1 FROM payout_hold WHERE transaction_id = v_txn)
     AND (SELECT available_balance FROM wallet WHERE wallet_id = w.wallet_id) > v_n, 'bekleme yok, kullanılabilir';
  RAISE NOTICE 'PASS 415-f bekleme kuralı olmayan yargı alanında hakediş doğrudan kullanılabilir bakiyeye geçer';
END $$;
ROLLBACK;
