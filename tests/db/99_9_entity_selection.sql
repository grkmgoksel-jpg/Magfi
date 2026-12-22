-- FR-52, S22 işlemi yapan tüzel kişilik seçim kuralı (migration 455). 00_fixture.sql sonrası çalışır; her şey geri alınır.
-- S22 ön koşulu: E1 (Türkiye, stopaj sorumlusu), E2 (yurt dışı). Türkiye'deki reklamverenin komisyon faturası E2'den,
-- Türkiye'deki bireysel topluluk sahibine ödeme E1'den. 1.000 USD harcamada komisyon %20 → hakediş 800 USD.
SET search_path = magfi, public;
SET magfi.audit_key = 'dev-only-audit-key';
SET magfi.data_key = 'dev-only-data-key';
\set ON_ERROR_STOP 1

BEGIN;
DO $$ DECLARE k TEXT := encode(gen_random_bytes(5), 'hex'); v_tr BIGINT; v_ae BIGINT; e1 BIGINT; e2 BIGINT;
              v_fin BIGINT; v_adv BIGINT; v_owner BIGINT; v_aw RECORD; v_id BIGINT; v_je BIGINT; v_camp BIGINT; v_cm BIGINT;
              v_txn BIGINT; v_txn2 BIGINT; r_bill BIGINT; r_pay BIGINT; r_new BIGINT; t RECORD; i RECORD; s RECORD; BEGIN
  SELECT jurisdiction_id INTO v_tr FROM jurisdiction WHERE iso_country_code = 'TR';
  SELECT jurisdiction_id INTO v_ae FROM jurisdiction WHERE iso_country_code <> 'TR' ORDER BY jurisdiction_id LIMIT 1;
  IF fn_default_entity() IS NULL THEN
    INSERT INTO legal_entity (legal_name, tax_number, registration_country_id, functional_currency) VALUES ('Test A.Ş.', '1', v_tr, 'TRY');
  END IF;
  e1 := fn_default_entity();   -- Türkiye, stopaj sorumlusu
  INSERT INTO legal_entity (legal_name, tax_number, registration_country_id, functional_currency)
  VALUES ('Magfi Global Ltd. (test)', 'E2-' || k, v_ae, 'USD') RETURNING legal_entity_id INTO e2;
  INSERT INTO crm_account (role, party_type, b2b_status, country_id, residency_region, display_name)
  VALUES ('FINANCE', 'INDIVIDUAL', 'B2C', v_tr, 'TR', 'S22 finans') RETURNING crm_account_id INTO v_fin;
  v_adv := fn_register_user('ADVERTISER', 'ea_' || k, 'demo1234', 'S22 reklamveren', 'TR', 'B2B', NULL);
  v_owner := fn_register_user('COMMUNITY_OWNER', 'eo_' || k, 'demo1234', 'S22 sahibi', 'TR', 'B2C', NULL);

  -- (a) kural veridir; fatura serisi olmayan tüzel kişilik fatura kesemez, geçmişe ve yetkisiz kural yazılmaz
  BEGIN PERFORM fn_entity_rule_set('BILLING', v_tr, NULL, NULL, NULL, NULL, e2, current_date, v_fin); RAISE EXCEPTION 'serisiz fatura kuralı';
  EXCEPTION WHEN SQLSTATE 'MG059' THEN NULL; END;
  INSERT INTO invoice_series (legal_entity_id, jurisdiction_id, document_kind, prefix) VALUES (e2, v_ae, 'INVOICE', 'MGE2');
  BEGIN PERFORM fn_entity_rule_set('BILLING', v_tr, NULL, NULL, NULL, NULL, e2, current_date - 1, v_fin); RAISE EXCEPTION 'geçmişe kural';
  EXCEPTION WHEN SQLSTATE 'MG059' THEN NULL; END;
  BEGIN PERFORM fn_entity_rule_set('BILLING', v_tr, NULL, NULL, NULL, NULL, e2, current_date, v_adv); RAISE EXCEPTION 'yetkisiz kural';
  EXCEPTION WHEN insufficient_privilege THEN NULL; END;
  r_bill := fn_entity_rule_set('BILLING', v_tr, NULL, NULL, NULL, NULL, e2, current_date, v_fin, 'S22: TR reklamverene E2 fatura keser');
  r_pay := fn_entity_rule_set('PAYOUT', NULL, v_tr, 'B2C', NULL, NULL, e1, current_date, v_fin, 'S22: TR bireysel sahibe E1 öder');
  BEGIN INSERT INTO entity_selection_rule (role, advertiser_country_id, legal_entity_id, valid_period)
        VALUES ('BILLING', v_tr, e1, daterange(current_date + 3, NULL)); RAISE EXCEPTION 'çakışan kural eklendi';
  EXCEPTION WHEN exclusion_violation THEN NULL; END;
  BEGIN UPDATE entity_selection_rule SET legal_entity_id = e1 WHERE entity_rule_id = r_bill; RAISE EXCEPTION 'kural değişti';
  EXCEPTION WHEN SQLSTATE 'MG005' THEN NULL; END;
  -- en özel kural kazanır; eşleşme yoksa varsayılan tüzel kişilik, kural boş
  SELECT * INTO s FROM fn_select_entity('PAYOUT', v_tr, v_tr, 'B2C', 'USD', 'AD_PLACEMENT', current_date);
  ASSERT s.legal_entity_id = e1 AND s.entity_rule_id = r_pay, 'TR bireysel sahip → E1';
  SELECT * INTO s FROM fn_select_entity('PAYOUT', v_tr, v_tr, 'B2B', 'USD', 'AD_PLACEMENT', current_date);
  ASSERT s.legal_entity_id = fn_default_entity() AND s.entity_rule_id IS NULL, 'eşleşme yoksa varsayılan';
  RAISE NOTICE 'PASS 455-a seçim kuralı geçerlilik tarihli veridir; çakışma, değişiklik, geçmiş tarih, serisiz tüzel kişilik ve yetkisiz tanım reddedilir (MG059)';

  -- (b) S22: TR reklamveren 1.000 USD harcar, komisyon %20; fatura E2'den, ödeme E1'den
  UPDATE crm_account SET segment = 'S22TEST', kyc_status = 'VERIFIED' WHERE crm_account_id = v_owner;
  INSERT INTO commission_rule (applies_to, segment, rate, volume_range, valid_period)
  VALUES ('COMMUNITY_OWNER', 'S22TEST', 0.20, numrange(0, NULL), daterange(current_date - 1, NULL));
  UPDATE entity_jurisdiction_obligation SET is_withholding_agent = FALSE WHERE jurisdiction_id = v_tr;   -- senaryoda stopaj ayrı
  v_id := fn_open_wallet(v_adv, 'USD'); SELECT * INTO v_aw FROM wallet WHERE wallet_id = v_id;
  INSERT INTO journal_entry (legal_entity_id, entry_date, entry_type, description) VALUES (e1, current_date, 'TOPUP', 'test hazırlık')
  RETURNING journal_entry_id INTO v_je;
  PERFORM fn_line(v_je, v_aw.available_account_id, 'USD', 0, 2000, now());
  PERFORM fn_line(v_je, fn_sys_account('PSP_CLEARING', 'USD'), 'USD', 2000, 0, now());
  UPDATE wallet SET available_balance = available_balance + 2000 WHERE wallet_id = v_aw.wallet_id;
  v_camp := fn_campaign_create(v_adv, 'S22 kampanyası', 'USD', 2000, now(), now() + INTERVAL '5 days');
  PERFORM fn_campaign_fund('TEST', 'ef' || k, v_camp, 2000, v_adv);
  INSERT INTO community (owner_id, external_id, title, country_id, currency_code)
  VALUES (v_owner, '-96' || v_owner, 'S22 topluluğu', v_tr, 'USD') RETURNING community_id INTO v_cm;
  v_txn := fn_campaign_payout('TEST', 'ep' || k, v_camp, v_cm, 1000, v_adv);

  SELECT * INTO t FROM financial_transaction WHERE transaction_id = v_txn;
  ASSERT t.billing_entity_id = e2 AND t.billing_rule_id = r_bill, format('fatura E2, kural %s (%s/%s)', r_bill, t.billing_entity_id, t.billing_rule_id);
  ASSERT t.payout_entity_id = e1 AND t.payout_rule_id = r_pay, 'ödeme E1 ve kural sürümü kayıtlı';
  SELECT iv.*, se.prefix INTO i FROM invoice iv JOIN invoice_line l USING (invoice_id) JOIN invoice_series se USING (invoice_series_id)
   WHERE l.transaction_id = v_txn;
  ASSERT i.legal_entity_id = e2 AND i.prefix = 'MGE2' AND i.invoice_number LIKE 'MGE2%', format('fatura E2 serisinden (%s)', i.invoice_number);
  ASSERT i.jurisdiction_id = v_ae AND i.gross_amount = 200, 'fatura E2 ülkesinden, komisyon 200 USD';
  ASSERT NOT EXISTS (SELECT 1 FROM external_compliance_queue WHERE target_system = 'GIB_EFATURA' AND reference_id = i.invoice_id),
         'yurt dışı tüzel kişiliğin faturası GİB e-Fatura kuyruğuna girmez';
  ASSERT (SELECT legal_entity_id FROM journal_entry WHERE source_transaction_id = v_txn) = e1, 'ödeme kaydı E1 defterinde';
  ASSERT (SELECT available_balance FROM wallet WHERE crm_account_id = v_owner AND currency_code = 'USD') = 800, 'hakediş 800 USD';
  ASSERT NOT EXISTS (SELECT 1 FROM tax_line WHERE transaction_id = v_txn AND legal_entity_id <> e2), 'vergi satırları faturayı kesen E2 adına';
  RAISE NOTICE 'PASS 455-b S22: fatura E2 adına ve E2 serisinden, 800 USD hakediş E1 üzerinden; iki kayıtta tüzel kişilik ve kural sürümü var';

  -- (c) kural ileri tarihle değişir: eski işlem değişmez, yeni tarihte yeni kural seçilir
  r_new := fn_entity_rule_set('BILLING', v_tr, NULL, NULL, NULL, NULL, e1, current_date + 10, v_fin, 'S22: yeni yıl');
  ASSERT upper((SELECT valid_period FROM entity_selection_rule WHERE entity_rule_id = r_bill)) = current_date + 10, 'eski kural kapandı';
  SELECT * INTO s FROM fn_select_entity('BILLING', v_tr, v_tr, 'B2B', 'USD', 'AD_PLACEMENT', current_date + 10);
  ASSERT s.legal_entity_id = e1 AND s.entity_rule_id = r_new, 'yeni tarihte yeni kural';
  SELECT * INTO s FROM fn_select_entity('BILLING', v_tr, v_tr, 'B2B', 'USD', 'AD_PLACEMENT', current_date);
  ASSERT s.entity_rule_id = r_bill, 'bugün eski kural geçerli';
  ASSERT (SELECT billing_entity_id FROM financial_transaction WHERE transaction_id = v_txn) = e2, 'eski işlem değişmedi';
  v_txn2 := fn_campaign_payout('TEST', 'eq' || k, v_camp, v_cm, 100, v_adv);
  ASSERT (SELECT billing_rule_id FROM financial_transaction WHERE transaction_id = v_txn2) = r_bill, 'bugünkü işlem bugünkü kuralla';
  RAISE NOTICE 'PASS 455-c kural ileri tarihle değişince eski işlemler değişmez; yeni tarihteki işlemler yeni kuralı kullanır';
END $$;
ROLLBACK;
