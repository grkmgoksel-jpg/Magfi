-- FR-22, FR-27: reklamveren faturası, matrah yöntemi, gömülü vergi ve müşterinin kestiği stopaj (migration 600; S2, S3, S4, S5, S20, S27).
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

-- ---------- S2, S20(a), S27: Brezilya ----------
DO $$ DECLARE br BIGINT := pg_temp.j('BR'); v_ent BIGINT; sp BIGINT; m1 BIGINT; m2 BIGINT; a BIGINT; c BIGINT; m BIGINT; t0 BIGINT; ta BIGINT; tb BIGINT; t BIGINT;
              i invoice; i2 invoice; n credit_note; v_before TEXT; d JSONB; e NUMERIC; v_day DATE := pg_temp.today('BR'); q RECORD; BEGIN
  a := pg_temp.adv('BR', 'B2B'); m := pg_temp.comm('BRL'); c := pg_temp.camp(a, 'BRL', 60000);
  -- kural yokken eski davranış: komisyon faturası sahibe, bütçeden harcama kadar
  t0 := pg_temp.pay(c, m, 1000);
  i := pg_temp.inv(t0);
  ASSERT i.gross_amount = 150 AND i.counterparty_id <> a AND NOT (SELECT advertiser_billed FROM financial_transaction WHERE transaction_id = t0), 'kural yok';
  RAISE NOTICE 'PASS 600-a kural yoksa fatura topluluk sahibine komisyon için kesilir';

  INSERT INTO legal_entity (legal_name, tax_number, registration_country_id, functional_currency) VALUES ('Magfi Brasil', '11222333000181', br, 'BRL')
  RETURNING legal_entity_id INTO v_ent;
  INSERT INTO invoice_series (legal_entity_id, jurisdiction_id, document_kind, prefix) VALUES (v_ent, br, 'INVOICE', 'BRF');
  PERFORM fn_entity_rule_set('BILLING', br, NULL, NULL, NULL, NULL, v_ent, fn_entity_today(1), pg_temp.fin(), 'Brezilya satışları');
  INSERT INTO jurisdiction (iso_country_code, subdivision_code, name, level, parent_jurisdiction_id, time_zone, reporting_currency, residency_region)
  VALUES ('BR', 'T-ST', 'Test eyaleti', 'STATE', br, 'America/Sao_Paulo', 'BRL', 'BR') RETURNING jurisdiction_id INTO sp;
  INSERT INTO jurisdiction (iso_country_code, subdivision_code, name, level, parent_jurisdiction_id, time_zone, reporting_currency, residency_region)
  VALUES ('BR', 'T-M1', 'M1', 'MUNICIPALITY', sp, 'America/Sao_Paulo', 'BRL', 'BR') RETURNING jurisdiction_id INTO m1;
  INSERT INTO jurisdiction (iso_country_code, subdivision_code, name, level, parent_jurisdiction_id, time_zone, reporting_currency, residency_region)
  VALUES ('BR', 'T-M2', 'M2', 'MUNICIPALITY', sp, 'America/Sao_Paulo', 'BRL', 'BR') RETURNING jurisdiction_id INTO m2;
  INSERT INTO entity_jurisdiction_obligation (legal_entity_id, jurisdiction_id, registration_status, valid_period) VALUES (v_ent, m2, 'REGISTERED', daterange('2025-01-01', NULL));
  PERFORM pg_temp.rule('T-M1', 1, m1, 'ISS', 'LINE', 'ANY', 0.02, 'INCLUDING_ISS', 'MAGFI', 'STANDARD', daterange('2025-01-01', NULL));
  PERFORM pg_temp.rule('T-M2', 1, m2, 'ISS', 'LINE', 'ANY', 0.03, 'INCLUDING_ISS', 'MAGFI', 'STANDARD', daterange('2025-01-01', NULL));
  PERFORM pg_temp.rule('T-PIS', 1, br, 'PIS', 'EMBEDDED', 'ANY', 0.0165, 'INCLUDING_ISS', 'MAGFI', 'STANDARD', daterange('2025-01-01', NULL));
  PERFORM pg_temp.rule('T-COF', 1, br, 'COFINS', 'EMBEDDED', 'ANY', 0.076, 'INCLUDING_ISS', 'MAGFI', 'STANDARD', daterange('2025-01-01', NULL));

  -- R-a: ISS matraha dahil
  SELECT balance INTO e FROM escrow_account WHERE campaign_id = c;
  ta := pg_temp.pay(c, m, 10000);
  ASSERT pg_temp.lines(ta) = 'COFINS:EMBEDDED:10000:760:MAGFI ISS:LINE:10000:300:MAGFI PIS:EMBEDDED:10000:165:MAGFI', pg_temp.lines(ta);
  i := pg_temp.inv(ta);
  ASSERT (i.counterparty_id, i.legal_entity_id, i.net_amount, i.tax_amount, i.gross_amount) = (a, v_ent, 9700, 300, 10000), format('fatura: %s', i);
  ASSERT (SELECT balance FROM escrow_account WHERE campaign_id = c) = e - 10000, 'fiyata dahil vergi bütçeden ayrıca alınmaz';
  ASSERT pg_temp.acc(ta, 'COMMISSION_INCOME') = 1500 AND pg_temp.acc(ta, 'TAX_PAYABLE') = 1225 AND pg_temp.acc(ta, 'SALES_TAX_EXPENSE') = -1225
     AND pg_temp.acc(ta, 'WALLET_AVAILABLE') = 8500, 'defter';
  ASSERT (SELECT bool_and(l.jurisdiction_id = CASE l.tax_type WHEN 'ISS' THEN m2 ELSE br END AND l.tax_amount_local = l.tax_amount AND l.local_currency_code = 'BRL')
            FROM tax_line l WHERE transaction_id = ta AND tax_type <> 'WHT'), 'yargı alanı ve yerel tutar';
  SELECT * INTO q FROM financial_transaction WHERE transaction_id = ta;
  ASSERT (q.place_of_supply_id, q.advertiser_country_id, q.advertiser_status, q.billing_entity_id) = (br, br, 'B2B', v_ent), 'bağlantı noktaları';
  v_before := pg_temp.lines(ta);
  RAISE NOTICE 'PASS 600-b S2 R-a: ISS 300, PIS 165, COFINS 760; fatura reklamverene, gömülü vergi faturada yok';

  -- R-b: ISS matrahtan hariç; yeni sürüm bugünden geçerli
  UPDATE tax_rule SET valid_period = daterange('2025-01-01', v_day) WHERE rule_code IN ('T-PIS', 'T-COF');
  PERFORM pg_temp.rule('T-PIS', 2, br, 'PIS', 'EMBEDDED', 'ANY', 0.0165, 'EXCLUDING_ISS', 'MAGFI', 'STANDARD', daterange(v_day, NULL));
  PERFORM pg_temp.rule('T-COF', 2, br, 'COFINS', 'EMBEDDED', 'ANY', 0.076, 'EXCLUDING_ISS', 'MAGFI', 'STANDARD', daterange(v_day, NULL));
  tb := pg_temp.pay(c, m, 10000);
  ASSERT pg_temp.lines(tb) = 'COFINS:EMBEDDED:9700:737.2:MAGFI ISS:LINE:10000:300:MAGFI PIS:EMBEDDED:9700:160.05:MAGFI', pg_temp.lines(tb);
  i2 := pg_temp.inv(tb);
  ASSERT i2.invoice_series_id = i.invoice_series_id AND i2.invoice_no = i.invoice_no + 1, 'sıradaki numara';
  ASSERT pg_temp.lines(ta) = v_before AND (SELECT count(DISTINCT tax_rule_id) FROM tax_line WHERE transaction_id IN (ta, tb) AND tax_type = 'PIS') = 2, 'geçmiş değişmez';
  RAISE NOTICE 'PASS 600-c S2 R-b: matrah 9.700, PIS 160,05, COFINS 737,20; önceki işlem değişmez, fatura numarası sıradaki';

  -- e-belge verisi: bedel 10.000, gömülü vergi sınıfıyla
  d := fn_edocument_data('INVOICE', i2.invoice_id, br);
  ASSERT (d ->> 'net')::NUMERIC + (d ->> 'tax')::NUMERIC = 10000 AND (d -> 'local' ->> 'tax')::NUMERIC = 300
     AND (SELECT count(*) FROM jsonb_array_elements(d -> 'taxes') x WHERE x ->> 'class' = 'EMBEDDED') = 2, d::TEXT;

  -- S20(a): 10.000'in 2.000'i düzeltilir
  SELECT balance INTO e FROM escrow_account WHERE campaign_id = c;
  PERFORM fn_payout_correct(ta, 2000, 'Kampanya iptali', pg_temp.fin());
  SELECT * INTO STRICT n FROM credit_note WHERE original_invoice_id = i.invoice_id;
  ASSERT n.net_amount + n.tax_amount = 2000 AND n.tax_amount = 60, format('düzeltme belgesi: %s', n);
  ASSERT (SELECT sum(tax_amount) FROM tax_line WHERE transaction_id = ta AND tax_type = 'ISS') = 240
     AND pg_temp.acc(ta, 'SALES_TAX_EXPENSE') = -980 AND (SELECT balance FROM escrow_account WHERE campaign_id = c) = e + 2000, 'ters kayıt';
  ASSERT (pg_temp.inv(ta)).gross_amount = 10000, 'özgün fatura değişmez';
  PERFORM fn_payout_correct(ta, 8000, 'Kalanı da iptal', pg_temp.fin());
  ASSERT (SELECT sum(net_amount) = 9700 AND sum(tax_amount) = 300 FROM credit_note WHERE original_invoice_id = i.invoice_id)
     AND pg_temp.acc(ta, 'TAX_PAYABLE') = 0 AND pg_temp.acc(ta, 'SALES_TAX_EXPENSE') = 0 AND pg_temp.acc(ta, 'COMMISSION_INCOME') = 0, 'parçalar tam kapanır';
  RAISE NOTICE 'PASS 600-d S20(a): düzeltme belgesi 2.000, ISS 60; parçalar kuruşu kuruşuna kapanır';

  -- S27: ISS M2'nin kuralından; Türkiye DHV hasılatı harcamanın gösterim payı
  UPDATE tax_rule SET rate = 0.05 WHERE rule_code = 'T-M2';
  UPDATE tax_rule SET place_of_supply_basis = 'IMPRESSION_COUNTRY' WHERE jurisdiction_id = pg_temp.j('TR') AND tax_type = 'DST' AND tax_class = 'PERIODIC';
  INSERT INTO fx_rate (base_currency, quote_currency, rate, rate_type, fx_provider_id, valid_from)
  SELECT 'BRL', 'TRY', 7, 'BUY', fx_provider_id, now() - INTERVAL '1 minute' FROM fx_provider ORDER BY fx_provider_id LIMIT 1;
  SELECT COALESCE(sum(revenue), 0) INTO e FROM v_periodic_tax WHERE iso_country_code = 'TR';
  c := pg_temp.camp(a, 'BRL', 5000);
  t := pg_temp.pay(c, m, 1000);
  ASSERT (SELECT tax_amount = 50 AND jurisdiction_id = m2 FROM tax_line WHERE transaction_id = t AND tax_type = 'ISS'), 'M2 kuralı';
  PERFORM fn_impressions_set(c, m, jsonb_build_array(jsonb_build_object('country', pg_temp.j('TR'), 'count', 600), jsonb_build_object('country', br, 'count', 400)), pg_temp.fin());
  ASSERT (SELECT sum(revenue) FROM v_periodic_tax WHERE iso_country_code = 'TR') - e = 600 * 7, format('DHV hasılatı: %s', (SELECT sum(revenue) FROM v_periodic_tax WHERE iso_country_code = 'TR') - e);
  RAISE NOTICE 'PASS 600-e S27: ISS M2 kuralından 50; DHV hasılatı harcamanın %%60''ı (ISS düşülmeden)';
