-- =====================================================================
-- 555 · Limit ve ücret kuralının tamamı uygulanır (FR-57, DR-06)
--   030 kural tablosunu günlük/aylık limit, yargı alanı ve segmentle kurmuştu; işlemler yalnız asgari/azami tutara
--   bakıyordu. Çekimde ülke ve segment süzülmüyor, ücret kesilmiyor, kural sürümü çekim işlemine yazılmıyordu.
--   · Kural seçimi: ülke + segment, ülke, segment, genel (STANDARD). Yükleme ve çekim aynı fonksiyondan geçer.
--   · Günlük ve aylık limit hesabın ülkesinin takvimine göre; başarısız ve iptal işlemler sayılmaz.
--   · Çekim ücreti çekilen tutardan düşülür: bankaya tutar − ücret gider, ücret gelir yazılır.
--   · Bakiye iadesinde ücret (REFUND kuralı) iade edilen tutardan düşülür, gelir ayrı satırdır (S20 b); düzeltme belgesi
--     müşteriye dönen tutar içindir.
--   · Kural ekrandan geçerlilik tarihiyle girilir (Finans → Kurallar).
-- =====================================================================
SET search_path = magfi, public;

INSERT INTO error_code (sqlstate, name, category, http_status, is_retryable, message_tr, message_en) VALUES
 ('MG068','PERIOD_LIMIT_EXCEEDED','BUSINESS',422,FALSE,
  'Bu tutarla günlük veya aylık işlem limitiniz aşılıyor. Daha küçük bir tutar deneyin ya da limitin yenilenmesini bekleyin.',
  'This amount exceeds your daily or monthly limit. Try a smaller amount or wait until the limit resets.'),
 ('MG069','LIMIT_RULE_INVALID','VALIDATION',422,FALSE,
  'Limit kuralı geçersiz: asgari ≤ azami, asgari ≤ günlük ≤ aylık olmalı, bedel oranı %0 ile %100 arasında olmalı ve başlangıç bugünden önce olmamalıdır.',
  'Invalid limit rule: minimum ≤ maximum, minimum ≤ daily ≤ monthly, fee rate between 0% and 100%, and the start date must not be in the past.');

ALTER TABLE withdrawal
    ADD COLUMN fee_amount        NUMERIC(19,4) NOT NULL DEFAULT 0 CHECK (fee_amount >= 0),
    ADD COLUMN limit_fee_rule_id BIGINT REFERENCES limit_fee_rule(limit_fee_rule_id),
    ADD CONSTRAINT withdrawal_fee_below_amount CHECK (fee_amount < amount);
-- Kesilen ücret işlem kaydında da durur (yükleme, iade, çekim)
ALTER TABLE financial_transaction ADD COLUMN fee_amount NUMERIC(19,4) NOT NULL DEFAULT 0;
CREATE INDEX topup_wallet_created_ix ON topup (wallet_id, created_at);
CREATE INDEX withdrawal_wallet_created_ix ON withdrawal (wallet_id, created_at);

-- Hesaba uygulanan kural; yoksa boş küme (limit ve ücret yok)
CREATE FUNCTION fn_limit_rule(p_op TEXT, p_country BIGINT, p_segment TEXT, p_currency CHAR(3), p_on DATE DEFAULT current_date)
RETURNS SETOF limit_fee_rule LANGUAGE sql STABLE SET search_path = magfi, public AS $$
    SELECT r.* FROM limit_fee_rule r
     WHERE r.operation_type = p_op AND r.currency_code = p_currency AND r.valid_period @> p_on
       AND (r.jurisdiction_id IS NULL OR r.jurisdiction_id = p_country)
       AND r.segment IN ('STANDARD', COALESCE(p_segment, 'STANDARD'))
     ORDER BY (r.jurisdiction_id IS NOT NULL) DESC, (r.segment = p_segment) DESC LIMIT 1
$$;

-- Cüzdanda bugün ve bu ay kullanılan tutar (hesabın ülkesinin takvimiyle)
CREATE FUNCTION fn_limit_usage(p_op TEXT, p_wallet BIGINT, OUT used_today NUMERIC, OUT used_month NUMERIC)
LANGUAGE plpgsql STABLE SET search_path = magfi, public AS $$
DECLARE v_tz TEXT; v_day TIMESTAMPTZ; v_month TIMESTAMPTZ;
BEGIN
    SELECT j.time_zone INTO v_tz FROM wallet w JOIN crm_account c USING (crm_account_id)
      JOIN jurisdiction j ON j.jurisdiction_id = c.country_id WHERE w.wallet_id = p_wallet;
    v_day := date_trunc('day', now() AT TIME ZONE v_tz) AT TIME ZONE v_tz;
    v_month := date_trunc('month', now() AT TIME ZONE v_tz) AT TIME ZONE v_tz;
    SELECT COALESCE(sum(x.amount) FILTER (WHERE x.created_at >= v_day), 0), COALESCE(sum(x.amount), 0) INTO used_today, used_month
      FROM (SELECT amount, created_at FROM topup WHERE p_op = 'TOPUP' AND wallet_id = p_wallet AND created_at >= v_month AND status <> 'FAILED'
            UNION ALL
            SELECT amount, created_at FROM withdrawal WHERE p_op = 'WITHDRAWAL' AND wallet_id = p_wallet AND created_at >= v_month
               AND status NOT IN ('FAILED','CANCELLED')
            UNION ALL
            SELECT f.amount, f.occurred_at FROM topup t JOIN financial_transaction f ON f.topup_id = t.topup_id
             WHERE p_op = 'REFUND' AND t.wallet_id = p_wallet AND f.transaction_type = 'REFUND' AND f.status = 'POSTED'
               AND f.occurred_at >= v_month) x;
