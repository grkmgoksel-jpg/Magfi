-- FR-53, S24: kullanıcıya gösterilen dönüşüm teklifi (kur, makas, tutar) tanımlı süre boyunca kilitlidir.
-- Çekim, seçilen para biriminde yalnız geçerli bir teklifle yapılır; süresi dolan teklif yenisini gerektirir.
SET search_path = magfi, public;

INSERT INTO error_code (sqlstate, name, category, http_status, is_retryable, message_tr, message_en) VALUES
 ('MG075','FX_QUOTE_INVALID','BUSINESS',409,FALSE,
  'Kur teklifinin süresi doldu ya da çekimle uyuşmuyor. Yeni teklif alın.',
  'The exchange rate quote has expired or does not match the withdrawal. Please get a new quote.');

CREATE TABLE fx_quote_policy (
    policy_id      SMALLINT    PRIMARY KEY DEFAULT 1 CHECK (policy_id = 1),
    valid_seconds  INT         NOT NULL CHECK (valid_seconds BETWEEN 10 AND 3600)
);
INSERT INTO fx_quote_policy (valid_seconds) VALUES (60);
CREATE TRIGGER fx_quote_policy_audit AFTER INSERT OR UPDATE OR DELETE ON fx_quote_policy
    FOR EACH ROW EXECUTE FUNCTION fn_audit_row('policy_id');

CREATE TABLE fx_quote (
    fx_quote_id      BIGINT        GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    crm_account_id   BIGINT        NOT NULL REFERENCES crm_account(crm_account_id),
    wallet_id        BIGINT        NOT NULL REFERENCES wallet(wallet_id),
    amount           NUMERIC(19,4) NOT NULL CHECK (amount > 0),
    fee_amount       NUMERIC(19,4) NOT NULL DEFAULT 0,
    base_currency    CHAR(3)       NOT NULL REFERENCES currency(currency_code),
    target_currency  CHAR(3)       NOT NULL REFERENCES currency(currency_code),
    fx_rate_id       BIGINT        NOT NULL REFERENCES fx_rate(fx_rate_id),
    rate             NUMERIC(20,10) NOT NULL,
    spread_rule_id   BIGINT        REFERENCES fx_spread_rule(spread_rule_id),
    spread_rate      NUMERIC(9,6)  NOT NULL DEFAULT 0,
    target_amount    NUMERIC(19,4) NOT NULL CHECK (target_amount > 0),
    spread_amount    NUMERIC(19,4) NOT NULL DEFAULT 0,
    created_at       TIMESTAMPTZ   NOT NULL DEFAULT now(),
    expires_at       TIMESTAMPTZ   NOT NULL,
    withdrawal_id    BIGINT        UNIQUE REFERENCES withdrawal(withdrawal_id),   -- dolu: teklif kullanıldı
    CONSTRAINT fx_quote_currencies CHECK (base_currency <> target_currency)
);
CREATE INDEX fx_quote_account_ix ON fx_quote (crm_account_id, created_at);

CREATE FUNCTION fn_fx_quote_create(p_wallet BIGINT, p_amount NUMERIC, p_target CHAR(3), p_actor BIGINT) RETURNS fx_quote
LANGUAGE plpgsql SECURITY DEFINER SET search_path = magfi, public AS $$
DECLARE w RECORD; l RECORD; x RECORD; s RECORD; q fx_quote; v_net NUMERIC;
BEGIN
    SELECT k.*, a.country_id, a.segment INTO w FROM wallet k JOIN crm_account a USING (crm_account_id) WHERE k.wallet_id = p_wallet;
    IF NOT FOUND OR w.crm_account_id <> p_actor THEN RAISE EXCEPTION 'Cüzdan size ait değil' USING ERRCODE = 'MG018'; END IF;
    IF p_amount IS NULL OR p_amount <= 0 THEN RAISE EXCEPTION 'Tutar pozitif olmalı' USING ERRCODE = '22023'; END IF;
    IF p_amount > w.available_balance THEN RAISE EXCEPTION 'Yetersiz bakiye' USING ERRCODE = 'MG001'; END IF;
    IF p_target = w.currency_code OR NOT EXISTS (SELECT 1 FROM currency WHERE currency_code = p_target) THEN
        RAISE EXCEPTION 'Para birimi geçersiz: %', p_target USING ERRCODE = '22023';
    END IF;
    SELECT * INTO l FROM fn_limit_apply('WITHDRAWAL', p_wallet, p_amount);
    v_net := p_amount - COALESCE(l.fee, 0);
    SELECT * INTO x FROM fn_fx_rate(w.currency_code, p_target);
    SELECT * INTO s FROM fn_fx_spread(w.country_id, w.segment, current_date);   -- FR-19
    INSERT INTO fx_quote (crm_account_id, wallet_id, amount, fee_amount, base_currency, target_currency, fx_rate_id, rate, spread_rule_id,
                          spread_rate, target_amount, spread_amount, created_at, expires_at)
    SELECT p_actor, p_wallet, p_amount, COALESCE(l.fee, 0), w.currency_code, p_target, x.rate_id, x.rate, s.spread_rule_id, COALESCE(s.rate, 0),
           t.cust, t.mid - t.cust, clock_timestamp(), clock_timestamp() + make_interval(secs => (SELECT valid_seconds FROM fx_quote_policy))
      FROM (SELECT fn_round_money(v_net * x.rate, p_target, w.country_id) AS mid,
                   fn_round_money(v_net * x.rate * (1 - COALESCE(s.rate, 0)), p_target, w.country_id) AS cust) t
    RETURNING * INTO q;
    RETURN q;
