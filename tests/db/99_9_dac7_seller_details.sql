-- FR-42 DAC7 satıcı verisinin tamamlanması (migration 490). 30_country_taxes.sql sonrası; her şey geri alınır.
-- Romanya'da bireysel topluluk sahibi: 1000 RON yayın ödemesi; tam adres, doğum tarihi ve son çekimin IBAN'ı DAC7 satırında
-- ve gönderim yükünde görünür; şirket satıcıda doğum tarihi yerine sicil numarası istenir.
SET search_path = magfi, public;
SET TIME ZONE 'Europe/Istanbul';   -- current_date tüzel kişiliğin günüyle aynı olsun (CI UTC gece yarısı çalışabilir)
SET magfi.audit_key = 'dev-only-audit-key';
SET magfi.data_key = 'dev';
\set ON_ERROR_STOP 1

BEGIN;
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

DO $$ DECLARE v_year INT := extract(year FROM fn_entity_today(fn_default_entity())); v_fin BIGINT; v_owner BIGINT; v_biz BIGINT;
              v_other BIGINT; t1 BIGINT; t2 BIGINT; v_w BIGINT; v_key BIGINT; s RECORD; v_payload JSONB; BEGIN
  INSERT INTO crm_account (role, party_type, b2b_status, country_id, residency_region, display_name)
  VALUES ('COMPLIANCE', 'INDIVIDUAL', 'B2C', 1, 'TR', 'FR-42 uyum') RETURNING crm_account_id INTO v_fin;
  t1 := pg_temp.pay('RO', 'B2C', 1000);
  SELECT community_owner_id INTO v_owner FROM financial_transaction WHERE transaction_id = t1;
  t2 := pg_temp.pay('RO', 'B2B', 1000);
  SELECT community_owner_id INTO v_biz FROM financial_transaction WHERE transaction_id = t2;
  UPDATE crm_account SET party_type = 'COMPANY' WHERE crm_account_id = v_biz;
  v_other := fn_register_user('ADVERTISER', 'x_' || encode(gen_random_bytes(4), 'hex'), 'demo1234', 'Başkası', 'TR', 'B2B', NULL);

  -- (a) doğrulama ve yetki
  BEGIN PERFORM fn_seller_details_set(v_owner, 'Kısa', DATE '1990-05-17', NULL, v_owner); RAISE EXCEPTION 'kısa adres';
  EXCEPTION WHEN SQLSTATE 'MG063' THEN NULL; END;
  BEGIN PERFORM fn_seller_details_set(v_owner, 'Strada Lungă 12, 500036 Brașov', (current_date - INTERVAL '17 years')::DATE, NULL, v_owner);
        RAISE EXCEPTION '18 yaş altı'; EXCEPTION WHEN SQLSTATE 'MG063' THEN NULL; END;
  BEGIN PERFORM fn_seller_details_set(v_biz, 'Bulevardul Unirii 1, 030119 București', NULL, NULL, v_biz); RAISE EXCEPTION 'sicil yok';
  EXCEPTION WHEN SQLSTATE 'MG063' THEN NULL; END;
  BEGIN PERFORM fn_seller_details_set(v_owner, 'Strada Lungă 12, 500036 Brașov', DATE '1990-05-17', NULL, v_other); RAISE EXCEPTION 'başkası';
  EXCEPTION WHEN insufficient_privilege THEN NULL; END;
  PERFORM fn_seller_details_set(v_owner, 'Strada Lungă 12, 500036 Brașov', DATE '1990-05-17', NULL, v_owner);
  PERFORM fn_seller_details_set(v_biz, 'Bulevardul Unirii 1, 030119 București', NULL, 'J40/1234/2020', v_fin);
  ASSERT (SELECT address_enc IS NOT NULL AND position('Brașov' IN encode(address_enc, 'escape')) = 0 FROM crm_account WHERE crm_account_id = v_owner),
         'adres şifreli saklanır';
  RAISE NOTICE 'PASS 490-a kısa adres, 18 yaş altı, sicilsiz şirket MG063; başkası 42501; bilgiler şifreli saklanır';

  -- (b) IBAN son tamamlanan çekimden; DAC7 satırında tam veri ve eksiksizlik
  SELECT wallet_id INTO v_w FROM wallet WHERE crm_account_id = v_owner AND currency_code = 'RON';
  INSERT INTO idempotency_key (source_system, idem_key, status) VALUES ('TEST', 'wd-' || v_owner, 'COMPLETED') RETURNING idempotency_key_id INTO v_key;
  INSERT INTO withdrawal (wallet_id, amount, currency_code, target_currency, bank_account_enc, bank_account_hash, is_new_bank_account,
                          status, idempotency_key_id)
  VALUES (v_w, 100, 'RON', 'RON', pgp_sym_encrypt('RO49AAAA1B31007593840000', fn_data_key()), repeat('d', 64), FALSE, 'COMPLETED', v_key);
  PERFORM fn_dac7_set_scope(v_year, TRUE, 'Kapsam analizi: AB yerleşik satıcı var (test)', (SELECT crm_account_id FROM crm_account WHERE role = 'FINANCE' LIMIT 1));
  SELECT * INTO s FROM fn_dac7_sellers(v_year) x WHERE x.crm_account_id = v_owner;
  ASSERT s.address = 'Strada Lungă 12, 500036 Brașov' AND s.birth_date = DATE '1990-05-17' AND s.iban = 'RO49AAAA1B31007593840000'
     AND s.registration_no IS NULL AND s.details_complete, format('bireysel satıcı satırı: %s', row_to_json(s));
  SELECT * INTO s FROM fn_dac7_sellers(v_year) x WHERE x.crm_account_id = v_biz;
  ASSERT s.registration_no = 'J40/1234/2020' AND s.birth_date IS NULL AND s.iban IS NULL AND NOT s.details_complete,
         'şirket satıcı: sicil var, çekim yok → eksik';
  RAISE NOTICE 'PASS 490-b DAC7 satırında tam adres, doğum tarihi, IBAN (son çekim) ve sicil no; çekimi olmayan şirket "eksik"';

  -- (c) gönderim yükünde ve erişim dökümünde; anonimleştirmede silinir
  PERFORM fn_dac7_enqueue(v_year, (SELECT crm_account_id FROM crm_account WHERE role = 'FINANCE' LIMIT 1));
  SELECT pgp_sym_decrypt(q.payload_enc, fn_data_key())::jsonb INTO v_payload FROM dac7_submission d JOIN external_compliance_queue q USING (queue_id)
   WHERE d.crm_account_id = v_owner AND d.reporting_year = v_year;
  ASSERT v_payload -> 'amounts' -> 0 ->> 'iban' = 'RO49AAAA1B31007593840000' AND v_payload -> 'amounts' -> 0 ->> 'birth_date' = '1990-05-17',
         'yükte IBAN ve doğum tarihi';
  ASSERT fn_dsr_export(v_owner) -> 'account' ->> 'address' = 'Strada Lungă 12, 500036 Brașov', 'erişim dökümünde adres';
  UPDATE crm_account SET anonymized_at = now() WHERE crm_account_id = v_owner;
  ASSERT (SELECT address_enc IS NULL AND birth_date_enc IS NULL AND registration_no_enc IS NULL FROM crm_account WHERE crm_account_id = v_owner),
         'anonimleştirmede silinir';
  RAISE NOTICE 'PASS 490-c DAC7 gönderim yükünde IBAN ve doğum tarihi; erişim dökümünde adres; anonimleştirmede alanlar silinir';
END $$;
ROLLBACK;
