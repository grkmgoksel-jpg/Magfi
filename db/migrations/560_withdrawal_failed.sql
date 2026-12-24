-- 560 · FR-09, S20(c): banka tarafından başarısız dönen çekim
--   · İşleniyor adımı ayrı işlemdir (fn_withdrawal_process): banka yanıtı beklenirken çekim İşleniyor durumunda durur.
--   · Banka reddederse (fn_withdrawal_fail) çekim Başarısız olur, bloke kaydı ters çevrilir (REVERSAL, reverses_entry_id),
--     tutarın tamamı kullanılabilir bakiyeye döner, ücret alınmaz; geçiş tarihçeye yazılır, sahibine bildirilir.
--   · İptal de aynı yoldan ters kayıtla yapılır (FR-09).
SET search_path = magfi, public;

INSERT INTO notification_template (template_code, description) VALUES ('WITHDRAWAL_FAILED', 'Çekim banka tarafından geri çevrildi');

ALTER TABLE withdrawal ADD COLUMN hold_entry_id BIGINT REFERENCES journal_entry(journal_entry_id);
UPDATE withdrawal w SET hold_entry_id = e.journal_entry_id
  FROM journal_entry e WHERE e.entry_type = 'WITHDRAWAL' AND e.description = format('Çekim #%s bloke', w.withdrawal_id);
CREATE INDEX withdrawal_processing_ix ON withdrawal (updated_at) WHERE status = 'PROCESSING';

CREATE FUNCTION fn_withdrawal_process(p_withdrawal BIGINT, p_actor BIGINT) RETURNS VOID
LANGUAGE plpgsql SET search_path = magfi, public AS $$
DECLARE v RECORD; v_owner BIGINT;
BEGIN
    SELECT * INTO v FROM withdrawal WHERE withdrawal_id = p_withdrawal FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'Çekim bulunamadı' USING ERRCODE = 'P0002'; END IF;
    SELECT crm_account_id INTO v_owner FROM wallet WHERE wallet_id = v.wallet_id;
    IF v_owner <> p_actor AND NOT fn_is_finance(p_actor) THEN
        RAISE EXCEPTION 'Çekim size ait değil' USING ERRCODE = 'MG018';
    END IF;
    IF v.is_new_bank_account AND v.two_factor_verified_at IS NULL THEN
        RAISE EXCEPTION 'Doğrulama kodu girilmedi' USING ERRCODE = 'MG015';
    END IF;
    PERFORM fn_transition_state('WITHDRAWAL', p_withdrawal, 'PROCESSING', p_actor, 'Banka transferi başlatıldı');
END $$;

-- Ödenmeyen çekim: bloke kaydının ters kaydı, tutar kullanılabilir bakiyeye döner
CREATE FUNCTION fn_withdrawal_release(p_withdrawal BIGINT, p_state TEXT, p_reason TEXT, p_actor BIGINT) RETURNS BIGINT
LANGUAGE plpgsql SET search_path = magfi, public AS $$
DECLARE v RECORD; v_w RECORD; v_je BIGINT; v_ent BIGINT; v_now TIMESTAMPTZ := now();
BEGIN
    SELECT * INTO v FROM withdrawal WHERE withdrawal_id = p_withdrawal FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'Çekim bulunamadı' USING ERRCODE = 'P0002'; END IF;
    SELECT * INTO v_w FROM wallet WHERE wallet_id = v.wallet_id FOR UPDATE;
    PERFORM fn_transition_state('WITHDRAWAL', p_withdrawal, p_state, p_actor, p_reason);
    SELECT legal_entity_id INTO STRICT v_ent FROM journal_entry WHERE journal_entry_id = v.hold_entry_id;
    INSERT INTO journal_entry (legal_entity_id, entry_date, posted_at, entry_type, description, reverses_entry_id, created_by)
    VALUES (v_ent, fn_entity_today(v_ent), v_now, 'REVERSAL',
            format('Ters kayıt #%s: çekim #%s %s', v.hold_entry_id, p_withdrawal, p_reason), v.hold_entry_id, p_actor)
    RETURNING journal_entry_id INTO v_je;
    PERFORM fn_line(v_je, v_w.held_account_id, v.currency_code, v.amount, 0, v_now);
    PERFORM fn_line(v_je, v_w.available_account_id, v.currency_code, 0, v.amount, v_now);
    UPDATE wallet SET held_balance = held_balance - v.amount, available_balance = available_balance + v.amount
     WHERE wallet_id = v_w.wallet_id;
    RETURN v_je;
