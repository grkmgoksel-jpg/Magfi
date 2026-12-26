-- FR-57 limit ve ücret kuralı (migration 555): kural seçimi, günlük/aylık limit, çekim ücreti, kural sürümü.
-- 00_fixture.sql sonrası; her şey geri alınır.
SET search_path = magfi, public;
SET magfi.audit_key = 'dev-only-audit-key';
SET magfi.data_key = 'dev-only-data-key';
\set ON_ERROR_STOP 1

BEGIN;
SET LOCAL ROLE magfi_app;   -- uygulamanın yetkileriyle çalışır
DO $$ DECLARE k TEXT := encode(gen_random_bytes(5), 'hex'); v_tr BIGINT; v_ro BIGINT; v_a BIGINT; v_o BIGINT; v_w BIGINT; v_ow BIGINT; v_gen BIGINT; v_ctry BIGINT;
  v_seg BIGINT; v_id BIGINT; v_txn BIGINT; r RECORD; v_iban TEXT := 'TR330006100519786457841326'; v_i INT; BEGIN
  SELECT jurisdiction_id INTO v_tr FROM jurisdiction WHERE iso_country_code = 'TR' AND level = 'COUNTRY';
  SELECT jurisdiction_id INTO v_ro FROM jurisdiction WHERE iso_country_code = 'RO' AND level = 'COUNTRY';
  v_a := fn_register_user('ADVERTISER', 'lim_' || k, 'demo1234', 'Limit A', 'TR', 'B2B', NULL);
  v_o := fn_register_user('COMMUNITY_OWNER', 'limo_' || k, 'demo1234', 'Limit O', 'TR', 'B2C', NULL);
  SELECT wallet_id INTO v_w FROM wallet WHERE crm_account_id = v_a AND currency_code = 'USD';
  RESET ROLE; v_ow := fn_open_wallet(v_o, 'USD'); SET LOCAL ROLE magfi_app;   -- hazırlık: iç fonksiyon uygulamaya kapalıdır (720)

  -- (a) kural yalnız finans/yöneticiden, tutarlı değerlerle
  BEGIN PERFORM fn_limit_rule_set('TOPUP', NULL, NULL, 'USD', 10, 1000, NULL, NULL, 0, 0, current_date, v_a); RAISE EXCEPTION 'reklamveren kural ekledi';
  EXCEPTION WHEN insufficient_privilege THEN NULL; END;
  FOR v_i IN 1..5 LOOP
    BEGIN
      CASE v_i WHEN 1 THEN PERFORM fn_limit_rule_set('TOPUP', NULL, NULL, 'USD', 100, 50, NULL, NULL, 0, 0, current_date, 2);
               WHEN 2 THEN PERFORM fn_limit_rule_set('TOPUP', NULL, NULL, 'USD', 10, 50, 500, 400, 0, 0, current_date, 2);
               WHEN 3 THEN PERFORM fn_limit_rule_set('TOPUP', NULL, NULL, 'USD', 10, 50, NULL, NULL, 1.5, 0, current_date, 2);
               WHEN 4 THEN PERFORM fn_limit_rule_set('TOPUP', NULL, NULL, 'USD', 10, 50, NULL, NULL, 0, 0, current_date - 1, 2);
               ELSE PERFORM fn_limit_rule_set('TOPUP', NULL, NULL, 'USD', 10, 50, 5, NULL, 0, 0, current_date, 2); END CASE;
      RAISE EXCEPTION 'geçersiz kural kabul edildi: %', v_i;
    EXCEPTION WHEN SQLSTATE 'MG069' THEN NULL; END;
  END LOOP;
  v_gen := fn_limit_rule_set('TOPUP', NULL, NULL, 'USD', 10, 1000, 300, 500, 0.02, 1, current_date, 2);
  RAISE NOTICE 'PASS 555-a limit kuralını yalnız finans ekler; çelişkili tutar, oran ve geçmiş tarih reddedilir (MG069)';

  -- (b) seçim: ülke + segment > ülke > segment > genel; başka ülkenin kuralı uygulanmaz
  PERFORM fn_limit_rule_set('TOPUP', v_ro, NULL, 'USD', 1, 2, NULL, NULL, 0, 0, current_date, 2);
  ASSERT (SELECT limit_fee_rule_id FROM fn_limit_rule('TOPUP', v_tr, 'STANDARD', 'USD')) = v_gen, 'Romanya kuralı Türkiye hesabına uygulanmaz';
  v_seg := fn_limit_rule_set('TOPUP', NULL, 'premium', 'USD', 10, 9000, NULL, NULL, 0.01, 0, current_date, 2);
  ASSERT (SELECT limit_fee_rule_id FROM fn_limit_rule('TOPUP', v_tr, 'PREMIUM', 'USD')) = v_seg AND
         (SELECT limit_fee_rule_id FROM fn_limit_rule('TOPUP', v_tr, 'STANDARD', 'USD')) = v_gen, 'segment kuralı yalnız kendi segmentine';
  v_ctry := fn_limit_rule_set('TOPUP', v_tr, NULL, 'USD', 20, 1000, 300, 500, 0.02, 1, current_date, 2);
  ASSERT (SELECT limit_fee_rule_id FROM fn_limit_rule('TOPUP', v_tr, 'PREMIUM', 'USD')) = v_ctry, 'ülke kuralı segmentten önce gelir';
  ASSERT NOT EXISTS (SELECT 1 FROM fn_limit_rule('TOPUP', v_tr, 'STANDARD', 'SAR')), 'kural yoksa boş';
  RAISE NOTICE 'PASS 555-b en özel kural uygulanır: ülke ve segment, ülke, segment, genel; başka ülkenin kuralı uygulanmaz';

  -- (c) günlük ve aylık limit
  v_id := fn_topup_create('TEST', 'lim1-' || k, v_w, 200, 'CARD', v_a);
  ASSERT (SELECT fee_amount = 4 AND limit_fee_rule_id = v_ctry FROM topup WHERE topup_id = v_id), 'ücret ve kural sürümü yüklemede';
  BEGIN PERFORM fn_topup_create('TEST', 'lim2-' || k, v_w, 100.01, 'CARD', v_a); RAISE EXCEPTION 'günlük limit aşıldı';
  EXCEPTION WHEN SQLSTATE 'MG068' THEN NULL; END;
  PERFORM fn_topup_create('TEST', 'lim3-' || k, v_w, 100, 'CARD', v_a);   -- tam sınır
  SELECT * INTO r FROM fn_limit_usage('TOPUP', v_w);
  ASSERT r.used_today = 300 AND r.used_month = 300, format('kullanılan %s / %s', r.used_today, r.used_month);
  PERFORM fn_transition_state('TOPUP', v_id, 'FAILED', v_a, 'kart reddi');
  ASSERT (SELECT used_today FROM fn_limit_usage('TOPUP', v_w)) = 100, 'başarısız yükleme limiti doldurmaz';
  PERFORM fn_topup_create('TEST', 'lim4-' || k, v_w, 200, 'CARD', v_a);
  RAISE NOTICE 'PASS 555-c günlük limit aşılınca MG068, sınırdaki tutar geçer, başarısız yükleme sayılmaz';
