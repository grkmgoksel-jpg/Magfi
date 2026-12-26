-- 210: ülkeye göre vergi (S2–S5, S7, S10; FR-26, FR-27, FR-28, FR-29). Önceki dosyaların fikstürünü kullanır.
SET search_path = magfi, public;
SET magfi.audit_key = 'dev-only-audit-key';
SET magfi.data_key = 'dev';
\set ON_ERROR_STOP 1

INSERT INTO entity_jurisdiction_obligation (legal_entity_id, jurisdiction_id, is_withholding_agent, registration_status, registered_on, valid_period)
SELECT 1, jurisdiction_id, iso_country_code IN ('TR','SA'), 'REGISTERED', '2025-01-01', daterange('2025-01-01', NULL) FROM jurisdiction
 WHERE level = 'COUNTRY' AND iso_country_code IN ('TR','BR','RO','KZ','SA');
INSERT INTO tax_rule (rule_code, version, jurisdiction_id, tax_type, tax_class, rate, liable_party, valid_period)
SELECT 'TR-KDV', 1, jurisdiction_id, 'VAT', 'LINE', 0.20, 'MAGFI', daterange('2023-07-10', NULL) FROM jurisdiction WHERE iso_country_code = 'TR';

-- Ülkenin parasıyla uçtan uca bir ödeme yapar: yükleme → kampanya → emanet → yayın ödemesi. İşlem numarasını döndürür.
CREATE FUNCTION pg_temp.pay(p_iso CHAR(2), p_b2b TEXT, p_amount NUMERIC, p_vat_no TEXT DEFAULT NULL) RETURNS BIGINT LANGUAGE plpgsql AS $$
DECLARE k TEXT := encode(gen_random_bytes(5), 'hex'); adv BIGINT; own BIGINT; w BIGINT; c BIGINT; cm BIGINT; v_cur CHAR(3);
BEGIN
  SELECT reporting_currency INTO v_cur FROM jurisdiction WHERE iso_country_code = p_iso AND level = 'COUNTRY';
  adv := fn_register_user('ADVERTISER', 'a_' || k, 'demo1234', 'Adv', p_iso, 'B2B', NULL);
  own := fn_register_user('COMMUNITY_OWNER', 'o_' || k, 'demo1234', 'Own', p_iso, p_b2b, NULL);
  UPDATE crm_account SET segment = (SELECT segment FROM commission_rule WHERE applies_to = 'COMMUNITY_OWNER' LIMIT 1) WHERE crm_account_id = own;
  IF p_vat_no IS NOT NULL THEN PERFORM fn_tax_id_record(own, p_vat_no, 'VIES', 'VALID', 'test'); END IF;
  SELECT wallet_id INTO w FROM wallet WHERE crm_account_id = adv AND currency_code = v_cur;
  PERFORM fn_topup_confirm(fn_topup_create('TEST', 't' || k, w, 5000, 'CARD', adv), 'PSP-' || k, adv);
  c := fn_campaign_create(adv, 'Vergi testi', v_cur, 4000, now(), now() + INTERVAL '5 days');
  PERFORM fn_campaign_fund('TEST', 'f' || k, c, 4000, adv);
  INSERT INTO community (owner_id, external_id, title, country_id, currency_code)
  SELECT own, '-9' || own, 'Topluluk ' || k, country_id, v_cur FROM crm_account WHERE crm_account_id = own RETURNING community_id INTO cm;
  RETURN fn_campaign_payout('TEST', 'p' || k, c, cm, p_amount, adv);
END $$;

-- Vergi satırları: tür:oran:tutar:sorumlu
CREATE FUNCTION pg_temp.lines(p_txn BIGINT) RETURNS TEXT LANGUAGE sql AS $$
  SELECT string_agg(concat_ws(':', tax_type, trim_scale(rate), trim_scale(tax_amount), liable_party, reason_code), ' ' ORDER BY tax_type)
    FROM magfi.tax_line WHERE transaction_id = p_txn $$;

