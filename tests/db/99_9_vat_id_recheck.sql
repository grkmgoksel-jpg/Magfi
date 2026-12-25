-- FR-29, FR-49, S3: VIES kesintisi, doğrulama kuyruğu ve "geçerli" sonucundan sonra KDV düzeltmesi (migration 620).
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

-- İşlemin bütün kayıtları dengeli ve cüzdan/emanet bakiyeleri defterle aynı
CREATE FUNCTION pg_temp.sane(p_txn BIGINT, p_label TEXT) RETURNS VOID LANGUAGE plpgsql SET search_path = magfi, public AS $$
BEGIN
  ASSERT NOT EXISTS (SELECT 1 FROM ledger_line l JOIN journal_entry j USING (journal_entry_id) WHERE j.source_transaction_id = p_txn
                      GROUP BY j.journal_entry_id, l.currency_code HAVING sum(l.debit) <> sum(l.credit)), p_label || ': yevmiye dengesiz';
  ASSERT NOT EXISTS (SELECT 1 FROM wallet w JOIN financial_transaction f ON w.crm_account_id IN (f.advertiser_id, f.community_owner_id) WHERE f.transaction_id = p_txn
                      AND w.available_balance <> (SELECT COALESCE(sum(credit - debit), 0) FROM ledger_line WHERE account_id = w.available_account_id)), p_label || ': cüzdan ≠ defter';
  ASSERT NOT EXISTS (SELECT 1 FROM escrow_account e JOIN financial_transaction f USING (campaign_id) WHERE f.transaction_id = p_txn
                      AND e.balance <> (SELECT COALESCE(sum(credit - debit), 0) FROM ledger_line WHERE account_id = e.account_id)), p_label || ': emanet ≠ defter';
END $$;
CREATE FUNCTION pg_temp.vat(p_txn BIGINT) RETURNS NUMERIC LANGUAGE sql AS $$
  SELECT COALESCE(sum(tax_amount), 0) FROM magfi.tax_line WHERE transaction_id = p_txn AND tax_type = 'VAT' $$;
CREATE FUNCTION pg_temp.open_invoice(p_txn BIGINT) RETURNS magfi.invoice LANGUAGE sql AS $$
  SELECT i FROM magfi.invoice i JOIN magfi.invoice_line l USING (invoice_id) WHERE l.transaction_id = p_txn AND i.document_type = 'INVOICE'
   ORDER BY i.invoice_id DESC LIMIT 1 $$;
CREATE FUNCTION pg_temp.doc(p_txn BIGINT) RETURNS NUMERIC LANGUAGE sql AS $$   -- faturalar − düzeltme belgeleri (vergi)
  SELECT sum(i.tax_amount - COALESCE((SELECT sum(c.tax_amount) FROM magfi.credit_note c WHERE c.original_invoice_id = i.invoice_id), 0))
    FROM magfi.invoice i JOIN magfi.invoice_line l USING (invoice_id) WHERE l.transaction_id = p_txn AND i.document_type = 'INVOICE' $$;

SELECT pg_temp.rule('T-RO', 1, pg_temp.j('RO'), 'VAT', 'LINE', 'ANY', 0.21, 'NET', 'MAGFI', 'STANDARD', daterange('2025-01-01', NULL));
SELECT pg_temp.rule('T-RO-RC', 1, pg_temp.j('RO'), 'VAT', 'LINE', 'B2B', 0, 'NET', 'CUSTOMER', 'REVERSE_CHARGE', daterange('2025-01-01', NULL));
INSERT INTO fx_rate (base_currency, quote_currency, rate, rate_type, fx_provider_id, valid_from)
SELECT x.b, x.q, x.r, 'BUY', fx_provider_id, now() - INTERVAL '1 minute' FROM fx_provider, (VALUES ('EUR','RON',5), ('EUR','TRY',50), ('USD','KZT',500)) x(b, q, r) WHERE provider_code = 'TCMB';