END $$;

-- Limitleri denetler; uygulanan kuralın sürümünü ve ücreti döner. MG006 tek işlem, MG068 günlük/aylık limit.
CREATE FUNCTION fn_limit_apply(p_op TEXT, p_wallet BIGINT, p_amount NUMERIC, OUT rule_id BIGINT, OUT fee NUMERIC)
LANGUAGE plpgsql SET search_path = magfi, public AS $$
DECLARE w RECORD; r limit_fee_rule; u RECORD;
BEGIN
    fee := 0;
    SELECT x.currency_code, c.country_id, c.segment INTO w FROM wallet x JOIN crm_account c USING (crm_account_id) WHERE x.wallet_id = p_wallet;
    SELECT * INTO r FROM fn_limit_rule(p_op, w.country_id, w.segment, w.currency_code);
    IF r.limit_fee_rule_id IS NULL THEN RETURN; END IF;
    IF p_amount < r.min_amount OR p_amount > r.max_amount THEN
        RAISE EXCEPTION 'Tutar limit dışı (% – % %)', r.min_amount, r.max_amount, w.currency_code USING ERRCODE = 'MG006';
    END IF;
    IF r.daily_limit IS NOT NULL OR r.monthly_limit IS NOT NULL THEN
        PERFORM 1 FROM wallet WHERE wallet_id = p_wallet FOR UPDATE;   -- aynı anda gelen iki işlem limiti birlikte aşamasın
        SELECT * INTO u FROM fn_limit_usage(p_op, p_wallet);
        IF u.used_today + p_amount > r.daily_limit THEN
            RAISE EXCEPTION 'Günlük limit aşıldı: % + % > % %', u.used_today, p_amount, r.daily_limit, w.currency_code USING ERRCODE = 'MG068';
        END IF;
        IF u.used_month + p_amount > r.monthly_limit THEN
            RAISE EXCEPTION 'Aylık limit aşıldı: % + % > % %', u.used_month, p_amount, r.monthly_limit, w.currency_code USING ERRCODE = 'MG068';
        END IF;
    END IF;
    rule_id := r.limit_fee_rule_id;
    IF r.fee_rate > 0 OR r.fee_min > 0 THEN fee := GREATEST(fn_round_money(p_amount * r.fee_rate, w.currency_code), r.fee_min); END IF;
    IF fee >= p_amount THEN
        RAISE EXCEPTION 'Tutar işlem ücretini karşılamıyor: % ≤ %', p_amount, fee USING ERRCODE = 'MG006';
    END IF;
END $$;

-- Yeni kural / sürüm. Aynı kapsamdaki süresiz kural başlangıç gününde kapanır; işlem kaydı kendi kural sürümünü taşır.
CREATE FUNCTION fn_limit_rule_set(p_op TEXT, p_country BIGINT, p_segment TEXT, p_currency CHAR(3), p_min NUMERIC, p_max NUMERIC,
                                  p_daily NUMERIC, p_monthly NUMERIC, p_fee_rate NUMERIC, p_fee_min NUMERIC, p_from DATE, p_actor BIGINT)
RETURNS BIGINT LANGUAGE plpgsql SET search_path = magfi, public AS $$
DECLARE v_seg TEXT := COALESCE(nullif(upper(trim(p_segment)), ''), 'STANDARD'); v_id BIGINT;
        v_min NUMERIC := COALESCE(p_min, 0); v_rate NUMERIC := COALESCE(p_fee_rate, 0); v_fmin NUMERIC := COALESCE(p_fee_min, 0);