END $$;

-- ---------- S5: Suudi Arabistan, müşterinin kestiği stopaj ----------
DO $$ DECLARE sa BIGINT := pg_temp.j('SA'); a BIGINT; c BIGINT; m BIGINT; t BIGINT; i invoice; w RECORD; v_day DATE := pg_temp.today('SA'); v_n INT; v_ent BIGINT; BEGIN
  PERFORM pg_temp.rule('T-SA-WHT', 1, sa, 'WHT', 'LINE', 'B2B', 0.05, 'NET', 'CUSTOMER', 'STANDARD', daterange('2025-01-01', NULL));
  PERFORM pg_temp.rule('T-SA-VAT', 1, sa, 'VAT', 'LINE', 'B2B', 0, 'NET', 'CUSTOMER', 'REVERSE_CHARGE', daterange('2025-01-01', NULL));
  a := pg_temp.adv('SA', 'B2B'); c := pg_temp.camp(a, 'SAR', 10000); m := pg_temp.comm('SAR');
  t := pg_temp.pay(c, m, 10000);
  ASSERT pg_temp.lines(t) LIKE '%VAT:LINE:10000:0:CUSTOMER WHT:LINE:10000:500:CUSTOMER%', pg_temp.lines(t);
  i := pg_temp.inv(t);
  ASSERT (i.counterparty_id, i.net_amount, i.tax_amount, i.gross_amount) = (a, 10000, 0, 10000), format('fatura: %s', i);
  ASSERT pg_temp.acc(t, 'ESCROW') = -9500 AND pg_temp.acc(t, 'TAX_RECEIVABLE') = -500 AND (SELECT balance FROM escrow_account WHERE campaign_id = c) = 500, 'net tahsilat 9.500';
  SELECT * INTO STRICT w FROM withholding_certificate WHERE community_owner_id = a;
  ASSERT (w.status, w.tax_amount, w.currency_code) = ('EXPECTED', 500, 'SAR'), 'beklenen belge';
  RAISE NOTICE 'PASS 600-f S5: stopaj 500 (sorumlu müşteri), net tahsilat 9.500, KDV %%0 (sorumlu müşteri), belge beklenir';

  UPDATE withholding_certificate SET expected_by = current_date - 1 WHERE community_owner_id = a;
  PERFORM fn_wht_mark_overdue();
  ASSERT EXISTS (SELECT 1 FROM notification WHERE crm_account_id = a AND template_code = 'WHT_CERT_MISSING'), 'reklamverene eksik belge bildirimi';
  -- kısmi düzeltme beklenen tutarı ve alacağı azaltır
  PERFORM fn_payout_correct(t, 2000, 'Kısmi iptal', pg_temp.fin());
  ASSERT (SELECT tax_amount FROM withholding_certificate WHERE community_owner_id = a) = 400 AND pg_temp.acc(t, 'TAX_RECEIVABLE') = -400
     AND (SELECT balance FROM escrow_account WHERE campaign_id = c) = 500 + 1900, 'düzeltme';
  v_n := fn_wht_record_certificate(a, w.period_month, 'SAR', 'ZATCA-1', current_date, pg_temp.fin());
  ASSERT v_n = 1 AND EXISTS (SELECT 1 FROM notification WHERE crm_account_id = a AND template_code = 'WHT_CERT_RECEIVED'), 'belge alındı';
  RAISE NOTICE 'PASS 600-g FR-50: belge reklamverenden beklenir, gecikince ve alınınca ona bildirilir; düzeltme alacağı azaltır';

  -- Suudi tüzel kişiliği yurt içi satıcıdır: müşteri stopaj kesmez
  INSERT INTO legal_entity (legal_name, tax_number, registration_country_id, functional_currency) VALUES ('Magfi KSA', '300000000000003', sa, 'SAR')
  RETURNING legal_entity_id INTO v_ent;
  ASSERT (SELECT array_agg(r.tax_type) FROM fn_sale_rules(a, v_ent, v_day) r) = ARRAY['VAT'], 'yurt içi satışta stopaj yok';
