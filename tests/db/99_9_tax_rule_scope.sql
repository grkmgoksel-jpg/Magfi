-- FR-22, FR-24, FR-25, DR-05: vergi rejimi, vergi doğum tarihi, dönemsel vergiler (migration 615).
-- 00_fixture.sql sonrası çalışır; her şey geri alınır.
SET search_path = magfi, public;
SET magfi.audit_key = 'dev-only-audit-key';
SET magfi.data_key = 'dev-only-data-key';
\set ON_ERROR_STOP 1

BEGIN;
UPDATE limit_fee_rule SET max_amount = NULL, min_amount = 0, daily_limit = NULL, monthly_limit = NULL, fee_rate = 0, fee_min = 0 WHERE operation_type = 'TOPUP';
DELETE FROM payout_hold_rule;
INSERT INTO invoice_series (legal_entity_id, jurisdiction_id, document_kind, prefix)
SELECT 1, registration_country_id, 'INVOICE', 'TST' FROM legal_entity WHERE legal_entity_id = 1
   AND NOT EXISTS (SELECT 1 FROM invoice_series WHERE legal_entity_id = 1 AND document_kind = 'INVOICE');
INSERT INTO commission_rule (segment, applies_to, rate, valid_period) VALUES ('RVF', 'COMMUNITY_OWNER', 0.15, daterange('2025-01-01', NULL));

CREATE FUNCTION pg_temp.j(p_iso CHAR(2)) RETURNS BIGINT LANGUAGE sql AS $$
  SELECT jurisdiction_id FROM magfi.jurisdiction WHERE iso_country_code = p_iso AND level = 'COUNTRY' $$;
CREATE FUNCTION pg_temp.fin() RETURNS BIGINT LANGUAGE sql AS $$ SELECT min(crm_account_id) FROM magfi.crm_account WHERE role = 'FINANCE' $$;
CREATE FUNCTION pg_temp.adv(p_iso CHAR(2), p_b2b TEXT) RETURNS BIGINT LANGUAGE sql AS $$
  SELECT magfi.fn_register_user('ADVERTISER', 'rv_' || encode(public.gen_random_bytes(6), 'hex'), 'demo1234', 'Müşteri', p_iso, p_b2b, 'rv_' || encode(public.gen_random_bytes(6), 'hex') || '@test.local') $$;
-- Türkiye'de bireysel sahip; kampanya para biriminde topluluk
CREATE FUNCTION pg_temp.comm(p_cur CHAR(3), p_b2b TEXT DEFAULT 'B2B') RETURNS BIGINT LANGUAGE plpgsql SET search_path = magfi, public AS $$
DECLARE o BIGINT; c BIGINT; BEGIN
  o := fn_register_user('COMMUNITY_OWNER', 'rs_' || encode(gen_random_bytes(6), 'hex'), 'demo1234', 'Sahip', 'TR', p_b2b, NULL);
  UPDATE crm_account SET segment = 'RVF' WHERE crm_account_id = o;
  INSERT INTO community (owner_id, external_id, title, country_id, currency_code, is_listed, price_per_post)
  VALUES (o, '-7' || encode(gen_random_bytes(5), 'hex'), 'Yayın kanalı', pg_temp.j('TR'), p_cur, TRUE, 100) RETURNING community_id INTO c;
  RETURN c;
END $$;
CREATE FUNCTION pg_temp.camp(p_adv BIGINT, p_cur CHAR(3), p_budget NUMERIC) RETURNS BIGINT LANGUAGE plpgsql SET search_path = magfi, public AS $$
DECLARE k TEXT := encode(gen_random_bytes(6), 'hex'); c BIGINT; BEGIN
  PERFORM fn_topup_confirm(fn_topup_create('TEST', 't' || k, fn_open_wallet(p_adv, p_cur), p_budget, 'CARD', p_adv), 'PSP-' || k, p_adv);
  c := fn_campaign_create(p_adv, 'Reklamveren faturası', p_cur, p_budget, now(), now() + INTERVAL '5 days');
  PERFORM fn_campaign_fund('TEST', 'f' || k, c, p_budget, p_adv);
  UPDATE campaign SET ad_text = 'Reklam metni' WHERE campaign_id = c;
  RETURN c;