END $$;
RESET ROLE;
DO $$ DECLARE v_a BIGINT; v_o BIGINT; v_w BIGINT; v_ow BIGINT; v_id BIGINT; v_txn BIGINT; v_rule BIGINT; v_iban TEXT := 'TR330006100519786457841326'; v_n INT; BEGIN
  SELECT max(crm_account_id) FILTER (WHERE role = 'ADVERTISER'), max(crm_account_id) FILTER (WHERE role = 'COMMUNITY_OWNER') INTO v_a, v_o FROM crm_account WHERE display_name IN ('Limit A','Limit O');
  SELECT wallet_id INTO v_w FROM wallet WHERE crm_account_id = v_a AND currency_code = 'USD';
  SELECT wallet_id INTO v_ow FROM wallet WHERE crm_account_id = v_o AND currency_code = 'USD';
  -- önceki güne alınan işlem günlük değil aylık limite sayılır (ayın ilk günü çalışırsa ikisine de sayılmaz)
  UPDATE topup SET created_at = date_trunc('day', now() AT TIME ZONE 'Europe/Istanbul') AT TIME ZONE 'Europe/Istanbul' - INTERVAL '1 second' WHERE wallet_id = v_w;
  ASSERT (SELECT used_today FROM fn_limit_usage('TOPUP', v_w)) = 0, 'gün yerel takvimle başlar';
  IF extract(day FROM now() AT TIME ZONE 'Europe/Istanbul') > 1 THEN
    ASSERT (SELECT used_month FROM fn_limit_usage('TOPUP', v_w)) = 300, 'dünkü işlem aylık limitte';
    BEGIN PERFORM fn_topup_create('TEST', 'lim5-' || v_w, v_w, 201, 'CARD', v_a); RAISE EXCEPTION 'aylık limit aşıldı';
    EXCEPTION WHEN SQLSTATE 'MG068' THEN NULL; END;
  END IF;
  PERFORM fn_topup_create('TEST', 'lim6-' || v_w, v_w, 200, 'CARD', v_a);
  RAISE NOTICE 'PASS 555-d gün ve ay hesabın ülkesinin takvimiyle başlar; aylık limit önceki günleri de sayar (MG068)';

  -- (e) çekim: ücret tutardan düşülür, gelir yazılır, kural sürümü işlemde; iptal limiti geri verir
  v_rule := fn_limit_rule_set('WITHDRAWAL', NULL, NULL, 'USD', 10, 1000, 250, NULL, 0.01, 2, current_date, 2);
  UPDATE wallet SET available_balance = 1000 WHERE wallet_id = v_ow;
  BEGIN PERFORM fn_withdrawal_request('TEST', 'wl0-' || v_ow, v_ow, 251, v_iban, v_o); RAISE EXCEPTION 'günlük çekim limiti aşıldı';
  EXCEPTION WHEN SQLSTATE 'MG068' THEN NULL; END;
  v_id := fn_withdrawal_request('TEST', 'wl1-' || v_ow, v_ow, 250, v_iban, v_o);
  PERFORM fn_withdrawal_cancel(v_id, v_o);
  v_id := fn_withdrawal_request('TEST', 'wl2-' || v_ow, v_ow, 250, v_iban, v_o);
  ASSERT (SELECT fee_amount = 2.5 AND limit_fee_rule_id = v_rule FROM withdrawal WHERE withdrawal_id = v_id), 'ücret %1';
  UPDATE withdrawal SET two_factor_verified_at = now() WHERE withdrawal_id = v_id;
  v_txn := fn_withdrawal_complete(v_id, v_o);
  ASSERT (SELECT limit_fee_rule_id = v_rule AND amount = 250 FROM financial_transaction WHERE transaction_id = v_txn), 'kural sürümü işlem kaydında';
  ASSERT (SELECT array_agg(a.account_type || ':' || (l.debit - l.credit)::NUMERIC(10,2) ORDER BY l.line_no) FROM journal_entry e JOIN ledger_line l USING (journal_entry_id)
            JOIN account a USING (account_id) WHERE e.source_transaction_id = v_txn) = ARRAY['WALLET_HELD:250.00', 'FEE_INCOME:-2.50', 'PSP_CLEARING:-247.50'],
         'bankaya 247,50 gider, 2,50 gelir yazılır';
  ASSERT (SELECT available_balance = 750 AND held_balance = 0 FROM wallet WHERE wallet_id = v_ow), 'cüzdandan 250 çıkar';
  RAISE NOTICE 'PASS 555-e çekim ücreti tutardan düşülür ve gelir yazılır; kural sürümü işlem kaydında; iptal edilen çekim limite sayılmaz';

  -- çevrilen çekim: ücret çevrimden önce düşülür (100 − 2) × 0,9
  UPDATE crm_account SET kyc_status = 'VERIFIED' WHERE crm_account_id = v_o;
  INSERT INTO fx_rate (base_currency, quote_currency, rate, rate_type, fx_provider_id, valid_from, is_fallback)
  SELECT 'USD', 'CHF', 0.9, 'BUY', fx_provider_id, now() - INTERVAL '1 minute', FALSE FROM fx_provider WHERE provider_code = 'TCMB';
  PERFORM fn_limit_rule_set('WITHDRAWAL', (SELECT jurisdiction_id FROM jurisdiction WHERE iso_country_code = 'TR' AND level = 'COUNTRY'), NULL, 'USD', 10, 1000, NULL, NULL, 0.01, 2, current_date, 2);
  v_id := fn_withdrawal_request('TEST', 'wl3-' || v_ow, v_ow, 100, v_iban, v_o);
  ASSERT fn_withdrawal_set_target(v_id, 'CHF', v_o) = 88.2, 'ücret çevrimden önce düşülür';
  UPDATE withdrawal SET two_factor_verified_at = now() WHERE withdrawal_id = v_id;
  v_txn := fn_withdrawal_complete(v_id, v_o);
  SET CONSTRAINTS ALL IMMEDIATE; SET CONSTRAINTS ALL DEFERRED;   -- yevmiye dengesi
  RAISE NOTICE 'PASS 555-f başka para biriminde çekimde ücret çevrimden önce düşülür, kayıt iki para biriminde de dengeli';

  -- (g) S20(b): 2.000 iade, 1 ücret → 1.999 iade edilir, kullanılabilir bakiye 0, ücret ayrı gelir satırı
  UPDATE wallet SET available_balance = 0 WHERE wallet_id = v_w;
  PERFORM fn_limit_rule_set('TOPUP', (SELECT jurisdiction_id FROM jurisdiction WHERE iso_country_code = 'TR' AND level = 'COUNTRY'), 'S20B', 'USD', 0, NULL, NULL, NULL, 0, 0, current_date, 2);
  UPDATE crm_account SET segment = 'S20B' WHERE crm_account_id = v_a;
  v_rule := fn_limit_rule_set('REFUND', NULL, NULL, 'USD', 0, NULL, NULL, NULL, 0, 1, current_date, 2);
  v_id := fn_topup_create('TEST', 'rf1-' || v_w, v_w, 2000, 'CARD', v_a);
  PERFORM fn_topup_confirm(v_id, 'PSP-RF-' || v_id, v_a);
  v_txn := fn_topup_refund('TEST', 'rf2-' || v_w, v_id, 2000, 'bakiye iadesi', v_a);
  SET CONSTRAINTS ALL IMMEDIATE;
  ASSERT (SELECT available_balance FROM wallet WHERE wallet_id = v_w) = 0, 'kullanılabilir bakiye 0';
  ASSERT (SELECT amount = 2000 AND fee_amount = 1 AND limit_fee_rule_id = v_rule FROM financial_transaction WHERE transaction_id = v_txn), 'ücret ve kural sürümü işlemde';
  ASSERT (SELECT array_agg(a.account_type || ':' || (l.debit - l.credit)::NUMERIC(10,2) ORDER BY l.line_no) FROM journal_entry e JOIN ledger_line l USING (journal_entry_id)
            JOIN account a USING (account_id) WHERE e.source_transaction_id = v_txn) = ARRAY['WALLET_AVAILABLE:2000.00', 'PSP_CLEARING:-1999.00', 'FEE_INCOME:-1.00'], '1.999 iade, 1 gelir';
  ASSERT (SELECT net_amount FROM credit_note WHERE refund_transaction_id = v_txn) = 1999, 'düzeltme belgesi iade edilen tutar için';
  RAISE NOTICE 'PASS 555-g iade ücreti iade tutarından düşülür ve ayrı gelir satırıdır (S20 b: 2.000 → 1.999 + 1)';
END $$;
SET CONSTRAINTS ALL IMMEDIATE;   -- yevmiye dengesi
ROLLBACK;