BEGIN
    IF NOT fn_is_finance(p_actor) THEN
        RAISE EXCEPTION 'Limit kuralını yalnız finans veya yönetici tanımlar' USING ERRCODE = '42501';
    END IF;
    IF p_op IS NULL OR p_op NOT IN ('TOPUP','WITHDRAWAL','REFUND') OR v_min < 0 OR v_rate NOT BETWEEN 0 AND 1 OR v_fmin < 0
       OR p_max < v_min OR p_max <= 0 OR p_daily < v_min OR p_daily <= 0 OR p_monthly < v_min OR p_monthly <= 0 OR p_monthly < p_daily
       OR p_from IS NULL OR p_from < current_date
       OR NOT EXISTS (SELECT 1 FROM currency WHERE currency_code = p_currency)
       OR (p_country IS NOT NULL AND NOT EXISTS (SELECT 1 FROM jurisdiction WHERE jurisdiction_id = p_country AND level = 'COUNTRY')) THEN
        RAISE EXCEPTION 'Limit kuralı geçersiz' USING ERRCODE = 'MG069';
    END IF;
    UPDATE limit_fee_rule SET valid_period = daterange(lower(valid_period), p_from)
     WHERE operation_type = p_op AND COALESCE(jurisdiction_id, 0) = COALESCE(p_country, 0) AND segment = v_seg
       AND currency_code = p_currency AND upper_inf(valid_period) AND lower(valid_period) < p_from;
    INSERT INTO limit_fee_rule (jurisdiction_id, segment, currency_code, operation_type, min_amount, max_amount, daily_limit, monthly_limit,
                                fee_rate, fee_min, valid_period)
    VALUES (p_country, v_seg, p_currency, p_op, v_min, p_max, p_daily, p_monthly, v_rate, v_fmin, daterange(p_from, NULL))
    RETURNING limit_fee_rule_id INTO v_id;
    RETURN v_id;
END $$;
GRANT INSERT, UPDATE (valid_period) ON limit_fee_rule TO magfi_app;
GRANT EXECUTE ON FUNCTION fn_limit_rule(TEXT, BIGINT, TEXT, CHAR, DATE), fn_limit_usage(TEXT, BIGINT), fn_limit_apply(TEXT, BIGINT, NUMERIC),
    fn_limit_rule_set(TEXT, BIGINT, TEXT, CHAR, NUMERIC, NUMERIC, NUMERIC, NUMERIC, NUMERIC, NUMERIC, DATE, BIGINT) TO magfi_app;

-- Yedi işlem fonksiyonunun güncel hâli + FR-57 (gerisi değişmedi)
CREATE OR REPLACE FUNCTION magfi.fn_topup_create(p_source text, p_key text, p_wallet bigint, p_amount numeric, p_method text, p_actor bigint)
 RETURNS bigint
 LANGUAGE plpgsql
 SET search_path TO 'magfi', 'public'
AS $function$
DECLARE v_idem RECORD; v_w RECORD; v_lim RECORD; v_id BIGINT;
BEGIN
    SELECT * INTO v_idem FROM fn_idem_begin(p_source, p_key, encode(digest(concat_ws('|', p_wallet, p_amount, p_method), 'sha256'), 'hex'));
    IF v_idem.key_id IS NULL THEN RETURN (v_idem.prev ->> 'topup_id')::BIGINT; END IF;
    SELECT w.*, c.segment, c.country_id INTO v_w FROM wallet w JOIN crm_account c USING (crm_account_id) WHERE w.wallet_id = p_wallet;
    IF NOT FOUND THEN RAISE EXCEPTION 'Cüzdan bulunamadı' USING ERRCODE = 'P0002'; END IF;
    IF v_w.crm_account_id <> p_actor THEN RAISE EXCEPTION 'Cüzdan size ait değil' USING ERRCODE = 'MG018'; END IF;
    IF p_amount IS NULL OR p_amount <= 0 THEN RAISE EXCEPTION 'Tutar pozitif olmalı' USING ERRCODE = '22023'; END IF;
    SELECT * INTO v_lim FROM fn_limit_apply('TOPUP', p_wallet, p_amount);   -- FR-57
    INSERT INTO topup (wallet_id, amount, currency_code, fee_amount, limit_fee_rule_id, payment_method, idempotency_key_id)
    VALUES (p_wallet, p_amount, v_w.currency_code, v_lim.fee, v_lim.rule_id, p_method, v_idem.key_id)
    RETURNING topup_id INTO v_id;
    INSERT INTO state_history (entity_type, entity_id, from_state, to_state, actor_id, reason)
    VALUES ('TOPUP', v_id, NULL, 'PENDING', p_actor, 'Ödeme başlatıldı');
    UPDATE idempotency_key SET status = 'COMPLETED', response = jsonb_build_object('topup_id', v_id) WHERE idempotency_key_id = v_idem.key_id;
    RETURN v_id;
END $function$
;

CREATE OR REPLACE FUNCTION magfi.fn_withdrawal_request(p_source text, p_key text, p_wallet bigint, p_amount numeric, p_account_no text, p_actor bigint)
 RETURNS bigint
 LANGUAGE plpgsql
AS $function$
DECLARE v_idem RECORD; v_w RECORD; v_lim RECORD; v_hash TEXT; v_new BOOLEAN; v_id BIGINT; v_je BIGINT;
        v_now TIMESTAMPTZ := now(); v_ent BIGINT := fn_default_entity(); v_acc TEXT := upper(regexp_replace(p_account_no, '[\s-]', '', 'g'));