END $$;

-- Banka yanıtı: işleniyor durumundaki çekim başarısız. Çağıran sistemdir (p_actor NULL) ya da finans ekibi.
CREATE FUNCTION fn_withdrawal_fail(p_withdrawal BIGINT, p_reason TEXT, p_actor BIGINT DEFAULT NULL) RETURNS BIGINT
LANGUAGE plpgsql SET search_path = magfi, public AS $$
DECLARE v_je BIGINT;
BEGIN
    IF p_actor IS NOT NULL AND NOT fn_is_finance(p_actor) THEN
        RAISE EXCEPTION 'Çekim sonucunu yalnız sistem ya da finans ekibi işler' USING ERRCODE = '42501';
    END IF;
    IF NULLIF(btrim(p_reason), '') IS NULL THEN RAISE EXCEPTION 'Gerekçe zorunludur' USING ERRCODE = '22023'; END IF;
    v_je := fn_withdrawal_release(p_withdrawal, 'FAILED', left(btrim(p_reason), 200), p_actor);
    PERFORM fn_notify(w.crm_account_id, 'WITHDRAWAL_FAILED', jsonb_build_object('amount', v.amount, 'currency', v.currency_code),
                      'WITHDRAWAL', p_withdrawal)
       FROM withdrawal v JOIN wallet w USING (wallet_id) WHERE v.withdrawal_id = p_withdrawal;
    RETURN v_je;
END $$;

CREATE OR REPLACE FUNCTION fn_withdrawal_cancel(p_withdrawal BIGINT, p_actor BIGINT) RETURNS VOID
LANGUAGE plpgsql SET search_path = magfi, public AS $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM withdrawal v JOIN wallet w USING (wallet_id)
                    WHERE v.withdrawal_id = p_withdrawal AND w.crm_account_id = p_actor) THEN
        RAISE EXCEPTION 'Çekim size ait değil' USING ERRCODE = 'MG018';
    END IF;
    PERFORM fn_withdrawal_release(p_withdrawal, 'CANCELLED', 'Kullanıcı iptali', p_actor);
END $$;

GRANT EXECUTE ON FUNCTION fn_withdrawal_process(BIGINT, BIGINT), fn_withdrawal_release(BIGINT, TEXT, TEXT, BIGINT),
    fn_withdrawal_fail(BIGINT, TEXT, BIGINT) TO magfi_app;

-- Bloke kaydının numarası çekimde tutulur; tamamlama, işleniyor durumundaki çekimi sürdürür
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
    UPDATE withdrawal SET hold_entry_id = v_je WHERE withdrawal_id = v_id;
    PERFORM fn_line(v_je, v_w.available_account_id, v_w.currency_code, p_amount, 0, v_now);
    PERFORM fn_line(v_je, v_w.held_account_id, v_w.currency_code, 0, p_amount, v_now);
    UPDATE wallet SET available_balance = available_balance - p_amount, held_balance = held_balance + p_amount WHERE wallet_id = p_wallet;
    UPDATE idempotency_key SET status = 'COMPLETED', response = jsonb_build_object('withdrawal_id', v_id) WHERE idempotency_key_id = v_idem.key_id;
    RETURN v_id;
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
    IF v.status <> 'PROCESSING' THEN PERFORM fn_withdrawal_process(p_withdrawal, p_actor); END IF;
    v_conv := v.target_currency IS NOT NULL AND v.target_currency <> v.currency_code;
    v_net := v.amount - v.fee_amount;   -- FR-57: ücret çekilen tutardan düşülür
    v_out := CASE WHEN v_conv THEN v.target_amount ELSE v_net END;
    v_out_cur := CASE WHEN v_conv THEN v.target_currency ELSE v.currency_code END;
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
