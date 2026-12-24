-- FR-53, S24: kur teklifi süreyle kilitlenir (migration 585). (c) sapma denetimi 10_tests.sql'dedir.
-- 00_fixture.sql sonrası çalışır; her şey geri alınır.
SET search_path = magfi, public;
SET magfi.audit_key = 'dev-only-audit-key';
SET magfi.data_key = 'dev-only-data-key';
\set ON_ERROR_STOP 1

BEGIN;
DO $$ DECLARE k TEXT := encode(gen_random_bytes(5), 'hex'); v_own BIGINT; v_oth BIGINT; v_fin BIGINT; w BIGINT; wo BIGINT; p BIGINT; je BIGINT;
              q fx_quote; q2 fx_quote; x BIGINT; r RECORD; v_iban TEXT := 'TR330006100519786457841326'; BEGIN
  SELECT fx_provider_id INTO p FROM fx_provider WHERE provider_code = 'TCMB';
  INSERT INTO crm_account (role, party_type, b2b_status, country_id, residency_region, display_name)
  SELECT 'FINANCE', 'INDIVIDUAL', 'B2C', jurisdiction_id, 'TR', 'Teklif finans' FROM jurisdiction WHERE iso_country_code = 'TR' AND level = 'COUNTRY'
  RETURNING crm_account_id INTO v_fin;
  v_own := fn_register_user('COMMUNITY_OWNER', 'qo_' || k, 'demo1234', 'Teklif sahibi', 'TR', 'B2C', NULL);
  v_oth := fn_register_user('COMMUNITY_OWNER', 'qx_' || k, 'demo1234', 'Başka sahip', 'TR', 'B2C', NULL);
  UPDATE limit_fee_rule SET min_amount = 0, max_amount = NULL, daily_limit = NULL, monthly_limit = NULL, fee_rate = 0, fee_min = 0 WHERE operation_type = 'WITHDRAWAL';
  UPDATE crm_account SET kyc_status = 'VERIFIED' WHERE crm_account_id = v_own;
  w := fn_open_wallet(v_own, 'USD'); wo := fn_open_wallet(v_oth, 'USD');
  FOR r IN SELECT * FROM wallet WHERE wallet_id IN (w, wo) LOOP
    INSERT INTO journal_entry (legal_entity_id, entry_date, entry_type, description, created_by)
    VALUES (fn_default_entity(), fn_entity_today(fn_default_entity()), 'TOPUP', 'test bakiyesi', v_fin) RETURNING journal_entry_id INTO je;
    PERFORM fn_line(je, fn_sys_account('CASH', 'USD'), 'USD', 500, 0, now());
    PERFORM fn_line(je, r.available_account_id, 'USD', 0, 500, now());
    UPDATE wallet SET available_balance = 500 WHERE wallet_id = r.wallet_id;
  END LOOP;
  UPDATE fx_rate SET review_status = 'REJECTED' WHERE (base_currency, quote_currency) IN (('USD','TRY'), ('TRY','USD'));
  INSERT INTO fx_rate (base_currency, quote_currency, rate, rate_type, fx_provider_id, valid_from) VALUES ('USD', 'TRY', 40, 'BUY', p, now() - INTERVAL '1 minute');

  -- (b) teklif kilitlidir: kur değişse de gösterilen tutar gerçekleşir
  q := fn_fx_quote_create(w, 100, 'TRY', v_own);
  ASSERT q.target_amount + q.spread_amount = 4000 AND q.rate = 40 AND q.expires_at - q.created_at BETWEEN INTERVAL '59 seconds' AND INTERVAL '61 seconds', 'teklif';
  INSERT INTO fx_rate (base_currency, quote_currency, rate, rate_type, fx_provider_id, valid_from) VALUES ('USD', 'TRY', 41, 'BUY', p, now());
  x := fn_withdrawal_request('TEST', 'w1' || k, w, 100, v_iban, v_own);
  ASSERT fn_withdrawal_apply_quote(x, q.fx_quote_id, v_own) = q.target_amount, 'kilitli tutar';
  ASSERT (SELECT target_amount = q.target_amount AND fx_rate_id = q.fx_rate_id AND target_currency = 'TRY' FROM withdrawal WHERE withdrawal_id = x), 'çekim kaydı';
  ASSERT fn_withdrawal_apply_quote(x, q.fx_quote_id, v_own) = q.target_amount, 'tekrarlanan istek aynı sonucu verir';
  q2 := fn_fx_quote_create(w, 100, 'TRY', v_own);
  ASSERT q2.rate = 41, 'yeni teklif yeni kurla';
  RAISE NOTICE 'PASS 585-a S24 (b): süresi içindeki teklif kilitli kurla işlenir, gösterilen ve gerçekleşen tutar aynıdır';

  -- (a) süresi dolan teklif reddedilir, yenisi istenir
  x := fn_withdrawal_request('TEST', 'w2' || k, w, 100, v_iban, v_own);
  UPDATE fx_quote SET expires_at = clock_timestamp() - INTERVAL '30 seconds' WHERE fx_quote_id = q2.fx_quote_id;
  BEGIN PERFORM fn_withdrawal_apply_quote(x, q2.fx_quote_id, v_own); RAISE EXCEPTION 'süresi dolan teklif kabul edildi';
  EXCEPTION WHEN SQLSTATE 'MG075' THEN NULL; END;
  RAISE NOTICE 'PASS 585-b S24 (a): süresi dolan teklif reddedilir (MG075)';

  -- teklif başka tutar, başka hesap ya da ikinci çekim için kullanılamaz
  BEGIN PERFORM fn_withdrawal_apply_quote(x, q.fx_quote_id, v_own); RAISE EXCEPTION 'kullanılmış teklif';
  EXCEPTION WHEN SQLSTATE 'MG075' THEN NULL; END;
  q2 := fn_fx_quote_create(w, 50, 'TRY', v_own);
  BEGIN PERFORM fn_withdrawal_apply_quote(x, q2.fx_quote_id, v_own); RAISE EXCEPTION 'başka tutarın teklifi';
  EXCEPTION WHEN SQLSTATE 'MG075' THEN NULL; END;
  q2 := fn_fx_quote_create(wo, 100, 'TRY', v_oth);
  BEGIN PERFORM fn_withdrawal_apply_quote(x, q2.fx_quote_id, v_own); RAISE EXCEPTION 'başkasının teklifi';
  EXCEPTION WHEN SQLSTATE 'MG075' THEN NULL; END;
  BEGIN PERFORM fn_fx_quote_create(wo, 100, 'TRY', v_own); RAISE EXCEPTION 'başkasının cüzdanı';
  EXCEPTION WHEN SQLSTATE 'MG018' THEN NULL; END;
  BEGIN PERFORM fn_fx_quote_create(w, 9999, 'TRY', v_own); RAISE EXCEPTION 'bakiyeden fazla';
  EXCEPTION WHEN SQLSTATE 'MG001' THEN NULL; END;
  -- süre parametresi
  BEGIN PERFORM fn_fx_quote_policy_set(90, v_own); RAISE EXCEPTION 'sahip süreyi değiştirdi';
  EXCEPTION WHEN insufficient_privilege THEN NULL; END;
  PERFORM fn_fx_quote_policy_set(90, v_fin);
  q2 := fn_fx_quote_create(w, 50, 'TRY', v_own);
  ASSERT q2.expires_at - q2.created_at BETWEEN INTERVAL '89 seconds' AND INTERVAL '91 seconds', 'süre parametreden';
  ASSERT NOT has_function_privilege('magfi_app', 'fn_withdrawal_set_target(bigint, character, bigint)', 'EXECUTE'), 'uygulama teklifsiz dönüştüremez';
  RAISE NOTICE 'PASS 585-c teklif tek kullanımlıktır, hesaba ve tutara bağlıdır; süresi parametredir (FR-53)';
END $$;
SET CONSTRAINTS ALL IMMEDIATE;
ROLLBACK;
