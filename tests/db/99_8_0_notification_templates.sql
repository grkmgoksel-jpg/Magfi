-- FR-64, DR-32: bildirim şablonları tabloda (migration 405; S30'un bildirim altyapısı). 00_fixture.sql sonrası çalışır; her şey geri alınır.
SET search_path = magfi, public;
SET magfi.audit_key = 'dev-only-audit-key';
SET magfi.data_key = 'dev-only-data-key';
\set ON_ERROR_STOP 1

BEGIN;
DO $$ DECLARE v_cp BIGINT; BEGIN
  INSERT INTO contact_point (crm_account_id, channel, address_enc, address_hash)
  VALUES (3, 'EMAIL', pgp_sym_encrypt('sablon@test.local', fn_data_key()), encode(digest('sablon@test.local', 'sha256'), 'hex'))
  RETURNING contact_point_id INTO v_cp;

  -- (a) CHECK listesi kalktı; bilinmeyen kod yabancı anahtarla reddedilir
  ASSERT NOT EXISTS (SELECT 1 FROM pg_constraint WHERE conrelid = 'magfi.notification'::regclass AND contype = 'c'
                        AND pg_get_constraintdef(oid) LIKE '%template_code%'), 'CHECK listesi kaldırıldı';
  BEGIN INSERT INTO notification (crm_account_id, contact_point_id, channel, template_code) VALUES (3, v_cp, 'EMAIL', 'BILINMEYEN_KOD');
        RAISE EXCEPTION 'tanımsız şablon kabul edildi';
  EXCEPTION WHEN foreign_key_violation THEN NULL; END;
  RAISE NOTICE 'PASS 405-a tanımsız şablon kodu yabancı anahtarla reddedilir';

  -- (b) yeni şablon tek satırla eklenir, mevcut kodlar etkilenmez
  INSERT INTO notification_template (template_code, description) VALUES ('TEST_YENI_SABLON', 'test');
  INSERT INTO notification (crm_account_id, contact_point_id, channel, template_code)
  VALUES (3, v_cp, 'EMAIL', 'TEST_YENI_SABLON'), (3, v_cp, 'EMAIL', 'OTP_WITHDRAWAL'), (3, v_cp, 'EMAIL', 'WITHDRAWAL_RELEASED');
  RAISE NOTICE 'PASS 405-b yeni şablon tek INSERT ile eklenir, eski kodlar çalışmaya devam eder';

  -- (c) uygulama rolü listeyi okur ama değiştiremez
  ASSERT has_table_privilege('magfi_app', 'magfi.notification_template', 'SELECT')
     AND NOT has_table_privilege('magfi_app', 'magfi.notification_template', 'INSERT')
     AND NOT has_table_privilege('magfi_app', 'magfi.notification_template', 'UPDATE')
     AND NOT has_table_privilege('magfi_app', 'magfi.notification_template', 'DELETE'), 'şablon listesi uygulamaya salt okunur';
  RAISE NOTICE 'PASS 405-c uygulama rolü şablon listesini okur, değiştiremez';
END $$;
ROLLBACK;
