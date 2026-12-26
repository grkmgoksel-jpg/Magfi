-- FR-05: açık teklifi olan topluluğa doğrudan ödeme yapılamaz, aynı yayın iki kez ödenmez (migration 710)
-- 00_fixture.sql sonrası çalışır; her şey geri alınır.
SET search_path = magfi, public;
SET magfi.audit_key = 'dev-only-audit-key';
SET magfi.data_key = 'dev-only-data-key';
\set ON_ERROR_STOP 1

BEGIN;
DO $$ DECLARE k TEXT := encode(gen_random_bytes(5), 'hex'); adv BIGINT; oth BIGINT; own BIGINT; c BIGINT; c2 BIGINT; a BIGINT; b BIGINT; o BIGINT; t BIGINT; s TEXT; x BIGINT; BEGIN
  adv := fn_register_user('ADVERTISER', 'oa_' || k, 'demo1234', 'Teklif veren', 'TR', 'B2C', NULL);
  oth := fn_register_user('ADVERTISER', 'ox_' || k, 'demo1234', 'Başka reklamveren', 'TR', 'B2C', NULL);
  own := fn_register_user('COMMUNITY_OWNER', 'oo_' || k, 'demo1234', 'Topluluk sahibi', 'TR', 'B2C', NULL);
  INSERT INTO community (owner_id, external_id, title, country_id, currency_code, is_listed, price_per_post)
  SELECT own, '-100' || n || (random() * 1e9)::BIGINT, 'Kanal ' || n, country_id, 'USD', TRUE, 100 FROM crm_account, generate_series(1, 2) n WHERE crm_account_id = own;
  SELECT min(community_id), max(community_id) INTO a, b FROM community WHERE owner_id = own;
  x := fn_topup_create('TEST', 'oy' || k, fn_open_wallet(adv, 'USD'), 2000, 'CARD', adv); PERFORM fn_topup_confirm(x, 'PSP-' || k, adv);
  c := fn_campaign_create(adv, 'Teklifli', 'USD', 1000, now(), now() + INTERVAL '5 days'); PERFORM fn_campaign_fund('TEST', 'oc' || k, c, 1000, adv);
  c2 := fn_campaign_create(adv, 'Teklifsiz', 'USD', 500, now(), now() + INTERVAL '5 days'); PERFORM fn_campaign_fund('TEST', 'od' || k, c2, 500, adv);
  UPDATE campaign SET ad_text = 'Test reklam metni' WHERE campaign_id IN (c, c2);

  t := fn_campaign_payout_quoted('WEB', 'p1' || k, c, a, 10, NULL, adv);
  o := fn_offer_create(c, a, 100, NULL, adv);
  FOREACH s IN ARRAY ARRAY['PENDING','ACCEPTED','PUBLISHED'] LOOP
    IF s = 'ACCEPTED' THEN PERFORM fn_offer_decide(o, TRUE, own);
    ELSIF s = 'PUBLISHED' THEN PERFORM fn_offer_publish(o, 'https://t.me/testkanali/42', own); END IF;
    ASSERT (SELECT status FROM ad_offer WHERE offer_id = o) = s, 'teklif durumu';
    BEGIN PERFORM fn_campaign_payout_quoted('WEB', s || k, c, a, 100, NULL, adv); RAISE EXCEPTION '%: doğrudan ödeme kabul edildi', s;
    EXCEPTION WHEN SQLSTATE 'MG091' THEN NULL; END;
    BEGIN PERFORM fn_payout_fx_quote_create(c, a, 100, adv); RAISE EXCEPTION '%: önizleme uyarmadı', s;
    EXCEPTION WHEN SQLSTATE 'MG091' THEN NULL; END;
  END LOOP;
  RAISE NOTICE 'PASS 710-a açık teklif (Bekliyor, Kabul, Yayında) varken doğrudan ödeme ve önizlemesi reddedilir (MG091)';

  ASSERT fn_campaign_payout_quoted('WEB', 'p1' || k, c, a, 10, NULL, adv) = t, 'tekrar gelen istek ilk ödemeyi döndürür';
  ASSERT fn_campaign_payout_quoted('WEB', 'p2' || k, c, b, 10, NULL, adv) > t, 'başka topluluk';
  ASSERT fn_campaign_payout_quoted('WEB', 'p3' || k, c2, a, 10, NULL, adv) > t, 'başka kampanya';
  BEGIN PERFORM fn_campaign_payout_quoted('WEB', 'p4' || k, c, a, 10, NULL, oth); RAISE EXCEPTION 'başkasının kampanyası';
  EXCEPTION WHEN SQLSTATE 'MG018' THEN NULL; END;
  RAISE NOTICE 'PASS 710-b tekrar gelen istek, başka topluluk ve başka kampanya etkilenmez; başkasının kampanyasında MG018';

  PERFORM fn_offer_pay(o, 'p5' || k, adv);
  ASSERT (SELECT count(*) FROM financial_transaction WHERE campaign_id = c AND community_id = a AND transaction_type = 'PAYOUT' AND amount = 100) = 1, 'teklif bir kez ödenir';
  PERFORM fn_campaign_payout_quoted('WEB', 'p6' || k, c, a, 10, NULL, adv);
  o := fn_offer_create(c, a, 50, NULL, adv); PERFORM fn_offer_cancel(o, adv);
  PERFORM fn_campaign_payout_quoted('WEB', 'p7' || k, c, a, 10, NULL, adv);
  RAISE NOTICE 'PASS 710-c teklifin kendi ödemesi çalışır; ödenen ya da geri çekilen tekliften sonra doğrudan ödeme açılır';
END $$;
SET CONSTRAINTS ALL IMMEDIATE;
ROLLBACK;