BEGIN
    SELECT * INTO v_idem FROM fn_idem_begin(p_source, p_key, encode(digest(concat_ws('|', p_wallet, p_amount, v_acc), 'sha256'), 'hex'));
    IF v_idem.key_id IS NULL THEN RETURN (v_idem.prev ->> 'withdrawal_id')::BIGINT; END IF;
    SELECT w.*, c.country_id INTO v_w FROM wallet w JOIN crm_account c USING (crm_account_id) WHERE w.wallet_id = p_wallet FOR UPDATE OF w;
    IF NOT FOUND THEN RAISE EXCEPTION 'Cüzdan bulunamadı' USING ERRCODE = 'P0002'; END IF;
    IF v_w.crm_account_id <> p_actor THEN RAISE EXCEPTION 'Cüzdan size ait değil' USING ERRCODE = 'MG018'; END IF;
    IF NOT fn_bank_account_ok(v_w.country_id, v_acc) THEN
        RAISE EXCEPTION 'Banka hesap numarası ülkenin biçimine uymuyor' USING ERRCODE = 'MG028';
    END IF;
    SELECT * INTO v_lim FROM fn_limit_apply('WITHDRAWAL', p_wallet, p_amount);   -- FR-57
    IF fn_kyc_required(p_wallet, p_amount) THEN   -- FR-35
        RAISE EXCEPTION 'KYC gerekli: hesap %', p_actor USING ERRCODE = 'MG037';
    END IF;
    IF v_w.available_balance < p_amount THEN
        RAISE EXCEPTION 'Yetersiz bakiye' USING ERRCODE = 'MG001';
    END IF;
    v_hash := encode(digest(v_acc, 'sha256'), 'hex');
    v_new := NOT EXISTS (SELECT 1 FROM withdrawal WHERE wallet_id = p_wallet AND bank_account_hash = v_hash AND status = 'COMPLETED');
    INSERT INTO withdrawal (wallet_id, amount, currency_code, target_currency, bank_account_enc, bank_account_hash,
                            is_new_bank_account, idempotency_key_id, fee_amount, limit_fee_rule_id)
    VALUES (p_wallet, p_amount, v_w.currency_code, v_w.currency_code, pgp_sym_encrypt(v_acc, fn_data_key()), v_hash, v_new, v_idem.key_id, v_lim.fee, v_lim.rule_id)
    RETURNING withdrawal_id INTO v_id;
    INSERT INTO state_history (entity_type, entity_id, from_state, to_state, actor_id, reason) VALUES ('WITHDRAWAL', v_id, NULL, 'REQUESTED', p_actor, 'Talep');
    -- bloke: kullanılabilir (B) / blokeli (A)
    INSERT INTO journal_entry (legal_entity_id, entry_date, entry_type, description, created_by)
    VALUES (v_ent, fn_entity_today(v_ent), 'WITHDRAWAL', format('Çekim #%s bloke', v_id), p_actor) RETURNING journal_entry_id INTO v_je;
    PERFORM fn_line(v_je, v_w.available_account_id, v_w.currency_code, p_amount, 0, v_now);
    PERFORM fn_line(v_je, v_w.held_account_id, v_w.currency_code, 0, p_amount, v_now);
    UPDATE wallet SET available_balance = available_balance - p_amount, held_balance = held_balance + p_amount WHERE wallet_id = p_wallet;
    UPDATE idempotency_key SET status = 'COMPLETED', response = jsonb_build_object('withdrawal_id', v_id) WHERE idempotency_key_id = v_idem.key_id;
    RETURN v_id;
END $function$
;

CREATE OR REPLACE FUNCTION magfi.fn_withdrawal_set_target(p_withdrawal bigint, p_target character, p_actor bigint)
 RETURNS numeric
 LANGUAGE plpgsql
 SET search_path TO 'magfi', 'public'
AS $function$
DECLARE v RECORD; v_fx RECORD; v_amount NUMERIC; v_sp RECORD; v_full NUMERIC;
BEGIN
    SELECT x.*, w.crm_account_id, a.country_id, a.segment INTO v FROM withdrawal x JOIN wallet w USING (wallet_id)
      JOIN crm_account a ON a.crm_account_id = w.crm_account_id
     WHERE x.withdrawal_id = p_withdrawal FOR UPDATE OF x;
    IF NOT FOUND THEN RAISE EXCEPTION 'Çekim bulunamadı' USING ERRCODE = 'P0002'; END IF;
    IF v.crm_account_id <> p_actor THEN RAISE EXCEPTION 'Çekim size ait değil' USING ERRCODE = 'MG018'; END IF;
    IF v.status NOT IN ('REQUESTED','PENDING_APPROVAL') THEN
        RAISE EXCEPTION 'Çekim işleme alınmış' USING ERRCODE = 'MG003';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM currency WHERE currency_code = p_target) THEN
        RAISE EXCEPTION 'Para birimi tanımsız: %', p_target USING ERRCODE = '22023';
    END IF;
    IF p_target = v.currency_code THEN
        UPDATE withdrawal SET target_currency = p_target, target_amount = NULL, fx_rate_id = NULL,
               spread_rule_id = NULL, spread_rate = 0, spread_amount = 0 WHERE withdrawal_id = p_withdrawal;
        RETURN v.amount - v.fee_amount;
    END IF;
    SELECT * INTO v_fx FROM fn_fx_rate(v.currency_code, p_target);
    -- FR-19: kur talep anında makasla sabitlenir; makas sahibin ülkesi ve segmentine göre
    SELECT * INTO v_sp FROM fn_fx_spread(v.country_id, v.segment, current_date);
    v_full := fn_round_money((v.amount - v.fee_amount) * v_fx.rate, p_target);
    v_amount := fn_round_money((v.amount - v.fee_amount) * v_fx.rate * (1 - COALESCE(v_sp.rate, 0)), p_target);
    IF v_amount <= 0 THEN RAISE EXCEPTION 'Dönüşen tutar sıfır' USING ERRCODE = 'MG006'; END IF;
    UPDATE withdrawal SET target_currency = p_target, target_amount = v_amount, fx_rate_id = v_fx.rate_id,
           spread_rule_id = v_sp.spread_rule_id, spread_rate = COALESCE(v_sp.rate, 0), spread_amount = v_full - v_amount
     WHERE withdrawal_id = p_withdrawal;
    RETURN v_amount;