END $$;

-- ---------- S3: Romanya ----------
DO $$ DECLARE ro BIGINT := pg_temp.j('RO'); a1 BIGINT; a2 BIGINT; m BIGINT; c1 BIGINT; c2 BIGINT; t1 BIGINT; t2 BIGINT; o BIGINT; v_seen BOOLEAN; BEGIN
  PERFORM pg_temp.rule('T-RO', 1, ro, 'VAT', 'LINE', 'ANY', 0.21, 'NET', 'MAGFI', 'STANDARD', daterange('2025-01-01', NULL));
  PERFORM pg_temp.rule('T-RO-RC', 1, ro, 'VAT', 'LINE', 'B2B', 0, 'NET', 'CUSTOMER', 'REVERSE_CHARGE', daterange('2025-01-01', NULL));
  INSERT INTO fx_rate (base_currency, quote_currency, rate, rate_type, fx_provider_id, valid_from)
  SELECT 'EUR', 'RON', 5, 'BUY', fx_provider_id, now() - INTERVAL '1 minute' FROM fx_provider ORDER BY fx_provider_id LIMIT 1;
  m := pg_temp.comm('EUR');
  a1 := pg_temp.adv('RO', 'B2B'); PERFORM fn_tax_id_record(a1, 'RO14399840', 'VIES', 'VALID', 'ref'); PERFORM fn_tax_id_record(a1, 'RO14399840', 'VIES', 'UNAVAILABLE', NULL);
  a2 := pg_temp.adv('RO', 'B2B');
  c1 := pg_temp.camp(a1, 'EUR', 1000); c2 := pg_temp.camp(a2, 'EUR', 1210);
  t1 := pg_temp.pay(c1, m, 1000); t2 := pg_temp.pay(c2, m, 1000);
  ASSERT pg_temp.lines(t1) LIKE 'VAT:LINE:1000:0:CUSTOMER%' AND pg_temp.lines(t2) LIKE 'VAT:LINE:1000:210:MAGFI%', pg_temp.lines(t1) || ' / ' || pg_temp.lines(t2);
  ASSERT (pg_temp.inv(t2)).gross_amount = 1210 AND (SELECT balance FROM escrow_account WHERE campaign_id = c2) = 0 AND pg_temp.acc(t2, 'SALES_TAX_EXPENSE') = 0,
         'fiyata eklenen KDV bütçeden alınır';
  ASSERT (SELECT tax_amount_local = 1050 AND local_currency_code = 'RON' AND fx_rate_id IS NOT NULL FROM tax_line WHERE transaction_id = t2 AND tax_type = 'VAT'), 'FR-26 yerel tutar';
  SELECT (crm_account_id, customer_status) = (a1, 'B2B') INTO v_seen FROM v_eu_b2b_reverse_charge WHERE transaction_id = t1;
  ASSERT v_seen, 'AB B2B raporu';
  RAISE NOTICE 'PASS 600-h S3: doğrulanmış müşteride ters yükümlülük, diğerinde %%21 KDV 210 EUR; AB B2B raporunda müşteri reklamveren';

  -- teklif, vergisiyle birlikte ayrılır; bütçe vergiyi karşılamıyorsa MG014
  c2 := pg_temp.camp(a2, 'EUR', 1200);
  BEGIN PERFORM fn_offer_create(c2, m, 1000, NULL, a2); RAISE EXCEPTION 'vergisi karşılanmayan teklif kabul edildi';
  EXCEPTION WHEN SQLSTATE 'MG014' THEN NULL; END;
  BEGIN PERFORM pg_temp.pay(c2, m, 1000); RAISE EXCEPTION 'vergisi karşılanmayan ödeme yapıldı';
  EXCEPTION WHEN SQLSTATE 'MG014' THEN NULL; END;
  PERFORM fn_offer_create(c2, m, 900, NULL, a2);
  ASSERT fn_campaign_committed(c2) = 1089, 'ayrılan tutar vergi dahil';
  RAISE NOTICE 'PASS 600-i teklif bütçeden vergisiyle ayrılır; yetmeyen bütçe MG014';