DO $$ DECLARE a BIGINT; a0 BIGINT; m BIGINT; c BIGINT; t BIGINT; t0 BIGINT; i invoice; n credit_note; d JSONB; v_je BIGINT; v_rev BIGINT; BEGIN
  m := pg_temp.comm('EUR');
  -- servis kapalıyken numara: harcama durmaz, %21 kesilir, doğrulama kuyruğa girer
  a := pg_temp.adv('RO', 'B2B'); PERFORM fn_tax_id_record(a, 'RO14399840', 'VIES', 'UNAVAILABLE', NULL);
  ASSERT (SELECT attempts = 1 AND next_attempt_at > now() FROM tax_id_check_queue WHERE crm_account_id = a), 'kuyruk';
  ASSERT NOT EXISTS (SELECT 1 FROM fn_tax_id_due(50) x WHERE x.crm_account_id = a), 'bekleme süresi dolmadan sorulmaz';
  UPDATE tax_id_check_queue SET next_attempt_at = now() - INTERVAL '1 second' WHERE crm_account_id = a;
  ASSERT EXISTS (SELECT 1 FROM fn_tax_id_due(50) x WHERE x.crm_account_id = a AND x.country = 'RO'), 'sırası gelen';
  c := pg_temp.camp(a, 'EUR', 5000); t := pg_temp.pay(c, m, 1000);
  ASSERT pg_temp.vat(t) = 210, 'standart KDV';
  PERFORM fn_tax_id_record(a, 'RO14399840', 'VIES', 'UNAVAILABLE', NULL);
  ASSERT (SELECT attempts FROM tax_id_check_queue WHERE crm_account_id = a) = 2 AND pg_temp.vat(t) = 210, 'ikinci deneme';
  RAISE NOTICE 'PASS 620-a S3: VIES yanıt vermezse harcama durmaz, %%21 KDV kesilir; doğrulama artan aralıkla kuyrukta bekler';

  PERFORM fn_tax_id_record(a, 'RO14399840', 'VIES', 'VALID', 'WAPIAAAA-1');
  ASSERT NOT EXISTS (SELECT 1 FROM tax_id_check_queue WHERE crm_account_id = a) AND
         (SELECT response_ref FROM tax_id_validation_history WHERE crm_account_id = a AND result = 'VALID') = 'WAPIAAAA-1', 'yanıt referansı';
  ASSERT pg_temp.vat(t) = 0 AND EXISTS (SELECT 1 FROM tax_line WHERE transaction_id = t AND tax_type = 'VAT' AND tax_amount = -210 AND reverses_tax_line_id IS NOT NULL)
     AND EXISTS (SELECT 1 FROM tax_line WHERE transaction_id = t AND reason_code = 'REVERSE_CHARGE' AND liable_party = 'CUSTOMER' AND rate = 0 AND taxable_base = 1000), 'ters kayıt ve yeni KDV satırı';
  ASSERT (SELECT balance FROM escrow_account WHERE campaign_id = c) = 4000, 'KDV bütçeye döner';
  SELECT * INTO STRICT n FROM credit_note cn WHERE cn.original_invoice_id = (pg_temp.inv(t)).invoice_id;
  i := pg_temp.open_invoice(t);
  ASSERT (n.reason, n.net_amount, n.tax_amount) = ('TAX_CORRECTION', 1000, 210) AND i.replaces_invoice_id = n.original_invoice_id
     AND (i.net_amount, i.tax_amount, i.gross_amount) = (1000, 0, 1000), format('belgeler: %s / %s', n, i);
  ASSERT (SELECT invoice_number FROM v_eu_b2b_reverse_charge WHERE transaction_id = t AND NOT is_reversal) = i.invoice_number, 'AB B2B raporu';
  ASSERT EXISTS (SELECT 1 FROM notification WHERE crm_account_id = a AND template_code = 'VAT_CORRECTED'), 'bildirim';
  d := fn_edocument_data('INVOICE', i.invoice_id, pg_temp.j('RO'));
  ASSERT jsonb_array_length(d -> 'taxes') = 1 AND d #>> '{taxes,0,reason}' = 'REVERSE_CHARGE' AND (d #>> '{taxes,0,base}')::NUMERIC = 1000, d::TEXT;
  d := fn_edocument_data('CREDIT_NOTE', n.credit_note_id, pg_temp.j('RO'));
  ASSERT jsonb_array_length(d -> 'taxes') = 1 AND (d #>> '{taxes,0,amount}')::NUMERIC = 210 AND (d ->> 'net')::NUMERIC = 1000, d::TEXT;
  PERFORM pg_temp.sane(t, '620-b');
  PERFORM fn_tax_id_record(a, 'RO14399840', 'VIES', 'VALID', 'WAPIAAAA-2');
  ASSERT (SELECT count(*) FROM reverse_charge_correction WHERE transaction_id = t) = 1 AND pg_temp.vat(t) = 0, 'ikinci sonuç yeniden düzeltmez';
  RAISE NOTICE 'PASS 620-b S3: sonuç geçerli gelince ters kayıt, yeni KDV satırı, düzeltme belgesi ve yeni fatura; KDV bütçeye döner, bir kez';

  -- düzeltilmiş ödeme kısmen, sonra tamamen iptal: KDV ikinci kez geri verilmez
  PERFORM fn_payout_correct(t, 400, 'Kısmi iptal denemesi', pg_temp.fin());
  ASSERT (SELECT balance FROM escrow_account WHERE campaign_id = c) = 4400 AND pg_temp.acc(t, 'TAX_PAYABLE') = 0, format('kısmi: %s', (SELECT balance FROM escrow_account WHERE campaign_id = c));
  ASSERT (SELECT net_amount FROM credit_note WHERE original_invoice_id = i.invoice_id) = 400 AND pg_temp.vat(t) = 0, 'yeni faturaya düzeltme';
  d := fn_edocument_data('CREDIT_NOTE', (SELECT credit_note_id FROM credit_note WHERE original_invoice_id = i.invoice_id), pg_temp.j('RO'));
  ASSERT (d #>> '{taxes,0,base}')::NUMERIC = 400 AND (d #>> '{after,taxes,0,base}')::NUMERIC = 600, d::TEXT;
  PERFORM pg_temp.sane(t, '620-c');
  PERFORM fn_payout_correct(t, 600, 'Kalanın iptali', pg_temp.fin());
  ASSERT (SELECT balance FROM escrow_account WHERE campaign_id = c) = 5000 AND (SELECT sum(taxable_base) FROM tax_line WHERE transaction_id = t AND tax_type = 'VAT') = 0
     AND (SELECT status FROM financial_transaction WHERE transaction_id = t) = 'REVERSED', 'tam iptal';
  PERFORM pg_temp.sane(t, '620-c tam');
  RAISE NOTICE 'PASS 620-c düzeltilmiş ödeme iptal edilince bütçe harcama kadar artar, geri verilmiş KDV ikinci kez verilmez';

  -- önce kısmi iptal, sonra doğrulama, sonra kalan iptal
  a := pg_temp.adv('RO', 'B2B'); PERFORM fn_tax_id_record(a, 'RO1111', 'VIES', 'UNAVAILABLE', NULL);
  c := pg_temp.camp(a, 'EUR', 1210); t := pg_temp.pay(c, m, 1000);
  PERFORM fn_payout_correct(t, 300, 'Önce kısmi iptal', pg_temp.fin());
  PERFORM fn_tax_id_record(a, 'RO1111', 'VIES', 'VALID', NULL);
  ASSERT (SELECT balance FROM escrow_account WHERE campaign_id = c) = 510 AND (pg_temp.open_invoice(t)).net_amount = 700 AND pg_temp.vat(t) = 0 AND pg_temp.doc(t) = 0, 'kalan kısım düzeltilir';
  PERFORM fn_payout_correct(t, 200, 'İkinci kısmi iptal', pg_temp.fin());
  d := fn_edocument_data('CREDIT_NOTE', (SELECT credit_note_id FROM credit_note WHERE original_invoice_id = (pg_temp.open_invoice(t)).invoice_id), pg_temp.j('RO'));
  ASSERT (d #>> '{taxes,0,base}')::NUMERIC = 200 AND (d #>> '{after,taxes,0,base}')::NUMERIC = 500, d::TEXT;
  PERFORM fn_payout_correct(t, 500, 'Kalanın iptali', pg_temp.fin());
  ASSERT (SELECT balance FROM escrow_account WHERE campaign_id = c) = 1210 AND (SELECT sum(taxable_base) FROM tax_line WHERE transaction_id = t AND tax_type = 'VAT') = 0, 'başa döner';
  PERFORM pg_temp.sane(t, '620-d');
  SELECT max(journal_entry_id) INTO v_je FROM journal_entry WHERE source_transaction_id = t AND entry_type = 'TAX';
  BEGIN CALL sp_reverse_journal_entry(v_je, pg_temp.fin(), 'deneme', v_rev);
        RAISE EXCEPTION 'düzeltme kaydı ters çevrildi';
  EXCEPTION WHEN SQLSTATE 'MG070' THEN NULL; END;
  RAISE NOTICE 'PASS 620-d kısmi iptalden sonra yalnız kalan kısım düzeltilir; düzeltme kaydı tek başına ters çevrilemez';

  -- geçersiz sonuç ve hiç sorulmamış numara düzeltme üretmez; sonuç geldikten sonraki ödeme zaten doğru vergilenir
  a := pg_temp.adv('RO', 'B2B'); PERFORM fn_tax_id_record(a, 'RO2222', 'VIES', 'UNAVAILABLE', NULL);
  c := pg_temp.camp(a, 'EUR', 5000); t := pg_temp.pay(c, m, 1000);
  PERFORM fn_tax_id_record(a, 'RO2222', 'VIES', 'INVALID', NULL);
  ASSERT pg_temp.vat(t) = 210 AND NOT EXISTS (SELECT 1 FROM tax_id_check_queue WHERE crm_account_id = a), 'geçersiz';
  t0 := pg_temp.pay(c, m, 100);
  PERFORM fn_tax_id_record(a, 'RO2222', 'VIES', 'VALID', NULL);
  ASSERT pg_temp.vat(t0) = 21, 'kesin sonuçla kesilen KDV geriye dönük değişmez';
  RAISE NOTICE 'PASS 620-e yalnız yanıt alınamadığı için kesilen KDV düzeltilir; "geçersiz" sonucuyla kesilen değişmez';

  -- süresi dolmak üzere olan doğrulama kuyruğa girer
  UPDATE tax_id_validation_history SET valid_until = now() + INTERVAL '2 days' WHERE crm_account_id = a AND result = 'VALID';
  ASSERT EXISTS (SELECT 1 FROM fn_tax_id_due(50) x WHERE x.crm_account_id = a), 'yenileme';
  RAISE NOTICE 'PASS 620-f süresi üç gün içinde dolacak doğrulama yeniden sorulur';
END $$;

-- ---------- Komisyon faturası: KDV topluluk sahibinin komisyonunun içinde ----------
DO $$ DECLARE a BIGINT; o BIGINT; m BIGINT; c BIGINT; t BIGINT; w0 NUMERIC; w1 NUMERIC; tax NUMERIC; i invoice; v_cur CHAR(3); BEGIN
  FOREACH v_cur IN ARRAY ARRAY['EUR','RON'] LOOP   -- aynı para birimi ve kur dönüşümlü
    a := pg_temp.adv('TR', 'B2B');
    o := fn_register_user('COMMUNITY_OWNER', 'rk_' || encode(gen_random_bytes(6), 'hex'), 'demo1234', 'RO sahip', 'RO', 'B2B', NULL);
    UPDATE crm_account SET segment = 'RVF' WHERE crm_account_id = o;
    INSERT INTO community (owner_id, external_id, title, country_id, currency_code) VALUES (o, '-8' || encode(gen_random_bytes(5), 'hex'), 'RO kanalı', pg_temp.j('RO'), v_cur) RETURNING community_id INTO m;
    PERFORM fn_tax_id_record(o, 'RO3333', 'VIES', 'UNAVAILABLE', NULL);
    c := pg_temp.camp(a, 'EUR', 1000); t := pg_temp.pay(c, m, 1000);
    tax := pg_temp.vat(t);
    ASSERT tax = 26.03, tax::TEXT;
    SELECT available_balance INTO w0 FROM wallet WHERE crm_account_id = o AND currency_code = v_cur;
    PERFORM fn_tax_id_record(o, 'RO3333', 'VIES', 'VALID', NULL);
    SELECT available_balance INTO w1 FROM wallet WHERE crm_account_id = o AND currency_code = v_cur;
    ASSERT w1 - w0 = CASE v_cur WHEN 'EUR' THEN 26.03 ELSE 130.15 END, format('%s: %s', v_cur, w1 - w0);
    i := pg_temp.open_invoice(t);
    ASSERT pg_temp.vat(t) = 0 AND i.tax_amount = 0 AND i.net_amount = 123.97 AND i.counterparty_id = o AND pg_temp.doc(t) = 0, i::TEXT;
    PERFORM pg_temp.sane(t, '620-g ' || v_cur);
    PERFORM fn_payout_correct(t, 1000, 'Tam iptal denemesi', pg_temp.fin());
    ASSERT (SELECT available_balance = 0 AND receivable_balance = 0 FROM wallet WHERE crm_account_id = o AND currency_code = v_cur)
       AND (SELECT balance FROM escrow_account WHERE campaign_id = c) = 1000 AND pg_temp.acc(t, 'TAX_PAYABLE') = 0, 'iptalde hepsi başa döner';
    PERFORM pg_temp.sane(t, '620-g iptal ' || v_cur);
  END LOOP;
  RAISE NOTICE 'PASS 620-g komisyon faturasında KDV topluluk sahibinin cüzdanına, ödemedeki kurla döner; iptalde geri alınır';
END $$;

-- ---------- Sonradan eklenen vergi açık teklifi bütçenin üstüne çıkarır ----------
DO $$ DECLARE a BIGINT; m BIGINT; c BIGINT; BEGIN
  a := pg_temp.adv('KZ', 'B2B'); m := pg_temp.comm('USD'); c := pg_temp.camp(a, 'USD', 1000);
  PERFORM fn_offer_create(c, m, 1000, NULL, a);
  ASSERT fn_campaign_shortfall(c) = 0, 'eksik yok';
  PERFORM pg_temp.rule('T-KZ-S', 1, pg_temp.j('KZ'), 'VAT', 'LINE', 'ANY', 0.16, 'NET', 'MAGFI', 'STANDARD', daterange('2025-01-01', NULL));
  ASSERT fn_campaign_shortfall(c) = 160, 'eksik tutar';
  PERFORM fn_budget_short_reminders(); PERFORM fn_budget_short_reminders();
  ASSERT (SELECT count(*) = 1 AND bool_and((template_params ->> 'amount')::NUMERIC = 160) FROM notification WHERE crm_account_id = a AND template_code = 'BUDGET_SHORT'), 'bir kez bildirilir';
  RAISE NOTICE 'PASS 620-h sonradan eklenen vergi bütçeyi aşarsa reklamverene eksik tutar bildirilir';
END $$;
SET CONSTRAINTS ALL IMMEDIATE;
ROLLBACK;
