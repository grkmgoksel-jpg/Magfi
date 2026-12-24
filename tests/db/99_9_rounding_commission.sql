-- NFR-02, DR-23, FR-06, S12: yuvarlama kuralı ve hesabı, segmente göre komisyon (migration 575).
-- 00_fixture.sql sonrası çalışır; her şey geri alınır.
SET search_path = magfi, public;
SET magfi.audit_key = 'dev-only-audit-key';
SET magfi.data_key = 'dev-only-data-key';
\set ON_ERROR_STOP 1

BEGIN;
CREATE FUNCTION pg_temp.camp(p_adv BIGINT, p_cur CHAR(3), p_budget NUMERIC) RETURNS BIGINT
LANGUAGE plpgsql SET search_path = magfi, public AS $$
DECLARE k TEXT := encode(gen_random_bytes(6), 'hex'); w BIGINT; c BIGINT; t BIGINT;
BEGIN
  w := fn_open_wallet(p_adv, p_cur);
  t := fn_topup_create('TEST', 't' || k, w, p_budget, 'CARD', p_adv);
  PERFORM fn_topup_confirm(t, 'PSP-' || k, p_adv);
  c := fn_campaign_create(p_adv, 'Yuvarlama testi', p_cur, p_budget, now(), now() + INTERVAL '5 days');
  PERFORM fn_campaign_fund('TEST', 'f' || k, c, p_budget, p_adv);
  RETURN c;
END $$;
CREATE FUNCTION pg_temp.comm(p_own BIGINT, p_cur CHAR(3)) RETURNS BIGINT LANGUAGE sql SET search_path = magfi, public AS $$
  INSERT INTO community (owner_id, external_id, title, country_id, currency_code)
  SELECT p_own, '-8' || encode(gen_random_bytes(5), 'hex'), 'Topluluk ' || p_cur, country_id, p_cur FROM crm_account WHERE crm_account_id = p_own RETURNING community_id $$;
-- Yayın ödemesinin (ters kayıtları dahil) bir hesap türündeki alacak − borç toplamı
CREATE FUNCTION pg_temp.acc(p_txn BIGINT, p_type TEXT) RETURNS NUMERIC LANGUAGE sql SET search_path = magfi, public AS $$
  SELECT COALESCE(sum(l.credit - l.debit), 0) FROM journal_entry j JOIN ledger_line l USING (journal_entry_id) JOIN account a USING (account_id)
   WHERE j.source_transaction_id = p_txn AND a.account_type = p_type $$;

