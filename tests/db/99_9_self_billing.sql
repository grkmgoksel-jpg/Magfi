-- FR-48, S22 belge yönü ve alıcı adına belge (migration 465). 00_fixture.sql sonrası çalışır; her şey geri alınır.
-- S22: Türkiye'deki bireysel topluluk sahibi fatura düzenlemez; Magfi onun adına gider pusulası düzenler.
-- 1.000 USD harcama, komisyon %20 → komisyon faturası 200 USD (Magfi keser), gider pusulası 800 USD (sahip adına).
SET search_path = magfi, public;
SET magfi.audit_key = 'dev-only-audit-key';
SET magfi.data_key = 'dev-only-data-key';
\set ON_ERROR_STOP 1

BEGIN;
DO $$ DECLARE k TEXT := encode(gen_random_bytes(5), 'hex'); v_tr BIGINT; v_fin BIGINT; v_adv BIGINT; v_owner BIGINT; v_biz BIGINT;
              v_aw RECORD; v_id BIGINT; v_je BIGINT; v_camp BIGINT; v_cm BIGINT; v_cm2 BIGINT; v_txn BIGINT; v_txn2 BIGINT; v_txn3 BIGINT;
              r_ev BIGINT; r_sb BIGINT; d RECORD; c RECORD; v_no1 BIGINT; v_pje BIGINT; v_rev BIGINT; BEGIN
  SELECT jurisdiction_id INTO v_tr FROM jurisdiction WHERE iso_country_code = 'TR';
  IF fn_default_entity() IS NULL THEN
    INSERT INTO legal_entity (legal_name, tax_number, registration_country_id, functional_currency) VALUES ('Test A.Ş.', '1', v_tr, 'TRY');
  END IF;
  INSERT INTO crm_account (role, party_type, b2b_status, country_id, residency_region, display_name)
  VALUES ('FINANCE', 'INDIVIDUAL', 'B2C', v_tr, 'TR', 'S22 belge finans') RETURNING crm_account_id INTO v_fin;
  v_adv := fn_register_user('ADVERTISER', 'sa_' || k, 'demo1234', 'S22 reklamveren', 'TR', 'B2B', NULL);
  v_owner := fn_register_user('COMMUNITY_OWNER', 'so_' || k, 'demo1234', 'S22 bireysel sahip', 'TR', 'B2C', NULL);
  v_biz := fn_register_user('COMMUNITY_OWNER', 'sb_' || k, 'demo1234', 'S22 kurumsal sahip', 'TR', 'B2B', NULL);

  -- (a) belge türü yargı alanı ve statüye göre veridir
  BEGIN PERFORM fn_payout_document_rule_set(v_tr, 'B2C', 'EXPENSE_VOUCHER', current_date - 1, v_fin); RAISE EXCEPTION 'geçmişe kural';
  EXCEPTION WHEN SQLSTATE 'MG060' THEN NULL; END;
  BEGIN PERFORM fn_payout_document_rule_set(v_tr, 'B2C', 'INVOICE', current_date, v_fin); RAISE EXCEPTION 'geçersiz tür';
  EXCEPTION WHEN SQLSTATE 'MG060' THEN NULL; END;
  BEGIN PERFORM fn_payout_document_rule_set(v_tr, 'B2C', 'EXPENSE_VOUCHER', current_date, v_adv); RAISE EXCEPTION 'yetkisiz kural';
  EXCEPTION WHEN insufficient_privilege THEN NULL; END;
  r_ev := fn_payout_document_rule_set(v_tr, 'B2C', 'EXPENSE_VOUCHER', current_date, v_fin);
  r_sb := fn_payout_document_rule_set(v_tr, NULL, 'SELF_BILLED', current_date, v_fin);
  BEGIN INSERT INTO payout_document_rule (jurisdiction_id, party_status, document_type, valid_period)
        VALUES (v_tr, 'B2C', 'NONE', daterange(current_date + 2, NULL)); RAISE EXCEPTION 'çakışan kural';
  EXCEPTION WHEN exclusion_violation THEN NULL; END;
  ASSERT (SELECT document_type FROM fn_payout_document_rule(v_tr, 'B2C', current_date)) = 'EXPENSE_VOUCHER', 'TR bireysel: gider pusulası';
  ASSERT (SELECT document_type FROM fn_payout_document_rule(v_tr, 'B2B', current_date)) = 'SELF_BILLED', 'TR kurumsal: alıcı adına fatura';
  ASSERT NOT EXISTS (SELECT 1 FROM fn_payout_document_rule(2, 'B2C', current_date)), 'kural yoksa belge yok';
  BEGIN INSERT INTO invoice (invoice_series_id, invoice_no, invoice_number, legal_entity_id, jurisdiction_id, counterparty_id,
            document_type, direction, issue_date, currency_code, net_amount, gross_amount, residency_region)
        SELECT invoice_series_id, 999999, 'X', legal_entity_id, jurisdiction_id, v_owner, 'EXPENSE_VOUCHER', 'ISSUED_BY_MAGFI',
               current_date, 'USD', 1, 1, 'TR' FROM invoice_series LIMIT 1;
        RAISE EXCEPTION 'tür ile yön uyuşmayan belge';
  EXCEPTION WHEN check_violation THEN NULL; END;
  RAISE NOTICE 'PASS 465-a belge türü yargı alanı ve statüye göre geçerlilik tarihli veridir; tür ile yön tutarlı olmalı (MG060)';

  -- (b) S22: 1.000 USD harcama, %20 komisyon; bireysel sahip adına 800 USD gider pusulası
  UPDATE crm_account SET segment = 'S22DOC', kyc_status = 'VERIFIED' WHERE crm_account_id IN (v_owner, v_biz);
  INSERT INTO commission_rule (applies_to, segment, rate, volume_range, valid_period)
  VALUES ('COMMUNITY_OWNER', 'S22DOC', 0.20, numrange(0, NULL), daterange(current_date - 1, NULL));
  UPDATE entity_jurisdiction_obligation SET is_withholding_agent = FALSE WHERE jurisdiction_id = v_tr;
  v_id := fn_open_wallet(v_adv, 'USD'); SELECT * INTO v_aw FROM wallet WHERE wallet_id = v_id;
  INSERT INTO journal_entry (legal_entity_id, entry_date, entry_type, description) VALUES (fn_default_entity(), current_date, 'TOPUP', 'test hazırlık')
  RETURNING journal_entry_id INTO v_je;
  PERFORM fn_line(v_je, v_aw.available_account_id, 'USD', 0, 3000, now());
  PERFORM fn_line(v_je, fn_sys_account('PSP_CLEARING', 'USD'), 'USD', 3000, 0, now());
  UPDATE wallet SET available_balance = available_balance + 3000 WHERE wallet_id = v_aw.wallet_id;
  v_camp := fn_campaign_create(v_adv, 'S22 belge kampanyası', 'USD', 3000, now(), now() + INTERVAL '5 days');
  PERFORM fn_campaign_fund('TEST', 'sf' || k, v_camp, 3000, v_adv);
  INSERT INTO community (owner_id, external_id, title, country_id, currency_code)
  VALUES (v_owner, '-93' || v_owner, 'S22 bireysel topluluk', v_tr, 'USD') RETURNING community_id INTO v_cm;
  INSERT INTO community (owner_id, external_id, title, country_id, currency_code)
  VALUES (v_biz, '-94' || v_biz, 'S22 kurumsal topluluk', v_tr, 'USD') RETURNING community_id INTO v_cm2;
  v_txn := fn_campaign_payout('TEST', 'sp' || k, v_camp, v_cm, 1000, v_adv);

  SELECT i.*, s.prefix, s.document_kind INTO d FROM invoice i JOIN invoice_line l USING (invoice_id) JOIN invoice_series s USING (invoice_series_id)
   WHERE l.transaction_id = v_txn AND i.document_type = 'EXPENSE_VOUCHER';
  ASSERT FOUND, 'gider pusulası düzenlendi';
  ASSERT d.direction = 'ISSUED_ON_BEHALF' AND d.counterparty_id = v_owner AND d.legal_entity_id = fn_default_entity(),
         'yön: Magfi sahip adına düzenler';
  ASSERT d.net_amount = 800 AND d.tax_amount = 0 AND d.gross_amount = 800 AND d.currency_code = 'USD', format('800 USD (%s)', d.gross_amount);
  ASSERT d.document_kind = 'EXPENSE_VOUCHER' AND d.invoice_number LIKE d.prefix || '%' AND d.invoice_no = 1, 'kendi serisi ilk belgede açıldı';
  SELECT * INTO c FROM invoice i JOIN invoice_line l USING (invoice_id) WHERE l.transaction_id = v_txn AND i.document_type = 'INVOICE';
  ASSERT c.direction = 'ISSUED_BY_MAGFI' AND c.gross_amount = 200, 'komisyon faturası Magfi tarafından, 200 USD';
  ASSERT (SELECT payout_document_rule_id FROM financial_transaction WHERE transaction_id = v_txn) = r_ev, 'uygulanan belge kuralı kayıtlı';
  ASSERT NOT EXISTS (SELECT 1 FROM external_compliance_queue WHERE reference_type = 'INVOICE' AND reference_id = d.invoice_id),
         'gider pusulası e-Fatura kuyruğuna girmez';
  RAISE NOTICE 'PASS 465-b S22: bireysel sahip adına 800 USD gider pusulası (ISSUED_ON_BEHALF), komisyon faturası 200 USD Magfi''den';

  -- (c) kurumsal sahip: alıcı adına fatura ayrı seriden; aynı türde numaralar boşluksuz
  v_txn2 := fn_campaign_payout('TEST', 'sq' || k, v_camp, v_cm2, 500, v_adv);
  ASSERT (SELECT document_type FROM invoice i JOIN invoice_line l USING (invoice_id)
           WHERE l.transaction_id = v_txn2 AND i.direction = 'ISSUED_ON_BEHALF') = 'SELF_BILLED', 'kurumsal: alıcı adına fatura';
  v_txn3 := fn_campaign_payout('TEST', 'sr' || k, v_camp, v_cm, 100, v_adv);
  SELECT invoice_no INTO v_no1 FROM invoice i JOIN invoice_line l USING (invoice_id)
   WHERE l.transaction_id = v_txn3 AND i.document_type = 'EXPENSE_VOUCHER';
  ASSERT v_no1 = 2, format('gider pusulası numarası boşluksuz (%s)', v_no1);
  -- (d) NONE: sahip kendi faturasını keser, Magfi belge düzenlemez ama kural kayıtta
  PERFORM fn_payout_document_rule_set(v_tr, 'B2C', 'NONE', current_date + 1, v_fin);
  ASSERT (SELECT document_type FROM fn_payout_document_rule(v_tr, 'B2C', current_date + 1)) = 'NONE', 'yarından itibaren belge yok';
  ASSERT (SELECT document_type FROM fn_payout_document_rule(v_tr, 'B2C', current_date)) = 'EXPENSE_VOUCHER', 'bugün eski kural';
  -- (e) ödeme ters çevrilince gider pusulası da düzeltme belgesiyle karşılanır (FR-49)
  SELECT journal_entry_id INTO v_pje FROM journal_entry WHERE source_transaction_id = v_txn3 AND reverses_entry_id IS NULL;
  CALL sp_reverse_journal_entry(v_pje, 2, 'Test: yayın kaldırıldı, ödeme geri alındı', v_rev);
  ASSERT (SELECT count(*) FROM credit_note cn JOIN invoice_line l ON l.invoice_id = cn.original_invoice_id
           WHERE l.transaction_id = v_txn3) = 2, 'komisyon faturası ve gider pusulası için düzeltme belgesi';
  RAISE NOTICE 'PASS 465-c kurumsal sahip için alıcı adına fatura; her tür kendi boşluksuz serisinde; kural ileri tarihle değişir; ters kayıtta belgeye düzeltme belgesi';
END $$;
ROLLBACK;