DO $$ DECLARE t BIGINT; own_bal NUMERIC; BEGIN
  -- S2 Brezilya: komisyon 150 = net + %12,25; stopaj yok (Magfi orada stopaj sorumlusu değil)
  t := pg_temp.pay('BR', 'B2C', 1000);
  ASSERT pg_temp.lines(t) = 'COFINS:0.076:10.16:MAGFI:STANDARD ISS:0.03:4.01:MAGFI:STANDARD PIS:0.0165:2.2:MAGFI:STANDARD', pg_temp.lines(t);
  ASSERT (SELECT net_amount = 133.63 AND tax_amount = 16.37 FROM invoice_line WHERE transaction_id = t), 'BR fatura';
  -- S3 Romanya: B2C %21; doğrulanmamış B2B %21; doğrulanmış B2B ters yükümlülük
  ASSERT pg_temp.lines(pg_temp.pay('RO', 'B2C', 1000)) = 'VAT:0.21:26.03:MAGFI:STANDARD';
  ASSERT pg_temp.lines(pg_temp.pay('RO', 'B2B', 1000)) = 'VAT:0.21:26.03:MAGFI:STANDARD', 'numarasız B2B standart KDV';
  ASSERT pg_temp.lines(pg_temp.pay('RO', 'B2C', 1000, 'RO14399840')) = 'VAT:0.21:26.03:MAGFI:STANDARD', 'B2C ters yükümlülük almaz';
  t := pg_temp.pay('RO', 'B2B', 1000, 'RO14399840');
  ASSERT pg_temp.lines(t) = 'VAT:0:0:CUSTOMER:REVERSE_CHARGE', pg_temp.lines(t);
  ASSERT (SELECT net_amount = 150 AND tax_amount = 0 FROM invoice_line WHERE transaction_id = t), 'RO ters yükümlülük faturası';
  -- S4 Kazakistan %16
  ASSERT pg_temp.lines(pg_temp.pay('KZ', 'B2C', 1000)) = 'VAT:0.16:20.69:MAGFI:STANDARD';
  -- S5 Suudi Arabistan: %15 KDV + payın %5'i stopaj; sahibine 850 − 42,50 = 807,50
  t := pg_temp.pay('SA', 'B2C', 1000);
  ASSERT pg_temp.lines(t) = 'VAT:0.15:19.57:MAGFI:STANDARD WHT:0.05:42.5:MAGFI:STANDARD', pg_temp.lines(t);
  SELECT w.available_balance INTO own_bal FROM wallet w JOIN financial_transaction f ON f.community_owner_id = w.crm_account_id
   WHERE f.transaction_id = t AND w.currency_code = 'SAR';
  ASSERT own_bal = 807.5, own_bal;
  ASSERT (SELECT withholding_amount = 42.5 FROM financial_transaction WHERE transaction_id = t);
  ASSERT (SELECT taxable_base = 850 AND tax_amount_local = 42.5 AND local_currency_code = 'SAR' FROM tax_line WHERE transaction_id = t AND tax_type = 'WHT');
  -- Türkiye: %20 KDV + %15 stopaj
  ASSERT pg_temp.lines(pg_temp.pay('TR', 'B2C', 1000)) = 'VAT:0.2:25:MAGFI:STANDARD WHT:0.15:127.5:MAGFI:STANDARD';
  ASSERT pg_temp.lines(pg_temp.pay('TR', 'B2B', 1000)) = 'VAT:0.2:25:MAGFI:STANDARD WHT:0:0:MAGFI:STANDARD', 'TR şirket stopajı %0';
  RAISE NOTICE 'PASS S2–S5 BR %%12,25 · RO ters yükümlülük · KZ %%16 · SA stopaj %%5 · TR stopaj %%15';
END $$;

-- S7: giren = çıkan + komisyon + vergi; mutabakat temiz. Ters kayıt vergiyi sıfırlar.
DO $$ DECLARE t BIGINT; je BIGINT; r BIGINT; BEGIN
  ASSERT NOT EXISTS (
    SELECT 1 FROM financial_transaction f JOIN invoice_line l USING (transaction_id)
     WHERE f.transaction_type = 'PAYOUT' AND f.fx_rate_id IS NULL
       AND f.amount <> l.net_amount + (SELECT sum(x.tax_amount) FROM tax_line x WHERE x.transaction_id = f.transaction_id)
                       + (SELECT sum(g.credit) FROM ledger_line g JOIN account a USING (account_id) JOIN journal_entry e USING (journal_entry_id)
                           WHERE e.source_transaction_id = f.transaction_id AND a.account_type = 'WALLET_AVAILABLE')), 'S7 denklemi';
  t := pg_temp.pay('SA', 'B2C', 500);
  SELECT journal_entry_id INTO je FROM journal_entry WHERE source_transaction_id = t;
  CALL sp_reverse_journal_entry(je, 2, 'vergi testi', r);
  ASSERT (SELECT sum(tax_amount) = 0 AND count(*) = 4 FROM tax_line WHERE transaction_id = t), 'ters kayıtta vergi sıfırlanır';
  ASSERT (SELECT count(*) FROM v_recon_wallet_ledger) + (SELECT count(*) FROM v_recon_journal_balance) = 0, 'mutabakat';
  RAISE NOTICE 'PASS S7 giren = çıkan + komisyon + vergi; ters kayıt ve mutabakat';
