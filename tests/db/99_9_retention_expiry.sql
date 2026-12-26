-- S16 (Saklama, Silme Talebi ve Anonimleştirme): FR-44 en uzun süre, FR-46 süre sonunda anonimleştirme ve anahtar
-- imhası (migration 545), FR-61 düzeltme talebi (540), bot anahtarı maskesi (550).
-- 00_fixture.sql sonrası; her şey geri alınır.
SET search_path = magfi, public;
SET magfi.audit_key = 'dev-only-audit-key';
SET magfi.data_key = 'dev-only-data-key';
\set ON_ERROR_STOP 1

BEGIN;
SET LOCAL ROLE magfi_app;   -- 540: uygulamanın yetkileriyle
DO $$ DECLARE k TEXT := encode(gen_random_bytes(5), 'hex'); v_a BIGINT; v_r BIGINT; v_e BIGINT; v_c TEXT; BEGIN
  v_a := fn_register_user('ADVERTISER', 'rec_' || k, 'demo1234', 'Yanlis Ad', 'TR', 'B2C', 'eski_' || k || '@ornek.test');
  FOREACH v_c IN ARRAY ARRAY['NAME|x', 'EMAIL|adres-degil', 'BIRTH_DATE|2001-02-31', 'BIRTH_DATE|2020-01-01', 'REGISTRATION_NO|J40/1/2020', 'ROLE|PLATFORM_ADMIN'] LOOP
    BEGIN PERFORM fn_dsr_create(v_a, 'RECTIFICATION', NULL, split_part(v_c, '|', 1), split_part(v_c, '|', 2)); RAISE EXCEPTION 'geçersiz düzeltme kabul edildi: %', v_c;
    EXCEPTION WHEN SQLSTATE 'MG067' THEN NULL; END;
  END LOOP;
  BEGIN PERFORM fn_dsr_create(v_a, 'RECTIFICATION'); RAISE EXCEPTION 'alansız düzeltme kabul edildi';
  EXCEPTION WHEN SQLSTATE 'MG067' THEN NULL; END;
  v_r := fn_dsr_create(v_a, 'RECTIFICATION', 'adım yanlış', 'NAME', '  Doğru Ad  ');
  ASSERT fn_dsr_rectify_value(v_r, v_a) = 'Doğru Ad' AND fn_dsr_rectify_value(v_r, 1) = 'Doğru Ad', 'istenen değeri kişi ve yönetici görür';
  BEGIN PERFORM fn_dsr_rectify_value(v_r, 4); RAISE EXCEPTION 'başkası istenen değeri gördü';
  EXCEPTION WHEN SQLSTATE 'MG018' THEN NULL; END;
  BEGIN RESET ROLE; PERFORM fn_dsr_rectify_apply(v_r, v_a); RAISE EXCEPTION 'kişi kendi düzeltmesini işledi';
  EXCEPTION WHEN SQLSTATE 'MG044' THEN NULL; END;
  ASSERT (SELECT display_name FROM crm_account WHERE crm_account_id = v_a) = 'Yanlis Ad', 'onaydan önce değişmez';
  RAISE NOTICE 'PASS 540-a düzeltme talebi alana uygun değerle açılır (MG067); değeri yalnız kişi ve yönetici görür, onaysız işlenmez';

  ASSERT fn_dsr_review(v_r, 'APPROVE', 'Kimlik belgesiyle doğrulandı', 1) = 'COMPLETED', 'onay';
  ASSERT (SELECT display_name = 'Doğru Ad' AND pgp_sym_decrypt(fn_pii(full_name_enc), fn_data_key()) = 'Doğru Ad' FROM crm_account WHERE crm_account_id = v_a), 'ad düzeldi';
  ASSERT (SELECT rectify_value_enc IS NULL AND export_enc IS NULL FROM data_subject_request WHERE data_subject_request_id = v_r), 'talepteki kopya silindi';
  ASSERT EXISTS (SELECT 1 FROM notification WHERE crm_account_id = v_a AND template_code = 'DSR_RECTIFIED'), 'kişiye bildirim';
  v_r := fn_dsr_create(v_a, 'RECTIFICATION', NULL, 'EMAIL', 'Yeni_' || k || '@Ornek.test');
  PERFORM fn_dsr_review(v_r, 'APPROVE', 'Adres doğrulandı', 1);
  ASSERT (SELECT fn_contact_address(contact_point_id) FROM contact_point WHERE crm_account_id = v_a AND channel = 'EMAIL') = 'yeni_' || k || '@ornek.test', 'e-posta düzeldi';
  v_r := fn_dsr_create(v_a, 'RECTIFICATION', NULL, 'TAX_NUMBER', '123 456 789 01');
  PERFORM fn_dsr_review(v_r, 'REJECT', 'Belge sunulmadı', 1);
  ASSERT fn_tax_number(v_a) IS NULL AND (SELECT rectify_value_enc IS NULL FROM data_subject_request WHERE data_subject_request_id = v_r), 'ret değeri işlemez, kopyayı siler';
  RAISE NOTICE 'PASS 540-b onaylanan düzeltme hesaba işlenir ve bildirilir; ret bir şey değiştirmez, istenen değer saklanmaz';

  -- anonimleştirme bekleyen düzeltmeyi kapatır: sonradan onayla kişisel veri geri yazılamaz
  v_r := fn_dsr_create(v_a, 'RECTIFICATION', NULL, 'NAME', 'Geri Yazılan Ad');
  v_e := fn_dsr_create(v_a, 'ERASURE');
  PERFORM fn_dsr_review(v_e, 'APPROVE', 'Silme uygun', 1);
  PERFORM fn_dsr_anonymize(v_e, 1);
  ASSERT (SELECT status = 'REJECTED' AND rectify_value_enc IS NULL FROM data_subject_request WHERE data_subject_request_id = v_r), 'bekleyen düzeltme kapandı';
  BEGIN PERFORM fn_dsr_review(v_r, 'APPROVE', 'geç kalan onay', 1); RAISE EXCEPTION 'anonim hesaba ad yazıldı';
  EXCEPTION WHEN SQLSTATE 'MG044' THEN NULL; END;
  BEGIN PERFORM 1 FROM outbox_payload_key; RAISE EXCEPTION 'uygulama rolü yük anahtarlarını okudu';
  EXCEPTION WHEN insufficient_privilege THEN NULL; END;
  RAISE NOTICE 'PASS 545-a anonimleştirme bekleyen düzeltme talebini kapatır; yük anahtarı tablosu uygulamaya kapalıdır';