END $$;

-- Teklifi çekime uygular. Aynı isteğin tekrarı aynı sonucu verir; süresi dolmuş, kullanılmış ya da başka tutarın teklifi reddedilir.
CREATE FUNCTION fn_withdrawal_apply_quote(p_withdrawal BIGINT, p_quote BIGINT, p_actor BIGINT) RETURNS NUMERIC
LANGUAGE plpgsql SECURITY DEFINER SET search_path = magfi, public AS $$
DECLARE v RECORD; q fx_quote;
BEGIN
    SELECT x.*, w.crm_account_id INTO v FROM withdrawal x JOIN wallet w USING (wallet_id) WHERE x.withdrawal_id = p_withdrawal FOR UPDATE OF x;
    IF NOT FOUND THEN RAISE EXCEPTION 'Çekim bulunamadı' USING ERRCODE = 'P0002'; END IF;
    IF v.crm_account_id <> p_actor THEN RAISE EXCEPTION 'Çekim size ait değil' USING ERRCODE = 'MG018'; END IF;
    SELECT * INTO q FROM fx_quote WHERE fx_quote_id = p_quote FOR UPDATE;
    IF q.withdrawal_id = p_withdrawal THEN RETURN q.target_amount; END IF;
    IF v.status NOT IN ('REQUESTED','PENDING_APPROVAL') THEN RAISE EXCEPTION 'Çekim işleme alınmış' USING ERRCODE = 'MG003'; END IF;
    IF q.fx_quote_id IS NULL OR q.crm_account_id <> p_actor OR q.withdrawal_id IS NOT NULL OR q.expires_at <= clock_timestamp()
       OR q.wallet_id <> v.wallet_id OR (q.amount, q.fee_amount) IS DISTINCT FROM (v.amount, v.fee_amount) THEN
        RAISE EXCEPTION 'Kur teklifi geçersiz (#%, bitiş %)', p_quote, q.expires_at USING ERRCODE = 'MG075';
    END IF;
    UPDATE withdrawal SET target_currency = q.target_currency, target_amount = q.target_amount, fx_rate_id = q.fx_rate_id,
           spread_rule_id = q.spread_rule_id, spread_rate = q.spread_rate, spread_amount = q.spread_amount WHERE withdrawal_id = p_withdrawal;
    UPDATE fx_quote SET withdrawal_id = p_withdrawal WHERE fx_quote_id = p_quote;
    RETURN q.target_amount;
END $$;

CREATE FUNCTION fn_fx_quote_policy_set(p_seconds INT, p_actor BIGINT) RETURNS VOID
LANGUAGE plpgsql SECURITY DEFINER SET search_path = magfi, public AS $$
BEGIN
    IF NOT fn_is_finance(p_actor) THEN RAISE EXCEPTION 'Teklif süresini finans tanımlar' USING ERRCODE = '42501'; END IF;
    UPDATE fx_quote_policy SET valid_seconds = p_seconds;
END $$;

-- Uygulama teklifsiz dönüşüm yapamaz
REVOKE ALL ON FUNCTION fn_withdrawal_set_target(BIGINT, CHAR, BIGINT) FROM PUBLIC, magfi_app;
REVOKE ALL ON FUNCTION fn_fx_quote_create(BIGINT, NUMERIC, CHAR, BIGINT), fn_withdrawal_apply_quote(BIGINT, BIGINT, BIGINT),
    fn_fx_quote_policy_set(INT, BIGINT) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION fn_fx_quote_create(BIGINT, NUMERIC, CHAR, BIGINT), fn_withdrawal_apply_quote(BIGINT, BIGINT, BIGINT),
    fn_fx_quote_policy_set(INT, BIGINT) TO magfi_app;
REVOKE ALL ON fx_quote, fx_quote_policy FROM PUBLIC, magfi_app;
GRANT SELECT ON fx_quote, fx_quote_policy TO magfi_app, magfi_auditor, magfi_reporting;