END $$;
CREATE FUNCTION pg_temp.pay(p_camp BIGINT, p_comm BIGINT, p_amount NUMERIC) RETURNS BIGINT LANGUAGE sql AS $$
  SELECT magfi.fn_campaign_payout('TEST', 'p' || encode(public.gen_random_bytes(6), 'hex'), p_camp, p_comm, p_amount,
                                  (SELECT advertiser_id FROM magfi.campaign WHERE campaign_id = p_camp)) $$;
CREATE FUNCTION pg_temp.rule(p_code TEXT, p_ver INT, p_juris BIGINT, p_type TEXT, p_class TEXT, p_status TEXT, p_rate NUMERIC, p_base TEXT, p_liable TEXT,
                             p_reason TEXT, p_period DATERANGE, p_reg BOOLEAN DEFAULT FALSE) RETURNS BIGINT LANGUAGE sql AS $$
  INSERT INTO magfi.tax_rule (rule_code, version, jurisdiction_id, tax_type, tax_class, customer_status, rate, base_method, liable_party, reason_code,
                              place_of_supply_basis, valid_period, requires_registration)
  VALUES (p_code, p_ver, p_juris, p_type, p_class, p_status, p_rate, p_base, p_liable, p_reason, 'ADVERTISER_COUNTRY', p_period, p_reg) RETURNING tax_rule_id $$;
-- Satış vergisi satırları (sahibin stopajı hariç): tür:sınıf:matrah:tutar:sorumlu
CREATE FUNCTION pg_temp.lines(p_txn BIGINT) RETURNS TEXT LANGUAGE sql AS $$
  SELECT string_agg(concat_ws(':', tax_type, tax_class, trim_scale(taxable_base), trim_scale(tax_amount), liable_party), ' ' ORDER BY tax_type)
    FROM magfi.tax_line WHERE transaction_id = p_txn AND reverses_tax_line_id IS NULL AND NOT (tax_type = 'WHT' AND liable_party = 'MAGFI') $$;
-- Hesap türünün işleme ait bütün kayıtlardaki alacak − borç toplamı
CREATE FUNCTION pg_temp.acc(p_txn BIGINT, p_type TEXT) RETURNS NUMERIC LANGUAGE sql AS $$
  SELECT COALESCE(sum(l.credit - l.debit), 0) FROM magfi.journal_entry j JOIN magfi.ledger_line l USING (journal_entry_id) JOIN magfi.account a USING (account_id)
   WHERE j.source_transaction_id = p_txn AND a.account_type = p_type $$;
CREATE FUNCTION pg_temp.inv(p_txn BIGINT) RETURNS magfi.invoice LANGUAGE sql AS $$
  SELECT i FROM magfi.invoice i JOIN magfi.invoice_line l USING (invoice_id) WHERE l.transaction_id = p_txn AND i.document_type = 'INVOICE' $$;
-- Sınama günü reklamverenin ülkesinin günü olduğundan kural sınırları ona göre
CREATE FUNCTION pg_temp.today(p_iso CHAR(2)) RETURNS DATE LANGUAGE sql AS $$ SELECT magfi.fn_jurisdiction_today(pg_temp.j(p_iso)) $$;

INSERT INTO fx_rate (base_currency, quote_currency, rate, rate_type, fx_provider_id, valid_from)
SELECT 'USD', 'KZT', 500, 'BUY', fx_provider_id, now() - INTERVAL '1 minute' FROM fx_provider WHERE provider_code = 'TCMB';