END $$;

-- ---------- S4: Kazakistan, kayıtla devreye giren KDV ----------
DO $$ DECLARE kz BIGINT := pg_temp.j('KZ'); a BIGINT; c BIGINT; m BIGINT; t1 BIGINT; t2 BIGINT; v_ob BIGINT; v_n INT; BEGIN
  DELETE FROM entity_jurisdiction_obligation WHERE legal_entity_id = 1 AND jurisdiction_id = kz;
  INSERT INTO entity_jurisdiction_obligation (legal_entity_id, jurisdiction_id, registration_trigger, registration_deadline, registration_status, valid_period)
  VALUES (1, kz, 'FIRST_B2C_PAYMENT', INTERVAL '1 month', 'NOT_REGISTERED', daterange('2025-01-01', NULL)) RETURNING obligation_id INTO v_ob;
  PERFORM pg_temp.rule('T-KZ', 1, kz, 'VAT', 'LINE', 'ANY', 0.16, 'NET', 'MAGFI', 'STANDARD', daterange('2025-01-01', NULL), TRUE);
  a := pg_temp.adv('KZ', 'B2C'); c := pg_temp.camp(a, 'KZT', 100000); m := pg_temp.comm('KZT');
  t1 := pg_temp.pay(c, m, 10000);
  ASSERT COALESCE(pg_temp.lines(t1), '') NOT LIKE '%VAT%' AND (pg_temp.inv(t1)).counterparty_id = a, 'kayıttan önce KDV yok';
  ASSERT (SELECT registration_status = 'PENDING' AND registration_due_on IS NOT NULL FROM entity_jurisdiction_obligation WHERE obligation_id = v_ob), 'ilk bireysel ödeme uyarısı';
  v_n := fn_registration_record(v_ob, fn_entity_today(1), pg_temp.fin());
  ASSERT v_n = 1 AND (SELECT tax_amount = 1600 AND is_correction FROM tax_line WHERE transaction_id = t1 AND tax_type = 'VAT') AND pg_temp.acc(t1, 'SALES_TAX_EXPENSE') = -1600,
         'geriye dönük düzeltme';
  t2 := pg_temp.pay(c, m, 10000);
  ASSERT pg_temp.lines(t2) LIKE '%VAT:LINE:10000:1600:MAGFI%' AND (pg_temp.inv(t2)).gross_amount = 11600, pg_temp.lines(t2);
  RAISE NOTICE 'PASS 600-j S4: ilk bireysel ödeme uyarı açar; kayıttan sonra %%16 KDV, geçmiş ödeme düzeltme satırıyla';
