-- FR-62, S22 · şirketler arası işlemler ve transfer fiyatlandırma kuralı (migration 435). 00_fixture.sql sonrası çalışır; her şey geri alınır.
-- S22: E1'in E2'ye kestiği grup içi hizmet bedeli şirketler arası işlem olarak işaretlenir; karşı tüzel kişilik ve
-- fiyatlandırma kuralının sürümü kayıtta bulunur, işlem ayrı raporlanır. Kural 01.01.2027'de değişirse eski işlemler değişmez.
-- Örnek değerler: maliyet artı yöntemi, matrah 10.000 EUR; 2026'da %5 → 10.500 EUR, 01.01.2027'den itibaren %8 → 10.800 EUR.
SET search_path = magfi, public;
SET magfi.audit_key = 'dev-only-audit-key';
SET magfi.data_key = 'dev';
\set ON_ERROR_STOP 1

BEGIN;
DO $$ DECLARE v_fin BIGINT; v_adv BIGINT; e1 BIGINT; e2 BIGINT; r1 BIGINT; r2 BIGINT; t1 BIGINT; t2 BIGINT; t3 BIGINT;
              r RECORD; ok BOOLEAN; v_je BIGINT; v_rev BIGINT; BEGIN
  SELECT crm_account_id INTO v_fin FROM crm_account WHERE role = 'FINANCE' ORDER BY crm_account_id LIMIT 1;
  SELECT crm_account_id INTO v_adv FROM crm_account WHERE role = 'ADVERTISER' ORDER BY crm_account_id LIMIT 1;
  INSERT INTO legal_entity (legal_name, tax_number, registration_country_id, functional_currency)
  SELECT 'E1 Magfi Holding (test)', 'E1-TEST', jurisdiction_id, 'TRY' FROM jurisdiction WHERE iso_country_code = 'TR' AND level = 'COUNTRY'
  RETURNING legal_entity_id INTO e1;
  INSERT INTO legal_entity (legal_name, tax_number, registration_country_id, functional_currency)
  SELECT 'E2 Magfi Romania (test)', 'E2-TEST', jurisdiction_id, 'RON' FROM jurisdiction WHERE iso_country_code = 'RO' AND level = 'COUNTRY'
  RETURNING legal_entity_id INTO e2;

  -- (a) kural: yalnız finans ekler; 2026 başından açık uçlu, maliyet artı %5
  BEGIN
    PERFORM fn_tp_rule_add('TP-E1-E2-SVC', e1, e2, 'GROUP_SERVICE', 'COST_PLUS', 0.05, '2026-01-01', 'TP belgesi 2026', v_adv);
    ok := FALSE;
  EXCEPTION WHEN SQLSTATE '42501' THEN ok := TRUE;
  END;
  ASSERT ok, 'reklamveren kural ekleyememeli';
  r1 := fn_tp_rule_add('TP-E1-E2-SVC', e1, e2, 'GROUP_SERVICE', 'COST_PLUS', 0.05, '2026-01-01',
                       'TP belgesi 2026 (OECD TPG Bölüm 6.6)', v_fin);
  ASSERT (SELECT version = 1 AND upper_inf(valid_period) FROM transfer_pricing_rule WHERE transfer_pricing_rule_id = r1);
  RAISE NOTICE 'PASS 435-a transfer fiyatlandırma kuralı yalnız finans tarafından, sürüm 1 olarak eklenir';

  -- (b) S22: E1 → E2 grup içi hizmet bedeli
  t1 := fn_intercompany_post('ic-s22-1', e1, e2, 'GROUP_SERVICE', 10000, 'EUR', '2026-12-15', 'Aralık yönetim hizmeti', v_fin);
  SELECT * INTO r FROM financial_transaction WHERE transaction_id = t1;
  ASSERT r.transaction_type = 'INTERCOMPANY' AND r.billing_entity_id = e1 AND r.counterparty_entity_id = e2
         AND r.transfer_pricing_rule_id = r1 AND r.entity_rule_ref = 'TP-E1-E2-SVC v1'
         AND r.intercompany_base = 10000 AND r.amount = 10500 AND r.currency_code = 'EUR' AND r.tax_point_date = '2026-12-15',
         row_to_json(r)::text;
  RAISE NOTICE 'PASS 435-b S22: işlem INTERCOMPANY, karşı tüzel kişilik E2, kural TP-E1-E2-SVC v1, bedel 10.000 × 1,05 = 10.500 EUR';

  -- (c) iki tüzel kişilikte de dengeli yevmiye kaydı
  ASSERT (SELECT count(*) FROM journal_entry WHERE source_transaction_id = t1 AND entry_type = 'INTERCOMPANY') = 2;
  ASSERT (SELECT array_agg(legal_entity_id ORDER BY legal_entity_id) FROM journal_entry WHERE source_transaction_id = t1)
         = ARRAY[LEAST(e1, e2), GREATEST(e1, e2)], 'kayıtlar E1 ve E2 adına';
  ASSERT NOT EXISTS (SELECT 1 FROM journal_entry je JOIN ledger_line l USING (journal_entry_id)
                      WHERE je.source_transaction_id = t1 GROUP BY je.journal_entry_id HAVING sum(l.debit) <> sum(l.credit)), 'denge';
  ASSERT NOT EXISTS (SELECT 1 FROM journal_entry je JOIN ledger_line l USING (journal_entry_id) JOIN account a USING (account_id)
                      WHERE je.source_transaction_id = t1 AND a.owner_legal_entity_id <> je.legal_entity_id), 'hesaplar kaydın tüzel kişiliğine ait';
  ASSERT (SELECT string_agg(a.account_type || ':' || trim_scale(l.debit) || ':' || trim_scale(l.credit), ' ' ORDER BY je.legal_entity_id = e2, l.line_no)
            FROM journal_entry je JOIN ledger_line l USING (journal_entry_id) JOIN account a USING (account_id)
           WHERE je.source_transaction_id = t1)
         = 'INTERCOMPANY_RECEIVABLE:10500:0 INTERCOMPANY_INCOME:0:10500 INTERCOMPANY_EXPENSE:10500:0 INTERCOMPANY_PAYABLE:0:10500';
  RAISE NOTICE 'PASS 435-c E1: alacak/gelir, E2: gider/borç; iki kayıt da dengeli ve kendi tüzel kişiliğinin hesaplarında';

  -- (d) işlem ayrı raporlanır
  SELECT * INTO r FROM v_intercompany WHERE transaction_id = t1;
  ASSERT FOUND AND r.provider_entity = 'E1 Magfi Holding (test)' AND r.counterparty_entity = 'E2 Magfi Romania (test)'
         AND r.rule_version = 1 AND r.method = 'COST_PLUS' AND r.rate = 0.05 AND r.amount = 10500 AND r.base_amount = 10000,
         row_to_json(r)::text;
  ASSERT NOT EXISTS (SELECT 1 FROM v_intercompany v JOIN financial_transaction f USING (transaction_id)
                      WHERE f.transaction_type <> 'INTERCOMPANY'), 'raporda yalnız şirketler arası işlem';
  RAISE NOTICE 'PASS 435-d S22: işlem şirketler arası raporunda karşı tüzel kişilik ve kural sürümüyle görünür';

  -- (e) S22: kural 01.01.2027'de değişir (%8, sürüm 2); eski sürüm 31.12.2026'da kapanır
  r2 := fn_tp_rule_add('TP-E1-E2-SVC', e1, e2, 'GROUP_SERVICE', 'COST_PLUS', 0.08, '2027-01-01', 'TP belgesi 2027', v_fin);
  ASSERT (SELECT valid_period = daterange('2026-01-01', '2027-01-01') FROM transfer_pricing_rule WHERE transfer_pricing_rule_id = r1);
  ASSERT (SELECT version = 2 AND rate = 0.08 AND lower(valid_period) = '2027-01-01' FROM transfer_pricing_rule WHERE transfer_pricing_rule_id = r2);
  t2 := fn_intercompany_post('ic-s22-2', e1, e2, 'GROUP_SERVICE', 10000, 'EUR', '2027-01-15', 'Ocak yönetim hizmeti', v_fin);
  ASSERT (SELECT transfer_pricing_rule_id = r2 AND amount = 10800 AND entity_rule_ref = 'TP-E1-E2-SVC v2'
            FROM financial_transaction WHERE transaction_id = t2);
  ASSERT (SELECT transfer_pricing_rule_id = r1 AND amount = 10500 AND entity_rule_ref = 'TP-E1-E2-SVC v1'
            FROM financial_transaction WHERE transaction_id = t1), 'eski işlem değişmemeli';
  ASSERT (SELECT rule_version = 1 AND rate = 0.05 AND amount = 10500 FROM v_intercompany WHERE transaction_id = t1), 'eski işlemin raporu';
  t3 := fn_intercompany_post('ic-s22-3', e1, e2, 'GROUP_SERVICE', 10000, 'EUR', '2026-12-31', 'Geç kesilen Aralık bedeli', v_fin);
  ASSERT (SELECT transfer_pricing_rule_id = r1 AND amount = 10500 FROM financial_transaction WHERE transaction_id = t3), '31.12.2026 eski kural';
  RAISE NOTICE 'PASS 435-e S22: 01.01.2027 değişikliğinden sonra yeni işlem %%8 (10.800), eski işlem v1 ve 10.500 olarak kalır';

  -- (f) kullanılmış kural değiştirilemez, silinemez
  BEGIN
    UPDATE transfer_pricing_rule SET rate = 0.10 WHERE transfer_pricing_rule_id = r1;
    ok := FALSE;
  EXCEPTION WHEN SQLSTATE 'MG005' THEN ok := TRUE;
  END;
  ASSERT ok, 'oran değiştirilememeli';
  BEGIN
    UPDATE transfer_pricing_rule SET valid_period = daterange('2026-01-01', '2026-06-01') WHERE transfer_pricing_rule_id = r1;
    ok := FALSE;
  EXCEPTION WHEN SQLSTATE 'MG005' THEN ok := TRUE;
  END;
  ASSERT ok, 'kapanmış aralık yeniden değiştirilememeli';
  BEGIN
    DELETE FROM transfer_pricing_rule WHERE transfer_pricing_rule_id = r1;
    ok := FALSE;
  EXCEPTION WHEN SQLSTATE 'MG005' THEN ok := TRUE;
  END;
  ASSERT ok, 'kural silinememeli';
  BEGIN
    INSERT INTO transfer_pricing_rule (rule_code, version, provider_entity_id, recipient_entity_id, service_type, method, rate,
                                       valid_period, documentation_ref)
    VALUES ('TP-CAKISMA', 1, e1, e2, 'GROUP_SERVICE', 'CUP', 0.01, daterange('2026-06-01', NULL), 'çakışan');
    ok := FALSE;
  EXCEPTION WHEN exclusion_violation THEN ok := TRUE;
  END;
  ASSERT ok, 'aynı ikili ve hizmet için çakışan aralık reddedilmeli';
  RAISE NOTICE 'PASS 435-f kural değiştirilemez/silinemez (MG005), çakışan geçerlilik aralığı reddedilir';

  -- (g) kural yoksa MG055; ters yön ve kural başlamadan önceki tarih de kuralsızdır
  BEGIN
    PERFORM fn_intercompany_post('ic-ters', e2, e1, 'GROUP_SERVICE', 100, 'EUR', '2026-12-15', NULL, v_fin);
    ok := FALSE;
  EXCEPTION WHEN SQLSTATE 'MG055' THEN ok := TRUE;
  END;
  ASSERT ok, 'ters yönde kural yok → MG055';
  BEGIN
    PERFORM fn_intercompany_post('ic-erken', e1, e2, 'GROUP_SERVICE', 100, 'EUR', '2025-12-31', NULL, v_fin);
    ok := FALSE;
  EXCEPTION WHEN SQLSTATE 'MG055' THEN ok := TRUE;
  END;
  ASSERT ok, 'kural başlamadan önce → MG055';
  RAISE NOTICE 'PASS 435-g geçerli kural yoksa işlem MG055 ile reddedilir';

  -- (h) aynı tüzel kişilik, yetkisiz kullanıcı ve tekrar gönderim
  BEGIN
    PERFORM fn_intercompany_post('ic-ayni', e1, e1, 'GROUP_SERVICE', 100, 'EUR', '2026-12-15', NULL, v_fin);
    ok := FALSE;
  EXCEPTION WHEN SQLSTATE '22023' THEN ok := TRUE;
  END;
  ASSERT ok, 'aynı tüzel kişilik reddedilmeli';
  BEGIN
    PERFORM fn_intercompany_post('ic-yetki', e1, e2, 'GROUP_SERVICE', 100, 'EUR', '2026-12-15', NULL, v_adv);
    ok := FALSE;
  EXCEPTION WHEN SQLSTATE '42501' THEN ok := TRUE;
  END;
  ASSERT ok, 'reklamveren işlem giremez';
  ASSERT fn_intercompany_post('ic-s22-1', e1, e2, 'GROUP_SERVICE', 10000, 'EUR', '2026-12-15', 'Aralık yönetim hizmeti', v_fin) = t1;
  ASSERT (SELECT count(*) FROM financial_transaction WHERE transaction_type = 'INTERCOMPANY' AND billing_entity_id = e1) = 3, 'tekrar yeni kayıt açmaz';
  RAISE NOTICE 'PASS 435-h aynı tüzel kişilik ve yetkisiz kullanıcı reddedilir; aynı anahtarla tekrar gönderim aynı işlemi döndürür';

  -- (i) nakit transferi: E1 kasası azalır, E2 kasası artar; karşılığında şirketler arası alacak/borç
  PERFORM fn_tp_rule_add('TP-E1-E2-CASH', e1, e2, 'CASH_TRANSFER', 'CUP', 0, '2026-01-01', 'Nakit havuzu sözleşmesi', v_fin);
  t1 := fn_intercompany_post('ic-nakit', e1, e2, 'CASH_TRANSFER', 2500, 'EUR', '2026-12-20', 'Nakit desteği', v_fin);
  ASSERT (SELECT string_agg(a.account_type || ':' || trim_scale(l.debit) || ':' || trim_scale(l.credit), ' ' ORDER BY je.legal_entity_id = e2, l.line_no)
            FROM journal_entry je JOIN ledger_line l USING (journal_entry_id) JOIN account a USING (account_id)
           WHERE je.source_transaction_id = t1)
         = 'INTERCOMPANY_RECEIVABLE:2500:0 CASH:0:2500 CASH:2500:0 INTERCOMPANY_PAYABLE:0:2500';
  RAISE NOTICE 'PASS 435-i nakit transferi: E1 alacak/kasa, E2 kasa/borç (oran 0, bedel = 2.500)';

  -- (j) düzeltme ters kayıtla: özgün kayıt durur, ters kayıt eklenir
  SELECT min(journal_entry_id) INTO v_je FROM journal_entry WHERE source_transaction_id = t3;
  CALL sp_reverse_journal_entry(v_je, v_fin, 'Yanlış dönem (test)', v_rev);
  ASSERT (SELECT reverses_entry_id = v_je AND entry_type = 'REVERSAL' FROM journal_entry WHERE journal_entry_id = v_rev), 'ters kayıt';
  ASSERT (SELECT count(*) FROM journal_entry WHERE journal_entry_id = v_je) = 1, 'özgün kayıt durur';
  RAISE NOTICE 'PASS 435-j şirketler arası kayıt ters kayıtla düzeltilir';
END $$;
ROLLBACK;