-- ---------- Vergi rejimi ----------
DO $$ DECLARE kz BIGINT := pg_temp.j('KZ'); a BIGINT; m BIGINT; c BIGINT; t BIGINT; v_day DATE := fn_entity_today(1); r1 BIGINT; r2 BIGINT; o BIGINT; BEGIN
  r1 := pg_temp.rule('T-KZ', 1, kz, 'VAT', 'LINE', 'ANY', 0.16, 'NET', 'MAGFI', 'STANDARD', daterange('2025-01-01', NULL));
  r2 := pg_temp.rule('T-KZ-B', 1, kz, 'VAT', 'LINE', 'ANY', 0.04, 'NET', 'MAGFI', 'STANDARD', '[2024-01-01,2024-01-02)');
  UPDATE tax_rule SET entity_tax_regime = 'SIMPLIFIED', valid_period = daterange('2025-01-01', NULL) WHERE tax_rule_id = r2;
  a := pg_temp.adv('KZ', 'B2B'); m := pg_temp.comm('USD'); c := pg_temp.camp(a, 'USD', 1000);
  t := pg_temp.pay(c, m, 100);
  ASSERT (SELECT tax_rule_id FROM tax_line WHERE transaction_id = t AND tax_type = 'VAT') = r1, 'rejim yokken genel kural';
  o := fn_obligation_set(1, kz, FALSE, FALSE, FALSE, FALSE, NULL, 'RETURN', 'NO_INTEREST', v_day, pg_temp.fin(), 'simplified');
  t := pg_temp.pay(c, m, 100);
  ASSERT (SELECT tax_rule_id = r2 AND tax_amount = 4 FROM tax_line WHERE transaction_id = t AND tax_type = 'VAT'), 'rejime özel kural';
  PERFORM fn_obligation_set(1, kz, FALSE, FALSE, FALSE, FALSE, NULL, 'RETURN', 'NO_INTEREST', v_day, pg_temp.fin());
  ASSERT (SELECT tax_regime FROM entity_jurisdiction_obligation WHERE obligation_id = o) = 'SIMPLIFIED', 'verilmeyen rejim korunur';
  -- komisyon faturasında da
  INSERT INTO tax_rule (rule_code, version, jurisdiction_id, tax_type, tax_class, rate, liable_party, entity_tax_regime, valid_period)
  VALUES ('T-KZ-K', 1, kz, 'VAT', 'LINE', 0.03, 'MAGFI', 'SIMPLIFIED', daterange('2025-01-01', NULL));
  ASSERT (SELECT x.rate FROM fn_applicable_taxes(4, kz, v_day) x WHERE x.tax_type = 'VAT') = 0.03, 'komisyon vergisi';
  BEGIN PERFORM fn_obligation_set(1, kz, FALSE, FALSE, FALSE, FALSE, NULL, 'RETURN', 'NO_INTEREST', v_day, pg_temp.fin(), 'a b!'); RAISE EXCEPTION 'bozuk rejim';
  EXCEPTION WHEN SQLSTATE 'MG071' THEN NULL; END;
  RAISE NOTICE 'PASS 615-a DR-05 kural, tüzel kişiliğin o ülkedeki vergi rejimine göre seçilir; rejime özel kural genel kuraldan önce gelir';
END $$;

