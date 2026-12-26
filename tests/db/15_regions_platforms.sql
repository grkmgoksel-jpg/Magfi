-- 160–180: yeni ülke ve platform yalnız veriyle (S8), alt yargı alanı ve hizmetin yeri (S27), CLABE denetimi
-- (10_tests.sql'den sonra çalışır; aynı fikstürü kullanır)
SET search_path = magfi, public;
SET magfi.audit_key = 'dev-only-audit-key';
SET magfi.data_key = 'dev';
\set ON_ERROR_STOP 1

-- S8(a): Meksikalı kullanıcı kaydolur; cüzdanı MXN, veri bölgesi MX olur
DO $$ DECLARE u BIGINT; c BIGINT; BEGIN
  u := fn_register_user('COMMUNITY_OWNER', 'mx_test', 'demo1234', 'MX Test', 'MX', 'B2C', 'mx@magfi.local');
  ASSERT (SELECT residency_region FROM crm_account WHERE crm_account_id = u) = 'MX';
  ASSERT (SELECT array_agg(currency_code::text) FROM wallet WHERE crm_account_id = u) = ARRAY['MXN'];
  SELECT country_id INTO c FROM crm_account WHERE crm_account_id = u;
  ASSERT fn_bank_account_ok(c, '032180000118359719'), 'geçerli CLABE';
  ASSERT NOT fn_bank_account_ok(c, '032180000118359718'), 'denetim hanesi yanlış';
  ASSERT NOT fn_bank_account_ok(c, '03218000011835971'), '17 hane';
  ASSERT NOT fn_bank_account_ok(c, 'TR330006100519786457841326'), 'Meksika için IBAN kabul edilmez';
  ASSERT NOT fn_bank_account_ok(c, NULL);
  SELECT jurisdiction_id INTO c FROM jurisdiction WHERE iso_country_code = 'TR';
  ASSERT fn_bank_account_ok(c, 'TR330006100519786457841326') AND NOT fn_bank_account_ok(c, '032180000118359719');
  RAISE NOTICE 'PASS S8(a) Meksika kaydı, MXN cüzdanı ve CLABE denetimi';
END $$;

-- S8(b): hiç bilinmeyen bir ülke (Kolombiya) yalnız INSERT ile açılır
DO $$ DECLARE u BIGINT; BEGIN
  INSERT INTO currency (currency_code, numeric_code, name, minor_unit) VALUES ('COP','170','Colombian Peso',2);
  INSERT INTO data_region VALUES ('CO','Kolombiya');
  INSERT INTO jurisdiction (level, iso_country_code, name, reporting_currency, time_zone, residency_region)
  VALUES ('COUNTRY','CO','Kolombiya','COP','America/Bogota','CO');
  u := fn_register_user('ADVERTISER', 'co_test', 'demo1234', 'CO Test', 'CO', 'B2B', NULL);
  ASSERT (SELECT count(*) FROM wallet WHERE crm_account_id = u AND residency_region = 'CO') = 2, 'COP ve USD cüzdanı';
  ASSERT (SELECT default_language FROM jurisdiction WHERE iso_country_code = 'CO') = 'en', 'dili belirtilmeyen ülke İngilizce';
  RAISE NOTICE 'PASS S8(b) yeni ülke kod değişmeden, yalnız veriyle eklendi';
END $$;

-- S8(c): bölgesi olmayan ülke ve tanımsız bölge reddedilir
DO $$ BEGIN
  BEGIN
    INSERT INTO jurisdiction (level, iso_country_code, name, reporting_currency, time_zone) VALUES ('COUNTRY','PE','Peru','USD','America/Lima');
    RAISE EXCEPTION 'beklenen 23514 gelmedi';
  EXCEPTION WHEN check_violation THEN NULL; END;
  BEGIN
    UPDATE crm_account SET residency_region = 'XX' WHERE crm_account_id = 3;
    RAISE EXCEPTION 'beklenen 23503 gelmedi';
  EXCEPTION WHEN foreign_key_violation THEN NULL; END;
  RAISE NOTICE 'PASS S8(c) bölgesi tanımsız ülke/hesap reddedilir';
END $$;

-- S1: her harcama kendi tarihindeki DHV oranına bağlanır (%7,5 → %5 → %2,5); eski sürüm yerinde kalır
DO $$ BEGIN
  INSERT INTO tax_rule (rule_code, version, jurisdiction_id, tax_type, tax_class, rate, base_method, liable_party, valid_period)
  SELECT 'TR-DST', 3, jurisdiction_id, 'DST', 'PERIODIC', 0.025, 'PERIOD_REVENUE', 'MAGFI', daterange('2027-01-01', NULL)
    FROM jurisdiction WHERE iso_country_code = 'TR';
  ASSERT (SELECT array_agg((SELECT t.rate FROM tax_rule t WHERE t.rule_code = 'TR-DST' AND t.valid_period @> d) ORDER BY d)
            FROM unnest(ARRAY['2025-12-31','2026-01-01','2026-12-31','2027-01-01']::date[]) d) = ARRAY[0.075, 0.05, 0.05, 0.025];
  RAISE NOTICE 'PASS S1 DHV oranı işlem tarihine göre seçilir';
END $$;

-- 180: WhatsApp kanalı kodla doğrulanır; onaylanana kadar pasiftir (uygulama rolüyle)
SET ROLE magfi_app;
SET search_path = magfi, public;
DO $$ DECLARE u BIGINT; o2 BIGINT; a BIGINT; b BIGINT; url TEXT := 'https://whatsapp.com/channel/0029VaTEST12345'; BEGIN
  SELECT crm_account_id INTO u FROM auth_identity WHERE provider_user_id = 'mx_test';
  o2 := fn_register_user('COMMUNITY_OWNER', 'mx_test2', 'demo1234', 'MX Test 2', 'MX', 'B2C', NULL);
  BEGIN PERFORM fn_community_add('WHATSAPP', 'https://chat.whatsapp.com/AbCdEf123456', 'Grup', u); RAISE EXCEPTION 'beklenen MG032 gelmedi';
  EXCEPTION WHEN SQLSTATE 'MG032' THEN NULL; END;
  a := fn_community_add('WHATSAPP', url || '?utm=x', 'Kanal', u);
  ASSERT (SELECT NOT is_active AND verification_status = 'PENDING' AND external_id = '0029VaTEST12345' AND verification_code ~ '^MAGFI-[0-9A-F]{8}$'
            FROM community WHERE community_id = a);
  BEGIN PERFORM fn_community_add('WHATSAPP', url, 'Kanal', u); RAISE EXCEPTION 'beklenen MG030 gelmedi';
  EXCEPTION WHEN SQLSTATE 'MG030' THEN NULL; END;
  -- kısıt yönetici rolünde denenir; hata rolü de geri alır, devamı yine magfi_app'tir (720)
  BEGIN RESET ROLE; UPDATE community SET is_active = TRUE WHERE community_id = a; RAISE EXCEPTION 'beklenen 23514 gelmedi';
  EXCEPTION WHEN check_violation THEN NULL; END;
  b := fn_community_add('WHATSAPP', url, 'Kanalın asıl sahibi', o2);   -- başkasının bekleyen başvurusu engel olmaz
  BEGIN PERFORM fn_community_review(b, TRUE, NULL, o2); RAISE EXCEPTION 'beklenen 42501 gelmedi';
  EXCEPTION WHEN insufficient_privilege THEN NULL; END;
  BEGIN PERFORM fn_community_review(a, FALSE, ' ', 2); RAISE EXCEPTION 'beklenen 22023 gelmedi';
  EXCEPTION WHEN SQLSTATE '22023' THEN NULL; END;
  PERFORM fn_community_review(b, TRUE, NULL, 2);
  BEGIN PERFORM fn_community_review(a, TRUE, NULL, 2); RAISE EXCEPTION 'beklenen MG030 gelmedi';
  EXCEPTION WHEN SQLSTATE 'MG030' THEN NULL; END;
  PERFORM fn_community_review(a, FALSE, 'Kod yok', 2);
  BEGIN PERFORM fn_community_review(a, TRUE, NULL, 2); RAISE EXCEPTION 'beklenen MG031 gelmedi';
  EXCEPTION WHEN SQLSTATE 'MG031' THEN NULL; END;
  ASSERT (SELECT is_active FROM community WHERE community_id = b) AND NOT (SELECT is_active FROM community WHERE community_id = a);
  ASSERT fn_post_url_ok(b, url || '/42') AND NOT fn_post_url_ok(b, 'https://whatsapp.com/channel/BASKAKANAL1/42')
     AND NOT fn_post_url_ok(b, 'https://t.me/x/1'), 'gönderi bağlantısı kanalın kendisine ait olmalı';
  RAISE NOTICE 'PASS 180 WhatsApp: kod, yetki, gerekçe, sahiplik çakışması, gönderi bağlantısı';
END $$;
RESET ROLE;
