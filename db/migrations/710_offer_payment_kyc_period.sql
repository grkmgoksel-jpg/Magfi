-- =====================================================================
-- 710 · Açık teklif varken doğrudan ödeme, hesap bazında KYC eşiği, kapalı döneme defter satırı
--   · FR-05: aynı kampanyada açık teklifi olan topluluğa doğrudan ödeme yapılamaz; aynı yayın iki kez ödenmez.
--   · FR-35: eşik, sahibin bütün cüzdanlarındaki çekimlerin toplamına uygulanır (S6: beş para biriminde beş çekim).
--   · FR-47: kapalı dönemdeki yevmiye kaydına sonradan satır eklenemez.
-- =====================================================================
SET search_path = magfi, public;

INSERT INTO error_code (sqlstate, name, category, http_status, is_retryable, message_tr, message_en) VALUES
 ('MG091','OFFER_OPEN','BUSINESS',409,FALSE,
  'Bu toplulukta açık bir teklifiniz var: ödemeyi Teklifler bölümünden yapın ya da önce teklifi geri çekin.',
  'You have an open offer to this community: pay it from the Offers section or withdraw the offer first.');

-- ---------------------------------------------------------------------
-- 1. Açık teklif varken doğrudan ödeme (MG091)
-- ---------------------------------------------------------------------
CREATE FUNCTION fn_open_offer_guard(p_campaign BIGINT, p_community BIGINT, p_actor BIGINT) RETURNS VOID
LANGUAGE plpgsql SET search_path = magfi, public AS $$
BEGIN
    -- fn_offer_create aynı satırı kilitler: teklif ile ödeme aynı anda gelirse biri diğerini görür
    PERFORM 1 FROM campaign WHERE campaign_id = p_campaign AND advertiser_id = p_actor FOR NO KEY UPDATE;
    IF NOT FOUND THEN RETURN; END IF;   -- başkasının kampanyası: asıl akış MG018 verir
    IF EXISTS (SELECT 1 FROM ad_offer WHERE campaign_id = p_campaign AND community_id = p_community
                AND status IN ('PENDING','ACCEPTED','PUBLISHED')) THEN
        RAISE EXCEPTION 'Açık teklif varken doğrudan ödeme: kampanya #%, topluluk #%', p_campaign, p_community USING ERRCODE = 'MG091';
    END IF;
END $$;
COMMENT ON FUNCTION fn_open_offer_guard(BIGINT, BIGINT, BIGINT) IS 'Teklifin kendi ödemesi (fn_offer_pay) bu denetimden geçmez';

DO $do$
DECLARE v_def TEXT; p RECORD;
BEGIN
    FOR p IN SELECT * FROM (VALUES
      ('fn_campaign_payout_quoted', $a$BEGIN
    SELECT * INTO q FROM payout_fx_quote$a$, $b$BEGIN
    IF NOT EXISTS (SELECT 1 FROM idempotency_key WHERE source_system = p_source AND idem_key = p_key) THEN   -- tekrar gelen istek ilk sonucu alır (FR-13)
        PERFORM fn_open_offer_guard(p_campaign, p_community, p_actor);
    END IF;
    SELECT * INTO q FROM payout_fx_quote$b$),
      ('fn_payout_fx_quote_create', $a$    PERFORM set_config('magfi.payout_quote', '', TRUE);$a$,
       $b$    PERFORM fn_open_offer_guard(p_campaign, p_community, p_actor);
    PERFORM set_config('magfi.payout_quote', '', TRUE);$b$),
      -- 2. aynı hesabın farklı cüzdanlarından eşzamanlı gelen talepler sıraya girer (FR-35)
      ('fn_withdrawal_request', $a$    SELECT w.*, c.country_id INTO v_w FROM wallet w$a$,
       $b$    PERFORM 1 FROM crm_account WHERE crm_account_id = (SELECT crm_account_id FROM wallet WHERE wallet_id = p_wallet) FOR NO KEY UPDATE;
    SELECT w.*, c.country_id INTO v_w FROM wallet w$b$)) v(fn, old, new) LOOP
        SELECT pg_get_functiondef(p.fn::regproc) INTO v_def;
        IF (length(v_def) - length(replace(v_def, p.old, ''))) / length(p.old) <> 1 THEN RAISE EXCEPTION '% beklenen biçimde değil', p.fn; END IF;
        EXECUTE replace(v_def, p.old, p.new);
    END LOOP;
END $do$;

-- ---------------------------------------------------------------------
-- 2. KYC eşiği hesabın bütün cüzdanlarına uygulanır (FR-35)
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION fn_kyc_required(p_wallet BIGINT, p_amount NUMERIC) RETURNS BOOLEAN
LANGUAGE plpgsql STABLE SET search_path = magfi, public AS $$
DECLARE a RECORD; v_limit RECORD; r RECORD; v_rate NUMERIC; v_sum NUMERIC := p_amount;
BEGIN
    SELECT c.crm_account_id, c.kyc_status, c.country_id, w.currency_code INTO a
      FROM wallet w JOIN crm_account c USING (crm_account_id) WHERE w.wallet_id = p_wallet;
    IF a.kyc_status = 'VERIFIED' THEN RETURN FALSE; END IF;
    SELECT * INTO v_limit FROM fn_kyc_threshold(p_wallet);   -- bu cüzdanın para biriminde
    FOR r IN SELECT w.currency_code, sum(x.amount) AS total FROM withdrawal x JOIN wallet w USING (wallet_id)
              WHERE w.crm_account_id = a.crm_account_id AND x.status NOT IN ('CANCELLED','FAILED')
                AND x.created_at > now() - make_interval(days => v_limit.window_days) GROUP BY w.currency_code LOOP
        v_rate := CASE WHEN r.currency_code = a.currency_code THEN 1
                       ELSE (fn_fx_pick(r.currency_code, a.currency_code, a.country_id, 'TRANSACTION', now())).rate END;
        IF v_rate IS NULL THEN RETURN TRUE; END IF;   -- kur yoksa ihtiyatlı davran: belge iste
        v_sum := v_sum + r.total * v_rate;
    END LOOP;
    RETURN fn_round_money(v_sum, a.currency_code) > v_limit.amount;
END $$;

-- ---------------------------------------------------------------------
-- 3. Kapalı dönemdeki kayda defter satırı eklenemez (FR-47)
-- ---------------------------------------------------------------------
CREATE FUNCTION fn_ledger_line_period_open() RETURNS TRIGGER
LANGUAGE plpgsql SET search_path = magfi, public AS $$
DECLARE j RECORD;
BEGIN
    SELECT legal_entity_id, entry_date INTO j FROM journal_entry WHERE journal_entry_id = NEW.journal_entry_id;
    IF EXISTS (SELECT 1 FROM accounting_period p WHERE p.legal_entity_id = j.legal_entity_id AND p.period_type = 'ACCOUNTING'
                AND p.status = 'CLOSED' AND p.period @> j.entry_date) THEN
        RAISE EXCEPTION 'Dönem kapalı: yevmiye #%, tarih=%', NEW.journal_entry_id, j.entry_date
            USING ERRCODE = 'MG002', HINT = 'Düzeltmeyi açık dönemde ters kayıtla yapın (FR-47).';
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER ledger_line_period_open BEFORE INSERT ON ledger_line FOR EACH ROW EXECUTE FUNCTION fn_ledger_line_period_open();
