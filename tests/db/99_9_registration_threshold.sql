-- FR-32 vergi kaydı eşiği ve kayıtla devreye giren kural (migration 475). 00_fixture.sql sonrası; her şey geri alınır.
-- Elle hesap: Meksika'da eşik 1.500 USD, süre 20 gün. 1.000 USD ödeme → satış 1.000 (uyarı yok); 600 USD → 1.600 ≥ 1.500:
-- uyarı, son tarih bugün + 20 gün. Kayıtla devreye giren %3 vergi: komisyon %20 → 1.000 USD için 200 USD komisyon;
-- ödemede başka vergi yoksa net 200 ÷ 1,03 = 194,17, vergi 194,17 × 0,03 = 5,83 USD düzeltme satırı.
SET search_path = magfi, public;
SET TIME ZONE 'Europe/Istanbul';   -- current_date tüzel kişiliğin günüyle aynı olsun (CI UTC gece yarısı çalışabilir)
SET magfi.audit_key = 'dev-only-audit-key';
SET magfi.data_key = 'dev-only-data-key';
\set ON_ERROR_STOP 1

BEGIN;
DO $$ DECLARE k TEXT := encode(gen_random_bytes(5), 'hex'); v_mx BIGINT; v_fin BIGINT; v_adv BIGINT; v_owner BIGINT; v_aw RECORD;
              v_id BIGINT; v_je BIGINT; v_camp BIGINT; v_cm BIGINT; v_t1 BIGINT; v_t2 BIGINT; v_t3 BIGINT; v_t4 BIGINT;
              v_obl BIGINT; o RECORD; v_rule BIGINT; v_n INT; v_notes INT; v_rates NUMERIC; v_exp NUMERIC; BEGIN
  SELECT jurisdiction_id INTO v_mx FROM jurisdiction WHERE iso_country_code = 'MX' AND level = 'COUNTRY';
  IF fn_default_entity() IS NULL THEN
    INSERT INTO legal_entity (legal_name, tax_number, registration_country_id, functional_currency) VALUES ('Test A.Ş.', '1', 1, 'TRY');
  END IF;
  INSERT INTO crm_account (role, party_type, b2b_status, country_id, residency_region, display_name)
  VALUES ('FINANCE', 'INDIVIDUAL', 'B2C', 1, 'TR', 'FR-32 finans') RETURNING crm_account_id INTO v_fin;
  INSERT INTO contact_point (crm_account_id, channel, address_enc, address_hash, is_verified, verified_at)
  VALUES (v_fin, 'EMAIL', pgp_sym_encrypt('fin@' || k, fn_data_key()), encode(digest('fin@' || k, 'sha256'), 'hex'), TRUE, now());
  v_adv := fn_register_user('ADVERTISER', 'ga_' || k, 'demo1234', 'FR-32 reklamveren', 'TR', 'B2B', NULL);
  v_owner := fn_register_user('COMMUNITY_OWNER', 'go_' || k, 'demo1234', 'FR-32 sahip', 'MX', 'B2C', NULL);
  UPDATE crm_account SET segment = 'FR32', kyc_status = 'VERIFIED' WHERE crm_account_id = v_owner;
  INSERT INTO commission_rule (applies_to, segment, rate, volume_range, valid_period)
  VALUES ('COMMUNITY_OWNER', 'FR32', 0.20, numrange(0, NULL), daterange(current_date - 1, NULL));
  DELETE FROM entity_jurisdiction_obligation WHERE jurisdiction_id = v_mx;
  INSERT INTO entity_jurisdiction_obligation (legal_entity_id, jurisdiction_id, registration_trigger, registration_threshold,
      threshold_currency, registration_deadline, registration_status, valid_period)
  VALUES (fn_default_entity(), v_mx, 'THRESHOLD', 1500, 'USD', INTERVAL '20 days', 'NOT_REGISTERED', daterange(current_date - 60, NULL))
  RETURNING obligation_id INTO v_obl;
  INSERT INTO tax_rule (rule_code, version, jurisdiction_id, tax_type, tax_class, rate, liable_party, place_of_supply_basis,
                        requires_registration, valid_period)
  VALUES ('MX-DST-' || k, 1, v_mx, 'DST', 'LINE', 0.03, 'MAGFI', 'COMMUNITY_COUNTRY', TRUE, daterange(current_date - 30, NULL))
  RETURNING tax_rule_id INTO v_rule;

  v_id := fn_open_wallet(v_adv, 'USD'); SELECT * INTO v_aw FROM wallet WHERE wallet_id = v_id;
  INSERT INTO journal_entry (legal_entity_id, entry_date, entry_type, description) VALUES (fn_default_entity(), current_date, 'TOPUP', 'test hazırlık')
  RETURNING journal_entry_id INTO v_je;
  PERFORM fn_line(v_je, v_aw.available_account_id, 'USD', 0, 5000, now());
  PERFORM fn_line(v_je, fn_sys_account('PSP_CLEARING', 'USD'), 'USD', 5000, 0, now());
  UPDATE wallet SET available_balance = available_balance + 5000 WHERE wallet_id = v_aw.wallet_id;
  v_camp := fn_campaign_create(v_adv, 'FR-32 kampanyası', 'USD', 5000, now(), now() + INTERVAL '5 days');
  PERFORM fn_campaign_fund('TEST', 'gf' || k, v_camp, 5000, v_adv);
  INSERT INTO community (owner_id, external_id, title, country_id, currency_code)
  VALUES (v_owner, '-95' || v_owner, 'FR-32 topluluğu', v_mx, 'USD') RETURNING community_id INTO v_cm;

  -- (a) eşik altında uyarı yok; eşik aşılınca son tarih ve bildirim, bir kez
  v_t1 := fn_campaign_payout('TEST', 'g1' || k, v_camp, v_cm, 1000, v_adv);
  SELECT * INTO o FROM entity_jurisdiction_obligation WHERE obligation_id = v_obl;
  ASSERT o.threshold_reached_on IS NULL AND o.registration_status = 'NOT_REGISTERED', 'eşik altı: uyarı yok';
  ASSERT NOT EXISTS (SELECT 1 FROM tax_line WHERE transaction_id = v_t1 AND tax_type = 'DST'), 'kayıtsızken kural uygulanmaz';
  v_t2 := fn_campaign_payout('TEST', 'g2' || k, v_camp, v_cm, 600, v_adv);
  SELECT * INTO o FROM entity_jurisdiction_obligation WHERE obligation_id = v_obl;
  ASSERT o.threshold_reached_on = fn_jurisdiction_today(v_mx) AND o.registration_due_on = o.threshold_reached_on + 20
     AND o.registration_status = 'PENDING', format('eşik aşıldı: %s / %s / %s', o.threshold_reached_on, o.registration_due_on, o.registration_status);
  SELECT count(*) INTO v_notes FROM notification WHERE template_code = 'REGISTRATION_DEADLINE' AND related_id = v_obl;
  ASSERT v_notes = (SELECT count(DISTINCT c.crm_account_id) FROM crm_account c JOIN contact_point p USING (crm_account_id)
                     WHERE c.role IN ('PLATFORM_ADMIN','FINANCE') AND p.is_verified)
     AND EXISTS (SELECT 1 FROM notification WHERE template_code = 'REGISTRATION_DEADLINE' AND related_id = v_obl AND crm_account_id = v_fin),
         'adresi doğrulanmış her yönetici ve finans hesabına birer bildirim';
  ASSERT (SELECT template_params ->> 'due' FROM notification WHERE template_code = 'REGISTRATION_DEADLINE' AND related_id = v_obl LIMIT 1)
       = to_char(o.registration_due_on, 'DD.MM.YYYY'), 'bildirimde son tarih';
  v_t3 := fn_campaign_payout('TEST', 'g3' || k, v_camp, v_cm, 100, v_adv);
  ASSERT (SELECT count(*) FROM notification WHERE template_code = 'REGISTRATION_DEADLINE' AND related_id = v_obl) = v_notes,
         'uyarı bir kez';
  RAISE NOTICE 'PASS 475-a 1.000 USD eşik altı; 1.600 ≥ 1.500 USD: PENDING, son tarih +20 gün, yönetici/finans bildirimi bir kez';

  -- (b) kayıt: geçersiz tarih ve yetki reddedilir
  BEGIN PERFORM fn_registration_record(v_obl, fn_jurisdiction_today(v_mx) + 1, v_fin); RAISE EXCEPTION 'gelecek tarih';
  EXCEPTION WHEN SQLSTATE 'MG061' THEN NULL; END;
  BEGIN PERFORM fn_registration_record(v_obl, fn_jurisdiction_today(v_mx) - 90, v_fin); RAISE EXCEPTION 'yükümlülükten önce';
  EXCEPTION WHEN SQLSTATE 'MG061' THEN NULL; END;
  BEGIN PERFORM fn_registration_record(v_obl, fn_jurisdiction_today(v_mx), v_adv); RAISE EXCEPTION 'yetkisiz';
  EXCEPTION WHEN SQLSTATE 'MG018' THEN NULL; END;
  RAISE NOTICE 'PASS 475-b gelecek ya da yükümlülükten önceki kayıt tarihi MG061, yetkisiz kişi MG018';

  -- (c) kayıt tarihi bugün: bugünkü üç ödemeye geriye dönük düzeltme satırı + defter; sonraki ödemede kural doğrudan uygulanır
  v_n := fn_registration_record(v_obl, fn_jurisdiction_today(v_mx), v_fin);
  ASSERT v_n = 3, format('üç ödeme düzeltildi (%s)', v_n);
  ASSERT (SELECT registration_status = 'REGISTERED' AND registered_on = fn_jurisdiction_today(v_mx) FROM entity_jurisdiction_obligation WHERE obligation_id = v_obl);
  SELECT COALESCE(sum(rate), 0) INTO v_rates FROM tax_line WHERE transaction_id = v_t1 AND tax_type NOT IN ('WHT','DST');
  v_exp := round(round(1000 * 0.20, 2) / (1 + v_rates + 0.03) * 0.03, 2);
  ASSERT (SELECT tax_amount = v_exp AND is_correction AND tax_rule_id = v_rule FROM tax_line WHERE transaction_id = v_t1 AND tax_type = 'DST'),
         format('1.000 USD ödemesine %s USD düzeltme', v_exp);
  ASSERT v_rates > 0 OR v_exp = 5.83, 'elle hesap 5,83 USD';
  ASSERT (SELECT sum(l.debit) FROM journal_entry e JOIN ledger_line l USING (journal_entry_id)
           WHERE e.entry_type = 'TAX' AND e.source_transaction_id IN (v_t1, v_t2, v_t3))
       = (SELECT sum(tax_amount) FROM tax_line WHERE transaction_id IN (v_t1, v_t2, v_t3) AND is_correction), 'düzeltmeler deftere işlendi';
  BEGIN PERFORM fn_registration_record(v_obl, fn_jurisdiction_today(v_mx), v_fin); RAISE EXCEPTION 'ikinci kayıt';
  EXCEPTION WHEN SQLSTATE 'MG061' THEN NULL; END;
  v_t4 := fn_campaign_payout('TEST', 'g4' || k, v_camp, v_cm, 1000, v_adv);
  ASSERT (SELECT NOT is_correction AND rate = 0.03 FROM tax_line WHERE transaction_id = v_t4 AND tax_type = 'DST'),
         'kayıttan sonra kural ödemede uygulanır';
  RAISE NOTICE 'PASS 475-c kayıt bugünden: 3 ödemeye düzeltme vergi satırı (1.000 USD → % USD) ve defter kaydı; sonraki ödemede kural doğrudan uygulanır', v_exp;
END $$;
ROLLBACK;
