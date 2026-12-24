-- FR-49, FR-11, S20(a): yayın ödemesinin kısmi düzeltmesi, ters ibrazda vergi ve fatura, borç mahsubu (migration 565).
-- 00_fixture.sql sonrası çalışır; her şey geri alınır.
SET search_path = magfi, public;
SET magfi.audit_key = 'dev-only-audit-key';
SET magfi.data_key = 'dev-only-data-key';
\set ON_ERROR_STOP 1

BEGIN;
-- Reklamveren cüzdanı → kampanya emaneti → yayın ödemesi; ödeme işleminin numarasını döndürür
CREATE FUNCTION pg_temp.pay(p_adv BIGINT, p_own BIGINT, p_cur CHAR(3), p_own_cur CHAR(3), p_amount NUMERIC, p_topup NUMERIC) RETURNS BIGINT
LANGUAGE plpgsql SET search_path = magfi, public AS $$
DECLARE k TEXT := encode(gen_random_bytes(6), 'hex'); w BIGINT; c BIGINT; cm BIGINT; t BIGINT;
BEGIN
  w := fn_open_wallet(p_adv, p_cur);
  t := fn_topup_create('TEST', 't' || k, w, p_topup, 'CARD', p_adv);
  PERFORM fn_topup_confirm(t, 'PSP-' || k, p_adv);
  c := fn_campaign_create(p_adv, 'Düzeltme testi', p_cur, p_amount, now(), now() + INTERVAL '5 days');
  PERFORM fn_campaign_fund('TEST', 'f' || k, c, p_amount, p_adv);
  INSERT INTO community (owner_id, external_id, title, country_id, currency_code)
  SELECT p_own, '-7' || k, 'Topluluk ' || k, country_id, p_own_cur FROM crm_account WHERE crm_account_id = p_own RETURNING community_id INTO cm;
  RETURN fn_campaign_payout('TEST', 'p' || k, c, cm, p_amount, p_adv);
END $$;
-- Ödemenin özgün kaydı ile bütün düzeltmelerinin hesap başına kalanı
CREATE FUNCTION pg_temp.left_over(p_txn BIGINT) RETURNS NUMERIC LANGUAGE sql SET search_path = magfi, public AS $$
  SELECT COALESCE(sum(abs(s)), 0) FROM (SELECT sum(l.debit - l.credit) AS s FROM journal_entry e JOIN ledger_line l USING (journal_entry_id)
    JOIN account a USING (account_id) WHERE e.source_transaction_id = p_txn
    GROUP BY CASE WHEN a.account_type LIKE 'WALLET%' THEN 'WALLET' ELSE a.account_id::TEXT END, l.currency_code) x $$;