END $$;

-- ---------- Ters ibraz, tam ters kayıt, sahibin stopajı ----------
DO $$ DECLARE sa BIGINT := pg_temp.j('SA'); a BIGINT; m BIGINT; c BIGINT; t BIGINT; v_top BIGINT; v_cb BIGINT; je BIGINT; r BIGINT; BEGIN
  -- stopaj komisyondan büyük: fark eksiye döner, yevmiye yine denk olmalı
  UPDATE tax_rule SET rate = 0.20 WHERE rule_code = 'T-SA-WHT';
  a := pg_temp.adv('SA', 'B2B'); m := pg_temp.comm('SAR'); c := pg_temp.camp(a, 'SAR', 1000);
  t := pg_temp.pay(c, m, 1000);
  ASSERT pg_temp.acc(t, 'ESCROW') = -800, 'net 800';
  SELECT p.topup_id INTO v_top FROM topup p JOIN wallet w USING (wallet_id) WHERE w.crm_account_id = a;
  v_cb := fn_topup_chargeback(v_top, NULL, 'Kart sahibi itirazı', pg_temp.fin());
  PERFORM fn_chargeback_resolve(v_cb, FALSE, 'Kaybedildi', pg_temp.fin());
  ASSERT pg_temp.acc(t, 'TAX_RECEIVABLE') = 0 AND pg_temp.acc(t, 'COMMISSION_INCOME') = 0
     AND (SELECT status FROM withholding_certificate WHERE community_owner_id = a) = 'CANCELLED', 'ters ibraz';
  -- tam ters kayıt; sahibin stopajı reklamveren faturasından etkilenmez
  UPDATE entity_jurisdiction_obligation SET is_withholding_agent = TRUE WHERE jurisdiction_id = pg_temp.j('TR') AND legal_entity_id = 1;
  m := pg_temp.comm('SAR', 'B2C'); c := pg_temp.camp(a, 'SAR', 1000);
  t := pg_temp.pay(c, m, 1000);
  ASSERT (SELECT withholding_amount FROM financial_transaction WHERE transaction_id = t) = 127.5
     AND (SELECT count(DISTINCT liable_party) FROM tax_line WHERE transaction_id = t AND tax_type = 'WHT') = 2, 'iki taraflı stopaj: ' || pg_temp.lines(t);
  SELECT journal_entry_id INTO je FROM journal_entry WHERE source_transaction_id = t;
  CALL sp_reverse_journal_entry(je, pg_temp.fin(), 'Tam iptal', r);
  ASSERT (SELECT balance FROM escrow_account WHERE campaign_id = c) = 1000 AND (SELECT sum(tax_amount) FROM tax_line WHERE transaction_id = t) = 0
     AND (SELECT sum(net_amount) FROM credit_note WHERE original_invoice_id = (pg_temp.inv(t)).invoice_id) = 1000, 'tam ters kayıt';
  ASSERT (SELECT count(*) FROM v_recon_wallet_ledger) + (SELECT count(*) FROM v_recon_journal_balance) = 0, 'mutabakat';
  RAISE NOTICE 'PASS 600-k ters ibraz ve tam ters kayıt satış vergisini ve müşteri stopajını kapatır; mutabakat temiz';
