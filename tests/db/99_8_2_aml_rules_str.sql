-- FR-60, S17: yükleme–çekim döngüsü, çok hesaba çekim ve STR verisi (migration 445). 00_fixture.sql sonrası; her şey geri alınır.
-- Elle hesap: 100 USD yükleme, 95 USD'si tek sahibe ödendi (%95), sahibe net 76 USD geçti. 30 USD çekim %39 → vaka yok;
-- toplam 70 USD çekim %92 → vaka. Eşik: %80.
SET search_path = magfi, public;
SET magfi.audit_key = 'dev-only-audit-key';
SET magfi.data_key = 'dev-only-data-key';
\set ON_ERROR_STOP 1

BEGIN;
CREATE FUNCTION pg_temp.hesap(p_role TEXT, p_name TEXT) RETURNS wallet LANGUAGE plpgsql AS $$
DECLARE a BIGINT; i BIGINT; w wallet; BEGIN
  INSERT INTO crm_account (role, party_type, b2b_status, country_id, residency_region, display_name, full_name_enc, kyc_status)
  VALUES (p_role, 'INDIVIDUAL', 'B2C', 1, 'TR', p_name, pgp_sym_encrypt(p_name || ' Kimlik', fn_data_key()), 'VERIFIED') RETURNING crm_account_id INTO a;
  i := fn_open_wallet(a, 'USD'); SELECT * INTO w FROM wallet WHERE wallet_id = i; RETURN w;
END $$;
CREATE FUNCTION pg_temp.yukle(w wallet, p_amount NUMERIC, p_fee NUMERIC, p_at TIMESTAMPTZ) RETURNS BIGINT LANGUAGE plpgsql AS $$
DECLARE k BIGINT; t BIGINT; BEGIN
  SELECT key_id INTO k FROM fn_idem_begin('T445', gen_random_uuid()::text, repeat('a', 64));
  INSERT INTO topup (wallet_id, amount, currency_code, fee_amount, payment_method, status, idempotency_key_id)
  VALUES (w.wallet_id, p_amount, 'USD', p_fee, 'CARD', 'CONFIRMED', k) RETURNING topup_id INTO t;
  INSERT INTO financial_transaction (occurred_at, transaction_type, idempotency_key_id, advertiser_id, topup_id, amount, currency_code)
  VALUES (p_at, 'TOPUP', k, w.crm_account_id, t, p_amount, 'USD');
  UPDATE wallet SET available_balance = available_balance + p_amount - p_fee WHERE wallet_id = w.wallet_id; RETURN t;
END $$;
CREATE FUNCTION pg_temp.ode(a wallet, o wallet, p_gross NUMERIC, p_net NUMERIC) RETURNS BIGINT LANGUAGE plpgsql AS $$
DECLARE f BIGINT; je BIGINT; BEGIN
  INSERT INTO financial_transaction (occurred_at, transaction_type, advertiser_id, community_owner_id, amount, currency_code)
  VALUES (now(), 'PAYOUT', a.crm_account_id, o.crm_account_id, p_gross, 'USD') RETURNING transaction_id INTO f;
  INSERT INTO journal_entry (legal_entity_id, entry_date, entry_type, source_transaction_id, source_transaction_at)
  VALUES (fn_default_entity(), fn_entity_today(fn_default_entity()), 'PAYOUT', f, now()) RETURNING journal_entry_id INTO je;
  PERFORM fn_line(je, a.available_account_id, 'USD', p_gross, 0, now()), fn_line(je, o.available_account_id, 'USD', 0, p_net, now());
  PERFORM fn_line(je, fn_sys_account('COMMISSION_INCOME', 'USD'), 'USD', 0, p_gross - p_net, now());
  UPDATE wallet SET available_balance = available_balance - p_gross WHERE wallet_id = a.wallet_id;
  UPDATE wallet SET available_balance = available_balance + p_net WHERE wallet_id = o.wallet_id; RETURN f;
END $$;
CREATE FUNCTION pg_temp.cek(w wallet, p_amount NUMERIC, p_no INT) RETURNS BIGINT LANGUAGE sql AS $$
  SELECT fn_withdrawal_request('T445', gen_random_uuid()::text, w.wallet_id, p_amount, 'TR33000610051978645784' || (1000 + p_no), w.crm_account_id) $$;
