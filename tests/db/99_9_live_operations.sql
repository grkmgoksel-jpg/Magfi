-- FR-01, FR-09, FR-10, FR-36, FR-41: havale, banka ödeme emri, yaptırım listesi, e-belgede elle sonuç (migration 625).
-- 00_fixture.sql sonrası çalışır; her şey geri alınır.
SET search_path = magfi, public;
SET magfi.audit_key = 'dev-only-audit-key';
SET magfi.data_key = 'dev-only-data-key';
\set ON_ERROR_STOP 1

BEGIN;
UPDATE limit_fee_rule SET max_amount = NULL, min_amount = 0, daily_limit = NULL, monthly_limit = NULL, fee_rate = 0, fee_min = 0;
DO $$ DECLARE v_fin BIGINT; a BIGINT; w BIGINT; t BIGINT; t2 BIGINT; r BIGINT; o BIGINT; q BIGINT; wd BIGINT; own BIGINT; ow BIGINT; b INT; x RECORD; v_bal NUMERIC; BEGIN
  SELECT min(crm_account_id) INTO v_fin FROM crm_account WHERE role = 'FINANCE';
  ASSERT fn_iban_ok('TR330006100519786457841326') AND NOT fn_iban_ok('TR330006100519786457841327') AND fn_iban_ok('GB82WEST12345698765432'), 'IBAN denetimi';
  ASSERT (SELECT count(DISTINCT fn_topup_code(g)) = 500 AND bool_and(fn_topup_code(g) ~ '^MGF[0-9]{10}$') FROM generate_series(1, 500) g), 'kod';
  BEGIN PERFORM fn_company_account_set('USD', 'Banka', 'TR330006100519786457841327', NULL, v_fin); RAISE EXCEPTION 'bozuk IBAN'; EXCEPTION WHEN SQLSTATE 'MG078' THEN NULL; END;
  PERFORM fn_company_account_set('USD', 'Örnek Banka', 'TR33 0006 1005 1978 6457 8413 26', 'TGBATRIS', v_fin);
  PERFORM fn_company_account_set('USD', 'Yeni Banka', 'TR330006100519786457841326', NULL, v_fin);
  ASSERT (SELECT count(*) FROM company_bank_account WHERE currency_code = 'USD' AND is_active) = 1, 'tek geçerli hesap';
  RAISE NOTICE 'PASS 625-a şirket hesabı: IBAN denetimi, para birimi başına tek geçerli hesap';

  a := fn_register_user('ADVERTISER', 'cn_' || encode(gen_random_bytes(6), 'hex'), 'demo1234', 'Canlı A.Ş.', 'TR', 'B2B', NULL);
  w := fn_open_wallet(a, 'USD');
  INSERT INTO contact_point (crm_account_id, channel, address_enc, address_hash, is_verified, verified_at, is_primary)
  VALUES (a, 'EMAIL', pgp_sym_encrypt('x@magfi.local', fn_data_key()), encode(gen_random_bytes(32), 'hex'), TRUE, now(), TRUE);
  t := fn_topup_create('T', 'cn1', w, 500, 'BANK_TRANSFER', a); t2 := fn_topup_create('T', 'cn2', w, 500, 'BANK_TRANSFER', a);
  BEGIN PERFORM fn_topup_bank_confirm(t, 500, 'USD', 'DK-1', a); RAISE EXCEPTION 'reklamveren onayladı'; EXCEPTION WHEN insufficient_privilege THEN NULL; END;
  BEGIN PERFORM fn_topup_bank_confirm(t, 499, 'USD', 'DK-1', v_fin); RAISE EXCEPTION 'tutar farkı'; EXCEPTION WHEN SQLSTATE 'MG079' THEN NULL; END;
  PERFORM fn_topup_bank_confirm(t, 500, 'USD', 'DK-1', v_fin);
  ASSERT (SELECT available_balance FROM wallet WHERE wallet_id = w) = 500, 'bakiye';
  BEGIN PERFORM fn_topup_bank_confirm(t2, 500, 'USD', 'DK-1', v_fin); RAISE EXCEPTION 'aynı dekont iki kez'; EXCEPTION WHEN SQLSTATE 'MG079' THEN NULL; END;
  PERFORM fn_topup_bank_reject(t2, 'Havale gelmedi', v_fin);
  ASSERT (SELECT status FROM topup WHERE topup_id = t2) = 'FAILED' AND EXISTS (SELECT 1 FROM notification WHERE crm_account_id = a AND template_code = 'TOPUP_REJECTED'), 'ret';
  RAISE NOTICE 'PASS 625-b havaleyi yalnız finans, tutar tutuyorsa ve dekont ilk kez kullanılıyorsa onaylar';

  r := fn_topup_refund('T', 'cn3', t, 200, 'iade', a); o := fn_bank_order_refund(r);
  ASSERT fn_bank_order_refund(r) IS NULL AND NOT EXISTS (SELECT 1 FROM notification WHERE crm_account_id = a AND template_code = 'REFUND_COMPLETED')
     AND EXISTS (SELECT 1 FROM notification WHERE crm_account_id = a AND template_code = 'REFUND_QUEUED'), 'iade alındı bildirimi';
  ASSERT fn_bank_order_settle(o, FALSE, NULL, 'Hesap kapalı', v_fin) = 'READY', 'iade emri açık kalır';
  ASSERT fn_bank_order_settle(o, TRUE, 'GD-1', NULL, v_fin) = 'PAID', 'emir ödendi';
  ASSERT EXISTS (SELECT 1 FROM notification WHERE crm_account_id = a AND template_code = 'REFUND_COMPLETED'), 'iade ödendi';
  BEGIN PERFORM fn_bank_order_settle(o, TRUE, 'GD-2', NULL, v_fin); RAISE EXCEPTION 'iki kez ödendi'; EXCEPTION WHEN SQLSTATE 'MG080' THEN NULL; END;
  RAISE NOTICE 'PASS 625-c iade banka emri olur; para gidince "yapıldı" bildirimi gönderilir, emir iki kez sonuçlanamaz';

  own := fn_register_user('COMMUNITY_OWNER', 'co_' || encode(gen_random_bytes(6), 'hex'), 'demo1234', 'Canlı Sahip', 'TR', 'B2C', NULL);
  ow := fn_open_wallet(own, 'USD');
  INSERT INTO journal_entry (legal_entity_id, entry_date, entry_type, description) VALUES (1, current_date, 'TOPUP', 'test hazırlık') RETURNING journal_entry_id INTO q;
  PERFORM fn_line(q, (SELECT available_account_id FROM wallet WHERE wallet_id = ow), 'USD', 0, 300, now());
  PERFORM fn_line(q, fn_sys_account('PSP_CLEARING', 'USD'), 'USD', 300, 0, now());
  UPDATE wallet SET available_balance = 300 WHERE wallet_id = ow;
  FOR i IN 1..2 LOOP
    wd := fn_withdrawal_request('T', 'cw' || i, ow, 100, 'TR330006100519786457841326', own);
    ASSERT fn_bank_order_withdrawal(wd) IS NULL, 'işlenmemiş çekim emir olmaz';
    UPDATE withdrawal SET two_factor_verified_at = now() WHERE withdrawal_id = wd;
    PERFORM fn_withdrawal_process(wd, own); PERFORM fn_bank_order_withdrawal(wd);
  END LOOP;
  PERFORM fn_sanctions_record(own, 'LIST_UPDATE', (SELECT list_version_id FROM fn_sanctions_list_seen('UN', 'cn-1', now(), 1)), 'MATCH', '[{"ref":"UN 1","name":"x"}]', NULL, NULL);
  BEGIN PERFORM fn_bank_order_export('USD', v_fin); RAISE EXCEPTION 'yaptırım vakası varken dosyaya girdi'; EXCEPTION WHEN SQLSTATE 'MG080' THEN NULL; END;
  PERFORM fn_aml_case_review((SELECT max(aml_case_id) FROM aml_case WHERE crm_account_id = own), 'CLOSE', 'İsim benzerliği', (SELECT min(crm_account_id) FROM crm_account WHERE role = 'PLATFORM_ADMIN'));
  b := fn_bank_order_export('USD', v_fin);
  ASSERT (SELECT count(*) = 2 AND bool_and(account_no = 'TR330006100519786457841326' AND amount = 100 AND holder = 'Canlı Sahip') FROM fn_bank_order_batch(b, v_fin)), 'dosya satırları';
  BEGIN PERFORM fn_bank_order_export('USD', v_fin); RAISE EXCEPTION 'aynı emir ikinci dosyada'; EXCEPTION WHEN SQLSTATE 'MG080' THEN NULL; END;
  BEGIN PERFORM * FROM fn_bank_order_batch(b, own); RAISE EXCEPTION 'hesap no sızdı'; EXCEPTION WHEN insufficient_privilege THEN NULL; END;
  SELECT min(bank_order_id) AS a, max(bank_order_id) AS b INTO x FROM bank_order WHERE batch_no = b;
  PERFORM fn_bank_order_settle(x.a, TRUE, 'EFT-1', NULL, v_fin); PERFORM fn_bank_order_settle(x.b, FALSE, NULL, 'Hesap kapalı', v_fin);
  ASSERT (SELECT available_balance = 200 AND held_balance = 0 FROM wallet WHERE wallet_id = ow), 'ödenen düşer, dönen bakiyeye geçer';
  ASSERT (SELECT array_agg(status ORDER BY withdrawal_id) = ARRAY['COMPLETED','FAILED'] FROM withdrawal WHERE wallet_id = ow), 'çekim durumları';
  ASSERT (SELECT count(*) FROM v_recon_wallet_ledger) = 0 AND (SELECT count(*) FROM v_recon_journal_balance) = 0, 'mutabakat';
  RAISE NOTICE 'PASS 625-d çekim, banka dosyasına bir kez girer; sonucu finans işler, ödenmeyen tutar bakiyeye döner; açık yaptırım vakası dosyaya girmeyi engeller';

  INSERT INTO sanctions_source (source_code, content_hash, entry_count) VALUES ('UN', 'x', 4);
  INSERT INTO sanctions_entry (source_code, entry_ref, entry_name, is_entity, name_tokens) VALUES
    ('UN','P1','Ali Veli',FALSE,'{ali,veli}'), ('UN','P2','Hasan',FALSE,'{hasan}'), ('UN','E1','Cimex',TRUE,'{cimex}'), ('UN','P1','Ali Veli Can',FALSE,'{ali,veli,can}');
  ASSERT (SELECT count(*) = 1 AND min(entry_name) = 'Ali Veli Can' FROM fn_sanctions_match('{can,veli,ali,uzun}')) AND (SELECT count(*) FROM fn_sanctions_match('{ali,can}')) = 0
     AND (SELECT count(*) FROM fn_sanctions_match('{hasan}')) = 0 AND (SELECT count(*) FROM fn_sanctions_match('{cimex}')) = 1
     AND (SELECT count(*) FROM fn_sanctions_match('{cimex,kahve}')) = 0 AND (SELECT count(*) FROM fn_sanctions_match('{}')) = 0, 'eşleştirme';
  RAISE NOTICE 'PASS 625-e yaptırım: listedeki adın tamamı geçmeli; tek sözcüklü ad yalnız kuruluşta tam eşitlikle';

  INSERT INTO external_compliance_queue (target_system, reference_type, reference_id, payload_hash, residency_region)
  VALUES ('GIB_EFATURA', 'INVOICE', 999999, repeat('0', 64), 'TR') RETURNING queue_id INTO q;
  BEGIN PERFORM fn_edocument_manual_result(q, TRUE, 'TEST-1', NULL, v_fin); RAISE EXCEPTION 'test numarası'; EXCEPTION WHEN invalid_parameter_value THEN NULL; END;
  BEGIN PERFORM fn_edocument_manual_result(q, TRUE, 'GIB-1', NULL, a); RAISE EXCEPTION 'yetkisiz'; EXCEPTION WHEN insufficient_privilege THEN NULL; END;
  ASSERT fn_edocument_manual_result(q, TRUE, 'GIB-2026-1', NULL, v_fin) = 'ACCEPTED', 'kabul durumu';
  ASSERT (SELECT external_ref FROM external_compliance_queue WHERE queue_id = q) = 'GIB-2026-1', 'kabul';
  BEGIN PERFORM fn_edocument_manual_result(q, TRUE, 'GIB-2', NULL, v_fin); RAISE EXCEPTION 'ikinci sonuç'; EXCEPTION WHEN SQLSTATE 'MG073' THEN NULL; END;
  RAISE NOTICE 'PASS 625-f otoritenin verdiği numarayı finans girer; TEST- numarası ve ikinci sonuç reddedilir';
END $$;
SET CONSTRAINTS ALL IMMEDIATE;
ROLLBACK;