END $function$
;

CREATE OR REPLACE FUNCTION magfi.fn_withdrawal_complete(p_withdrawal bigint, p_actor bigint)
 RETURNS bigint
 LANGUAGE plpgsql
 SET search_path TO 'magfi', 'public'
AS $function$
DECLARE v RECORD; v_w RECORD; v_now TIMESTAMPTZ := now(); v_ent BIGINT := fn_default_entity(); v_txn BIGINT; v_je BIGINT;
        v_conv BOOLEAN; v_out NUMERIC; v_out_cur CHAR(3); v_net NUMERIC;
BEGIN
    SELECT * INTO v FROM withdrawal WHERE withdrawal_id = p_withdrawal FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'Çekim bulunamadı' USING ERRCODE = 'P0002'; END IF;
    SELECT * INTO v_w FROM wallet WHERE wallet_id = v.wallet_id FOR UPDATE;
    IF v_w.crm_account_id <> p_actor AND NOT EXISTS (SELECT 1 FROM crm_account WHERE crm_account_id = p_actor AND role IN ('FINANCE','PLATFORM_ADMIN')) THEN
        RAISE EXCEPTION 'Çekim size ait değil' USING ERRCODE = 'MG018';
    END IF;
    IF v.is_new_bank_account AND v.two_factor_verified_at IS NULL THEN
        RAISE EXCEPTION 'Doğrulama kodu girilmedi' USING ERRCODE = 'MG015';
    END IF;
    v_conv := v.target_currency IS NOT NULL AND v.target_currency <> v.currency_code;
    v_net := v.amount - v.fee_amount;   -- FR-57: ücret çekilen tutardan düşülür
    v_out := CASE WHEN v_conv THEN v.target_amount ELSE v_net END;
    v_out_cur := CASE WHEN v_conv THEN v.target_currency ELSE v.currency_code END;
    PERFORM fn_transition_state('WITHDRAWAL', p_withdrawal, 'PROCESSING', p_actor, 'Banka transferi başlatıldı');
    PERFORM fn_transition_state('WITHDRAWAL', p_withdrawal, 'COMPLETED', p_actor, 'Banka transferi tamamlandı (test)');
    INSERT INTO financial_transaction (occurred_at, transaction_type, idempotency_key_id, community_owner_id, withdrawal_id,
                                       amount, currency_code, amount_local, local_currency_code, fx_rate_id, payout_entity_id, limit_fee_rule_id, fee_amount)
    VALUES (v_now, 'WITHDRAWAL', v.idempotency_key_id, v_w.crm_account_id, p_withdrawal, v.amount, v.currency_code,
            CASE WHEN v_conv THEN v_out END, CASE WHEN v_conv THEN v_out_cur END, CASE WHEN v_conv THEN v.fx_rate_id END, v_ent, v.limit_fee_rule_id, v.fee_amount)
    RETURNING transaction_id INTO v_txn;
    INSERT INTO journal_entry (legal_entity_id, entry_date, entry_type, description, source_transaction_id, source_transaction_at, created_by)
    VALUES (v_ent, fn_entity_today(v_ent), 'WITHDRAWAL',
            format('Çekim #%s ödendi%s', p_withdrawal, CASE WHEN v_conv THEN format(' (%s %s → %s %s)', v_net, v.currency_code, v_out, v_out_cur) ELSE '' END),
            v_txn, v_now, p_actor) RETURNING journal_entry_id INTO v_je;
    PERFORM fn_line(v_je, v_w.held_account_id, v.currency_code, v.amount, 0, v_now);
    IF v.fee_amount > 0 THEN
        PERFORM fn_line(v_je, fn_sys_account('FEE_INCOME', v.currency_code), v.currency_code, 0, v.fee_amount, v_now);
    END IF;
    IF v_conv THEN
        PERFORM fn_line(v_je, fn_sys_account('FX_CLEARING', v.currency_code), v.currency_code, 0, v_net, v_now, v.fx_rate_id);
        PERFORM fn_line(v_je, fn_sys_account('FX_CLEARING', v_out_cur), v_out_cur, v_out + v.spread_amount, 0, v_now, v.fx_rate_id);
        PERFORM fn_line(v_je, fn_sys_account('PSP_CLEARING', v_out_cur), v_out_cur, 0, v_out, v_now, v.fx_rate_id);
        -- FR-19: çekimdeki makas geliri
        PERFORM fn_fx_spread_book(v_je, v_out_cur, v.spread_amount, v.spread_rule_id,
                                  (SELECT rate FROM fx_rate WHERE fx_rate_id = v.fx_rate_id), v.target_amount / v_net, v.fx_rate_id);
    ELSE
        PERFORM fn_line(v_je, fn_sys_account('PSP_CLEARING', v.currency_code), v.currency_code, 0, v_net, v_now);
    END IF;
    IF v_conv THEN PERFORM fn_fx_realize(v_je); END IF;   -- FR-18 gerçekleşen kur farkı
    UPDATE wallet SET held_balance = held_balance - v.amount WHERE wallet_id = v_w.wallet_id;
    PERFORM fn_notify(v_w.crm_account_id, 'WITHDRAWAL_STATUS', jsonb_build_object('amount', v_out, 'currency', v_out_cur, 'status', 'COMPLETED'), 'WITHDRAWAL', p_withdrawal);
    RETURN v_txn;