END $$;
RESET ROLE;

DO $$ DECLARE v_tr BIGINT; v_ro BIGINT; v_owner BIGINT; v_old BIGINT; v_rich BIGINT; v_young BIGINT; v_w BIGINT; v_q BIGINT; v_case BIGINT; v_n INT; v_log BIGINT;
  v_enc BYTEA; v_at TIMESTAMPTZ := now() - INTERVAL '13 years'; v_idem BIGINT; v_x BIGINT; BEGIN
  SELECT jurisdiction_id INTO v_tr FROM jurisdiction WHERE iso_country_code = 'TR' AND level = 'COUNTRY';
  SELECT jurisdiction_id INTO v_ro FROM jurisdiction WHERE iso_country_code = 'RO' AND level = 'COUNTRY';
  -- (b) S16: Romanyalı sahibe TR tüzel kişiliği öder → RO 5 yıl değil, TR 10 yıl
  INSERT INTO crm_account (role, party_type, b2b_status, country_id, residency_region, display_name)
  VALUES ('COMMUNITY_OWNER', 'INDIVIDUAL', 'B2C', v_ro, 'EU', 'RO Sahip') RETURNING crm_account_id INTO v_owner;
  INSERT INTO financial_transaction (occurred_at, transaction_type, community_owner_id, amount, currency_code)
  VALUES ('2026-12-10 12:00+00', 'PAYOUT', v_owner, 25, 'USD');
  ASSERT fn_account_retention_until(v_owner, 'FINANCIAL') = fn_retention_until(v_ro, 'FINANCIAL', '2026-12-10'), 'tek yargı alanı: RO süresi';
  INSERT INTO financial_transaction (occurred_at, transaction_type, community_owner_id, owner_country_id, payout_entity_id, amount, currency_code)
  VALUES ('2026-12-10 12:00+00', 'PAYOUT', v_owner, v_ro, 1, 25, 'USD');
  ASSERT fn_account_retention_until(v_owner, 'FINANCIAL') = '2037-01-01'
     AND fn_retention_until(v_ro, 'FINANCIAL', '2026-12-10') < '2037-01-01', 'iki yargı alanı: uzun olan (TR 10 yıl)';
  INSERT INTO kyc_document (crm_account_id, doc_type, content_enc, sha256, file_name, mime_type, size_bytes)
  VALUES (v_owner, 'IDENTITY', pgp_sym_encrypt_bytea('\x00', fn_data_key()), repeat('0', 64), 'kimlik.png', 'image/png', 1);
  ASSERT fn_account_retention_until(v_owner, 'KYC') = GREATEST(fn_retention_until(v_ro, 'KYC', current_date), fn_retention_until(v_tr, 'KYC', current_date)),
         'KYC: belgeyi tutan tüzel kişiliğin ülkesi de sayılır';
  RAISE NOTICE 'PASS 545-b birden fazla yargı alanına bağlı kayıtta en uzun süre uygulanır (S16: RO sahibi, TR tüzel kişiliği, 10 yıl)';

  -- (c) süresi dolan hesap: 13 yıl önce açılmış, işlemi, çekimi, belgesi, vakası ve bildirim yükü var
  -- Kuralı olmayan tarih "sonsuz" sayılır; 13 yıl öncesini denemek için kuralların başlangıcı geriye çekilir (geri alınır)
  ASSERT fn_retention_until(v_tr, 'FINANCIAL', v_at::DATE) = 'infinity', 'kuralı olmayan tarihteki kayıt silinmez';
  UPDATE retention_policy SET valid_period = daterange('2000-01-01', upper(valid_period)) WHERE lower(valid_period) = '2025-01-01';
  INSERT INTO crm_account (role, party_type, b2b_status, country_id, residency_region, display_name, created_at)
  VALUES ('COMMUNITY_OWNER', 'INDIVIDUAL', 'B2C', v_tr, 'TR', 'Eski Sahip', v_at) RETURNING crm_account_id INTO v_old;
  INSERT INTO crm_account (role, party_type, b2b_status, country_id, residency_region, display_name, created_at)
  VALUES ('COMMUNITY_OWNER', 'INDIVIDUAL', 'B2C', v_tr, 'TR', 'Paralı Sahip', v_at) RETURNING crm_account_id INTO v_rich;
  INSERT INTO crm_account (role, party_type, b2b_status, country_id, residency_region, display_name, created_at)
  VALUES ('COMMUNITY_OWNER', 'INDIVIDUAL', 'B2C', v_tr, 'TR', 'Genç Sahip', now() - INTERVAL '7 years') RETURNING crm_account_id INTO v_young;
  PERFORM fn_open_wallet(v_rich, 'USD');
  UPDATE wallet SET available_balance = 5 WHERE crm_account_id = v_rich;
  v_w := fn_open_wallet(v_old, 'USD');
  INSERT INTO idempotency_key (source_system, idem_key, status) VALUES ('TEST', 'ret-' || v_old, 'COMPLETED') RETURNING idempotency_key_id INTO v_idem;
  ALTER TABLE withdrawal DISABLE TRIGGER withdrawal_aml_check;
  INSERT INTO withdrawal (wallet_id, amount, currency_code, target_currency, target_amount, bank_account_enc, bank_account_hash, is_new_bank_account, status, idempotency_key_id, created_at)
  VALUES (v_w, 10, 'USD', 'USD', 10, pgp_sym_encrypt('TR330006100519786457841326', fn_data_key()), repeat('b', 64), FALSE, 'COMPLETED', v_idem, v_at) RETURNING withdrawal_id INTO v_x;
  ALTER TABLE withdrawal ENABLE TRIGGER withdrawal_aml_check;
  INSERT INTO kyc_document (crm_account_id, doc_type, content_enc, sha256, file_name, mime_type, size_bytes)
  VALUES (v_old, 'IDENTITY', pgp_sym_encrypt_bytea('\x00', fn_data_key()), repeat('1', 64), 'kimlik.png', 'image/png', 1);
  INSERT INTO external_compliance_queue (target_system, reference_type, reference_id, payload_hash, payload_enc, residency_region, created_at)
  VALUES ('DAC7', 'CRM_ACCOUNT', v_old, repeat('a', 64), pgp_sym_encrypt('{"ad":"Eski Sahip"}', fn_data_key()), 'TR', v_at) RETURNING queue_id, payload_enc INTO v_q, v_enc;
  INSERT INTO dac7_scope (reporting_year, in_scope, note, decided_by) VALUES (2023, TRUE, 'saklama testi', 1);
  INSERT INTO dac7_filing (reporting_year, seller_count, created_by) VALUES (2023, 1, 1);
  INSERT INTO dac7_submission (reporting_year, crm_account_id, queue_id, created_by) VALUES (2023, v_old, v_q, 1);
  ASSERT fn_outbox_payload(v_q) = '{"ad":"Eski Sahip"}', 'yük anahtarıyla okunur';
  BEGIN PERFORM pgp_sym_decrypt(v_enc, fn_data_key()); RAISE EXCEPTION 'yük ortak anahtarla açıldı';
  EXCEPTION WHEN external_routine_invocation_exception THEN NULL; END;
  RAISE NOTICE 'PASS 545-c dış bildirim yükü satırın kendi anahtarıyla şifrelenir, ortak veri anahtarıyla açılmaz';

  SELECT max(audit_log_id) INTO v_log FROM audit_log;
  v_n := fn_retention_expire();
  ASSERT (SELECT anonymized_at IS NOT NULL AND residual_cleared_at IS NOT NULL AND display_name = 'Anonim hesap #' || v_old FROM crm_account WHERE crm_account_id = v_old), 'süresi dolan hesap';
  ASSERT NOT EXISTS (SELECT 1 FROM kyc_document WHERE crm_account_id = v_old), 'KYC belgesi silindi';
  ASSERT (SELECT length(bank_account_enc) = 0 AND bank_account_hash <> repeat('b', 64) AND amount = 10 FROM withdrawal WHERE withdrawal_id = v_x), 'banka hesabı kapandı, tutar aynı';
  ASSERT fn_outbox_payload(v_q) IS NULL AND EXISTS (SELECT 1 FROM external_compliance_queue WHERE queue_id = v_q AND payload_hash = repeat('a', 64)),
         'yükün anahtarı silindi, kuyruk satırı ve özeti kaldı';
  ASSERT fn_seller_iban(v_old) IS NULL, 'kapatılan banka hesabı okumayı durdurmaz';
  ASSERT (SELECT count(*) FROM audit_log WHERE audit_log_id > v_log AND table_name = 'crm_account' AND record_id = v_old::TEXT AND reason LIKE 'FR-46%') = 2, 'denetim izi';
  ASSERT NOT EXISTS (SELECT 1 FROM audit_log WHERE audit_log_id > v_log AND reason LIKE '%Eski Sahip%'), 'denetim izinde ad yok';
  ASSERT (SELECT bool_and(anonymized_at IS NULL) FROM crm_account WHERE crm_account_id IN (v_rich, v_young, v_owner)), 'parası olan ve süresi dolmayan hesaba dokunulmaz';
  ASSERT fn_retention_expire() = 0, 'tekrar çalıştırmak bir şey değiştirmez';
  RAISE NOTICE 'PASS 545-d süresi dolan hesap başvuru beklenmeden anonimleşir: belge, banka hesabı ve yük anahtarı gider, tutar ve denetim izi kalır';

  -- (e) süre dolmadan silinen kayıt yok: anonim hesabın yeni banka hesabı ve incelemesi süren vaka korunur
  UPDATE crm_account SET residual_cleared_at = NULL WHERE crm_account_id = v_old;
  UPDATE withdrawal SET bank_account_enc = pgp_sym_encrypt('X', fn_data_key()) WHERE withdrawal_id = v_x;
  INSERT INTO aml_case (crm_account_id, rule_code, details, client_ip) VALUES (v_old, 'CARD_COUNTRY_MISMATCH', '{"ip":"203.0.113.9"}', '203.0.113.9') RETURNING aml_case_id INTO v_case;
  ASSERT fn_retention_expire() = 0 AND (SELECT client_ip IS NOT NULL FROM aml_case WHERE aml_case_id = v_case)
     AND (SELECT length(bank_account_enc) > 0 FROM withdrawal WHERE withdrawal_id = v_x), 'açık vakanın verisi durur';
  BEGIN DELETE FROM crm_account WHERE crm_account_id = v_old; RAISE EXCEPTION 'açık vakalı hesap silindi';
  EXCEPTION WHEN SQLSTATE 'MG042' THEN NULL; END;
  RAISE NOTICE 'PASS 545-e incelemesi süren vakanın verisi süre sayılmadan korunur';

  -- (f) yalnız eklemeye açık tablolar yine kapalı; tek istisna sabit anonim değer
  INSERT INTO residency_certificate (crm_account_id, country_id, valid_period, received_on, document_ref)
  VALUES (v_owner, v_ro, daterange('2026-01-01', '2027-01-01'), '2026-01-05', 'RO-CERT-1');
  BEGIN UPDATE residency_certificate_history SET document_ref = 'BASKA' WHERE crm_account_id = v_owner; RAISE EXCEPTION 'tarihçe değişti';
  EXCEPTION WHEN SQLSTATE 'MG005' THEN NULL; END;
  BEGIN UPDATE residency_certificate_history SET document_ref = 'ANONIM', received_on = '2020-01-01' WHERE crm_account_id = v_owner; RAISE EXCEPTION 'tarihçenin başka alanı değişti';
  EXCEPTION WHEN SQLSTATE 'MG005' THEN NULL; END;
  BEGIN DELETE FROM residency_certificate_history WHERE crm_account_id = v_owner; RAISE EXCEPTION 'tarihçe silindi';
  EXCEPTION WHEN SQLSTATE 'MG005' THEN NULL; END;
  UPDATE residency_certificate_history SET document_ref = 'ANONIM' WHERE crm_account_id = v_owner;
  RAISE NOTICE 'PASS 545-f belge tarihçesinde yalnız sabit anonim değere geçiş serbest, başka değişiklik ve silme MG005';

  ASSERT fn_mask_sensitive('403 for url https://api.telegram.org/bot123456789:AAHdqTcvCH1vGWJxfSeofSAs0K5PALDsaw_x/sendMessage')
         = '403 for url https://api.telegram.org/bot****:****/sendMessage', fn_mask_sensitive('bot123456789:AAHdqTcvCH1vGWJxfSeofSAs0K5PALDsaw_x');
  RAISE NOTICE 'PASS 550-a bot anahtarı hata günlüğünde maskelenir';
END $$;
ROLLBACK;
