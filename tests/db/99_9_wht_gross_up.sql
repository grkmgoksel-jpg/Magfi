-- FR-27: stopajı ödeyen üstlenirse brüte iblağ (migration 595).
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
  c := fn_campaign_create(p_adv, 'Brüte iblağ testi', p_cur, p_budget, now(), now() + INTERVAL '5 days');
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

DO $$ DECLARE k TEXT := encode(gen_random_bytes(5), 'hex'); v_fin BIGINT; v_adv BIGINT; v_own BIGINT; j_tr BIGINT; c BIGINT; m BIGINT; t BIGINT; t0 BIGINT; q RECORD; q0 RECORD; l RECORD; f RECORD;
              v_rule BIGINT; v_today DATE; v_bal NUMERIC; v_seg TEXT := upper('SEG ' || encode(gen_random_bytes(4), 'hex')); BEGIN
  SELECT jurisdiction_id INTO j_tr FROM jurisdiction WHERE iso_country_code = 'TR' AND level = 'COUNTRY';
  v_today := fn_entity_today(fn_default_entity());
  INSERT INTO crm_account (role, party_type, b2b_status, country_id, residency_region, display_name)
  VALUES ('FINANCE', 'INDIVIDUAL', 'B2C', j_tr, 'TR', 'Stopaj finans') RETURNING crm_account_id INTO v_fin;
  v_adv := fn_register_user('ADVERTISER', 'ga_' || k, 'demo1234', 'Stopaj reklamveren', 'TR', 'B2B', NULL);
  v_own := fn_register_user('COMMUNITY_OWNER', 'go_' || k, 'demo1234', 'Stopaj sahibi', 'TR', 'B2C', NULL);
  UPDATE crm_account SET segment = v_seg WHERE crm_account_id = v_own;
  UPDATE limit_fee_rule SET max_amount = NULL, min_amount = 0, daily_limit = NULL, monthly_limit = NULL, fee_rate = 0, fee_min = 0 WHERE operation_type = 'TOPUP';
  UPDATE entity_jurisdiction_obligation SET is_withholding_agent = TRUE WHERE jurisdiction_id = j_tr AND legal_entity_id = fn_default_entity();
  DELETE FROM payout_hold_rule;
  PERFORM fn_commission_rule_set('COMMUNITY_OWNER', v_seg, NULL, NULL, NULL, 0.15, v_today, v_fin);
  c := pg_temp.camp(v_adv, 'TRY', 10000); m := pg_temp.comm(v_own, 'TRY');

  -- (a) üstlenme yokken stopaj sahibin payından kesilir
  SELECT * INTO q0 FROM fn_payout_quote(c, m, 1000);
  ASSERT (q0.share_gross, q0.withholding, q0.share) = (850, 127.5, 722.5), format('kesinti: %s', q0);
  t0 := fn_campaign_payout('TEST', 'a' || k, c, m, 1000, v_adv);
  ASSERT pg_temp.acc(t0, 'WHT_EXPENSE') = 0, 'gider yok';
  RAISE NOTICE 'PASS 595-a üstlenme yoksa stopaj sahibin payından kesilir';

  -- (b) yeni sürüm: Magfi üstlenir → brüt = 850 ÷ 0,85 = 1000, vergi 150, net 850
  UPDATE tax_rule SET borne_by_payer = TRUE WHERE rule_code = 'TR-STOPAJ' AND valid_period @> v_today;
  SELECT * INTO q FROM fn_payout_quote(c, m, 1000);
  ASSERT (q.withholding, q.share, q.net_commission) = (0, 850, q0.net_commission), format('üstlenme: %s', q);
  t := fn_campaign_payout('TEST', 'b' || k, c, m, 1000, v_adv);
  SELECT * INTO STRICT l FROM tax_line WHERE transaction_id = t AND tax_type = 'WHT';
  ASSERT (l.taxable_base, l.tax_amount, l.taxable_base - l.tax_amount, l.liable_party) = (1000, 150, 850, 'MAGFI'), format('brüt, vergi, net: %s', l);
  SELECT * INTO f FROM financial_transaction WHERE transaction_id = t;
  ASSERT f.withholding_amount = 0 AND pg_temp.acc(t, 'WHT_EXPENSE') = -150 AND pg_temp.acc(t, 'WALLET_AVAILABLE') = 850, 'defter';
  ASSERT (SELECT sum(x.debit) = sum(x.credit) FROM journal_entry j JOIN ledger_line x USING (journal_entry_id) WHERE j.source_transaction_id = t), 'denk';
  RAISE NOTICE 'PASS 595-b FR-27: üstlenilen stopajda brüt = net ÷ (1 − oran); brüt, net ve vergi birlikte saklanır';

  -- (c) kısmi düzeltme üstlenilen vergiyi ve gideri de oranınca geri alır
  PERFORM fn_payout_correct(t, 500, 'Yarısı yayınlanmadı', v_fin);
  ASSERT pg_temp.acc(t, 'WHT_EXPENSE') = -75 AND pg_temp.acc(t, 'WALLET_AVAILABLE') = 425
     AND (SELECT sum(tax_amount) FROM tax_line WHERE transaction_id = t AND tax_type = 'WHT') = 75, 'yarısı geri';
  RAISE NOTICE 'PASS 595-c düzeltme üstlenilen stopajı ve gideri oranınca geri alır';

  -- (d) yalnız Magfi''nin sorumlu olduğu stopaj kuralında
  BEGIN UPDATE tax_rule SET borne_by_payer = TRUE WHERE tax_type = 'VAT'; RAISE EXCEPTION 'KDV üstlenildi';
  EXCEPTION WHEN check_violation THEN NULL; END;
  RAISE NOTICE 'PASS 595-d yalnız Magfi''nin kestiği stopaj üstlenilebilir';
END $$;
SET CONSTRAINTS ALL IMMEDIATE;
ROLLBACK;