END $function$
;

CREATE OR REPLACE FUNCTION magfi.fn_topup_refund(p_source text, p_key text, p_topup bigint, p_amount numeric, p_reason text, p_actor bigint)
 RETURNS bigint
 LANGUAGE plpgsql
 SET search_path TO 'magfi', 'public'
AS $function$
DECLARE v_idem RECORD; v_t RECORD; v_w RECORD; v_lim RECORD; v_net NUMERIC; v_refunded NUMERIC; v_left NUMERIC; v_to TEXT;
        v_now TIMESTAMPTZ := now(); v_txn BIGINT; v_je BIGINT; v_ent BIGINT := fn_default_entity();
BEGIN
    SELECT * INTO v_idem FROM fn_idem_begin(p_source, p_key,
        encode(digest(concat_ws('|', 'REFUND', p_topup, p_amount), 'sha256'), 'hex'));
    IF v_idem.key_id IS NULL THEN RETURN (v_idem.prev ->> 'transaction_id')::BIGINT; END IF;

    SELECT * INTO v_t FROM topup WHERE topup_id = p_topup FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'Ödeme bulunamadı' USING ERRCODE = 'P0002'; END IF;
    SELECT * INTO v_w FROM wallet WHERE wallet_id = v_t.wallet_id FOR UPDATE;
    IF v_w.crm_account_id <> p_actor THEN RAISE EXCEPTION 'Ödeme size ait değil' USING ERRCODE = 'MG018'; END IF;
    IF v_t.status NOT IN ('CONFIRMED', 'REFUNDED_PARTIAL') THEN
        RAISE EXCEPTION 'İade edilemez durum: %', v_t.status USING ERRCODE = 'MG034';
    END IF;
    p_amount := fn_round_money(p_amount, v_t.currency_code);
    IF p_amount IS NULL OR p_amount <= 0 THEN RAISE EXCEPTION 'Tutar pozitif olmalı' USING ERRCODE = '22023'; END IF;

    v_refunded := fn_topup_refunded(p_topup);
    v_left := v_t.amount - v_t.fee_amount - v_refunded;
    IF p_amount > v_left THEN
        RAISE EXCEPTION 'İade % > iade edilebilir %', p_amount, v_left USING ERRCODE = 'MG033';
    END IF;
    IF p_amount > v_w.available_balance THEN
        RAISE EXCEPTION 'Yetersiz bakiye: % < %', v_w.available_balance, p_amount USING ERRCODE = 'MG001';
    END IF;

    -- FR-57, S20(b): iade ücreti iade edilen tutardan düşülür
    SELECT * INTO v_lim FROM fn_limit_apply('REFUND', v_w.wallet_id, p_amount);
    v_net := p_amount - v_lim.fee;
    INSERT INTO financial_transaction (occurred_at, transaction_type, idempotency_key_id, advertiser_id, topup_id,
                                       amount, currency_code, billing_entity_id, limit_fee_rule_id, fee_amount)
    VALUES (v_now, 'REFUND', v_idem.key_id, v_w.crm_account_id, p_topup, p_amount, v_t.currency_code, v_ent, v_lim.rule_id, v_lim.fee)
    RETURNING transaction_id INTO v_txn;
    INSERT INTO journal_entry (legal_entity_id, entry_date, entry_type, description, source_transaction_id, source_transaction_at, created_by)
    VALUES (v_ent, fn_entity_today(v_ent), 'REFUND',
            format('İade: yükleme #%s (%s)%s', p_topup, v_t.psp_reference, COALESCE(' — ' || NULLIF(trim(p_reason), ''), '')),
            v_txn, v_now, p_actor)
    RETURNING journal_entry_id INTO v_je;
    PERFORM fn_line(v_je, v_w.available_account_id, v_t.currency_code, p_amount, 0, v_now);
    PERFORM fn_line(v_je, fn_sys_account('PSP_CLEARING', v_t.currency_code), v_t.currency_code, 0, v_net, v_now);
    IF v_lim.fee > 0 THEN
        PERFORM fn_line(v_je, fn_sys_account('FEE_INCOME', v_t.currency_code), v_t.currency_code, 0, v_lim.fee, v_now);
    END IF;
    UPDATE wallet SET available_balance = available_balance - p_amount WHERE wallet_id = v_w.wallet_id;

    -- Durum: tamamı iade edildiyse REFUNDED_FULL. Kısmi iadenin ardından gelen kısmi iade durumu değiştirmez
    -- (aynı duruma geçiş tanımlı değildir); her iade ayrı bir REFUND işlemi olarak defterde ve geçmişte görünür.
    v_to := CASE WHEN p_amount = v_left THEN 'REFUNDED_FULL' ELSE 'REFUNDED_PARTIAL' END;
    IF v_to <> v_t.status THEN
        PERFORM fn_transition_state('TOPUP', p_topup, v_to, p_actor,
            format('İade %s %s%s', p_amount, v_t.currency_code, COALESCE(': ' || NULLIF(trim(p_reason), ''), '')));
    END IF;
    PERFORM fn_notify(v_w.crm_account_id, 'REFUND_COMPLETED',
        jsonb_build_object('amount', v_net, 'currency', v_t.currency_code, 'topup', p_topup,
                           'method', v_t.payment_method), 'TOPUP', p_topup);
    UPDATE idempotency_key SET status = 'COMPLETED', response = jsonb_build_object('transaction_id', v_txn)
     WHERE idempotency_key_id = v_idem.key_id;
    RETURN v_txn;