CREATE FUNCTION pg_temp.vaka(w wallet, p_rule TEXT) RETURNS SETOF aml_case LANGUAGE sql AS $$
  SELECT * FROM aml_case WHERE crm_account_id = w.crm_account_id AND rule_code = p_rule ORDER BY aml_case_id $$;

DO $$ DECLARE a wallet; o wallet; b wallet; v_t BIGINT; v_f BIGINT; v_w1 BIGINT; v_w2 BIGINT; c aml_case; s JSONB; q RECORD; v_l BIGINT; BEGIN
  IF fn_default_entity() IS NULL THEN
    INSERT INTO legal_entity (legal_name, tax_number, registration_country_id, functional_currency) VALUES ('Test A.Ş.', '1', 1, 'TRY');
  END IF;
  INSERT INTO contact_point (crm_account_id, channel, address_enc, address_hash, is_verified, verified_at)
  VALUES (1, 'EMAIL', pgp_sym_encrypt('admin@test', fn_data_key()), repeat('c', 64), TRUE, now());

  -- (a) döngü: reklamveren → tek sahip → çekim
  a := pg_temp.hesap('ADVERTISER', 'Döngü reklamvereni'); o := pg_temp.hesap('COMMUNITY_OWNER', 'Döngü sahibi');
  v_t := pg_temp.yukle(a, 100, 0, now()); v_f := pg_temp.ode(a, o, 95, 76);
  v_w1 := pg_temp.cek(o, 30, 1);
  ASSERT NOT EXISTS (SELECT 1 FROM pg_temp.vaka(o, 'TOPUP_WITHDRAWAL_CYCLE')), '30/76 = %39: vaka yok';
  SET LOCAL ROLE magfi_app;   -- uygulamanın kısıtlı yetkisiyle
  v_w2 := fn_withdrawal_request('T445', 'cyc-2', o.wallet_id, 40, 'TR330006100519786457841001', o.crm_account_id);
  RESET ROLE;
  SELECT * INTO c FROM pg_temp.vaka(o, 'TOPUP_WITHDRAWAL_CYCLE');
  ASSERT c.status = 'OPEN' AND (c.details ->> 'inflow')::NUMERIC = 76 AND (c.details ->> 'withdrawn')::NUMERIC = 70, '70/76 = %92: vaka';
  ASSERT c.details -> 'topups' = to_jsonb(ARRAY[v_t]) AND c.details -> 'payouts' = to_jsonb(ARRAY[v_f])
     AND c.details -> 'withdrawals' = to_jsonb(ARRAY[v_w1, v_w2]) AND c.details -> 'counterparties' = to_jsonb(ARRAY[a.crm_account_id]), 'işlemler vakada';
  ASSERT (SELECT status FROM withdrawal WHERE withdrawal_id = v_w2) = 'REQUESTED', 'kural işaretler, çekimi durdurmaz';
  ASSERT EXISTS (SELECT 1 FROM notification WHERE crm_account_id = 1 AND template_code = 'AML_CYCLE_ALERT' AND related_id = c.aml_case_id)
     AND NOT EXISTS (SELECT 1 FROM notification WHERE crm_account_id IN (a.crm_account_id, o.crm_account_id) AND template_code LIKE 'AML%'), 'yalnız uyum ekibi bilir';
  RAISE NOTICE 'PASS 445-a yükleme → tek sahibe ödeme → çekim döngüsü vaka açar (70/76 USD); çekim durmaz, hesap sahibine haber verilmez';

  -- (b) olağan kampanya vaka açmaz; kendi yüklemesini çekmek açar (tam eşikte); pencere dışı yükleme sayılmaz
  a := pg_temp.hesap('ADVERTISER', 'Olağan reklamveren'); b := pg_temp.hesap('COMMUNITY_OWNER', 'Olağan sahip');
  PERFORM pg_temp.yukle(a, 100, 0, now()), pg_temp.ode(a, b, 30, 24), pg_temp.cek(b, 24, 1);
  ASSERT NOT EXISTS (SELECT 1 FROM pg_temp.vaka(b, 'TOPUP_WITHDRAWAL_CYCLE')), 'yüklemenin %30''u: döngü değil';
  b := pg_temp.hesap('COMMUNITY_OWNER', 'Kendi yükleyen');
  PERFORM pg_temp.yukle(b, 102, 2, now()), pg_temp.cek(b, 79, 1);
  ASSERT NOT EXISTS (SELECT 1 FROM pg_temp.vaka(b, 'TOPUP_WITHDRAWAL_CYCLE')), '79/100 eşik altı';
  PERFORM pg_temp.cek(b, 1, 1);
  ASSERT (SELECT count(*) FROM pg_temp.vaka(b, 'TOPUP_WITHDRAWAL_CYCLE')) = 1, '80/100 tam eşik';
  b := pg_temp.hesap('COMMUNITY_OWNER', 'Eski yükleyen');
  PERFORM pg_temp.yukle(b, 100, 0, now() - INTERVAL '73 hours'), pg_temp.cek(b, 100, 1);
  ASSERT NOT EXISTS (SELECT 1 FROM pg_temp.vaka(b, 'TOPUP_WITHDRAWAL_CYCLE')), '72 saat dışı';
  RAISE NOTICE 'PASS 445-b olağan kampanya (yüklemenin 0,30''u) ve pencere dışı yükleme vaka açmaz; kendi yüklemesini çekmek tam 0,80 eşiğinde açar';

  -- (c) kısa sürede çok hesaba çekim; eşik parametredir
  b := pg_temp.hesap('COMMUNITY_OWNER', 'Çok hesaplı'); UPDATE wallet SET available_balance = 500 WHERE wallet_id = b.wallet_id;
  PERFORM pg_temp.cek(b, 10, 1), pg_temp.cek(b, 10, 1), pg_temp.cek(b, 10, 1), pg_temp.cek(b, 10, 2);
  ASSERT NOT EXISTS (SELECT 1 FROM pg_temp.vaka(b, 'MULTI_ACCOUNT_WITHDRAWAL')), 'dört çekim, iki hesap: vaka yok';
  PERFORM pg_temp.cek(b, 10, 3); PERFORM pg_temp.cek(b, 10, 4);
  ASSERT (SELECT count(*) = 1 AND bool_and((details ->> 'accounts')::INT = 4 AND jsonb_array_length(details -> 'withdrawals') = 6)
            FROM pg_temp.vaka(b, 'MULTI_ACCOUNT_WITHDRAWAL')), 'üçüncü hesapta tek vaka, dördüncüde güncellenir';
  UPDATE fraud_rule SET is_active = FALSE WHERE rule_code = 'MULTI_ACCOUNT_WITHDRAWAL';
  b := pg_temp.hesap('COMMUNITY_OWNER', 'Kural kapalı'); UPDATE wallet SET available_balance = 500 WHERE wallet_id = b.wallet_id;
  PERFORM pg_temp.cek(b, 10, 1), pg_temp.cek(b, 10, 2), pg_temp.cek(b, 10, 3);
  ASSERT NOT EXISTS (SELECT 1 FROM pg_temp.vaka(b, 'MULTI_ACCOUNT_WITHDRAWAL')), 'kapalı kural çalışmaz';
  BEGIN UPDATE fraud_rule SET min_accounts = NULL WHERE rule_code = 'MULTI_ACCOUNT_WITHDRAWAL'; RAISE EXCEPTION 'parametresiz kural';
  EXCEPTION WHEN check_violation THEN NULL; END;
  RAISE NOTICE 'PASS 445-c 24 saatte üçüncü farklı banka hesabı vaka açar, açık vaka güncellenir; kural tablodan kapatılır, parametresiz olamaz';

  -- (d) STR yükü yapılı ve şifreli: vaka, kural, hesap, ülke, işlemler, tutarlar, inceleme sonucu
  PERFORM fn_aml_case_review(c.aml_case_id, 'REPORT', 'Paravan kampanya şüphesi', 1);
  SELECT x.* INTO q FROM external_compliance_queue x JOIN aml_case z ON z.str_queue_id = x.queue_id WHERE z.aml_case_id = c.aml_case_id;
  s := pgp_sym_decrypt(q.payload_enc, fn_data_key())::JSONB;
  ASSERT q.target_system = 'STR' AND q.payload_hash = encode(digest(pgp_sym_decrypt(q.payload_enc, fn_data_key()), 'sha256'), 'hex'), 'kuyruk ve özet';
  ASSERT s ->> 'country' = 'TR' AND (s #>> '{case,id}')::BIGINT = c.aml_case_id AND s #>> '{rule,code}' = 'TOPUP_WITHDRAWAL_CYCLE'
     AND s #>> '{account,name}' = 'Döngü sahibi Kimlik' AND s #>> '{review,result}' = 'Paravan kampanya şüphesi' AND s #>> '{review,reviewed_by}' = '1', 'başlık';
  ASSERT (SELECT count(*) = 4 AND sum((x ->> 'amount')::NUMERIC) FILTER (WHERE x ->> 'type' = 'WITHDRAWAL') = 70
             AND bool_or(x ->> 'type' = 'TOPUP' AND (x ->> 'amount')::NUMERIC = 100) AND bool_or(x ->> 'type' = 'PAYOUT' AND (x ->> 'amount')::NUMERIC = 95)
             AND bool_or(x ->> 'bank_account' = 'TR330006100519786457841001') FROM jsonb_array_elements(s -> 'transactions') x), 'dört işlem, tutarlarıyla';
  ASSERT (SELECT count(*) = 3 AND bool_or(x ->> 'type' = 'WITHDRAWAL' AND x ->> 'currency' = 'USD' AND (x ->> 'count')::INT = 2 AND (x ->> 'amount')::NUMERIC = 70)
            FROM jsonb_array_elements(s -> 'totals') x), 'toplamlar';
  RAISE NOTICE 'PASS 445-d STR yükü yapılı ve şifreli kuyrukta: vaka, kural, hesap, ülke, 4 işlem, toplamlar, inceleme sonucu';

  -- (e) S17: yaptırım eşleşmesinde bekletilen çekim STR'de de yer alır
  b := pg_temp.hesap('COMMUNITY_OWNER', 'Listedeki'); UPDATE wallet SET available_balance = 500 WHERE wallet_id = b.wallet_id;
  v_w1 := pg_temp.cek(b, 25, 1);
  SELECT list_version_id INTO v_l FROM fn_sanctions_list_seen('TEST', 'T-445', now(), 1);
  PERFORM fn_sanctions_record(b.crm_account_id, 'LIST_UPDATE', v_l, 'MATCH', '[{"ref": "TEST-SDN-0445", "name": "Listedeki", "score": 1.0}]', NULL, NULL);
  ASSERT (SELECT status FROM withdrawal WHERE withdrawal_id = v_w1) = 'PENDING_APPROVAL', 'S17: çekim Onay Bekliyor';
  SELECT * INTO c FROM pg_temp.vaka(b, 'SANCTIONS_MATCH');
  PERFORM fn_aml_case_review(c.aml_case_id, 'REPORT', 'Listedeki kişi', 1);
  SELECT pgp_sym_decrypt(x.payload_enc, fn_data_key())::JSONB INTO s FROM external_compliance_queue x WHERE x.reference_type = 'AML_CASE' AND x.reference_id = c.aml_case_id;
  ASSERT s #>> '{evidence,matches,0,ref}' = 'TEST-SDN-0445' AND s #>> '{evidence,list}' = 'TEST T-445' AND s #>> '{rule,description}' IS NOT NULL
     AND jsonb_array_length(s -> 'transactions') = 1 AND (s #>> '{transactions,0,id}')::BIGINT = v_w1 AND s #>> '{transactions,0,status}' = 'PENDING_APPROVAL', 'S17 STR';
  RAISE NOTICE 'PASS 445-e S17: eşleşen kullanıcının bekleyen çekimi Onay Bekliyor''a alınır; eşleşme, liste sürümü ve çekim STR yükünde';
END $$;
ROLLBACK;
