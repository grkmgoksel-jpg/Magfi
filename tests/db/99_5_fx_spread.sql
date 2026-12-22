-- FR-19, S11 kur makası (migration 410). 00_fixture.sql sonrası çalışır; her şey geri alınır.
-- Elle hesaplanmış örnek (S11): reklamveren 1.000 USD'yi 34,00 kurundan yükler, 800 USD 34,80 kurundan TRY'ye çevrilir,
-- komisyon ve vergi 0, makas %0,50:
--   gerçekleşen kur farkı 800 × (34,80 − 34,00) = 640,00 TRY · makas geliri 800 × 34,80 × 0,005 = 139,20 TRY
--   topluluk sahibine 800 × 34,80 − 139,20 = 27.700,80 TRY
SET search_path = magfi, public;
SET magfi.audit_key = 'dev-only-audit-key';
SET magfi.data_key = 'dev-only-data-key';
\set ON_ERROR_STOP 1

BEGIN;
DO $$ DECLARE f BIGINT; v_now TIMESTAMPTZ := now(); t0 TIMESTAMPTZ := now() - INTERVAL '3 days';
              k TEXT := encode(gen_random_bytes(5), 'hex'); v_fin BIGINT; v_adv BIGINT; v_owner BIGINT; v_aw RECORD; v_ow RECORD;
              v_je BIGINT; v_camp BIGINT; v_cm BIGINT; v_txn BIGINT; v_pje BIGINT; v_rev BIGINT; v_rule BIGINT; v_rule2 BIGINT;
              q RECORD; v_w BIGINT; v_wd RECORD; v_wje BIGINT; v_before RECORD; v_after RECORD; v_id BIGINT;
              v_iban TEXT := 'TR330006100519786457841326'; BEGIN
  IF fn_default_entity() IS NULL THEN
    INSERT INTO legal_entity (legal_name, tax_number, registration_country_id, functional_currency) VALUES ('Test A.Ş.', '1', 1, 'TRY');
  END IF;
  SELECT fx_provider_id INTO f FROM fx_provider WHERE provider_code = 'TCMB';
  INSERT INTO fx_rate (base_currency, quote_currency, rate, rate_type, fx_provider_id, valid_from, is_fallback) VALUES
    ('USD','TRY',34.00,'BUY',f,t0,FALSE), ('USD','TRY',34.80,'BUY',f,v_now - INTERVAL '1 minute',FALSE),
    ('USD','TRY',35.00,'SELL',f,v_now - INTERVAL '1 minute',FALSE);
  INSERT INTO crm_account (role, party_type, b2b_status, country_id, residency_region, display_name)
  VALUES ('FINANCE', 'INDIVIDUAL', 'B2C', 1, 'TR', 'Makas finans') RETURNING crm_account_id INTO v_fin;
  v_adv := fn_register_user('ADVERTISER', 'sa_' || k, 'demo1234', 'S11 reklamveren', 'TR', 'B2B', NULL);
  v_owner := fn_register_user('COMMUNITY_OWNER', 'so_' || k, 'demo1234', 'S11 sahibi', 'TR', 'B2C', NULL);
  SELECT * INTO v_before FROM v_fx_result WHERE period_month = date_trunc('month', current_date) AND functional_currency = 'TRY';

  -- (a) makas kuralı veri olarak, geçerlilik tarihli tutulur; aynı kapsamda çakışan iki kural reddedilir
  v_rule := fn_fx_spread_rule_set(1, NULL, 0.005, current_date, v_fin);
  ASSERT (SELECT rate FROM fn_fx_spread(1, 'STANDARD', current_date)) = 0.005, 'TR için %0,50';
  ASSERT NOT EXISTS (SELECT 1 FROM fn_fx_spread(2, 'STANDARD', current_date)), 'kural yoksa makas yok';
  BEGIN INSERT INTO fx_spread_rule (jurisdiction_id, rate, valid_period) VALUES (1, 0.01, daterange(current_date + 5, NULL));
        RAISE EXCEPTION 'çakışan makas kuralı eklendi';
  EXCEPTION WHEN exclusion_violation THEN NULL; END;
  BEGIN PERFORM fn_fx_spread_rule_set(1, NULL, 0.2, current_date, v_fin); RAISE EXCEPTION '%%20 makas kabul edildi';
  EXCEPTION WHEN SQLSTATE 'MG047' THEN NULL; END;
  BEGIN PERFORM fn_fx_spread_rule_set(1, NULL, 0.004, current_date - 1, v_fin); RAISE EXCEPTION 'geçmişe makas yazıldı';
  EXCEPTION WHEN SQLSTATE 'MG047' THEN NULL; END;
  BEGIN PERFORM fn_fx_spread_rule_set(1, NULL, 0.004, current_date, v_adv); RAISE EXCEPTION 'yetkisiz makas';
  EXCEPTION WHEN insufficient_privilege THEN NULL; END;
  RAISE NOTICE 'PASS 410-a makas ülke/segment bazında geçerlilik tarihli veridir; çakışma, %%10 üstü ve geçmiş tarih reddedilir (MG047)';

  -- (b) S11: yükleme 34,00 kurundan, harcama 34,80 kurundan TRY topluluğa
  UPDATE crm_account SET segment = 'S11TEST', kyc_status = 'VERIFIED' WHERE crm_account_id = v_owner;   -- komisyon kuralı yok: komisyon 0
  UPDATE entity_jurisdiction_obligation SET is_withholding_agent = FALSE WHERE jurisdiction_id = 1;     -- senaryoda vergi 0
  v_id := fn_open_wallet(v_adv, 'USD'); SELECT * INTO v_aw FROM wallet WHERE wallet_id = v_id;
  INSERT INTO journal_entry (legal_entity_id, entry_date, entry_type, description) VALUES (fn_default_entity(), current_date, 'TOPUP', 'test hazırlık')
  RETURNING journal_entry_id INTO v_je;
  PERFORM fn_line(v_je, v_aw.available_account_id, 'USD', 0, 1000, t0);
  PERFORM fn_line(v_je, fn_sys_account('PSP_CLEARING', 'USD'), 'USD', 1000, 0, t0);
  UPDATE wallet SET available_balance = available_balance + 1000 WHERE wallet_id = v_aw.wallet_id;
  v_camp := fn_campaign_create(v_adv, 'S11 kampanyası', 'USD', 1000, now(), now() + INTERVAL '5 days');
  PERFORM fn_campaign_fund('TEST', 'sf' || k, v_camp, 1000, v_adv);
  INSERT INTO community (owner_id, external_id, title, country_id, currency_code)
  VALUES (v_owner, '-95' || v_owner, 'S11 topluluğu', 1, 'TRY') RETURNING community_id INTO v_cm;

  SELECT * INTO q FROM fn_payout_quote(v_camp, v_cm, 800);
  ASSERT q.commission = 0 AND q.withholding = 0 AND q.share = 800, format('S11 ön koşulu: komisyon ve vergi 0 (%s)', row_to_json(q));
  ASSERT q.fx_rate = 34.80 AND q.spread_rule_id = v_rule AND q.spread_rate = 0.005 AND q.customer_rate = 34.626
     AND q.spread_local = 139.20 AND q.share_local = 27700.80, format('önizleme makası gösterir: %s', row_to_json(q));
  v_txn := fn_campaign_payout('TEST', 'sp' || k, v_camp, v_cm, 800, v_adv);
  SELECT journal_entry_id INTO v_pje FROM journal_entry WHERE source_transaction_id = v_txn;
  ASSERT (SELECT amount FROM fx_ledger WHERE journal_entry_id = v_pje AND kind = 'REALIZED') = 640.00, 'gerçekleşen fark 640,00 TRY';
  ASSERT (SELECT amount = 139.20 AND source_currency = 'TRY' AND source_amount = 139.20 AND carrying_rate = 34.80
             AND settlement_rate = 34.626 AND spread_rule_id = v_rule
            FROM fx_ledger WHERE journal_entry_id = v_pje AND kind = 'SPREAD'), 'makas geliri ayrı satırda 139,20 TRY';
  ASSERT (SELECT credit FROM ledger_line WHERE journal_entry_id = v_pje AND account_id = fn_sys_account('FX_SPREAD_INCOME', 'TRY')) = 139.20,
         'makas geliri FX_SPREAD_INCOME hesabında';
  ASSERT NOT EXISTS (SELECT 1 FROM ledger_line WHERE journal_entry_id = v_pje AND account_id = fn_sys_account('FX_GAIN_LOSS', 'TRY')
                       AND credit = 640.00 + 139.20), 'makas kur farkına karışmaz';
  SELECT * INTO v_ow FROM wallet WHERE crm_account_id = v_owner AND currency_code = 'TRY';
  ASSERT v_ow.available_balance = 27700.80, 'topluluk sahibi müşteri kuruyla alır: 27.700,80 TRY';
  ASSERT (SELECT amount_local FROM financial_transaction WHERE transaction_id = v_txn) = 27700.80, 'işlem kaydında ödenen tutar';
  ASSERT NOT EXISTS (SELECT 1 FROM v_recon_journal_balance), 'tüm kayıtlar dengeli';
  ASSERT NOT EXISTS (SELECT 1 FROM v_recon_wallet_ledger WHERE wallet_id = v_ow.wallet_id), 'cüzdan defterle tutar';
  RAISE NOTICE 'PASS 410-b S11: gerçekleşen kur farkı 640,00 TRY ve makas geliri 139,20 TRY fx_ledger''da ayrı satırlarda; sahibe 27.700,80 TRY';

  -- (c) kambiyo sonucu raporunda makas ayrı sütun
  SELECT * INTO v_after FROM v_fx_result WHERE period_month = date_trunc('month', current_date) AND functional_currency = 'TRY';
  ASSERT v_after.spread - COALESCE(v_before.spread, 0) = 139.20 AND v_after.realized - COALESCE(v_before.realized, 0) = 640.00,
         'v_fx_result: makas 139,20, gerçekleşen 640,00';
  RAISE NOTICE 'PASS 410-c kambiyo sonucu makas gelirini gerçekleşen/gerçekleşmemiş kur farkından ayrı verir';

  -- (d) çekimde makas: 3.500 TRY USD olarak; 3.500 ÷ 35,00 = 100 USD, makasla 99,50 USD, gelir 0,50 USD (= 17,40 TRY)
  v_w := fn_withdrawal_request('T', 'sw' || k, v_ow.wallet_id, 3500, v_iban, v_owner);
  ASSERT fn_withdrawal_set_target(v_w, 'USD', v_owner) = 99.50, 'kullanıcıya makaslı tutar gösterilir';
  SELECT * INTO v_wd FROM withdrawal WHERE withdrawal_id = v_w;
  ASSERT v_wd.spread_rule_id = v_rule AND v_wd.spread_rate = 0.005 AND v_wd.spread_amount = 0.50, 'çekimde makas sabitlenir';
  UPDATE withdrawal SET two_factor_verified_at = now() WHERE withdrawal_id = v_w;
  v_txn := fn_withdrawal_complete(v_w, v_owner);
  SELECT journal_entry_id INTO v_wje FROM journal_entry WHERE source_transaction_id = v_txn;
  ASSERT (SELECT credit FROM ledger_line WHERE journal_entry_id = v_wje AND account_id = fn_sys_account('PSP_CLEARING', 'USD')) = 99.50
     AND (SELECT credit FROM ledger_line WHERE journal_entry_id = v_wje AND account_id = fn_sys_account('FX_SPREAD_INCOME', 'USD')) = 0.50,
         'bankaya 99,50 USD, makas geliri 0,50 USD';
  ASSERT (SELECT amount = 17.40 AND source_currency = 'USD' AND source_amount = 0.50 FROM fx_ledger
           WHERE journal_entry_id = v_wje AND kind = 'SPREAD'), 'fx_ledger''da fonksiyonel para karşılığı 17,40 TRY';
  ASSERT NOT EXISTS (SELECT 1 FROM v_recon_journal_balance), 'çekim kaydı dengeli';
  -- aynı para biriminde çekimde makas yok
  v_w := fn_withdrawal_request('T', 'sx' || k, v_ow.wallet_id, 100, v_iban, v_owner);
  ASSERT fn_withdrawal_set_target(v_w, 'TRY', v_owner) = 100
     AND (SELECT spread_amount = 0 AND spread_rule_id IS NULL FROM withdrawal WHERE withdrawal_id = v_w), 'dönüşümsüz çekimde makas yok';
  RAISE NOTICE 'PASS 410-d çekimde makas talep anında sabitlenir (100 → 99,50 USD), gelir ayrı hesaba ve fx_ledger''a yazılır';

  -- (e) ödeme ters çevrilince makas geliri de geri alınır: kalan emanetten 100 USD → makas 100 × 34,80 × 0,005 = 17,40 TRY
  v_txn := fn_campaign_payout('TEST', 'sq' || k, v_camp, v_cm, 100, v_adv);
  SELECT journal_entry_id INTO v_je FROM journal_entry WHERE source_transaction_id = v_txn;
  ASSERT (SELECT amount FROM fx_ledger WHERE journal_entry_id = v_je AND kind = 'SPREAD') = 17.40, 'ikinci ödemede 17,40';
  CALL sp_reverse_journal_entry(v_je, v_fin, 'Test: S11 ödemesi geri alındı', v_rev);
  ASSERT (SELECT amount FROM fx_ledger WHERE journal_entry_id = v_rev AND kind = 'SPREAD') = -17.40, 'ters kayıtta −17,40';
  ASSERT (SELECT sum(credit) - sum(debit) FROM ledger_line WHERE journal_entry_id IN (v_je, v_rev)
           AND account_id = fn_sys_account('FX_SPREAD_INCOME', 'TRY')) = 0, 'makas geliri hesabı sıfırlanır';
  RAISE NOTICE 'PASS 410-e ters kayıt makas gelirini hesapta ve fx_ledger''da eksiyle geri alır';

  -- (f) en özel kural seçilir; yeni oran eskisini kapatır, eski işlemler kendi kuralını taşır
  INSERT INTO fx_spread_rule (jurisdiction_id, segment, rate, valid_period) VALUES
    (NULL, NULL, 0.002, daterange(current_date, NULL)), (NULL, 'S11TEST', 0.004, daterange(current_date, NULL)),
    (1, 'S11TEST', 0.003, daterange(current_date, NULL));
  ASSERT (SELECT rate FROM fn_fx_spread(1, 'S11TEST', current_date)) = 0.003, 'ülke + segment';
  ASSERT (SELECT rate FROM fn_fx_spread(1, 'STANDARD', current_date)) = 0.005, 'ülke';
  ASSERT (SELECT rate FROM fn_fx_spread(2, 'S11TEST', current_date)) = 0.004, 'segment';
  ASSERT (SELECT rate FROM fn_fx_spread(2, 'STANDARD', current_date)) = 0.002, 'genel';
  v_rule2 := fn_fx_spread_rule_set(1, NULL, 0.006, current_date + 10, v_fin);
  ASSERT (SELECT upper(valid_period) FROM fx_spread_rule WHERE spread_rule_id = v_rule) = current_date + 10, 'eski kural kapanır';
  ASSERT (SELECT rate FROM fn_fx_spread(1, 'STANDARD', current_date + 10)) = 0.006
     AND (SELECT rate FROM fn_fx_spread(1, 'STANDARD', current_date + 9)) = 0.005, 'geçiş günü';
  ASSERT (SELECT spread_rule_id FROM fx_ledger WHERE journal_entry_id = v_pje AND kind = 'SPREAD') = v_rule, 'eski işlem eski kural';
  ASSERT EXISTS (SELECT 1 FROM audit_log WHERE table_name = 'fx_spread_rule'), 'kural değişikliği denetim izinde';
  RAISE NOTICE 'PASS 410-f en özel makas kuralı seçilir (ülke+segment > ülke > segment > genel); yeni oran eskisini kapatır, denetim izine yazılır';
END $$;
ROLLBACK;