END $function$
;

CREATE OR REPLACE FUNCTION magfi.fn_topup_confirm(p_topup bigint, p_psp_ref text, p_actor bigint)
 RETURNS bigint
 LANGUAGE plpgsql
AS $function$
DECLARE v_t RECORD; v_w RECORD; v_now TIMESTAMPTZ := now(); v_txn BIGINT; v_je BIGINT; v_ent BIGINT := fn_default_entity();
BEGIN
    -- FR-38: Beklemedeki ödemenin PSP onayı yalnız kaydedilir; bakiye uyum kararıyla yüklenir
    IF (SELECT status FROM topup WHERE topup_id = p_topup) = 'ON_HOLD'
       AND NOT EXISTS (SELECT 1 FROM crm_account WHERE crm_account_id = p_actor AND role IN ('PLATFORM_ADMIN','COMPLIANCE')) THEN
        UPDATE topup SET psp_reference = p_psp_ref WHERE topup_id = p_topup;
        RETURN NULL;
    END IF;
    PERFORM fn_transition_state('TOPUP', p_topup, 'CONFIRMED', p_actor,
        CASE WHEN (SELECT status FROM topup WHERE topup_id = p_topup) = 'ON_HOLD' THEN 'Uyum incelemesi: serbest bırakıldı' ELSE 'PSP onayı' END);
    SELECT * INTO v_t FROM topup WHERE topup_id = p_topup;
    UPDATE topup SET psp_reference = COALESCE(p_psp_ref, psp_reference) WHERE topup_id = p_topup;
    SELECT * INTO v_w FROM wallet WHERE wallet_id = v_t.wallet_id FOR UPDATE;
    INSERT INTO financial_transaction (occurred_at, transaction_type, idempotency_key_id, advertiser_id, topup_id,
                                       amount, currency_code, billing_entity_id, limit_fee_rule_id, fee_amount)
    VALUES (v_now, 'TOPUP', v_t.idempotency_key_id, v_w.crm_account_id, p_topup, v_t.amount, v_t.currency_code, v_ent, v_t.limit_fee_rule_id, v_t.fee_amount)
    RETURNING transaction_id INTO v_txn;
    INSERT INTO journal_entry (legal_entity_id, entry_date, entry_type, description, source_transaction_id, source_transaction_at, created_by)
    VALUES (v_ent, fn_entity_today(v_ent), 'TOPUP', format('Bakiye yükleme #%s (%s)', p_topup, COALESCE(p_psp_ref, v_t.psp_reference)), v_txn, v_now, p_actor)
    RETURNING journal_entry_id INTO v_je;
    PERFORM fn_line(v_je, fn_sys_account('PSP_CLEARING', v_t.currency_code), v_t.currency_code, v_t.amount, 0, v_now);
    PERFORM fn_line(v_je, v_w.available_account_id, v_t.currency_code, 0, v_t.amount - v_t.fee_amount, v_now);
    PERFORM fn_line(v_je, fn_sys_account('FEE_INCOME', v_t.currency_code), v_t.currency_code, 0, v_t.fee_amount, v_now);
    UPDATE wallet SET available_balance = available_balance + v_t.amount - v_t.fee_amount WHERE wallet_id = v_w.wallet_id;
    PERFORM fn_notify(v_w.crm_account_id, 'TOPUP_CONFIRMED',
        jsonb_build_object('amount', v_t.amount - v_t.fee_amount, 'currency', v_t.currency_code, 'fee', v_t.fee_amount), 'TOPUP', p_topup);
    RETURN v_txn;
