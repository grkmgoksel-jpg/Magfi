-- FR-59, S27: hedef ülkeler, gösterimlerin ülke dağılımı ve DHV hasılatı (migration 590).
-- 00_fixture.sql sonrası çalışır; her şey geri alınır. S27'nin ISS kısmı 99_9_tax_connection_points.sql'dedir.
SET search_path = magfi, public;
SET magfi.audit_key = 'dev-only-audit-key';
SET magfi.data_key = 'dev-only-data-key';
\set ON_ERROR_STOP 1

BEGIN;
DO $$ DECLARE k TEXT := encode(gen_random_bytes(5), 'hex'); v_fin BIGINT; v_adv BIGINT; v_own BIGINT; v_oth BIGINT; c BIGINT; cm BIGINT; w BIGINT; t BIGINT; pay BIGINT;
              j_tr BIGINT; j_br BIGINT; base NUMERIC; rev NUMERIC; net NUMERIC; p BIGINT; ent BIGINT; pd BIGINT; BEGIN
  SELECT jurisdiction_id INTO j_tr FROM jurisdiction WHERE iso_country_code = 'TR' AND level = 'COUNTRY';
  SELECT jurisdiction_id INTO j_br FROM jurisdiction WHERE iso_country_code = 'BR' AND level = 'COUNTRY';
  SELECT fx_provider_id INTO p FROM fx_provider WHERE provider_code = 'TCMB';
  INSERT INTO crm_account (role, party_type, b2b_status, country_id, residency_region, display_name)
  VALUES ('FINANCE', 'INDIVIDUAL', 'B2C', j_tr, 'TR', 'S27 finans') RETURNING crm_account_id INTO v_fin;
  v_adv := fn_register_user('ADVERTISER', 'pa_' || k, 'demo1234', 'S27 reklamveren', 'BR', 'B2B', NULL);
  v_own := fn_register_user('COMMUNITY_OWNER', 'po_' || k, 'demo1234', 'S27 sahip', 'BR', 'B2C', NULL);
  v_oth := fn_register_user('COMMUNITY_OWNER', 'px_' || k, 'demo1234', 'Başka sahip', 'TR', 'B2C', NULL);
  UPDATE limit_fee_rule SET min_amount = 0, max_amount = NULL, daily_limit = NULL, monthly_limit = NULL, fee_rate = 0, fee_min = 0;
  UPDATE fx_rate SET review_status = 'REJECTED' WHERE 'BRL' IN (base_currency, quote_currency);
  INSERT INTO fx_rate (base_currency, quote_currency, rate, rate_type, fx_provider_id, valid_from) VALUES ('BRL', 'TRY', 8, 'BUY', p, now() - INTERVAL '1 minute');
  INSERT INTO community (owner_id, platform_code, external_id, title, country_id, currency_code, is_active, verification_status)
  VALUES (v_own, 'TELEGRAM', 'pos_' || k, 'S27 topluluğu', j_br, 'BRL', TRUE, 'VERIFIED') RETURNING community_id INTO cm;
  w := fn_open_wallet(v_adv, 'BRL');
  t := fn_topup_create('TEST', 'pt' || k, w, 2000, 'BANK_TRANSFER', v_adv); PERFORM fn_topup_confirm(t, 'PSP-' || k, v_adv);
  c := fn_campaign_create(v_adv, 'S27 kampanyası', 'BRL', 2000, now(), now() + INTERVAL '5 days');
  PERFORM fn_campaign_fund('TEST', 'pf' || k, c, 1500, v_adv);

  -- hedef ülkeler
  ASSERT fn_campaign_targets_set(c, ARRAY[j_tr, j_br, j_tr], v_adv) = 2, 'iki hedef ülke';
  ASSERT fn_campaign_targets_set(c, ARRAY[j_tr], v_adv) = 1, 'seçim değişir';
  BEGIN PERFORM fn_campaign_targets_set(c, ARRAY[j_tr], v_oth); RAISE EXCEPTION 'başkası değiştirdi';
  EXCEPTION WHEN SQLSTATE 'MG018' THEN NULL; END;
  BEGIN PERFORM fn_campaign_targets_set(c, '{}', v_adv); RAISE EXCEPTION 'boş seçim';
  EXCEPTION WHEN invalid_parameter_value THEN NULL; END;
  BEGIN PERFORM fn_impressions_set(c, cm, jsonb_build_array(jsonb_build_object('country', j_tr, 'count', 1)), v_own); RAISE EXCEPTION 'yayın yok';
  EXCEPTION WHEN no_data_found THEN NULL; END;
  RAISE NOTICE 'PASS 590-a kampanyanın hedef ülkeleri kaydedilir (FR-59)';

  -- S27: gösterimlerin %60'ı Türkiye'de, %40'ı Brezilya'da
  UPDATE tax_rule SET place_of_supply_basis = 'IMPRESSION_COUNTRY' WHERE jurisdiction_id = j_tr AND tax_class = 'PERIODIC';   -- DHV kuralı fikstürden varsayılanla gelir
  SELECT COALESCE(sum(revenue), 0) INTO base FROM v_periodic_tax WHERE iso_country_code = 'TR' AND tax_type = 'DST';
  pay := fn_campaign_payout('TEST', 'pp' || k, c, cm, 1000, v_adv);
  SELECT l.net_amount, f.billing_entity_id INTO net, ent FROM financial_transaction f JOIN invoice_line l ON l.transaction_id = f.transaction_id AND l.transaction_occurred_at = f.occurred_at
    JOIN invoice i ON i.invoice_id = l.invoice_id AND i.direction = 'ISSUED_BY_MAGFI' WHERE f.transaction_id = pay;
  SELECT COALESCE(sum(revenue), 0) INTO rev FROM v_periodic_tax WHERE iso_country_code = 'TR' AND tax_type = 'DST';
  ASSERT rev = base, 'dağılım yokken topluluğun ülkesi (Brezilya) sayılır';
  ASSERT fn_impressions_set(c, cm, jsonb_build_array(jsonb_build_object('country', j_tr, 'count', 600), jsonb_build_object('country', j_br, 'count', 400)), v_own) = 1000, 'toplam';
  SELECT sum(revenue) INTO rev FROM v_periodic_tax WHERE iso_country_code = 'TR' AND tax_type = 'DST';
  ASSERT rev - base = round(net * 0.6 * 8, 2), format('Türkiye payı: %s, beklenen %s', rev - base, round(net * 0.6 * 8, 2));
  RAISE NOTICE 'PASS 590-b S27: gösterimlerin %%60''ı Türkiye''deyse hasılatın %%60''ı kur kaydıyla DHV matrahına yazılır';

  -- listede olmayan ülkelerin payı da paydaya girer; yeni dağılım öncekinin yerine geçer
  PERFORM fn_impressions_set(c, cm, jsonb_build_array(jsonb_build_object('country', j_tr, 'count', 300), jsonb_build_object('country', NULL, 'count', 700)), v_fin);
  SELECT sum(revenue) INTO rev FROM v_periodic_tax WHERE iso_country_code = 'TR' AND tax_type = 'DST';
  ASSERT rev - base = round(net * 0.3 * 8, 2), 'diğer ülkeler';
  -- hizmetin yeri kuraldan okunur
  UPDATE tax_rule SET place_of_supply_basis = 'COMMUNITY_COUNTRY' WHERE jurisdiction_id = j_tr AND tax_class = 'PERIODIC';
  SELECT COALESCE(sum(revenue), 0) INTO rev FROM v_periodic_tax WHERE iso_country_code = 'TR' AND tax_type = 'DST';
  ASSERT rev = base, 'topluluğun ülkesine göre';
  UPDATE tax_rule SET place_of_supply_basis = 'IMPRESSION_COUNTRY' WHERE jurisdiction_id = j_tr AND tax_class = 'PERIODIC';
  ASSERT fn_supply_share('ADVERTISER_COUNTRY', j_br, c, cm, j_tr, NULL, ent) = 1 AND fn_supply_share('ADVERTISER_COUNTRY', j_tr, c, cm, j_tr, j_br, ent) = 0, 'reklamveren ülkesi';
  RAISE NOTICE 'PASS 590-c hizmetin yeri yargı alanı ve vergi türü kuralından belirlenir';

  BEGIN PERFORM fn_impressions_set(c, cm, jsonb_build_array(jsonb_build_object('country', j_tr, 'count', 1)), v_oth); RAISE EXCEPTION 'başkası yazdı';
  EXCEPTION WHEN SQLSTATE 'MG018' THEN NULL; END;
  BEGIN PERFORM fn_impressions_set(c, cm, '[]', v_own); RAISE EXCEPTION 'boş dağılım';
  EXCEPTION WHEN invalid_parameter_value THEN NULL; END;
  BEGIN PERFORM fn_impressions_set(c, cm, jsonb_build_array(jsonb_build_object('country', j_tr, 'count', -5)), v_own); RAISE EXCEPTION 'eksi sayı';
  EXCEPTION WHEN invalid_parameter_value THEN NULL; END;
  -- kapalı dönem
  SELECT accounting_period_id INTO pd FROM accounting_period WHERE legal_entity_id = ent AND period_type = 'TAX' AND period @> fn_entity_today(ent);
  IF pd IS NULL THEN
    INSERT INTO accounting_period (legal_entity_id, period_type, period) VALUES (ent, 'TAX', daterange(fn_entity_today(ent) - 1, fn_entity_today(ent) + 2)) RETURNING accounting_period_id INTO pd;
  END IF;
  UPDATE accounting_period SET status = 'CLOSED', closed_by = v_fin, closed_at = now() WHERE accounting_period_id = pd;
  BEGIN PERFORM fn_impressions_set(c, cm, jsonb_build_array(jsonb_build_object('country', j_tr, 'count', 1)), v_own); RAISE EXCEPTION 'kapalı dönem değişti';
  EXCEPTION WHEN SQLSTATE 'MG002' THEN NULL; END;
  RAISE NOTICE 'PASS 590-d dağılımı topluluğun sahibi ya da finans yazar; kapalı dönemin matrahı değişmez';
END $$;
SET CONSTRAINTS ALL IMMEDIATE;
ROLLBACK;