DO $$ DECLARE k TEXT := encode(gen_random_bytes(5), 'hex'); v_fin BIGINT; v_vip BIGINT; v_std BIGINT; v_cbk BIGINT; v_own BIGINT; v_bro BIGINT; j_tr BIGINT; j_br BIGINT;
              cv BIGINT; cs BIGINT; cb BIGINT; m1 BIGINT; m2 BIGINT; mb BIGINT; q RECORD; q2 RECORD; t BIGINT; f RECORD; r1 BIGINT; r2 BIGINT; v_today DATE; i RECORD; v_n INT;
              seg TEXT := 'VIP AJANS ' || encode(gen_random_bytes(3), 'hex'); std TEXT := 'STD ' || encode(gen_random_bytes(3), 'hex'); BEGIN
  SELECT jurisdiction_id INTO j_tr FROM jurisdiction WHERE iso_country_code = 'TR' AND level = 'COUNTRY';
  SELECT jurisdiction_id INTO j_br FROM jurisdiction WHERE iso_country_code = 'BR' AND level = 'COUNTRY';
  v_today := fn_entity_today(fn_default_entity());
  INSERT INTO crm_account (role, party_type, b2b_status, country_id, residency_region, display_name)
  VALUES ('FINANCE', 'INDIVIDUAL', 'B2C', j_tr, 'TR', 'Yuvarlama finans') RETURNING crm_account_id INTO v_fin;
  v_vip := fn_register_user('ADVERTISER', 'rv_' || k, 'demo1234', 'VIP reklamveren', 'TR', 'B2B', NULL);
  v_std := fn_register_user('ADVERTISER', 'rs_' || k, 'demo1234', 'Standart reklamveren', 'TR', 'B2B', NULL);
  v_own := fn_register_user('COMMUNITY_OWNER', 'ro_' || k, 'demo1234', 'TR sahibi', 'TR', 'B2C', NULL);
  v_bro := fn_register_user('COMMUNITY_OWNER', 'rb_' || k, 'demo1234', 'BR sahibi', 'BR', 'B2C', NULL);
  UPDATE crm_account SET segment = upper(seg) WHERE crm_account_id = v_vip;
  UPDATE crm_account SET segment = 'BASKA ' || k WHERE crm_account_id = v_std;
  UPDATE crm_account SET segment = upper(std) WHERE crm_account_id IN (v_own, v_bro);
  UPDATE limit_fee_rule SET max_amount = NULL, min_amount = 0, daily_limit = NULL, monthly_limit = NULL WHERE operation_type = 'TOPUP';

  -- (a) modlar; alt yargı alanı üst alanın kuralını alır
  ASSERT fn_round_money(0.125, 'USD', j_tr) = 0.13 AND fn_round_money(-0.125, 'USD', j_tr) = -0.13, 'kural yoksa yarım yukarı';
  PERFORM fn_rounding_mode_set(j_br, 'HALF_EVEN', v_fin);
  ASSERT fn_round_money(0.125, 'USD', j_br) = 0.12 AND fn_round_money(0.135, 'USD', j_br) = 0.14 AND fn_round_money(-0.125, 'USD', j_br) = -0.12
     AND fn_round_money(0.1251, 'USD', j_br) = 0.13 AND fn_round_money(2.5, 'JPY', j_br) = 2 AND fn_round_money(3.5, 'JPY', j_br) = 4, 'yarım çifte';
  INSERT INTO jurisdiction (parent_jurisdiction_id, level, iso_country_code, subdivision_code, name, reporting_currency, time_zone)
  VALUES (j_br, 'STATE', 'BR', 'X' || k, 'Test eyaleti', 'BRL', 'America/Sao_Paulo') RETURNING jurisdiction_id INTO r1;
  ASSERT fn_round_money(0.125, 'USD', r1) = 0.12, 'alt yargı alanı üstten alır';
  PERFORM fn_rounding_mode_set(r1, 'UP', v_fin);
  ASSERT fn_round_money(0.121, 'USD', r1) = 0.13 AND fn_round_money(-0.121, 'USD', r1) = -0.13 AND fn_round_money(0.12, 'USD', r1) = 0.12, 'yukarı';
  PERFORM fn_rounding_mode_set(r1, 'DOWN', v_fin);
  ASSERT fn_round_money(0.129, 'USD', r1) = 0.12 AND fn_round_money(1.2349, 'KWD', r1) = 1.234, 'aşağı';
  BEGIN PERFORM fn_rounding_mode_set(j_br, 'HALF_UP', v_vip); RAISE EXCEPTION 'reklamveren kural tanımladı';
  EXCEPTION WHEN insufficient_privilege THEN NULL; END;
  PERFORM fn_rounding_mode_set(j_br, NULL, v_fin);
  RAISE NOTICE 'PASS 575-a yuvarlama modu yargı alanı kuralından okunur; kural yoksa yarım yukarı (NFR-02)';

  -- (b) S12: kural segmenti reklamverene göre uygular; komisyon yuvarlanır, sahibin payı kalandır
  UPDATE entity_jurisdiction_obligation SET is_withholding_agent = FALSE WHERE jurisdiction_id = j_tr;
  r1 := fn_commission_rule_set('ADVERTISER', seg, NULL, NULL, NULL, 0.12, v_today, v_fin);
  r2 := fn_commission_rule_set('COMMUNITY_OWNER', std, NULL, 0, NULL, 0.20, v_today, v_fin);
  cv := pg_temp.camp(v_vip, 'USD', 2000); cs := pg_temp.camp(v_std, 'USD', 2000);
  m1 := pg_temp.comm(v_own, 'USD'); m2 := pg_temp.comm(v_own, 'USD');
  SELECT * INTO q FROM fn_payout_quote(cv, m1, 1000);
  ASSERT q.commission = 120 AND q.share_gross = 880, format('VIP 1000: %s / %s', q.commission, q.share_gross);
  SELECT * INTO q FROM fn_payout_quote(cv, m2, 33.33);
  ASSERT q.commission = 4.00 AND q.share_gross = 29.33, format('VIP 33,33: %s / %s', q.commission, q.share_gross);
  SELECT * INTO q FROM fn_payout_quote(cs, m1, 1000);
  ASSERT q.commission = 200, format('standart: %s', q.commission);
  t := fn_campaign_payout('TEST', 'p1' || k, cv, m1, 1000, v_vip);
  SELECT x.commission_rule_id, x.commission_rate, c.segment, c.applies_to INTO f FROM financial_transaction x JOIN commission_rule c USING (commission_rule_id) WHERE x.transaction_id = t;
  ASSERT f.commission_rule_id = r1 AND f.commission_rate = 0.12 AND f.segment = upper(seg) AND f.applies_to = 'ADVERTISER', 'işlemde kural sürümü';
  RAISE NOTICE 'PASS 575-b S12: VIP reklamverene %%12 (120,00 ve 4,00), standart %%20; işlem kuralın sürümünü taşır (FR-06)';

  -- (c) kural tanımı: hacim dilimi, sürüm, yetki
  BEGIN PERFORM fn_commission_rule_set('ADVERTISER', seg, NULL, 0, NULL, 1.2, v_today, v_fin); RAISE EXCEPTION 'oran %%120';
  EXCEPTION WHEN SQLSTATE 'MG074' THEN NULL; END;
  BEGIN PERFORM fn_commission_rule_set('ADVERTISER', seg, NULL, 0, NULL, 0.1, v_today - 1, v_fin); RAISE EXCEPTION 'geçmiş tarih';
  EXCEPTION WHEN SQLSTATE 'MG074' THEN NULL; END;
  BEGIN PERFORM fn_commission_rule_set('ADVERTISER', seg, NULL, 500, NULL, 0.1, v_today, v_fin); RAISE EXCEPTION 'çakışan dilim';
  EXCEPTION WHEN exclusion_violation THEN NULL; END;
  BEGIN PERFORM fn_commission_rule_set('ADVERTISER', seg, NULL, 0, NULL, 0.1, v_today, v_vip); RAISE EXCEPTION 'reklamveren kural tanımladı';
  EXCEPTION WHEN insufficient_privilege THEN NULL; END;
  PERFORM fn_commission_rule_set('ADVERTISER', seg, NULL, 0, NULL, 0.10, v_today + 1, v_fin);
  ASSERT (SELECT upper(valid_period) FROM commission_rule WHERE commission_rule_id = r1) = v_today + 1, 'önceki sürüm kapanır';
  PERFORM fn_commission_rule_set('ADVERTISER', seg, j_tr, 0, 500, 0.08, v_today, v_fin);
  PERFORM fn_commission_rule_set('ADVERTISER', seg, j_tr, 500, NULL, 0.05, v_today, v_fin);
  SELECT * INTO q FROM fn_payout_quote(cv, m1, 100); SELECT * INTO q2 FROM fn_payout_quote(cv, m1, 500);
  ASSERT q.commission_rate = 0.08 AND q2.commission_rate = 0.05, 'ülke kuralı ve hacim dilimi';
  RAISE NOTICE 'PASS 575-c komisyon ülke ve işlem hacmine göre; yeni sürüm eskisini kapatır (MG074)';

  -- (d) kalan kuruş: 0,75 USD × %%20 = 0,15; net 0,125 → 0,13, KDV 0,025 → 0,03, fark −0,01 ROUNDING hesabına
  t := fn_campaign_payout('TEST', 'p2' || k, cs, m1, 0.75, v_std);
  SELECT i2.* INTO i FROM invoice i2 JOIN invoice_line il USING (invoice_id) WHERE il.transaction_id = t AND i2.document_type = 'INVOICE';
  ASSERT i.net_amount = 0.12 AND i.tax_amount = 0.03 AND i.gross_amount = 0.15, 'fatura toplamı komisyona eşit';
  ASSERT pg_temp.acc(t, 'COMMISSION_INCOME') = 0.13 AND pg_temp.acc(t, 'TAX_PAYABLE') = 0.03 AND pg_temp.acc(t, 'ROUNDING') = -0.01,
         format('gelir %s, fark %s', pg_temp.acc(t, 'COMMISSION_INCOME'), pg_temp.acc(t, 'ROUNDING'));
  PERFORM fn_payout_correct(t, 0.75, 'tam iptal', v_fin);
  ASSERT pg_temp.acc(t, 'COMMISSION_INCOME') = 0 AND pg_temp.acc(t, 'TAX_PAYABLE') = 0 AND pg_temp.acc(t, 'ROUNDING') = 0, 'düzeltme farkı da geri alır';
  v_cbk := fn_register_user('ADVERTISER', 'rc_' || k, 'demo1234', 'Ters ibrazlı reklamveren', 'TR', 'B2B', NULL);
  UPDATE crm_account SET segment = 'BASKA ' || k WHERE crm_account_id = v_cbk;
  t := fn_campaign_payout('TEST', 'p3' || k, pg_temp.camp(v_cbk, 'USD', 0.75), m1, 0.75, v_cbk);
  SELECT topup_id INTO r1 FROM topup JOIN wallet USING (wallet_id) WHERE crm_account_id = v_cbk;
  PERFORM fn_chargeback_resolve(fn_topup_chargeback(r1, NULL, 'kart itirazı', v_fin), FALSE, 'kaybedildi', v_fin);
  ASSERT pg_temp.acc(t, 'COMMISSION_INCOME') = 0 AND pg_temp.acc(t, 'ROUNDING') = 0 AND pg_temp.acc(t, 'WRITE_OFF') = 0.15, format('ters ibraz: %s', pg_temp.acc(t, 'WRITE_OFF'));
  SELECT count(*) INTO v_n FROM v_recon_journal_balance;
  ASSERT v_n = 0, 'borç = alacak';
  RAISE NOTICE 'PASS 575-d kalan kuruş yuvarlama hesabına yazılır; düzeltme ve ters ibraz onu da geri alır (NFR-02, DR-23)';

  -- (e) yuvarlama düzeyi: fatura toplamında vergi bir kez yuvarlanır, satırların toplamı onu tutar
  cb := pg_temp.camp(v_std, 'BRL', 100); mb := pg_temp.comm(v_bro, 'BRL');
  v_n := 0;
  FOR i IN SELECT g / 100.0 AS gross FROM generate_series(100, 400, 5) g LOOP
    UPDATE tax_rule SET rounding_level = 'LINE' WHERE jurisdiction_id = j_br;
    SELECT * INTO q FROM fn_payout_quote(cb, mb, i.gross);
    UPDATE tax_rule SET rounding_level = 'INVOICE' WHERE jurisdiction_id = j_br;
    SELECT * INTO q2 FROM fn_payout_quote(cb, mb, i.gross);
    ASSERT (SELECT count(*) = 3 AND sum((x ->> 'amount')::NUMERIC) = q2.tax
                   AND q2.tax = round(q2.commission * sum((x ->> 'rate')::NUMERIC) / (1 + sum((x ->> 'rate')::NUMERIC)), 2)
              FROM jsonb_array_elements(q2.taxes) x WHERE x ->> 'tax_type' <> 'WHT'), format('%s: toplam bir kez yuvarlanır', i.gross);
    ASSERT (SELECT sum((x ->> 'amount')::NUMERIC) = q.tax FROM jsonb_array_elements(q.taxes) x WHERE x ->> 'tax_type' <> 'WHT'), 'satır düzeyi';
    IF q.tax <> q2.tax THEN v_n := v_n + 1; END IF;
  END LOOP;
  ASSERT v_n > 0, 'iki düzey en az bir tutarda ayrışır';
  RAISE NOTICE 'PASS 575-e vergi yuvarlamasının düzeyi kuraldan: satır bazında ya da fatura toplamında (NFR-02)';
END $$;
SET CONSTRAINTS ALL IMMEDIATE;
ROLLBACK;