DO $$ DECLARE k TEXT := encode(gen_random_bytes(5), 'hex'); v_fin BIGINT; v_adv BIGINT; v_own BIGINT; v_tr BIGINT; v_txn BIGINT; v_t2 BIGINT;
              i RECORD; n RECORD; c RECORD; w RECORD; v_no BIGINT; v_old TEXT; v_id BIGINT; v_n INT; v_rev BIGINT; v_cb BIGINT; v_lines NUMERIC; BEGIN
  INSERT INTO crm_account (role, party_type, b2b_status, country_id, residency_region, display_name)
  VALUES ('FINANCE', 'INDIVIDUAL', 'B2C', 1, 'TR', 'Düzeltme finans') RETURNING crm_account_id INTO v_fin;
  v_adv := fn_register_user('ADVERTISER', 'ca_' || k, 'demo1234', 'S20 reklamveren', 'BR', 'B2B', NULL);
  v_own := fn_register_user('COMMUNITY_OWNER', 'co_' || k, 'demo1234', 'S20 sahibi', 'BR', 'B2B', NULL);
  v_tr := fn_register_user('COMMUNITY_OWNER', 'ct_' || k, 'demo1234', 'TR sahibi', 'TR', 'B2C', NULL);
  UPDATE crm_account SET segment = 'S20TEST' WHERE crm_account_id IN (v_own, v_tr);
  INSERT INTO contact_point (crm_account_id, channel, address_enc, address_hash, is_verified, verified_at)
  VALUES (v_own, 'EMAIL', pgp_sym_encrypt('co@test', fn_data_key()), md5(k) || md5('x' || k), TRUE, now());
  UPDATE limit_fee_rule SET max_amount = NULL, daily_limit = NULL, monthly_limit = NULL WHERE operation_type = 'TOPUP';

  -- S20 test kuralı: yalnız ISS %3. Fatura 10.000 + 300 olsun diye komisyon 10.300 (20.600'ün %50'si)
  UPDATE tax_rule SET valid_period = daterange('2020-01-01', '2020-01-02') WHERE rule_code IN ('BR-PIS','BR-COFINS');
  INSERT INTO commission_rule (segment, applies_to, rate, valid_period) VALUES ('S20TEST', 'COMMUNITY_OWNER', 0.50, daterange(current_date - 1, NULL));
  v_txn := pg_temp.pay(v_adv, v_own, 'BRL', 'BRL', 20600, 30000);
  SELECT inv.* INTO i FROM invoice inv JOIN invoice_line il USING (invoice_id) WHERE il.transaction_id = v_txn AND inv.document_type = 'INVOICE';
  ASSERT i.net_amount = 10000 AND i.tax_amount = 300, format('fatura 10.000 + 300: %s + %s', i.net_amount, i.tax_amount);
  v_old := i::TEXT;
  SELECT last_number INTO v_no FROM invoice_series WHERE legal_entity_id = i.legal_entity_id AND document_kind = 'CREDIT_NOTE'
     AND jurisdiction_id = i.jurisdiction_id;
  v_no := COALESCE(v_no, 0);

  BEGIN PERFORM fn_payout_correct(v_txn, 4120, 'kampanya iptali', v_adv); RAISE EXCEPTION 'reklamveren düzeltti';
  EXCEPTION WHEN insufficient_privilege THEN NULL; END;
  BEGIN PERFORM fn_payout_correct(v_txn, 20600.01, 'kampanya iptali', v_fin); RAISE EXCEPTION 'ödemeden fazlası düzeltildi';
  EXCEPTION WHEN SQLSTATE 'MG070' THEN NULL; END;
  PERFORM fn_payout_correct(v_txn, 4120, 'Kampanya iptali: 2/10', v_fin);
  SET CONSTRAINTS ALL IMMEDIATE; SET CONSTRAINTS ALL DEFERRED;
  SELECT * INTO n FROM credit_note WHERE original_invoice_id = i.invoice_id;
  ASSERT n.net_amount = 2000 AND n.tax_amount = 60 AND n.credit_note_no = v_no + 1 AND n.reason = 'CANCELLATION', format('belge 2.000 + 60, sıradaki numara: %s', n);
  ASSERT (SELECT tax_amount = -60 AND taxable_base = -2000 AND reverses_tax_line_id IS NOT NULL FROM tax_line
           WHERE transaction_id = v_txn AND tax_type = 'ISS' AND tax_amount < 0), 'ISS 60 ters satırla düzeltilir';
  ASSERT (SELECT inv::TEXT FROM invoice inv WHERE invoice_id = i.invoice_id) = v_old, 'özgün fatura değişmez';
  ASSERT (SELECT e.balance FROM escrow_account e JOIN financial_transaction f USING (campaign_id) WHERE f.transaction_id = v_txn) = 4120, 'emanete 4.120 döner';
  ASSERT (SELECT available_balance FROM wallet WHERE crm_account_id = v_own AND currency_code = 'BRL') = 10300 - 2060, 'sahip payından 2.060 geri alınır';
  ASSERT (SELECT count(*) FROM v_recon_wallet_ledger) = 0 AND (SELECT count(*) FROM v_recon_escrow) = 0 AND (SELECT count(*) FROM v_recon_journal_balance) = 0, 'mutabakat';
  ASSERT EXISTS (SELECT 1 FROM notification WHERE crm_account_id = v_own AND template_code = 'PAYOUT_CORRECTED'), 'sahibe bildirim';
  RAISE NOTICE 'PASS 565-a S20(a): 10.000 faturanın 2.000''i için sıradaki numarayla düzeltme belgesi, ISS 60 ters satırla, fatura değişmez';

  -- (b) kalan, kuruşlu parçalarla; toplam tam sıfırlanır, belge toplamı faturaya eşit, numaralar boşluksuz
  PERFORM fn_payout_correct(v_txn, 3333.33, 'ikinci parça', v_fin);
  PERFORM fn_payout_correct(v_txn, 6666.67, 'üçüncü parça', v_fin);
  SELECT journal_entry_id INTO v_id FROM journal_entry WHERE source_transaction_id = v_txn AND entry_type = 'PAYOUT' ORDER BY 1 LIMIT 1;
  BEGIN CALL sp_reverse_journal_entry(v_id, v_fin, 'tamamını çevir', v_rev); RAISE EXCEPTION 'kısmen düzeltilmiş ödeme ters çevrildi';
  EXCEPTION WHEN SQLSTATE 'MG070' THEN NULL; END;
  PERFORM fn_payout_correct(v_txn, 6480, 'kalanı', v_fin);
  SET CONSTRAINTS ALL IMMEDIATE; SET CONSTRAINTS ALL DEFERRED;
  ASSERT pg_temp.left_over(v_txn) = 0, format('hesaplarda kalan %s', pg_temp.left_over(v_txn));
  ASSERT (SELECT sum(tax_amount) = 0 AND sum(taxable_base) = 0 FROM tax_line WHERE transaction_id = v_txn), 'vergi satırları sıfırlanır';
  ASSERT (SELECT sum(net_amount) = 10000 AND sum(tax_amount) = 300 AND count(*) = 4 AND max(credit_note_no) - min(credit_note_no) = 3
            FROM credit_note WHERE original_invoice_id = i.invoice_id), 'belgeler toplamı fatura, numara boşluksuz';
  ASSERT (SELECT status = 'REVERSED' AND corrected_amount = amount FROM financial_transaction WHERE transaction_id = v_txn), 'ödeme tamamen düzeltildi';
  BEGIN PERFORM fn_payout_correct(v_txn, 1, 'fazlası', v_fin); RAISE EXCEPTION 'fazla düzeltme';
  EXCEPTION WHEN SQLSTATE 'MG070' THEN NULL; END;
  RAISE NOTICE 'PASS 565-b parçalı düzeltmede hesaplar, vergi ve belgeler kuruşu kuruşuna kapanır; kalan yoksa MG070';

  -- (c) başka para birimi, makas, stopaj ve sahip adına belge: her parça iki para biriminde dengeli
  INSERT INTO fx_rate (base_currency, quote_currency, rate, rate_type, fx_provider_id, valid_from, is_fallback)
  SELECT 'BRL', 'TRY', 7.123457, 'BUY', fx_provider_id, now() - INTERVAL '1 second', FALSE FROM fx_provider WHERE provider_code = 'TCMB';
  v_t2 := pg_temp.pay(v_adv, v_tr, 'BRL', 'TRY', 777.77, 2000);
  FOREACH v_lines IN ARRAY ARRAY[100.01, 333.33, 344.43] LOOP PERFORM fn_payout_correct(v_t2, v_lines, 'parça parça', v_fin); END LOOP;
  SET CONSTRAINTS ALL IMMEDIATE; SET CONSTRAINTS ALL DEFERRED;
  ASSERT pg_temp.left_over(v_t2) = 0, format('kurlu ödemede kalan %s', pg_temp.left_over(v_t2));
  ASSERT (SELECT COALESCE(sum(x.amount), 0) FROM fx_ledger x JOIN journal_entry e USING (journal_entry_id) WHERE e.source_transaction_id = v_t2) = 0, 'kur farkı ve makas geri alınır';
  ASSERT NOT EXISTS (SELECT 1 FROM withholding_certificate wc JOIN tax_line t ON t.tax_line_id = wc.tax_line_id
                      WHERE t.transaction_id = v_t2 AND wc.status IN ('EXPECTED','OVERDUE')), 'stopaj belgesi beklentisi kapanır';
  ASSERT NOT EXISTS (SELECT 1 FROM invoice inv JOIN invoice_line il USING (invoice_id) WHERE il.transaction_id = v_t2
                       AND inv.net_amount <> (SELECT COALESCE(sum(net_amount), 0) FROM credit_note WHERE original_invoice_id = inv.invoice_id)), 'her belge düzeltilir';
  RAISE NOTICE 'PASS 565-c kurlu ödemede kısmi düzeltme iki para biriminde dengeli; makas, kur farkı ve stopaj belgesi de düzelir';

  -- (d) bakiyesi yetmeyen sahipte kalan kısım borç olur; borç sonraki hakedişten mahsup edilir (FR-11)
  v_txn := pg_temp.pay(v_adv, v_own, 'BRL', 'BRL', 1000, 3000);
  SELECT * INTO w FROM wallet WHERE crm_account_id = v_own AND currency_code = 'BRL';
  ASSERT w.available_balance = 500 AND w.receivable_balance = 0, format('sahip 500: %s', w.available_balance);
  UPDATE crm_account SET kyc_status = 'VERIFIED' WHERE crm_account_id = v_own;
  UPDATE limit_fee_rule SET min_amount = 0, max_amount = NULL, daily_limit = NULL, monthly_limit = NULL WHERE operation_type = 'WITHDRAWAL';
  PERFORM fn_withdrawal_request('TEST', 'wd' || k, w.wallet_id, 420, 'BR1500000000000010932840814P2', v_own);
  PERFORM fn_payout_correct(v_txn, 600, 'geçersiz trafik', v_fin);
  SELECT * INTO w FROM wallet WHERE wallet_id = w.wallet_id;
  ASSERT w.available_balance = 0 AND w.receivable_balance = 220, format('80 bakiyeden, 220 borç: %s / %s', w.available_balance, w.receivable_balance);
  PERFORM pg_temp.pay(v_adv, v_own, 'BRL', 'BRL', 1000, 3000);
  SELECT * INTO w FROM wallet WHERE wallet_id = w.wallet_id;
  ASSERT w.available_balance = 280 AND w.receivable_balance = 0, 'yeni 500''ün 220''si borca';
  ASSERT EXISTS (SELECT 1 FROM notification WHERE crm_account_id = v_own AND template_code = 'DEBT_OFFSET'), 'mahsup bildirimi';
  ASSERT (SELECT count(*) FROM v_recon_wallet_ledger) = 0, 'mutabakat';
  RAISE NOTICE 'PASS 565-d kullanılabilir bakiye eksiye düşmez, yetmeyen kısım borçtur; borç sonraki hakedişten mahsup edilir';

  -- (e) beklemedeki hakediş: kısmi düzeltme bloke tutarı azaltır; tam ters kayıt hakedişi kapatır
  INSERT INTO payout_hold_rule (jurisdiction_id, segment, hold_days, valid_period)
  SELECT country_id, 'S20TEST', 7, daterange(current_date, NULL) FROM crm_account WHERE crm_account_id = v_own;
  v_txn := pg_temp.pay(v_adv, v_own, 'BRL', 'BRL', 1000, 3000);
  PERFORM fn_payout_correct(v_txn, 200, 'geçersiz trafik', v_fin);
  ASSERT (SELECT remaining = 400 AND status = 'HELD' FROM payout_hold WHERE transaction_id = v_txn), 'bekleyen 500 → 400';
  PERFORM fn_payout_dispute((SELECT payout_hold_id FROM payout_hold WHERE transaction_id = v_txn), 400, 'OTHER', 'kalan hakedişe itiraz', v_fin);
  ASSERT (SELECT d.escrow_amount FROM payout_dispute d JOIN payout_hold h USING (payout_hold_id) WHERE h.transaction_id = v_txn) = 400, 'itiraz yalnız kalanı döndürür';
  v_txn := pg_temp.pay(v_adv, v_own, 'BRL', 'BRL', 1000, 3000);
  SELECT journal_entry_id INTO v_id FROM payout_hold WHERE transaction_id = v_txn;
  CALL sp_reverse_journal_entry(v_id, v_fin, 'tamamı iptal', v_rev);
  ASSERT (SELECT status = 'REVERSED' AND remaining = 0 FROM payout_hold WHERE transaction_id = v_txn), 'tam ters kayıtta hakediş kapanır';
  ASSERT (SELECT held_balance FROM wallet WHERE wallet_id = w.wallet_id) = 420, 'blokede yalnız çekim kalır';
  ASSERT (SELECT count(*) FROM v_recon_wallet_ledger) = 0 AND (SELECT count(*) FROM v_recon_escrow) = 0, 'mutabakat';
  UPDATE payout_hold_rule SET valid_period = daterange('2020-01-01', '2020-01-02') WHERE segment = 'S20TEST';
  RAISE NOTICE 'PASS 565-e beklemedeki hakedişte kısmi düzeltme, itiraz ve ters kayıt birlikte tutar';

  -- (f) FR-11: kaybedilen ters ibrazda harcamanın vergisi ve faturası da düzeltilir; kazanılırsa dokunulmaz
  DECLARE a2 BIGINT; tp BIGINT; BEGIN
    a2 := fn_register_user('ADVERTISER', 'cb_' || k, 'demo1234', 'Ters ibraz reklamvereni', 'BR', 'B2B', NULL);
    v_txn := pg_temp.pay(a2, v_own, 'BRL', 'BRL', 1030, 1100);
    SELECT t.topup_id INTO tp FROM topup t JOIN wallet wt USING (wallet_id) WHERE wt.crm_account_id = a2;
    v_cb := fn_topup_chargeback(tp, NULL, 'kart sahibi itiraz etti', v_fin);
    SELECT ch.payout_portion INTO v_lines FROM chargeback_hold ch WHERE chargeback_id = v_cb;
    BEGIN PERFORM fn_payout_correct(v_txn, 1030, 'aynı kısım ikinci kez', v_fin); RAISE EXCEPTION 'ters ibraza konu kısım ayrıca düzeltildi';
    EXCEPTION WHEN SQLSTATE 'MG070' THEN NULL; END;
    ASSERT NOT EXISTS (SELECT 1 FROM payout_correction WHERE transaction_id = v_txn), 'inceleme sürerken düzeltme yok';
    PERFORM fn_chargeback_resolve(v_cb, FALSE, 'kaybedildi', v_fin);
    SET CONSTRAINTS ALL IMMEDIATE; SET CONSTRAINTS ALL DEFERRED;
    SELECT p.* INTO c FROM payout_correction p WHERE transaction_id = v_txn;
    ASSERT c.amount = v_lines AND c.chargeback_id = v_cb, 'düzeltme bloke edilen kısım kadar';
    SELECT cn.* INTO n FROM credit_note cn WHERE cn.journal_entry_id = c.journal_entry_id;
    ASSERT n.reason = 'CHARGEBACK' AND n.net_amount = fn_round_money(500 * v_lines / 1030, 'BRL') AND n.tax_amount = fn_round_money(15 * v_lines / 1030, 'BRL'),
           format('düzeltme belgesi oranla: %s', n);
    ASSERT (SELECT -sum(tax_amount) FROM tax_line WHERE transaction_id = v_txn AND reverses_tax_line_id IS NOT NULL) = n.tax_amount, 'ters vergi satırı';
  END;
  ASSERT (SELECT count(*) FROM v_recon_wallet_ledger) = 0 AND (SELECT count(*) FROM v_recon_journal_balance) = 0, 'mutabakat';
  RAISE NOTICE 'PASS 565-f kaybedilen ters ibrazda harcamanın vergi satırı ve faturası düzeltilir (FR-11, FR-49)';
END $$;
SET CONSTRAINTS ALL IMMEDIATE;
ROLLBACK;
