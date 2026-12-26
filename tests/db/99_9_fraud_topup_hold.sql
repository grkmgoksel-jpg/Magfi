-- FR-38 sahtekârlık kuralı tetiklenince yüklemenin Beklemede tutulması (migration 480). 00_fixture.sql sonrası; geri alınır.
-- Elle hesap: aynı IP'den TR (40 EUR) ve US (60 EUR) kartı → vaka; iki yükleme Beklemede, PSP onayı gelse de cüzdan 0.
-- Vaka gerekçeyle kapatılınca onayı gelmiş 60 EUR yüklenir (cüzdan 60), onayı gelmemiş 40 EUR reddedilir.
-- İkinci IP'de DE (25) ve GB (35) → vaka STR'ye bildirilince ikisi de reddedilir; cüzdan 60 kalır.
SET search_path = magfi, public;
SET magfi.audit_key = 'dev-only-audit-key';
SET magfi.data_key = 'dev-only-data-key';
\set ON_ERROR_STOP 1

BEGIN;
DO $$ DECLARE k TEXT := encode(gen_random_bytes(5), 'hex'); v_adv BIGINT; v_w BIGINT; a BIGINT; b BIGINT; c BIGINT; d BIGINT;
              v_case BIGINT; v_case2 BIGINT; v_r BIGINT; BEGIN
  v_adv := fn_register_user('ADVERTISER', 'fh_' || k, 'demo1234', 'FR-38 reklamveren', 'TR', 'B2B', NULL);
  INSERT INTO contact_point (crm_account_id, channel, address_enc, address_hash, is_verified, verified_at)
  VALUES (v_adv, 'EMAIL', pgp_sym_encrypt('fh@' || k, fn_data_key()), encode(digest('fh@' || k, 'sha256'), 'hex'), TRUE, now());
  v_w := fn_open_wallet(v_adv, 'EUR');
  a := fn_topup_create('T', 'a' || k, v_w, 40, 'CARD', v_adv);
  b := fn_topup_create('T', 'b' || k, v_w, 60, 'CARD', v_adv);

  UPDATE fraud_rule SET window_minutes = 60, min_countries = 2 WHERE rule_code = 'IP_MULTI_COUNTRY_CARD';   -- eşik parametredir; varsayılan (S17) test_fr_38'de
  -- (a) tek ülke kartı bekletmez; ikinci ülke kartı vaka açar ve sonuçlanmamış yüklemeleri Beklemede'ye alır
  PERFORM fn_card_attempt(a, 'TR', '192.0.2.44', v_adv);
  ASSERT (SELECT status FROM topup WHERE topup_id = a) = 'PENDING', 'tek ülke: bekletme yok';
  PERFORM fn_card_attempt(b, 'US', '192.0.2.44', v_adv);
  SELECT aml_case_id INTO v_case FROM aml_case WHERE crm_account_id = v_adv AND status = 'OPEN';
  ASSERT v_case IS NOT NULL, 'vaka açıldı';
  ASSERT (SELECT array_agg(status ORDER BY topup_id) FROM topup WHERE topup_id IN (a, b)) = ARRAY['ON_HOLD','ON_HOLD'],
         'iki yükleme Beklemede';
  ASSERT (SELECT count(*) FROM topup WHERE hold_case_id = v_case) = 2, 'vakaya bağlı';
  ASSERT (SELECT count(*) FROM notification WHERE crm_account_id = v_adv AND template_code = 'TOPUP_HELD') = 2, 'reklamverene bildirim';
  RAISE NOTICE 'PASS 480-a TR + US kartı aynı IP''den: vaka açılır, 40 ve 60 EUR yükleme Beklemede, reklamverene bildirim';

  -- (b) beklemedeki ödemenin PSP onayı bakiye yüklemez
  v_r := fn_topup_confirm(b, 'PSP-B' || k, v_adv);
  ASSERT v_r IS NULL AND (SELECT status = 'ON_HOLD' AND psp_reference = 'PSP-B' || k FROM topup WHERE topup_id = b), 'onay yalnız kaydedildi';
  ASSERT (SELECT available_balance FROM wallet WHERE wallet_id = v_w) = 0, 'cüzdan 0';
  ASSERT NOT EXISTS (SELECT 1 FROM financial_transaction WHERE topup_id = b), 'defter kaydı yok';
  RAISE NOTICE 'PASS 480-b beklemedeki 60 EUR için PSP onayı gelir: referans kaydedilir, cüzdan 0, defter kaydı yok';

  -- (c) gerekçeyle kapatılan vaka: onayı gelmiş yükleme bakiyeye geçer, gelmemiş reddedilir
  PERFORM fn_aml_case_review(v_case, 'CLOSE', 'Müşteri yurt dışı kartını doğruladı', 1);
  ASSERT (SELECT status FROM topup WHERE topup_id = b) = 'CONFIRMED' AND (SELECT status FROM topup WHERE topup_id = a) = 'FAILED',
         'onaylı serbest, onaysız reddedildi';
  ASSERT (SELECT available_balance FROM wallet WHERE wallet_id = v_w) = 60, 'cüzdan 60';
  ASSERT (SELECT count(*) FROM v_recon_wallet_ledger) = 0, 'cüzdan = defter';
  RAISE NOTICE 'PASS 480-c vaka kapanınca onaylı 60 EUR cüzdana geçer (cüzdan = defter), onayı gelmemiş 40 EUR reddedilir';

  -- (d) STR'ye bildirilen vaka: beklemedeki yüklemeler reddedilir
  c := fn_topup_create('T', 'c' || k, v_w, 25, 'CARD', v_adv);
  d := fn_topup_create('T', 'd' || k, v_w, 35, 'CARD', v_adv);
  PERFORM fn_card_attempt(c, 'DE', '192.0.2.99', v_adv);
  PERFORM fn_card_attempt(d, 'GB', '192.0.2.99', v_adv);
  PERFORM fn_topup_confirm(c, 'PSP-C' || k, v_adv);
  SELECT aml_case_id INTO v_case2 FROM aml_case WHERE crm_account_id = v_adv AND status = 'OPEN';
  PERFORM fn_aml_case_review(v_case2, 'REPORT', 'İki ülke kartı aynı dakikada', 1);
  ASSERT (SELECT array_agg(status ORDER BY topup_id) FROM topup WHERE topup_id IN (c, d)) = ARRAY['FAILED','FAILED'], 'ikisi reddedildi';
  ASSERT (SELECT available_balance FROM wallet WHERE wallet_id = v_w) = 60, 'cüzdan 60 kalır';
  BEGIN PERFORM fn_topup_confirm(c, 'PSP-X', v_adv); RAISE EXCEPTION 'reddedilen onaylandı';
  EXCEPTION WHEN SQLSTATE 'MG003' THEN NULL; END;
  RAISE NOTICE 'PASS 480-d STR''ye bildirilen vakada 25 ve 35 EUR reddedilir, cüzdan 60 kalır; reddedilen sonradan onaylanamaz (MG003)';
END $$;
ROLLBACK;
