-- FR-51, FR-30, S18, S23(c,d)
-- Mukimlik belgesi ve anlaşma oranı (migration 420). 00_fixture + 30_country_taxes sonrası çalışır; her şey geri alınır.
SET search_path = magfi, public;
SET magfi.audit_key = 'dev-only-audit-key';
SET magfi.data_key = 'dev';
\set ON_ERROR_STOP 1

BEGIN;
DO $$
DECLARE k TEXT := encode(gen_random_bytes(5), 'hex'); adv BIGINT; own BIGINT; w BIGINT; c BIGINT; cm BIGINT; t BIGINT;
        v_tr BIGINT; v_ro BIGINT; v_cert BIGINT; q RECORD; v_today DATE := fn_entity_today(fn_default_entity()); v_n INT;
BEGIN
  SELECT jurisdiction_id INTO v_tr FROM jurisdiction WHERE iso_country_code = 'TR' AND level = 'COUNTRY';
  SELECT jurisdiction_id INTO v_ro FROM jurisdiction WHERE iso_country_code = 'RO' AND level = 'COUNTRY';
  -- S18: stopaj matrahı tam 1.000 TRY olsun diye topluluk sahibine komisyon kuralı olmayan bir segment verilir
  adv := fn_register_user('ADVERTISER', 'a_' || k, 'demo1234', 'Adv', 'TR', 'B2B', NULL);
  own := fn_register_user('COMMUNITY_OWNER', 'o_' || k, 'demo1234', 'Own', 'TR', 'B2C', NULL);
  UPDATE crm_account SET segment = (SELECT s FROM unnest(ARRAY['STANDARD','SILVER','GOLD','PREMIUM','VIP']) s
     WHERE NOT EXISTS (SELECT 1 FROM commission_rule r WHERE r.segment = s AND r.applies_to = 'COMMUNITY_OWNER') LIMIT 1)
   WHERE crm_account_id = own;
  SELECT wallet_id INTO w FROM wallet WHERE crm_account_id = adv AND currency_code = 'TRY';
  PERFORM fn_topup_confirm(fn_topup_create('TEST', 't' || k, w, 5000, 'CARD', adv), 'PSP-' || k, adv);
  c := fn_campaign_create(adv, 'DTT testi', 'TRY', 4000, now(), now() + INTERVAL '5 days');
  PERFORM fn_campaign_fund('TEST', 'f' || k, c, 4000, adv);
  INSERT INTO community (owner_id, external_id, title, country_id, currency_code)
  VALUES (own, '-9' || own, 'DTT ' || k, v_tr, 'TRY') RETURNING community_id INTO cm;

  SELECT * INTO q FROM fn_payout_quote(c, cm, 1000);
  ASSERT q.share_gross = 1000 AND q.withholding = 150 AND q.share = 850, format('belgesiz: %s %s', q.withholding, q.share);
  RAISE NOTICE 'PASS 420-a belge yokken iç mevzuat: stopaj 150, net 850';

  -- belge geçerli
  v_cert := fn_residency_save(own, NULL, v_ro, v_today - 100, v_today + 100, v_today - 100, 'RO-2026-1', own);
  ASSERT (SELECT withholding = 150 FROM fn_payout_quote(c, cm, 1000)), 'onaysız belge oranı düşürmez';
  PERFORM fn_residency_review(v_cert, TRUE, '', 1);
  t := fn_campaign_payout('TEST', 'p1' || k, c, cm, 1000, adv);
  ASSERT (SELECT tax_amount = 100 AND rate = 0.10 AND reason_code = 'DTT_REDUCED' AND taxable_base = 1000
            FROM tax_line WHERE transaction_id = t AND tax_type = 'WHT'), 'DTT satırı';
  ASSERT (SELECT available_balance = 900 FROM wallet WHERE crm_account_id = own AND currency_code = 'TRY'), 'net 900';
  RAISE NOTICE 'PASS 420-b S18 geçerli belge: stopaj 100 (DTT_REDUCED), net 900';

  -- süresi geçmiş: aynı belge düzeltilerek dün bitirilir
  PERFORM fn_residency_save(own, v_cert, v_ro, v_today - 100, v_today - 1, v_today - 100, 'RO-2026-1', own);
  t := fn_campaign_payout('TEST', 'p2' || k, c, cm, 1000, adv);
  ASSERT (SELECT tax_amount = 150 AND rate = 0.15 AND reason_code = 'STANDARD' FROM tax_line
           WHERE transaction_id = t AND tax_type = 'WHT'), 'iç oran';
  ASSERT (SELECT available_balance = 1750 FROM wallet WHERE crm_account_id = own AND currency_code = 'TRY'), 'net 850';
  RAISE NOTICE 'PASS 420-c S18 süresi geçmiş belge: stopaj 150, net 850';

  ASSERT (SELECT count(*) = 2 AND count(DISTINCT valid_period) = 2 AND bool_and(changed_by = own)
            FROM residency_certificate_history WHERE residency_certificate_id = v_cert), 'tarihçe';
  BEGIN
    UPDATE residency_certificate_history SET document_ref = 'x' WHERE residency_certificate_id = v_cert;
    RAISE EXCEPTION 'tarihçe değişti';
  EXCEPTION WHEN SQLSTATE 'MG005' THEN NULL;
  END;
  RAISE NOTICE 'PASS 420-d değişiklik tarihçesi saklanır ve değiştirilemez';

  BEGIN
    PERFORM fn_residency_save(own, NULL, v_ro, v_today - 50, v_today + 50, v_today, 'RO-2', own);
    RAISE EXCEPTION 'beklenen MG051 gelmedi';
  EXCEPTION WHEN SQLSTATE 'MG051' THEN NULL;
  END;
  BEGIN
    PERFORM fn_residency_save(own, NULL, v_ro, v_today, v_today - 1, v_today, 'RO-3', own);
    RAISE EXCEPTION 'beklenen MG050 gelmedi';
  EXCEPTION WHEN SQLSTATE 'MG050' THEN NULL;
  END;
  BEGIN
    PERFORM fn_residency_save(own, NULL, v_ro, v_today, v_today + 1, v_today, 'RO-4', adv);
    RAISE EXCEPTION 'beklenen MG018 gelmedi';
  EXCEPTION WHEN SQLSTATE 'MG018' THEN NULL;
  END;
  RAISE NOTICE 'PASS 420-e çakışan, ters aralıklı ve başkasına ait belge reddedilir';

  -- S23(c,d): 31.12.2026'da biten belge
  INSERT INTO contact_point (crm_account_id, channel, address_enc, address_hash, is_verified, verified_at, is_primary)
  VALUES (own, 'EMAIL', pgp_sym_encrypt(k || '@x.test', 'dev'), encode(digest(k || '@x.test', 'sha256'), 'hex'), TRUE, now(), TRUE)
  ON CONFLICT DO NOTHING;
  v_cert := fn_residency_save(own, NULL, (SELECT jurisdiction_id FROM jurisdiction WHERE iso_country_code = 'KZ' AND level = 'COUNTRY'),
                             DATE '2026-01-01', DATE '2026-12-31', DATE '2026-01-05', 'KZ-S23', own);
  PERFORM fn_residency_review(v_cert, TRUE, '', 1);
  PERFORM fn_residency_reminders(DATE '2026-11-30');
  ASSERT NOT EXISTS (SELECT 1 FROM notification WHERE template_code = 'RESIDENCY_EXPIRING' AND related_id = v_cert), '31 gün kala uyarı yok';
  v_n := fn_residency_reminders(DATE '2026-12-01');
  ASSERT v_n >= 1 AND (SELECT count(*) = 1 FROM notification WHERE related_type = 'RESIDENCY' AND related_id = v_cert
           AND template_code = 'RESIDENCY_EXPIRING' AND template_params ->> 'valid_until' = '2026-12-31'), '30 gün kala uyarı';
  PERFORM fn_residency_reminders(DATE '2026-12-02');
  ASSERT (SELECT count(*) = 1 FROM notification WHERE template_code = 'RESIDENCY_EXPIRING' AND related_id = v_cert), 'bir kez';
  RAISE NOTICE 'PASS 420-f S23(c) 01.12.2026 (30 gün kala) uyarı, bir kez';

  ASSERT fn_dtt_rate(own, v_tr, DATE '2026-12-31') = 0.10 AND fn_dtt_rate(own, v_tr, DATE '2027-01-01') IS NULL, 'bitiş';
  ASSERT (SELECT (fn_dtt_apply(r, own, DATE '2027-01-01')).rate = 0.15 AND (fn_dtt_apply(r, own, DATE '2027-01-01')).reason_code = 'STANDARD'
            FROM tax_rule r WHERE r.rule_code = 'TR-STOPAJ'), 'iç oran';
  RAISE NOTICE 'PASS 420-g S23(d) 01.01.2027 ödemesinde iç mevzuat oranı';
END $$;
ROLLBACK;
