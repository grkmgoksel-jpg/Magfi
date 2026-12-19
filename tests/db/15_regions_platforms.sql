-- 160–180: yeni ülke ve platform yalnız veriyle (S8), CLABE denetimi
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
