-- FR-42, S3 · DAC7 satıcı verisi ve AB B2B ters yükümlülük raporu (migration 430). 30_country_taxes.sql sonrası çalışır; her şey geri alınır.
-- S3 (Romanya): doğrulanmış KDV numaralı B2B topluluk sahibine 1000 RON yayın ödemesi → %15 komisyon (150), ters yükümlülük (KDV 0);
-- sahibin kazancı 1000 − 150 = 850 RON.
SET search_path = magfi, public;
SET magfi.audit_key = 'dev-only-audit-key';
SET magfi.data_key = 'dev';
\set ON_ERROR_STOP 1

BEGIN;
-- Ülkenin parasıyla uçtan uca ödeme (30_country_taxes.sql'deki yardımcıyla aynı): yükleme → kampanya → emanet → yayın ödemesi.
CREATE FUNCTION pg_temp.pay(p_iso CHAR(2), p_b2b TEXT, p_amount NUMERIC, p_vat_no TEXT DEFAULT NULL) RETURNS BIGINT LANGUAGE plpgsql AS $$
DECLARE k TEXT := encode(gen_random_bytes(5), 'hex'); adv BIGINT; own BIGINT; w BIGINT; c BIGINT; cm BIGINT; v_cur CHAR(3);
BEGIN
  SELECT reporting_currency INTO v_cur FROM jurisdiction WHERE iso_country_code = p_iso AND level = 'COUNTRY';
  adv := fn_register_user('ADVERTISER', 'a_' || k, 'demo1234', 'Adv', p_iso, 'B2B', NULL);
  own := fn_register_user('COMMUNITY_OWNER', 'o_' || k, 'demo1234', 'Sahip ' || k, p_iso, p_b2b, NULL);
  UPDATE crm_account SET segment = (SELECT segment FROM commission_rule WHERE applies_to = 'COMMUNITY_OWNER' LIMIT 1) WHERE crm_account_id = own;
  IF p_vat_no IS NOT NULL THEN PERFORM fn_tax_id_record(own, p_vat_no, 'VIES', 'VALID', 'test'); END IF;
  SELECT wallet_id INTO w FROM wallet WHERE crm_account_id = adv AND currency_code = v_cur;
  PERFORM fn_topup_confirm(fn_topup_create('TEST', 't' || k, w, 5000, 'CARD', adv), 'PSP-' || k, adv);
  c := fn_campaign_create(adv, 'DAC7 testi', v_cur, 4000, now(), now() + INTERVAL '5 days');
  PERFORM fn_campaign_fund('TEST', 'f' || k, c, 4000, adv);
  INSERT INTO community (owner_id, external_id, title, country_id, currency_code)
  SELECT own, '-7' || own, 'Topluluk ' || k, country_id, v_cur FROM crm_account WHERE crm_account_id = own RETURNING community_id INTO cm;
  RETURN fn_campaign_payout('TEST', 'p' || k, c, cm, p_amount, adv);
END $$;

DO $$ DECLARE v_year INT := extract(year FROM fn_entity_today(fn_default_entity()));
              v_q INT := extract(quarter FROM fn_entity_today(fn_default_entity()));
              v_fin BIGINT; t_rc BIGINT; t_b2c BIGINT; t_tr BIGINT; v_owner BIGINT; v_b2c_owner BIGINT; v_tr_owner BIGINT;
              r RECORD; v_n INT; v_q_rows INT; v_payload JSONB; ok BOOLEAN; BEGIN
  SELECT crm_account_id INTO v_fin FROM crm_account WHERE role = 'FINANCE' ORDER BY crm_account_id LIMIT 1;

  -- S3: RO doğrulanmış B2B (ters yükümlülük), RO B2C (standart KDV), TR (AB dışı)
  t_rc  := pg_temp.pay('RO', 'B2B', 1000, 'RO14399840');
  t_b2c := pg_temp.pay('RO', 'B2C', 1000);
  t_tr  := pg_temp.pay('TR', 'B2C', 1000);
  SELECT community_owner_id INTO v_owner FROM financial_transaction WHERE transaction_id = t_rc;
  SELECT community_owner_id INTO v_b2c_owner FROM financial_transaction WHERE transaction_id = t_b2c;
  SELECT community_owner_id INTO v_tr_owner FROM financial_transaction WHERE transaction_id = t_tr;

  -- (a) S3: ters yükümlülüklü Romanya B2B işlemi AB B2B raporunda listelenir
  SELECT * INTO r FROM v_eu_b2b_reverse_charge WHERE transaction_id = t_rc;
  ASSERT FOUND, 'S3 işlemi AB B2B raporunda yok';
  ASSERT r.iso_country_code = 'RO' AND r.customer_vat_number = 'RO14399840' AND r.customer_status = 'B2B'
         AND r.tax_type = 'VAT' AND r.rate = 0 AND r.tax_amount = 0 AND r.liable_party = 'CUSTOMER' AND r.currency_code = 'RON'
         AND r.invoice_number IS NOT NULL AND NOT r.is_reversal, row_to_json(r)::text;
  RAISE NOTICE 'PASS 430-a S3: ters yükümlülüklü RO B2B işlemi AB B2B raporunda (KDV no, oran 0, sorumlu müşteri, fatura no)';

  -- (b) standart KDV'li B2C ve AB dışı (TR) işlemler raporda yok
  ASSERT NOT EXISTS (SELECT 1 FROM v_eu_b2b_reverse_charge WHERE transaction_id IN (t_b2c, t_tr)), 'B2C/TR raporda olmamalı';
  RAISE NOTICE 'PASS 430-b RO B2C (standart KDV) ve TR işlemi AB B2B raporunda yok';

  -- (c) kapsam kapalıyken satıcı raporu boş, gönderim MG053 ile reddedilir
  ASSERT NOT fn_dac7_in_scope(v_year), 'kapsam varsayılanı kapalı olmalı';
  ASSERT NOT EXISTS (SELECT 1 FROM fn_dac7_sellers(v_year)), 'kapsam kapalıyken satır dönmemeli';
  BEGIN
    PERFORM fn_dac7_enqueue(v_year, v_fin);
    ok := FALSE;
  EXCEPTION WHEN SQLSTATE 'MG053' THEN ok := TRUE;
  END;
  ASSERT ok, 'kapsam kapalıyken gönderim MG053 vermeli';
  RAISE NOTICE 'PASS 430-c DAC7 kapsamı kapalıyken rapor boş, gönderim MG053';

  -- (d) kapsam kararı yalnız finans, gerekçeyle verilir
  BEGIN
    PERFORM fn_dac7_set_scope(v_year, TRUE, 'kapsam analizi', v_owner);
    ok := FALSE;
  EXCEPTION WHEN SQLSTATE '42501' THEN ok := TRUE;
  END;
  ASSERT ok, 'topluluk sahibi kapsam kararı verememeli';
  PERFORM fn_dac7_set_scope(v_year, TRUE, 'Kapsam analizi: AB yerleşik satıcı var (test)', v_fin);
  ASSERT fn_dac7_in_scope(v_year);
  RAISE NOTICE 'PASS 430-d kapsam kararı yalnız finans tarafından verilir';

  -- (e) AB yerleşik satıcının yıllık verisi: kazanç = 1000 − 150 komisyon = 850 RON, işlem sayısı 1, bulunduğu çeyrekte
  SELECT * INTO r FROM fn_dac7_sellers(v_year) WHERE crm_account_id = v_owner;
  ASSERT FOUND, 'RO satıcı DAC7 raporunda yok';
  ASSERT r.address_country = 'RO' AND r.tax_residence = 'RO' AND r.tax_number = 'RO14399840' AND r.currency_code = 'RON'
         AND r.seller_name LIKE 'Sahip %', row_to_json(r)::text;
  ASSERT r.total_consideration = 850 AND r.total_activities = 1 AND r.fees = 150 AND r.taxes_withheld = 0, row_to_json(r)::text;
  ASSERT (ARRAY[r.q1_consideration, r.q2_consideration, r.q3_consideration, r.q4_consideration])[v_q] = 850
     AND (ARRAY[r.q1_activities, r.q2_activities, r.q3_activities, r.q4_activities])[v_q] = 1
     AND r.q1_consideration + r.q2_consideration + r.q3_consideration + r.q4_consideration = 850, row_to_json(r)::text;
  ASSERT EXISTS (SELECT 1 FROM fn_dac7_sellers(v_year) WHERE crm_account_id = v_b2c_owner AND total_consideration = 850),
         'B2C AB satıcısı da DAC7 verisinde olmalı';
  ASSERT NOT EXISTS (SELECT 1 FROM fn_dac7_sellers(v_year) WHERE crm_account_id = v_tr_owner), 'TR satıcı DAC7 verisinde olmamalı';
  ASSERT NOT EXISTS (SELECT 1 FROM fn_dac7_sellers(v_year - 1) WHERE crm_account_id = v_owner), 'önceki yılda satır olmamalı';
  RAISE NOTICE 'PASS 430-e S3 satıcısı: kazanç 850 RON, 1 işlem, komisyon 150, doğru çeyrekte; TR satıcı yok';

  -- (f) DAC7 alt sınırı: 30'dan az işlem ve 2.000 EUR'dan az kazanç raporlanmaz; EUR karşılığı yoksa ihtiyatla raporlanır
  ASSERT NOT fn_dac7_reportable(29, 1999.99) AND fn_dac7_reportable(30, 0) AND fn_dac7_reportable(1, 2000)
     AND fn_dac7_reportable(1, NULL), 'alt sınır';
  RAISE NOTICE 'PASS 430-f DAC7 alt sınırı (30 işlem / 2.000 EUR)';

  -- (g) gönderim: raporlanacak her satıcı için DAC7 kuyruğu, şifreli yük; aynı yıl ikinci kez MG054
  SELECT count(*) INTO v_q_rows FROM fn_dac7_sellers(v_year) WHERE reportable;
  SELECT count(DISTINCT crm_account_id) INTO v_n FROM fn_dac7_sellers(v_year) WHERE reportable;
  ASSERT fn_dac7_enqueue(v_year, v_fin) = v_n, 'kuyruğa alınan satıcı sayısı';
  ASSERT (SELECT count(*) FROM external_compliance_queue q JOIN dac7_submission s USING (queue_id)
           WHERE s.reporting_year = v_year AND q.target_system = 'DAC7' AND q.residency_region = 'EU'
             AND q.status = 'PENDING' AND q.payload_enc IS NOT NULL) = v_n, 'kuyruk satırları';
  IF EXISTS (SELECT 1 FROM fn_dac7_sellers(v_year) WHERE crm_account_id = v_owner AND reportable) THEN
    SELECT pgp_sym_decrypt(q.payload_enc, fn_data_key())::jsonb INTO v_payload
      FROM external_compliance_queue q JOIN dac7_submission s USING (queue_id)
     WHERE s.reporting_year = v_year AND s.crm_account_id = v_owner;
    ASSERT (v_payload -> 'amounts' -> 0 ->> 'total_consideration')::numeric = 850
       AND v_payload -> 'amounts' -> 0 ->> 'tax_number' = 'RO14399840', v_payload::text;
  END IF;
  BEGIN
    PERFORM fn_dac7_enqueue(v_year, v_fin);
    ok := FALSE;
  EXCEPTION WHEN SQLSTATE 'MG054' THEN ok := TRUE;
  END;
  ASSERT ok, 'aynı yıl ikinci gönderim MG054 vermeli';
  RAISE NOTICE 'PASS 430-g DAC7 verisi kuyruğa (target_system=DAC7, şifreli yük) bir kez yazılır; tekrar MG054';

  -- (h) raporlanacak satıcı olmayan yıl: boş beyan (nil return) kaydı yazılır, kuyruğa satır düşmez; tekrar MG054
  PERFORM fn_dac7_set_scope(v_year - 1, TRUE, 'Kapsam analizi (test, önceki yıl)', v_fin);
  ASSERT fn_dac7_enqueue(v_year - 1, v_fin) = 0, 'boş yıl 0 satıcı';
  ASSERT (SELECT seller_count = 0 FROM dac7_filing WHERE reporting_year = v_year - 1), 'boş beyan kaydı';
  ASSERT NOT EXISTS (SELECT 1 FROM dac7_submission WHERE reporting_year = v_year - 1), 'boş yılda kuyruk satırı olmamalı';
  BEGIN
    PERFORM fn_dac7_enqueue(v_year - 1, v_fin);
    ok := FALSE;
  EXCEPTION WHEN SQLSTATE 'MG054' THEN ok := TRUE;
  END;
  ASSERT ok, 'boş beyan da ikinci kez gönderilemez';
  ASSERT (SELECT seller_count = v_n FROM dac7_filing WHERE reporting_year = v_year), 'beyandaki satıcı sayısı';
  RAISE NOTICE 'PASS 430-h raporlanacak satıcı yoksa boş beyan kaydı yazılır ve tekrar gönderilemez (MG054)';

  -- (i) kapsam kararı denetim izine düşer
  ASSERT EXISTS (SELECT 1 FROM audit_log WHERE table_name = 'dac7_scope' AND record_id = v_year::text), 'audit_log';
  RAISE NOTICE 'PASS 430-i kapsam kararı denetim izinde';
END $$;
ROLLBACK;
