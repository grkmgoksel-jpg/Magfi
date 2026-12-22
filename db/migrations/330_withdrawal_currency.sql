-- FR-07: Topluluk sahibi kazancını seçtiği para biriminde çekebilir. Talep anında güncel kurla (fn_fx_rate, FR-17
-- yedekli) hedef tutar hesaplanır ve kurun kimliğiyle saklanır (FR-15); ödeme kaydında cüzdan para birimi ve hedef
-- para birimi ayrı ayrı dengelenir (kur farkı hesabı FX_CLEARING üzerinden, çapraz kurlu yayın ödemesi gibi).
SET search_path = magfi, public;

ALTER TABLE withdrawal ADD COLUMN target_amount NUMERIC(20,4) CHECK (target_amount > 0),
                       ADD COLUMN fx_rate_id    BIGINT;
ALTER TABLE withdrawal ADD CONSTRAINT withdrawal_target_currency_fk FOREIGN KEY (target_currency) REFERENCES currency(currency_code);
ALTER TABLE withdrawal ADD CONSTRAINT withdrawal_target_consistent
    CHECK ((target_currency = currency_code AND fx_rate_id IS NULL) OR (target_amount IS NOT NULL AND fx_rate_id IS NOT NULL));
GRANT UPDATE (target_amount, fx_rate_id) ON withdrawal TO magfi_app;

-- Talebin hedef para birimini belirler (çekim talebiyle aynı işlemde çağrılır)
CREATE FUNCTION fn_withdrawal_set_target(p_withdrawal BIGINT, p_target CHAR(3), p_actor BIGINT)
RETURNS NUMERIC LANGUAGE plpgsql SET search_path = magfi, public AS $$
DECLARE v RECORD; v_fx RECORD; v_amount NUMERIC;
BEGIN
    SELECT x.*, w.crm_account_id INTO v FROM withdrawal x JOIN wallet w USING (wallet_id)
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
        UPDATE withdrawal SET target_currency = p_target, target_amount = NULL, fx_rate_id = NULL WHERE withdrawal_id = p_withdrawal;
        RETURN v.amount;
    END IF;
    SELECT * INTO v_fx FROM fn_fx_rate(v.currency_code, p_target);
    v_amount := fn_round_money(v.amount * v_fx.rate, p_target);
    IF v_amount <= 0 THEN RAISE EXCEPTION 'Dönüşen tutar sıfır' USING ERRCODE = 'MG006'; END IF;
    UPDATE withdrawal SET target_currency = p_target, target_amount = v_amount, fx_rate_id = v_fx.rate_id
     WHERE withdrawal_id = p_withdrawal;
    RETURN v_amount;
END $$;
GRANT EXECUTE ON FUNCTION fn_withdrawal_set_target(BIGINT, CHAR, BIGINT) TO magfi_app;

-- Ödeme: hedef para birimi farklıysa her para birimi kendi içinde dengelenir
--   cüzdan pb:  B blokeli (held)        A FX_CLEARING
--   hedef pb:   B FX_CLEARING           A PSP_CLEARING (bankaya giden)
CREATE OR REPLACE FUNCTION fn_withdrawal_complete(p_withdrawal BIGINT, p_actor BIGINT) RETURNS BIGINT LANGUAGE plpgsql
SET search_path = magfi, public AS $$
DECLARE v RECORD; v_w RECORD; v_now TIMESTAMPTZ := now(); v_ent BIGINT := fn_default_entity(); v_txn BIGINT; v_je BIGINT;
        v_conv BOOLEAN; v_out NUMERIC; v_out_cur CHAR(3);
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
    v_out := CASE WHEN v_conv THEN v.target_amount ELSE v.amount END;
    v_out_cur := CASE WHEN v_conv THEN v.target_currency ELSE v.currency_code END;
    PERFORM fn_transition_state('WITHDRAWAL', p_withdrawal, 'PROCESSING', p_actor, 'Banka transferi başlatıldı');
    PERFORM fn_transition_state('WITHDRAWAL', p_withdrawal, 'COMPLETED', p_actor, 'Banka transferi tamamlandı (test)');
    INSERT INTO financial_transaction (occurred_at, transaction_type, idempotency_key_id, community_owner_id, withdrawal_id,
                                       amount, currency_code, amount_local, local_currency_code, fx_rate_id, payout_entity_id)
    VALUES (v_now, 'WITHDRAWAL', v.idempotency_key_id, v_w.crm_account_id, p_withdrawal, v.amount, v.currency_code,
            CASE WHEN v_conv THEN v_out END, CASE WHEN v_conv THEN v_out_cur END, CASE WHEN v_conv THEN v.fx_rate_id END, v_ent)
    RETURNING transaction_id INTO v_txn;
    INSERT INTO journal_entry (legal_entity_id, entry_date, entry_type, description, source_transaction_id, source_transaction_at, created_by)
    VALUES (v_ent, fn_entity_today(v_ent), 'WITHDRAWAL',
            format('Çekim #%s ödendi%s', p_withdrawal, CASE WHEN v_conv THEN format(' (%s %s → %s %s)', v.amount, v.currency_code, v_out, v_out_cur) ELSE '' END),
            v_txn, v_now, p_actor) RETURNING journal_entry_id INTO v_je;
    PERFORM fn_line(v_je, v_w.held_account_id, v.currency_code, v.amount, 0, v_now);
    IF v_conv THEN
        PERFORM fn_line(v_je, fn_sys_account('FX_CLEARING', v.currency_code), v.currency_code, 0, v.amount, v_now, v.fx_rate_id);
        PERFORM fn_line(v_je, fn_sys_account('FX_CLEARING', v_out_cur), v_out_cur, v_out, 0, v_now, v.fx_rate_id);
        PERFORM fn_line(v_je, fn_sys_account('PSP_CLEARING', v_out_cur), v_out_cur, 0, v_out, v_now, v.fx_rate_id);
    ELSE
        PERFORM fn_line(v_je, fn_sys_account('PSP_CLEARING', v.currency_code), v.currency_code, 0, v.amount, v_now);
    END IF;
    UPDATE wallet SET held_balance = held_balance - v.amount WHERE wallet_id = v_w.wallet_id;
    PERFORM fn_notify(v_w.crm_account_id, 'WITHDRAWAL_STATUS', jsonb_build_object('amount', v_out, 'currency', v_out_cur, 'status', 'COMPLETED'), 'WITHDRAWAL', p_withdrawal);
    RETURN v_txn;
END $$;