END $$;

-- KDV numarası: numara değişince ya da geçersiz çıkınca ters yükümlülük kalkar; servis yanıt vermezse son sonuç korunur
DO $$ DECLARE o BIGINT; BEGIN
  o := fn_register_user('COMMUNITY_OWNER', 'vies_test', 'demo1234', 'Vies', 'RO', 'B2B', NULL);
  ASSERT NOT fn_has_valid_tax_id(o);
  PERFORM fn_tax_id_record(o, 'RO 143-99840', 'VIES', 'VALID', NULL);
  ASSERT fn_has_valid_tax_id(o) AND fn_tax_number(o) = 'RO14399840';
  PERFORM fn_tax_id_record(o, 'RO14399840', 'VIES', 'UNAVAILABLE', NULL);
  ASSERT fn_has_valid_tax_id(o), 'servis yanıt vermedi';
  PERFORM fn_tax_id_record(o, 'RO999999', 'VIES', 'UNAVAILABLE', NULL);
  ASSERT NOT fn_has_valid_tax_id(o), 'yeni numara doğrulanmadı';
  PERFORM fn_tax_id_record(o, 'RO14399840', 'VIES', 'INVALID', NULL);
  ASSERT NOT fn_has_valid_tax_id(o);
  ASSERT fn_gross_up(850, 0.15, 'TRY') = 1000, 'FR-27: brüt = net ÷ 0,85';
  RAISE NOTICE 'PASS FR-29 KDV numarası doğrulaması, FR-27 netten brüte';
END $$;

-- S10: oran değişince geçmiş vergi satırları değişmez, yeni işlem yeni orana bağlanır
DO $$ DECLARE t1 BIGINT; t2 BIGINT; BEGIN
  t1 := pg_temp.pay('SA', 'B2C', 1000);
  UPDATE tax_rule SET valid_period = daterange(lower(valid_period), fn_entity_today(1)) WHERE rule_code = 'SA-WHT';
  INSERT INTO tax_rule (rule_code, version, jurisdiction_id, tax_type, tax_class, rate, base_method, liable_party, valid_period)
  SELECT 'SA-WHT', 2, jurisdiction_id, 'WHT', 'LINE', 0.25, 'GROSS_UP', 'MAGFI', daterange(fn_entity_today(1), NULL) FROM jurisdiction WHERE iso_country_code = 'SA';
  t2 := pg_temp.pay('SA', 'B2C', 1000);
  ASSERT pg_temp.lines(t1) LIKE '%WHT:0.05:42.5:%' AND pg_temp.lines(t2) LIKE '%WHT:0.25:212.5:%';
  RAISE NOTICE 'PASS S10 stopaj artışı geçmiş işlemi değiştirmez';
END $$;

-- DHV: eşik aşılmadan 0, aşılınca ayın hasılatı × o günkü oran
DO $$ DECLARE v RECORD; BEGIN
  UPDATE tax_rule SET threshold_amount = 20000000 WHERE rule_code = 'TR-DST';
  SELECT * INTO v FROM v_periodic_tax WHERE iso_country_code = 'TR';
  ASSERT v.revenue = 250 AND v.rate = 0.05 AND NOT v.is_due AND v.tax_amount = 0, v::text;
  UPDATE tax_rule SET threshold_amount = 100 WHERE rule_code = 'TR-DST';
  SELECT * INTO v FROM v_periodic_tax WHERE iso_country_code = 'TR';
  ASSERT v.is_due AND v.tax_amount = 12.5, v::text;
  RAISE NOTICE 'PASS DHV eşik ve aylık hesap';
END $$;