-- ---------- Vergi doğum tarihi ----------
DO $$ DECLARE kz BIGINT := pg_temp.j('KZ'); a BIGINT; m BIGINT; c BIGINT; t BIGINT; o BIGINT; v_day DATE := pg_temp.today('KZ'); v_pub DATE; l tax_line; BEGIN
  DELETE FROM entity_jurisdiction_obligation WHERE jurisdiction_id = kz;
  UPDATE tax_rule SET valid_period = daterange('2025-01-01', v_day - 1), tax_point_basis = 'SERVICE' WHERE rule_code = 'T-KZ';
  o := pg_temp.rule('T-KZ', 2, kz, 'VAT', 'LINE', 'ANY', 0.20, 'NET', 'MAGFI', 'STANDARD', daterange(v_day - 1, NULL));
  UPDATE tax_rule SET tax_point_basis = 'SERVICE' WHERE tax_rule_id = o;
  a := pg_temp.adv('KZ', 'B2B'); m := pg_temp.comm('USD'); c := pg_temp.camp(a, 'USD', 1000);
  o := fn_offer_create(c, m, 100, NULL, a);
  UPDATE ad_offer SET status = 'PUBLISHED', post_url = 'https://t.me/x/1', published_at = now() - INTERVAL '3 days' WHERE offer_id = o;
  v_pub := (now() - INTERVAL '3 days') AT TIME ZONE (SELECT time_zone FROM jurisdiction WHERE jurisdiction_id = kz);
  t := fn_offer_pay(o, 'tp-' || o, a);
  SELECT * INTO STRICT l FROM tax_line WHERE transaction_id = t AND tax_type = 'VAT';
  ASSERT l.rate = 0.16 AND l.tax_point_date = v_pub AND (SELECT service_date FROM financial_transaction WHERE transaction_id = t) = v_pub, format('ifa günündeki oran: %s', l);
  -- yayın kaydı olmayan ödemede ifa günü ödeme günüdür
  t := pg_temp.pay(c, m, 100);
  ASSERT (SELECT rate = 0.20 AND tax_point_date = v_day FROM tax_line WHERE transaction_id = t AND tax_type = 'VAT'), 'teklifsiz';
  -- kural ödeme tarihine bağlıysa yeni oran
  UPDATE tax_rule SET tax_point_basis = 'PAYMENT' WHERE rule_code = 'T-KZ';
  o := fn_offer_create(c, m, 100, NULL, a);
  UPDATE ad_offer SET status = 'PUBLISHED', post_url = 'https://t.me/x/2', published_at = now() - INTERVAL '3 days' WHERE offer_id = o;
  t := fn_offer_pay(o, 'tq-' || o, a);
  ASSERT (SELECT rate = 0.20 AND tax_point_date = v_day FROM tax_line WHERE transaction_id = t AND tax_type = 'VAT'), 'ödeme günündeki oran';
  -- ifa gününün vergi dönemi kapalıysa oran değişmez, satır açık döneme yazılır (FR-47)
  UPDATE tax_rule SET tax_point_basis = 'SERVICE' WHERE rule_code = 'T-KZ';
  DELETE FROM accounting_period WHERE legal_entity_id = 1 AND period_type = 'TAX';
  INSERT INTO accounting_period (legal_entity_id, period_type, period, status, closed_by, closed_at) VALUES (1, 'TAX', daterange(v_day - 10, v_day - 1), 'CLOSED', pg_temp.fin(), now());
  o := fn_offer_create(c, m, 100, NULL, a);
  UPDATE ad_offer SET status = 'PUBLISHED', post_url = 'https://t.me/x/3', published_at = now() - INTERVAL '3 days' WHERE offer_id = o;
  t := fn_offer_pay(o, 'tr-' || o, a);
  ASSERT (SELECT rate = 0.16 AND tax_point_date = v_day FROM tax_line WHERE transaction_id = t AND tax_type = 'VAT'), 'kapalı dönem';
  RAISE NOTICE 'PASS 615-b FR-24 oran ve vergi tarihi kuraldaki ölçüte göre: hizmetin ifası, ödeme; kapalı dönemde açık döneme yazılır';
END $$;