END $function$
;

CREATE OR REPLACE FUNCTION magfi.fn_topup_documents()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO 'magfi', 'public'
AS $function$
DECLARE f RECORD; t RECORD; w RECORD; v_juris BIGINT; v_series BIGINT; s RECORD; v_no BIGINT; v_inv RECORD; v_id BIGINT;
        v_today DATE;
BEGIN
    SELECT * INTO f FROM financial_transaction
     WHERE transaction_id = NEW.source_transaction_id AND occurred_at = NEW.source_transaction_at;
    IF NOT FOUND OR f.topup_id IS NULL OR f.transaction_type NOT IN ('TOPUP','REFUND') THEN RETURN NULL; END IF;
    SELECT * INTO t FROM topup WHERE topup_id = f.topup_id;
    SELECT * INTO w FROM wallet WHERE wallet_id = t.wallet_id;
    SELECT registration_country_id INTO v_juris FROM legal_entity WHERE legal_entity_id = NEW.legal_entity_id;
    v_today := fn_entity_today(NEW.legal_entity_id);

    IF f.transaction_type = 'TOPUP' THEN
        IF EXISTS (SELECT 1 FROM invoice WHERE topup_id = t.topup_id) THEN RETURN NULL; END IF;
        -- belge numaralandırması tanımlı olmayan tüzel kişilik (fatura serisi yok) belge düzenlemez
        IF NOT EXISTS (SELECT 1 FROM invoice_series WHERE legal_entity_id = NEW.legal_entity_id AND document_kind = 'INVOICE') THEN
            RETURN NULL;
        END IF;
        v_series := fn_document_series(NEW.legal_entity_id, v_juris, 'PREPAYMENT', 'B');
        SELECT * INTO s FROM invoice_series WHERE invoice_series_id = v_series;
        v_no := fn_next_document_number(v_series);
        INSERT INTO invoice (invoice_series_id, invoice_no, invoice_number, legal_entity_id, jurisdiction_id, counterparty_id,
            document_type, direction, issue_date, currency_code, net_amount, tax_amount, gross_amount, residency_region, topup_id)
        VALUES (v_series, v_no, s.prefix || to_char(v_today, 'YYYY') || lpad(v_no::text, 9, '0'), NEW.legal_entity_id, v_juris,
            w.crm_account_id, 'PREPAYMENT', 'ISSUED_BY_MAGFI', v_today, t.currency_code, t.amount, 0, t.amount,
            (SELECT residency_region FROM crm_account WHERE crm_account_id = w.crm_account_id), t.topup_id)
        RETURNING invoice_id INTO v_id;
        INSERT INTO invoice_line (invoice_id, line_no, transaction_id, transaction_occurred_at, description, net_amount, tax_amount)
        VALUES (v_id, 1, f.transaction_id, f.occurred_at, format('Bakiye yükleme #%s', t.topup_id), t.amount - t.fee_amount, 0);
        IF t.fee_amount > 0 THEN
            INSERT INTO invoice_line (invoice_id, line_no, transaction_id, transaction_occurred_at, description, net_amount, tax_amount)
            VALUES (v_id, 2, f.transaction_id, f.occurred_at, 'Hizmet bedeli (iade edilmez)', t.fee_amount, 0);
        END IF;
    ELSE
        SELECT * INTO v_inv FROM invoice WHERE topup_id = t.topup_id;
        IF NOT FOUND THEN RETURN NULL; END IF;   -- 470'ten önceki yükleme: belgesi yok
        IF f.amount - f.fee_amount + COALESCE((SELECT sum(net_amount) FROM credit_note WHERE original_invoice_id = v_inv.invoice_id
                                   AND reason = 'REFUND' AND status = 'ISSUED'), 0) > v_inv.net_amount THEN
            RAISE EXCEPTION 'İade düzeltmeleri belgeyi aşıyor' USING ERRCODE = 'MG033';
        END IF;
        v_series := fn_document_series(v_inv.legal_entity_id, v_inv.jurisdiction_id, 'CREDIT_NOTE', 'I');
        v_no := fn_next_document_number(v_series);
        INSERT INTO credit_note (invoice_series_id, credit_note_no, credit_note_number, original_invoice_id, reason, issue_date,
                                 net_amount, tax_amount, journal_entry_id, refund_transaction_id)
        SELECT v_series, v_no, prefix || to_char(v_today, 'YYYY') || lpad(v_no::TEXT, 9, '0'), v_inv.invoice_id, 'REFUND',
               v_today, f.amount - f.fee_amount, 0, NEW.journal_entry_id, f.transaction_id
          FROM invoice_series WHERE invoice_series_id = v_series;
    END IF;
    RETURN NULL;
END $function$
;
