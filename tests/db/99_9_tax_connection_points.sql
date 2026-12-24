-- FR-21, FR-24, FR-31, S27: vergi bağlantı noktaları, ülkenin yerel günü, alt yargı alanı (migration 580).
-- 00_fixture.sql sonrası çalışır; her şey geri alınır.
SET search_path = magfi, public;
SET magfi.audit_key = 'dev-only-audit-key';
SET magfi.data_key = 'dev-only-data-key';
\set ON_ERROR_STOP 1

BEGIN;
DO $$ DECLARE k TEXT := encode(gen_random_bytes(5), 'hex'); v_adv BIGINT; v_own BIGINT; v_ent BIGINT := fn_default_entity(); j_br BIGINT; j_st BIGINT; m1 BIGINT; m2 BIGINT;
              r2 BIGINT; w BIGINT; t BIGINT; c BIGINT; cm BIGINT; f RECORD; l RECORD; v_today DATE; v_tz TEXT; q RECORD; BEGIN
  SELECT jurisdiction_id INTO j_br FROM jurisdiction WHERE iso_country_code = 'BR' AND level = 'COUNTRY';
  v_today := fn_entity_today(v_ent);
  v_adv := fn_register_user('ADVERTISER', 'ta_' || k, 'demo1234', 'RO reklamvereni', 'RO', 'B2B', NULL);
  v_own := fn_register_user('COMMUNITY_OWNER', 'to_' || k, 'demo1234', 'BR sahibi', 'BR', 'B2C', NULL);
  UPDATE crm_account SET segment = 'T580' || upper(k) WHERE crm_account_id = v_own;
  INSERT INTO commission_rule (segment, applies_to, rate, valid_period) VALUES ('T580' || upper(k), 'COMMUNITY_OWNER', 0.20, daterange(v_today - 2, NULL));
  UPDATE limit_fee_rule SET max_amount = NULL, daily_limit = NULL, monthly_limit = NULL WHERE operation_type = 'TOPUP';

  -- Brezilya → eyalet → M1 (ISS %%2), M2 (ISS %%5); tüzel kişilik M2'de kayıtlı
  INSERT INTO jurisdiction (parent_jurisdiction_id, level, iso_country_code, subdivision_code, name, reporting_currency, time_zone)
  VALUES (j_br, 'STATE', 'BR', 'S' || k, 'Test eyaleti', 'BRL', 'America/Sao_Paulo') RETURNING jurisdiction_id INTO j_st;
  INSERT INTO jurisdiction (parent_jurisdiction_id, level, iso_country_code, subdivision_code, name, reporting_currency, time_zone)
  VALUES (j_st, 'MUNICIPALITY', 'BR', 'M1' || k, 'M1', 'BRL', 'America/Sao_Paulo') RETURNING jurisdiction_id INTO m1;
  INSERT INTO jurisdiction (parent_jurisdiction_id, level, iso_country_code, subdivision_code, name, reporting_currency, time_zone)
  VALUES (j_st, 'MUNICIPALITY', 'BR', 'M2' || k, 'M2', 'BRL', 'America/Sao_Paulo') RETURNING jurisdiction_id INTO m2;
  INSERT INTO tax_rule (rule_code, version, jurisdiction_id, tax_type, tax_class, rate, base_method, liable_party, place_of_supply_basis, valid_period)
  SELECT 'T-ISS-M1-' || k, 1, m1, 'ISS', 'LINE', 0.02, 'NET', 'MAGFI', 'COMMUNITY_COUNTRY', daterange(v_today - 2, NULL);
  INSERT INTO tax_rule (rule_code, version, jurisdiction_id, tax_type, tax_class, rate, base_method, liable_party, place_of_supply_basis, valid_period)
  SELECT 'T-ISS-M2-' || k, 1, m2, 'ISS', 'LINE', 0.05, 'NET', 'MAGFI', 'COMMUNITY_COUNTRY', daterange(v_today - 2, NULL) RETURNING tax_rule_id INTO r2;
  ASSERT (SELECT jurisdiction_id FROM fn_applicable_taxes(v_own, j_br, v_today) WHERE tax_type = 'ISS') = j_br, 'kayıt yokken ülke kuralı';
  INSERT INTO entity_jurisdiction_obligation (legal_entity_id, jurisdiction_id, valid_period) VALUES (v_ent, m2, daterange(v_today - 2, NULL));
  ASSERT (SELECT tax_rule_id FROM fn_applicable_taxes(v_own, j_br, v_today) WHERE tax_type = 'ISS') = r2, 'M2 kuralı, M1 değil';
  ASSERT (SELECT count(*) = count(DISTINCT tax_type) AND count(*) = 3 FROM fn_applicable_taxes(v_own, j_br, v_today)), 'PIS ve COFINS ülkeden';
  RAISE NOTICE 'PASS 580-a S27: ISS, tüzel kişiliğin kayıtlı olduğu belediyenin kuralından; diğer vergiler ülkeden (FR-31)';

  -- Saat dilimi: Brezilya'nın yerel günü tüzel kişiliğinkinden farklı olacak biçimde seçilir (günün her saatinde biri tutar)
  SELECT z INTO v_tz FROM unnest(ARRAY['Pacific/Kiritimati', 'Etc/GMT+12']) z WHERE (now() AT TIME ZONE z)::DATE <> v_today LIMIT 1;
  UPDATE jurisdiction SET time_zone = v_tz WHERE jurisdiction_id = j_br;
  ASSERT fn_jurisdiction_today(j_br) <> v_today, 'yerel gün farklı';
  w := fn_open_wallet(v_adv, 'BRL');
  t := fn_topup_create('TEST', 't' || k, w, 5000, 'CARD', v_adv);
  PERFORM fn_topup_confirm(t, 'PSP-' || k, v_adv);
  c := fn_campaign_create(v_adv, 'Bağlantı testi', 'BRL', 2000, now(), now() + INTERVAL '5 days');
  PERFORM fn_campaign_fund('TEST', 'f' || k, c, 2000, v_adv);
  INSERT INTO community (owner_id, external_id, title, country_id, currency_code) VALUES (v_own, '-5' || k, 'BR topluluğu', j_br, 'BRL') RETURNING community_id INTO cm;
  t := fn_campaign_payout('TEST', 'p' || k, c, cm, 1000, v_adv);
  SELECT * INTO f FROM financial_transaction WHERE transaction_id = t;
  ASSERT f.tax_point_date = fn_jurisdiction_today(j_br) AND (SELECT bool_and(tax_point_date = f.tax_point_date) FROM tax_line WHERE transaction_id = t), 'vergi tarihi ülkenin günü';
  ASSERT (SELECT entry_date FROM journal_entry WHERE source_transaction_id = t AND entry_type = 'PAYOUT') = v_today, 'defter günü tüzel kişiliğin';
  SELECT * INTO l FROM tax_line WHERE transaction_id = t AND tax_type = 'ISS';
  ASSERT l.jurisdiction_id = m2 AND l.tax_rule_id = r2 AND l.rate = 0.05
     AND l.tax_amount = round(200 / (1 + 0.05 + 0.0165 + 0.076) * 0.05, 2), format('ISS satırı: %s %s', l.jurisdiction_id, l.tax_amount);
  -- yarın başlayan kural, ülkede yarın olduysa uygulanır; olmadıysa uygulanmaz
  SELECT * INTO q FROM fn_payout_quote(c, cm, 100);
  UPDATE tax_rule SET valid_period = daterange(greatest(v_today, fn_jurisdiction_today(j_br)), NULL) WHERE tax_rule_id = r2;
  ASSERT EXISTS (SELECT 1 FROM fn_payout_quote(c, cm, 100) x, jsonb_array_elements(x.taxes) e WHERE (e ->> 'tax_rule_id')::BIGINT = r2)
         = (fn_jurisdiction_today(j_br) > v_today), 'kural ülkenin gününe göre seçilir';
  RAISE NOTICE 'PASS 580-b vergi tarihi ve kuralı ülkenin yerel gününden; defter günü tüzel kişiliğin (FR-24)';

  ASSERT f.advertiser_country_id = (SELECT country_id FROM crm_account WHERE crm_account_id = v_adv) AND f.advertiser_status = 'B2B'
     AND f.owner_country_id = j_br AND f.owner_status = 'B2C' AND f.place_of_supply_id = j_br AND f.billing_entity_id IS NOT NULL, 'ödeme';
  ASSERT (SELECT count(*) > 1 AND bool_and(advertiser_country_id IS NOT NULL AND advertiser_status = 'B2B') FROM financial_transaction WHERE advertiser_id = v_adv), 'yükleme ve bütçe';
  UPDATE crm_account SET b2b_status = 'B2C' WHERE crm_account_id = v_adv;
  ASSERT (SELECT advertiser_status FROM financial_transaction WHERE transaction_id = t) = 'B2B', 'geçmiş işlem değişmez';
  RAISE NOTICE 'PASS 580-c her işlemde reklamverenin ve sahibin ülkesi ile statüsü; sonraki değişiklik geçmişi etkilemez (FR-21)';
END $$;
SET CONSTRAINTS ALL IMMEDIATE;
ROLLBACK;
