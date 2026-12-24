-- S16 (Saklama, Silme Talebi ve Anonimleştirme).
-- FR-61 veri sahibi başvurusu ve ihlal kaydı, FR-46 anonimleştirme, FR-45 / DR-19 saklama süresi koruması,
-- FR-34 / DR-14 segment tarihçesi (migration 390).
-- 00_fixture.sql sonrası çalışır; testin açtığı hesaplar dahil her şey geri alınır.
SET search_path = magfi, public;
SET magfi.audit_key = 'dev-only-audit-key';
SET magfi.data_key = 'dev-only-data-key';
\set ON_ERROR_STOP 1

BEGIN;
DO $$ DECLARE v_acc BIGINT; v_r BIGINT; v_e BIGINT; v_out TEXT; v_json JSONB; v_w BIGINT; v_pw TEXT := 'Gizli-Sifre-123'; BEGIN
  -- Türkiye'de bir topluluk sahibi: adı, vergi numarası, e-postası, şifreli girişi, onayı ve bir ödemesi var
  INSERT INTO crm_account (role, party_type, b2b_status, country_id, residency_region, display_name, full_name_enc, tax_number_enc, created_at)
  VALUES ('COMMUNITY_OWNER', 'INDIVIDUAL', 'B2C', 1, 'TR', 'Ayşe Örnek', pgp_sym_encrypt('Ayşe Örnek', fn_data_key()),
          pgp_sym_encrypt('12345678901', fn_data_key()), now() - interval '400 days')
  RETURNING crm_account_id INTO v_acc;
  INSERT INTO contact_point (crm_account_id, channel, address_enc, address_hash, is_verified, verified_at, is_primary)
  VALUES (v_acc, 'EMAIL', pgp_sym_encrypt('ayse@ornek.test', fn_data_key()), encode(digest('ayse@ornek.test', 'sha256'), 'hex'), TRUE, now(), TRUE);
  INSERT INTO auth_identity (crm_account_id, provider, provider_user_id, provider_username, secret_hash)
  VALUES (v_acc, 'PASSWORD', 'ayse_dsr', 'ayse_dsr', crypt(v_pw, gen_salt('bf', 4)));
  INSERT INTO consent_record (crm_account_id, consent_type, text_version) VALUES (v_acc, 'PRIVACY_NOTICE', 'v1');
  INSERT INTO financial_transaction (occurred_at, transaction_type, community_owner_id, amount, currency_code)
  VALUES (now() - interval '10 days', 'PAYOUT', v_acc, 25, 'USD');
  ASSERT (SELECT count(*) FROM segment_history WHERE crm_account_id = v_acc AND lower(valid_period) = (now() - interval '400 days')::DATE) = 1,
         'yeni hesabın segment tarihçesi açıldığı günden başlar';

  -- (a) başvuru: yasal dayanak ve süre ülkeden gelir; aynı türde ikinci açık başvuru olmaz
  v_r := fn_dsr_create(v_acc, 'ACCESS', 'Hakkımdaki verileri görmek istiyorum');
  ASSERT (SELECT legal_basis = 'KVKK' AND due_at::DATE = (received_at + interval '30 days')::DATE AND status = 'RECEIVED'
            FROM data_subject_request WHERE data_subject_request_id = v_r), 'Türkiye: KVKK, 30 gün';
  BEGIN PERFORM fn_dsr_create(v_acc, 'ACCESS'); RAISE EXCEPTION 'ikinci açık başvuru kabul edildi';
  EXCEPTION WHEN unique_violation THEN NULL; END;
  BEGIN PERFORM fn_dsr_create(v_acc, 'OBJECTION'); RAISE EXCEPTION 'tanımsız tür kabul edildi';
  EXCEPTION WHEN SQLSTATE '22023' THEN NULL; END;
  RAISE NOTICE 'PASS 390-a başvuru ülkenin yasal dayanağı ve süresiyle açılır; aynı türde ikinci açık başvuru reddedilir';

  -- (b) karar: yalnız yönetici/uyum, gerekçe zorunlu; erişim onayında kişinin verisi JSON olarak üretilir
  BEGIN PERFORM fn_dsr_review(v_r, 'APPROVE', 'uygun görüldü', 4); RAISE EXCEPTION 'topluluk sahibi karar verdi';
  EXCEPTION WHEN insufficient_privilege THEN NULL; END;
  BEGIN PERFORM fn_dsr_review(v_r, 'APPROVE', '  ', 1); RAISE EXCEPTION 'gerekçesiz karar kabul edildi';
  EXCEPTION WHEN check_violation THEN NULL; END;
  ASSERT fn_dsr_review(v_r, 'APPROVE', 'Kimlik doğrulandı, veri dökümü hazırlandı', 1) = 'COMPLETED', 'erişim onayı tamamlar';
  SELECT pgp_sym_decrypt(export_enc, fn_data_key())::JSONB INTO v_json FROM data_subject_request WHERE data_subject_request_id = v_r;
  ASSERT v_json -> 'account' ->> 'full_name' = 'Ayşe Örnek' AND v_json -> 'contacts' -> 0 ->> 'address' = 'ayse@ornek.test'
         AND jsonb_array_length(v_json -> 'transactions') = 1 AND NOT (v_json::TEXT LIKE '%' || 'secret' || '%'),
         'döküm kişinin verisini içerir, şifre özeti içermez';
  ASSERT EXISTS (SELECT 1 FROM notification WHERE crm_account_id = v_acc AND template_code = 'DSR_COMPLETED' AND related_id = v_r),
         'kişiye bildirim gider';
  BEGIN PERFORM fn_dsr_review(v_r, 'REJECT', 'ikinci karar denemesi', 1); RAISE EXCEPTION 'karara bağlı başvuru değişti';
  EXCEPTION WHEN SQLSTATE 'MG044' THEN NULL; END;
  ASSERT fn_dsr_export_get(v_r, v_acc) -> 'account' ->> 'full_name' = 'Ayşe Örnek', 'kişi kendi dökümünü indirir';
  BEGIN PERFORM fn_dsr_export_get(v_r, 4); RAISE EXCEPTION 'başkasının dökümü indirildi';
  EXCEPTION WHEN SQLSTATE 'MG018' THEN NULL; END;
  RAISE NOTICE 'PASS 390-b karar yalnız yönetici/uyumdan ve gerekçeyle; erişim onayı veriyi şifreli JSON döküm olarak üretir';

  -- (c) silme: onaysız anonimleştirme yok; bakiye varken engellenir (MG043)
  v_e := fn_dsr_create(v_acc, 'ERASURE');
  BEGIN PERFORM fn_dsr_anonymize(v_e, 1); RAISE EXCEPTION 'onaysız anonimleştirme yapıldı';
  EXCEPTION WHEN SQLSTATE 'MG044' THEN NULL; END;
  ASSERT fn_dsr_review(v_e, 'APPROVE', 'Silme talebi uygun, saklama yükümlülüğü kontrol edilecek', 1) = 'IN_PROGRESS', 'silme onayı';
  IF fn_default_entity() IS NULL THEN   -- fikstürde tüzel kişilik yok; cüzdan hesabı için geçici olarak eklenir
    INSERT INTO legal_entity (legal_name, tax_number, registration_country_id, functional_currency) VALUES ('Test A.Ş.', '1', 1, 'TRY');
  END IF;
  v_w := fn_open_wallet(v_acc, 'USD');
  UPDATE wallet SET available_balance = 5 WHERE wallet_id = v_w;
  BEGIN PERFORM fn_dsr_anonymize(v_e, 1); RAISE EXCEPTION 'bakiyeli hesap anonimleştirildi';
  EXCEPTION WHEN SQLSTATE 'MG043' THEN NULL; END;
  UPDATE wallet SET available_balance = 0 WHERE wallet_id = v_w;
  RAISE NOTICE 'PASS 390-c silme başvurusu onaysız uygulanamaz; bakiyesi olan hesap anonimleştirilemez (MG043)';

  -- (d) anonimleştirme: kişisel alanlar geri dönmez biçimde kapanır, finansal kayıt aynen kalır
  v_out := fn_dsr_anonymize(v_e, 1);
  ASSERT v_out = 'PARTIALLY_COMPLETED', 'saklanan finansal kayıt var: kısmen tamamlandı';
  ASSERT (SELECT display_name = 'Anonim hesap #' || v_acc AND full_name_enc IS NULL AND tax_number_enc IS NULL
                 AND anonymized_at IS NOT NULL AND data_key_ref LIKE 'SHREDDED:%' FROM crm_account WHERE crm_account_id = v_acc),
         'hesabın kişisel alanları kapanmalı';
  ASSERT NOT EXISTS (SELECT 1 FROM contact_point WHERE crm_account_id = v_acc
                      AND (length(address_enc) > 0 OR address_hash = encode(digest('ayse@ornek.test', 'sha256'), 'hex') OR is_verified)),
         'e-posta adresi ve eşleştirme özeti kalmamalı';
  BEGIN PERFORM fn_login('ayse_dsr', v_pw); RAISE EXCEPTION 'eski kullanıcı adı ve şifreyle giriş yapıldı';
  EXCEPTION WHEN SQLSTATE 'MG013' THEN NULL; END;
  ASSERT NOT EXISTS (SELECT 1 FROM auth_identity WHERE crm_account_id = v_acc AND (is_active OR provider_username IS NOT NULL)),
         'giriş kimliği kapanmalı';
  ASSERT (SELECT withdrawn_at IS NOT NULL FROM consent_record WHERE crm_account_id = v_acc), 'onaylar geri çekilir';
  ASSERT (SELECT count(*) FROM financial_transaction WHERE community_owner_id = v_acc AND amount = 25) = 1, 'finansal kayıt aynen kalır';
  ASSERT (SELECT retention_reason LIKE '%finansal işlemler 20%' AND completed_at IS NOT NULL
            FROM data_subject_request WHERE data_subject_request_id = v_e), 'neyin neden saklandığı yazılır';
  BEGIN PERFORM fn_dsr_create(v_acc, 'ACCESS'); RAISE EXCEPTION 'anonim hesaba başvuru açıldı';
  EXCEPTION WHEN SQLSTATE 'MG044' THEN NULL; END;
  RAISE NOTICE 'PASS 390-d anonimleştirme ad, vergi no, iletişim ve girişi geri dönmez biçimde kapatır; finansal kayıt ve bağı kalır';

  -- (e) saklama süresi: başlangıç kuralına göre hesaplanır; süresi dolmamış kaydı olan hesap silinemez (MG042)
  ASSERT fn_retention_until(1, 'FINANCIAL', '2026-06-15') = '2037-01-01', 'TR: izleyen yılın başından 10 yıl (TTK m. 82)';
  ASSERT fn_retention_until(1, 'INVOICE', '2026-06-15') = '2037-01-01', 'TR fatura: 10 yıl (525)';
  ASSERT fn_retention_until(3, 'FINANCIAL', '2026-08-01') = '2032-07-01', 'RO: izleyen 1 Temmuz''dan 5 yıl';
  ASSERT fn_retention_until(5, 'FINANCIAL', '2026-08-10') = '2036-09-01', 'SA: dönem sonundan 10 yıl';
  BEGIN DELETE FROM crm_account WHERE crm_account_id = v_acc; RAISE EXCEPTION 'saklama süresindeki hesap silindi';
  EXCEPTION WHEN SQLSTATE 'MG042' THEN NULL; END;
  RAISE NOTICE 'PASS 390-e saklama süresi ülke kuralıyla hesaplanır; süresi dolmamış finansal kaydı olan hesap silinemez (MG042)';

  -- (f) segment değişikliği tarihçeye yazılır; yalnız yönetici/finans değiştirir
  INSERT INTO commission_rule (segment, applies_to, rate, valid_period) VALUES ('PREMIUM', 'COMMUNITY_OWNER', 0.10, daterange(current_date - 1, NULL));
  BEGIN PERFORM fn_account_set_segment(4, 'PREMIUM', 4); RAISE EXCEPTION 'topluluk sahibi segment değiştirdi';
  EXCEPTION WHEN insufficient_privilege THEN NULL; END;
  BEGIN PERFORM fn_account_set_segment(4, 'GOLD', 1); RAISE EXCEPTION 'kuralı olmayan segment kabul edildi';
  EXCEPTION WHEN SQLSTATE '22023' THEN NULL; END;
  PERFORM fn_account_set_segment(v_acc, 'PREMIUM', 2);
  ASSERT (SELECT segment FROM crm_account WHERE crm_account_id = v_acc) = 'PREMIUM', 'segment değişti';
  ASSERT (SELECT array_agg(segment || ':' || upper_inf(valid_period) ORDER BY lower(valid_period)) FROM segment_history
           WHERE crm_account_id = v_acc) = ARRAY['STANDARD:false', 'PREMIUM:true'], 'eski segment kapanır, yenisi açılır';
  ASSERT (SELECT changed_by FROM segment_history WHERE crm_account_id = v_acc AND upper_inf(valid_period)) = 2, 'değiştiren kaydedilir';
  RAISE NOTICE 'PASS 390-f segment değişikliği tek fonksiyondan yapılır ve tarihçeye (değiştirenle) yazılır';

  -- (g) ihlal kaydı: bildirim süresi ülkeden; süresinde bildirim izlenir, kapanış gerekçeli
  BEGIN PERFORM fn_breach_open(1, now() - interval '1 hour', 'Yetkisiz erişim denemesi', 3, 4); RAISE EXCEPTION 'sahip ihlal açtı';
  EXCEPTION WHEN insufficient_privilege THEN NULL; END;
  BEGIN PERFORM fn_breach_open(1, now(), 'kısa', 3, 1); RAISE EXCEPTION 'açıklamasız ihlal açıldı';
  EXCEPTION WHEN check_violation THEN NULL; END;
  INSERT INTO contact_point (crm_account_id, channel, address_enc, address_hash, is_verified, verified_at, is_primary)
  VALUES (1, 'EMAIL', pgp_sym_encrypt('uyum@ornek.test', fn_data_key()), encode(digest('uyum@ornek.test', 'sha256'), 'hex'), TRUE, now(), TRUE)
  ON CONFLICT DO NOTHING;   -- bildirim doğrulanmış adrese gider
  v_e := fn_breach_open(4, now() - interval '30 hours', 'Kazakistan bölgesindeki yedekten veri sızıntısı', 12, 1);
  ASSERT (SELECT notification_deadline = detected_at + interval '24 hours' AND is_overdue AND status = 'OPEN'
            FROM v_breach_status WHERE data_breach_incident_id = v_e), 'KZ: 24 saat; 30 saat geçti, süresi aşıldı';
  ASSERT EXISTS (SELECT 1 FROM notification WHERE template_code = 'BREACH_OPENED' AND related_id = v_e AND crm_account_id = 1),
         'yöneticiye bildirim';
  ASSERT fn_breach_notified(v_e, 'KZ-ADP-2026-77', 1) = FALSE, 'süresi geçtikten sonra bildirildi';
  BEGIN PERFORM fn_breach_notified(v_e, 'tekrar', 1); RAISE EXCEPTION 'ikinci bildirim';
  EXCEPTION WHEN SQLSTATE 'MG045' THEN NULL; END;
  v_r := fn_breach_open(1, now() - interval '2 hours', 'Türkiye: yanlış alıcıya giden e-posta', 1, 1);
  ASSERT (SELECT notification_deadline = detected_at + interval '72 hours' AND NOT is_overdue FROM v_breach_status
           WHERE data_breach_incident_id = v_r), 'TR: KVKK 72 saat';
  ASSERT fn_breach_notified(v_r, 'KVKK-2026-001', 1), 'süresinde bildirildi';
  BEGIN PERFORM fn_breach_close(v_r, '', 1); RAISE EXCEPTION 'gerekçesiz kapanış';
  EXCEPTION WHEN check_violation THEN NULL; END;
  PERFORM fn_breach_close(v_r, 'Alıcı e-postayı sildi, teyit alındı', 1);
  ASSERT (SELECT status = 'CLOSED' AND notified_in_time FROM v_breach_status WHERE data_breach_incident_id = v_r), 'kapandı';
  RAISE NOTICE 'PASS 390-g ihlal kaydı ülkenin bildirim süresiyle açılır (KZ 24 s, TR 72 s), gecikme ve süresinde bildirim izlenir, kapanış gerekçeli';
END $$;
ROLLBACK;
