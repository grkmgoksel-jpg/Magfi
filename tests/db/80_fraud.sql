-- FR-38 aynı IP'den farklı ülke kartları → fraud vakası (migration 290). 00_fixture.sql sonrası; her şey geri alınır.
-- Reklamveren 3'ün iki kart ödemesi (1 onaylı, 2 reddedilmiş) aynı IP'den farklı ülke kartlarıyla denenir.
SET search_path = magfi, public;
SET magfi.audit_key = 'dev-only-audit-key';
SET magfi.data_key = 'dev-only-data-key';
\set ON_ERROR_STOP 1

BEGIN;
DO $$ DECLARE v_case BIGINT; v_n INT; BEGIN
  -- Yöneticiye bildirim gidebilsin diye doğrulanmış iletişim adresi
  INSERT INTO contact_point (crm_account_id, channel, address_enc, address_hash, is_verified, verified_at)
  VALUES (1, 'EMAIL', pgp_sym_encrypt('admin@test', fn_data_key()), repeat('c', 64), TRUE, now());

  UPDATE fraud_rule SET window_minutes = 60, min_countries = 2 WHERE rule_code = 'IP_MULTI_COUNTRY_CARD';   -- eşik parametredir; varsayılan (S17) test_fr_38'de
  BEGIN
    PERFORM fn_card_attempt(1, 'TR', '203.0.113.7', 4);
    RAISE EXCEPTION 'beklenen MG018 gelmedi';
  EXCEPTION WHEN SQLSTATE 'MG018' THEN NULL;
  END;
  v_n := fn_card_attempt(1, 'TR', '203.0.113.7', 3);
  ASSERT v_n = 0 AND NOT EXISTS (SELECT 1 FROM aml_case), 'tek ülke kartı vaka açmamalı';
  ASSERT (SELECT card_country = 'TR' AND client_ip = '203.0.113.7' FROM topup WHERE topup_id = 1), 'deneme kaydedilmeli';
  RAISE NOTICE 'PASS 290-a deneme ülke ve IP ile kaydedilir; tek ülke vaka açmaz; başkasının ödemesi → MG018';

  v_n := fn_card_attempt(2, 'US', '203.0.113.7', 3);   -- reddedilen ödeme de deneme sayılır
  SELECT aml_case_id INTO v_case FROM aml_case WHERE crm_account_id = 3 AND rule_code = 'IP_MULTI_COUNTRY_CARD';
  ASSERT v_n = 1 AND v_case IS NOT NULL, 'ikinci ülke kartı vaka açmalı';
  ASSERT (SELECT details -> 'countries' = '["TR", "US"]'::jsonb AND status = 'OPEN' FROM aml_case WHERE aml_case_id = v_case), 'ülkeler TR, US';
  ASSERT EXISTS (SELECT 1 FROM notification WHERE crm_account_id = 1 AND template_code = 'FRAUD_ALERT' AND related_id = v_case),
         'yöneticiye FRAUD_ALERT gitmeli';
  v_n := fn_card_attempt(1, 'DE', '203.0.113.7', 3);
  ASSERT v_n = 0 AND (SELECT count(*) FROM aml_case) = 1, 'açık vaka varken yenisi açılmamalı';
  ASSERT (SELECT details -> 'countries' FROM aml_case WHERE aml_case_id = v_case) = '["DE", "US"]'::jsonb,
         'açık vaka güncel ülkelerle güncellenmeli';
  RAISE NOTICE 'PASS 290-b aynı IP''den ikinci ülke kartı → vaka + yönetici bildirimi; açık vaka tekrarlanmaz, güncellenir';

  UPDATE topup SET card_attempt_at = now() - interval '2 hours' WHERE topup_id IN (1, 2);
  v_n := fn_card_attempt(2, 'GB', '198.51.100.9', 3);
  ASSERT v_n = 0, 'başka IP tek ülkeyle vaka açmamalı';
  RAISE NOTICE 'PASS 290-c pencere dışı denemeler ve başka IP sayılmaz';

  BEGIN
    PERFORM fn_aml_case_review(v_case, 'CLOSE', 'yok', 2);
    RAISE EXCEPTION 'beklenen 42501 gelmedi';
  EXCEPTION WHEN insufficient_privilege THEN NULL;
  END;
  BEGIN
    PERFORM fn_aml_case_review(v_case, 'CLOSE', '', 1);
    RAISE EXCEPTION 'beklenen 23514 gelmedi';
  EXCEPTION WHEN check_violation THEN NULL;
  END;
  PERFORM fn_aml_case_review(v_case, 'REVIEW', '', 1);
  ASSERT (SELECT status FROM aml_case WHERE aml_case_id = v_case) = 'UNDER_REVIEW', 'incelemede olmalı';
  PERFORM fn_aml_case_review(v_case, 'REPORT', 'üç ülke kartı', 1);
  ASSERT (SELECT a.status = 'REPORTED' AND q.target_system = 'STR' AND q.reference_id = v_case
            FROM aml_case a JOIN external_compliance_queue q ON q.queue_id = a.str_queue_id WHERE a.aml_case_id = v_case),
         'STR kuyruğuna alınmalı';
  BEGIN
    PERFORM fn_aml_case_review(v_case, 'CLOSE', 'geri al', 1);
    RAISE EXCEPTION 'beklenen MG040 gelmedi';
  EXCEPTION WHEN SQLSTATE 'MG040' THEN NULL;
  END;
  RAISE NOTICE 'PASS 290-d finans karar veremez (42501), gerekçesiz kapatma yok (23514), STR bildirimi, bildirilen vaka kilitli (MG040)';
END $$;
ROLLBACK;