-- ---------- Dönemsel vergiler ----------
DO $$ DECLARE tr BIGINT := pg_temp.j('TR'); a BIGINT; m BIGINT; c BIGINT; e2 BIGINT; b1 NUMERIC; b2 NUMERIC; v_day DATE := fn_entity_today(1); v RECORD; v_prof NUMERIC; BEGIN
  BEGIN
    INSERT INTO tax_rule (rule_code, version, jurisdiction_id, tax_type, tax_class, rate, base_method, liable_party, place_of_supply_basis, valid_period)
    SELECT 'T-DHV2', 1, tr, 'DST', 'PERIODIC', rate, 'PERIOD_REVENUE', 'MAGFI', 'ADVERTISER_COUNTRY', valid_period FROM tax_rule
     WHERE jurisdiction_id = tr AND tax_type = 'DST' AND tax_class = 'PERIODIC' AND valid_period @> v_day;
    RAISE EXCEPTION 'hizmetin yeri farklı ikinci DHV kuralı eklendi';
  EXCEPTION WHEN exclusion_violation THEN NULL; END;
  RAISE NOTICE 'PASS 615-c aynı dönemsel verginin çakışan ikinci kuralı, hizmetin yeri farklı olsa da reddedilir';

  -- tüzel kişilik bazında: ikinci tüzel kişiliğin faturası ayrı satır, ayrı eşik
  INSERT INTO legal_entity (legal_name, tax_number, registration_country_id, functional_currency) VALUES ('Magfi İkinci A.Ş.', '9999999999', tr, 'TRY') RETURNING legal_entity_id INTO e2;
  INSERT INTO invoice_series (legal_entity_id, jurisdiction_id, document_kind, prefix) VALUES (e2, tr, 'INVOICE', 'IKI');
  a := pg_temp.adv('TR', 'B2B'); m := pg_temp.comm('TRY'); c := pg_temp.camp(a, 'TRY', 10000);
  SELECT COALESCE(sum(revenue), 0) INTO b1 FROM v_periodic_tax WHERE tax_type = 'DST' AND iso_country_code = 'TR' AND legal_entity_id = 1;
  PERFORM pg_temp.pay(c, m, 1000);
  PERFORM fn_entity_rule_set('BILLING', tr, NULL, NULL, 'TRY', NULL, e2, v_day, pg_temp.fin(), 'test');
  PERFORM pg_temp.pay(c, m, 2000);
  SELECT COALESCE(sum(revenue), 0) INTO b2 FROM v_periodic_tax WHERE tax_type = 'DST' AND iso_country_code = 'TR' AND legal_entity_id = 1;
  ASSERT b2 - b1 = 125, format('birinci: %s', b2 - b1);
  ASSERT (SELECT sum(revenue) FROM v_periodic_tax WHERE tax_type = 'DST' AND legal_entity_id = e2) = 250, 'ikinci tüzel kişilik';
  RAISE NOTICE 'PASS 615-d FR-25 dönemsel vergi hasılatı faturayı kesen tüzel kişilik bazında hesaplanır';

  -- kurumlar vergisi: birikimli kazanç; eşik ve zarar
  INSERT INTO tax_rule (rule_code, version, jurisdiction_id, tax_type, tax_class, rate, base_method, liable_party, place_of_supply_basis, valid_period)
  VALUES ('T-KV', 1, tr, 'CIT', 'PERIODIC', 0.25, 'PERIOD_PROFIT', 'MAGFI', 'ENTITY_COUNTRY', daterange('2020-01-01', NULL));
  FOR v IN SELECT p.*, x.profit AS ledger FROM v_periodic_tax p JOIN v_entity_profit x USING (legal_entity_id, period_month) WHERE p.tax_type = 'CIT' LOOP
    ASSERT v.revenue = round(v.ledger, 2), 'matrah = defterdeki kazanç';
  END LOOP;
  SELECT sum(tax_amount) AS tax, max(year_to_date) FILTER (WHERE period_month = date_trunc('month', v_day)) AS ytd INTO v FROM v_periodic_tax
   WHERE tax_type = 'CIT' AND legal_entity_id = 1 AND date_part('year', period_month) = date_part('year', v_day);
  ASSERT v.ytd IS NOT NULL AND v.tax = round(greatest(v.ytd, 0) * 0.25, 2), v::TEXT;
  ASSERT NOT EXISTS (SELECT 1 FROM tax_line WHERE tax_type IN ('CIT','DST')), 'işlem satırına yansımaz';
  UPDATE tax_rule SET threshold_amount = 1000000000 WHERE rule_code = 'T-KV';
  ASSERT (SELECT bool_and(tax_amount = 0 AND NOT is_due) FROM v_periodic_tax WHERE tax_type = 'CIT'), 'eşik altında vergi yok';
  BEGIN INSERT INTO tax_rule (rule_code, version, jurisdiction_id, tax_type, tax_class, rate, base_method, liable_party, valid_period)
        VALUES ('T-KV', 2, tr, 'CIT', 'LINE', 0.25, 'PERIOD_PROFIT', 'MAGFI', daterange('2019-01-01', '2020-01-01')); RAISE EXCEPTION 'işlem vergisinde kazanç matrahı';
  EXCEPTION WHEN check_violation THEN NULL; END;
  RAISE NOTICE 'PASS 615-e FR-25 kurumlar vergisi tüzel kişiliğin yılbaşından biriken kazancından, eşik altında 0; işlem satırına yansımaz';
END $$;
SET CONSTRAINTS ALL IMMEDIATE;
ROLLBACK;
