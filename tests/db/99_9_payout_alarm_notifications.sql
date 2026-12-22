-- FR-54, NFR-13 bildirimleri (migration 460): hakediş serbest kalınca ve itirazla geri alınınca topluluk sahibine,
-- eşik alarmı açılınca yöneticiye bildirim kuyruğa yazılır. 00_fixture.sql sonrası çalışır; her şey geri alınır.
SET search_path = magfi, public;
SET magfi.audit_key = 'dev-only-audit-key';
SET magfi.data_key = 'dev-only-data-key';
\set ON_ERROR_STOP 1

BEGIN;
DO $$ DECLARE k TEXT := encode(gen_random_bytes(5), 'hex'); v_fin BIGINT; v_adv BIGINT; v_owner BIGINT; v_admin BIGINT; v_aw RECORD;
              v_id BIGINT; v_je BIGINT; v_camp BIGINT; v_cm BIGINT; v_txn BIGINT; h RECORD; n RECORD; BEGIN
  IF fn_default_entity() IS NULL THEN
    INSERT INTO legal_entity (legal_name, tax_number, registration_country_id, functional_currency) VALUES ('Test A.Ş.', '1', 1, 'TRY');
  END IF;
  INSERT INTO crm_account (role, party_type, b2b_status, country_id, residency_region, display_name)
  VALUES ('FINANCE', 'INDIVIDUAL', 'B2C', 1, 'TR', 'Bildirim finans') RETURNING crm_account_id INTO v_fin;
  INSERT INTO crm_account (role, party_type, b2b_status, country_id, residency_region, display_name)
  VALUES ('PLATFORM_ADMIN', 'INDIVIDUAL', 'B2C', 1, 'TR', 'Bildirim yönetici') RETURNING crm_account_id INTO v_admin;
  v_adv := fn_register_user('ADVERTISER', 'na_' || k, 'demo1234', 'Bildirim reklamveren', 'KZ', 'B2B', NULL);
  v_owner := fn_register_user('COMMUNITY_OWNER', 'no_' || k, 'demo1234', 'Bildirim sahibi', 'KZ', 'B2C', NULL);
  INSERT INTO contact_point (crm_account_id, channel, address_enc, address_hash, is_verified, verified_at, is_primary)
  SELECT a, 'EMAIL', pgp_sym_encrypt(a || '@magfi.local', 'dev'), encode(digest(a || '@magfi.local' || k, 'sha256'), 'hex'), TRUE, now(), TRUE
    FROM unnest(ARRAY[v_owner, v_admin]) a;
  UPDATE crm_account SET segment = 'N460TEST', kyc_status = 'VERIFIED' WHERE crm_account_id = v_owner;
  PERFORM fn_payout_hold_rule_set(4, 'N460TEST', 7, current_date, v_fin);

  v_id := fn_open_wallet(v_adv, 'USD'); SELECT * INTO v_aw FROM wallet WHERE wallet_id = v_id;
  INSERT INTO journal_entry (legal_entity_id, entry_date, entry_type, description) VALUES (fn_default_entity(), current_date, 'TOPUP', 'test hazırlık')
  RETURNING journal_entry_id INTO v_je;
  PERFORM fn_line(v_je, v_aw.available_account_id, 'USD', 0, 500, now());
  PERFORM fn_line(v_je, fn_sys_account('PSP_CLEARING', 'USD'), 'USD', 500, 0, now());
  UPDATE wallet SET available_balance = available_balance + 500 WHERE wallet_id = v_aw.wallet_id;
  v_camp := fn_campaign_create(v_adv, 'Bildirim kampanyası', 'USD', 500, now(), now() + INTERVAL '5 days');
  PERFORM fn_campaign_fund('TEST', 'nf' || k, v_camp, 500, v_adv);
  INSERT INTO community (owner_id, external_id, title, country_id, currency_code)
  VALUES (v_owner, '-99' || v_owner, 'Bildirim topluluğu', 4, 'USD') RETURNING community_id INTO v_cm;
  v_txn := fn_campaign_payout('TEST', 'np' || k, v_camp, v_cm, 100, v_adv);
  SELECT * INTO h FROM payout_hold WHERE transaction_id = v_txn;
  ASSERT h.status = 'HELD' AND h.remaining = 100, 'hakediş beklemede (komisyon kuralı yok: 100 USD)';

  -- (a) itiraz: topluluk sahibine geri alınan tutarla bildirim
  PERFORM fn_payout_dispute(h.payout_hold_id, 30, 'INVALID_TRAFFIC', 'Gösterimlerin bir kısmı bot trafiği', v_adv);
  SELECT * INTO n FROM notification WHERE crm_account_id = v_owner AND template_code = 'PAYOUT_DISPUTED';
  ASSERT FOUND AND n.status = 'QUEUED' AND n.related_type = 'PAYOUT_HOLD' AND n.related_id = h.payout_hold_id, 'itiraz bildirimi kuyrukta';
  ASSERT (n.template_params ->> 'amount')::NUMERIC = 30 AND n.template_params ->> 'currency' = 'USD'
     AND n.template_params ->> 'community' = 'Bildirim topluluğu', format('itiraz bildirimi parametreleri (%s)', n.template_params);
  RAISE NOTICE 'PASS 460-a hakediş itirazla geri alınınca topluluk sahibine tutar ve toplulukla bildirim gider (FR-54)';

  -- (b) serbest kalma: kalan 70 USD için bildirim; kural yoksa (itiraz yok, serbest yok) bildirim de yok
  UPDATE payout_hold SET held_at = held_at - INTERVAL '7 days', release_at = release_at - INTERVAL '7 days'
   WHERE payout_hold_id = h.payout_hold_id;
  ASSERT fn_payout_release_due() = 1, 'hakediş serbest';
  SELECT * INTO n FROM notification WHERE crm_account_id = v_owner AND template_code = 'PAYOUT_RELEASED';
  ASSERT FOUND AND (n.template_params ->> 'amount')::NUMERIC = 70, 'serbest kalma bildirimi kalan 70 USD ile';
  ASSERT (SELECT count(*) FROM notification WHERE crm_account_id = v_owner AND template_code IN ('PAYOUT_RELEASED','PAYOUT_DISPUTED')) = 2,
         'her olay için tek bildirim';
  RAISE NOTICE 'PASS 460-b bekleme süresi dolunca topluluk sahibine kullanılabilir hale gelen tutarla bildirim gider (FR-54)';

  -- (c) eşik alarmı açılınca yöneticiye bildirim; sorun sürerken ikinci bildirim yok
  UPDATE alarm_threshold SET is_active = (metric_code = 'BREAKER_OPEN');
  PERFORM fn_breaker_record('VIES', FALSE, 'x'); PERFORM fn_breaker_record('VIES', FALSE, 'x'); PERFORM fn_breaker_record('VIES', FALSE, 'x');
  ASSERT fn_alarm_check() = 1, 'açık devre alarmı';
  SELECT * INTO n FROM notification WHERE crm_account_id = v_admin AND template_code = 'ALARM_RAISED';
  ASSERT FOUND AND n.template_params ->> 'metric' = 'BREAKER_OPEN' AND n.template_params ->> 'value' = '1'
     AND n.template_params ->> 'threshold' = '0', format('alarm bildirimi (%s)', n.template_params);
  ASSERT fn_alarm_check() = 0, 'sorun sürüyor';
  ASSERT (SELECT count(*) FROM notification WHERE crm_account_id = v_admin AND template_code = 'ALARM_RAISED') = 1, 'tek bildirim';
  ASSERT NOT EXISTS (SELECT 1 FROM notification WHERE crm_account_id = v_fin AND template_code = 'ALARM_RAISED'), 'finansa gitmez';
  RAISE NOTICE 'PASS 460-c eşik alarmı açılınca yöneticiye ölçüt, değer ve eşikle bildirim gider; sorun sürerken tekrar gitmez (NFR-13)';
END $$;
ROLLBACK;