END $$;

-- ---------- Fiyata eklenen ISS, kural denetimi ----------
DO $$ DECLARE mx BIGINT := pg_temp.j('MX'); a BIGINT; c BIGINT; s RECORD; BEGIN
  a := pg_temp.adv('MX', 'B2B'); c := pg_temp.camp(a, 'MXN', 1000);
  PERFORM pg_temp.rule('T-MX-ISS', 1, mx, 'ISS', 'LINE', 'ANY', 0.05, 'NET', 'MAGFI', 'STANDARD', daterange('2025-01-01', NULL));
  PERFORM pg_temp.rule('T-MX-PIS', 1, mx, 'PIS', 'EMBEDDED', 'ANY', 0.10, 'INCLUDING_ISS', 'MAGFI', 'STANDARD', daterange('2025-01-01', NULL));
  SELECT * INTO s FROM fn_sale_quote(c, NULL, 100);
  ASSERT (s.added, s.included, s.embedded, s.charge, s.net) = (5, 0, 10.5, 105, 100), s::TEXT;
  -- NFR-02: fatura düzeyinde yuvarlama. 33,33'ün %5,05'i ve %5,05'i ayrı ayrı 1,68 + 1,68; toplamda 3,37
  UPDATE tax_rule SET rate = 0.0505, rounding_level = 'INVOICE' WHERE rule_code = 'T-MX-ISS';
  INSERT INTO tax_rule (rule_code, version, jurisdiction_id, tax_type, tax_class, rate, liable_party, place_of_supply_basis, rounding_level, valid_period)
  VALUES ('T-MX-VAT', 1, mx, 'VAT', 'LINE', 0.0505, 'MAGFI', 'ADVERTISER_COUNTRY', 'INVOICE', daterange('2025-01-01', NULL));
  SELECT * INTO s FROM fn_sale_quote(c, NULL, 33.33);
  ASSERT s.added = round(33.33 * 0.0505 * 2, 2) AND s.added <> 2 * round(33.33 * 0.0505, 2)
     AND s.added = (SELECT sum((x ->> 'amount')::NUMERIC) FROM jsonb_array_elements(s.taxes) x WHERE x ->> 'tax_class' = 'LINE'), s::TEXT;
  BEGIN UPDATE tax_rule SET place_of_supply_basis = 'COMMUNITY_COUNTRY' WHERE rule_code = 'T-MX-PIS'; RAISE EXCEPTION 'gömülü vergi komisyona bağlandı';
  EXCEPTION WHEN check_violation THEN NULL; END;
  BEGIN PERFORM pg_temp.rule('T-X', 1, mx, 'WHT', 'LINE', 'ANY', 0.1, 'NET', 'MAGFI', 'STANDARD', daterange('2025-01-01', NULL)); RAISE EXCEPTION 'satışta Magfi stopajı';
  EXCEPTION WHEN check_violation THEN NULL; END;
  RAISE NOTICE 'PASS 600-l fiyata eklenen ISS matraha girer, fatura düzeyinde yuvarlama satırlarla tutar, geçersiz kural reddedilir';
END $$;
SET CONSTRAINTS ALL IMMEDIATE;
ROLLBACK;
