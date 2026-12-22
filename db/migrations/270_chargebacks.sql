-- =====================================================================
-- 270 · FR-11 Ters ibraz (chargeback) ve bloke
--   Kart sahibi bankasına itiraz eder, ödeme sağlayıcısı (PSP) yüklenen parayı geri çeker. Finans ekibi
--   bunu yüklemeye işler (fn_topup_chargeback):
--   1. Tutar önce reklamverenin kullanılabilir bakiyesinden düşülür.
--   2. Karşılanamayan kısım reklamverene borç (WALLET_RECEIVABLE) yazılır ve bu paradan sonra yapılan yayın
--      ödemelerinden kazanç elde eden topluluk sahiplerinin payı, en eski ödemeden başlayarak bloke edilir:
--      sahibin kullanılabilir bakiyesi bloke hesabına (WALLET_HELD) geçer; bakiyesi yetmezse eksik kısım
--      sahibe borç yazılır (eksi bakiye). Bloke tutar çekilemez.
--   3. İnceleme sonucu (fn_chargeback_resolve):
--      - kazanıldı: PSP parayı geri verir; reklamverenin düşülen bakiyesi ve borcu, sahiplerin blokesi ve borcu geri açılır;
--      - kaybedildi: bloke tutar platforma geçer (WRITE_OFF hesabında zararı karşılar), reklamverenin
--        karşılanamayan borcu silinir; sahibin borcu tahsil edilene kadar kalır.
--   Her adım çift taraflı kayıttır; her para birimi kendi içinde dengelenir.
-- =====================================================================
SET search_path = magfi, public;

INSERT INTO error_code (sqlstate, name, category, http_status, is_retryable, message_tr, message_en) VALUES
 ('MG035','CHARGEBACK_NOT_ALLOWED','BUSINESS',409,FALSE,
  'Bu ödeme için ters ibraz işlenemez: yalnız onaylanmış ve ters ibrazı açık olmayan ödemelere işlenir.',
  'A chargeback cannot be recorded for this payment: only confirmed payments without an open chargeback.'),
 ('MG036','CHARGEBACK_EXCEEDS','BUSINESS',422,FALSE,
  'Ters ibraz tutarı, ödemenin iade edilmemiş tutarını aşıyor.',
  'The chargeback exceeds the non-refunded amount of the payment.')
ON CONFLICT (sqlstate) DO NOTHING;

ALTER TABLE topup DROP CONSTRAINT topup_status_check;
ALTER TABLE topup ADD CONSTRAINT topup_status_check CHECK (status IN ('PENDING','CONFIRMED','FAILED','REFUNDED_PARTIAL',
    'REFUNDED_FULL','CHARGEBACK','CHARGEBACK_DISPUTE','CHARGEBACK_WON','CHARGEBACK_LOST'));
INSERT INTO state_transition_rule (entity_type, from_state, to_state)
SELECT 'TOPUP', 'CHARGEBACK_DISPUTE', 'CHARGEBACK_LOST'
 WHERE NOT EXISTS (SELECT 1 FROM state_transition_rule WHERE entity_type = 'TOPUP'
                      AND from_state = 'CHARGEBACK_DISPUTE' AND to_state = 'CHARGEBACK_LOST');

ALTER TABLE notification DROP CONSTRAINT notification_template_code_check;
ALTER TABLE notification ADD CONSTRAINT notification_template_code_check CHECK (template_code IN (
    'OTP_WITHDRAWAL','OTP_CONTACT_VERIFY','WITHDRAWAL_STATUS','CHARGEBACK_NOTICE','WHT_CERT_OVERDUE',
    'RESIDENCY_EXPIRING','REGISTRATION_DEADLINE','PERIOD_CLOSE_REMINDER','EXPORT_READY',
    'TOPUP_CONFIRMED','CAMPAIGN_FUNDED','PAYOUT_RECEIVED','TELEGRAM_LINKED','WELCOME',
    'OFFER_RECEIVED','OFFER_ACCEPTED','OFFER_REJECTED','OFFER_CANCELLED','OFFER_PUBLISHED',
    'COMMUNITY_APPROVED','COMMUNITY_REJECTED','REFUND_COMPLETED',
    'CHARGEBACK_HOLD','CHARGEBACK_RELEASED','CHARGEBACK_COLLECTED','CHARGEBACK_WON','CHARGEBACK_LOST'));

CREATE TABLE chargeback (
    chargeback_id         BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    topup_id              BIGINT        NOT NULL UNIQUE REFERENCES topup (topup_id),
    transaction_id        BIGINT        NOT NULL,
    transaction_at        TIMESTAMPTZ   NOT NULL,
    amount                NUMERIC(20,4) NOT NULL CHECK (amount > 0),
    currency_code         CHAR(3)       NOT NULL REFERENCES currency (currency_code),
    from_wallet           NUMERIC(20,4) NOT NULL CHECK (from_wallet >= 0),       -- reklamverenin bakiyesinden düşülen
    advertiser_debt       NUMERIC(20,4) NOT NULL CHECK (advertiser_debt >= 0),   -- karşılanamayıp borç yazılan
    reason                TEXT,
    status                TEXT          NOT NULL DEFAULT 'OPEN' CHECK (status IN ('OPEN','WON','LOST')),
    opened_by             BIGINT        NOT NULL REFERENCES crm_account (crm_account_id),
    opened_at             TIMESTAMPTZ   NOT NULL DEFAULT now(),
    resolved_by           BIGINT        REFERENCES crm_account (crm_account_id),
    resolved_at           TIMESTAMPTZ,
    resolution_note       TEXT,
    CONSTRAINT chargeback_split CHECK (from_wallet + advertiser_debt = amount),
    CONSTRAINT chargeback_resolved CHECK ((status = 'OPEN') = (resolved_at IS NULL))
);
COMMENT ON TABLE chargeback IS 'FR-11: yüklemeye gelen ters ibraz ve sonucu';

CREATE TABLE chargeback_hold (
    chargeback_hold_id    BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    chargeback_id         BIGINT        NOT NULL REFERENCES chargeback (chargeback_id),
    wallet_id             BIGINT        NOT NULL REFERENCES wallet (wallet_id),
    payout_transaction_id BIGINT        NOT NULL,                                   -- payı bloke edilen yayın ödemesi
    payout_portion        NUMERIC(20,4) NOT NULL CHECK (payout_portion > 0),         -- ödemenin karşılık gösterilen kısmı (reklamverenin para biriminde)
    share_amount          NUMERIC(20,4) NOT NULL CHECK (share_amount > 0),           -- bloke edilen toplam (sahibin para biriminde)
    debt_amount           NUMERIC(20,4) NOT NULL CHECK (debt_amount >= 0),           -- bakiyesi yetmeyip borç yazılan kısım
    currency_code         CHAR(3)       NOT NULL REFERENCES currency (currency_code),
    status                TEXT          NOT NULL DEFAULT 'HELD' CHECK (status IN ('HELD','RELEASED','COLLECTED')),
    created_at            TIMESTAMPTZ   NOT NULL DEFAULT now(),
    resolved_at           TIMESTAMPTZ,
    CONSTRAINT chargeback_hold_debt CHECK (debt_amount <= share_amount)
);
CREATE INDEX chargeback_hold_cb_idx ON chargeback_hold (chargeback_id);
CREATE INDEX chargeback_hold_payout_idx ON chargeback_hold (payout_transaction_id) WHERE status <> 'RELEASED';
CREATE INDEX chargeback_hold_wallet_idx ON chargeback_hold (wallet_id) WHERE status = 'HELD';
COMMENT ON TABLE chargeback_hold IS 'FR-11: ters ibraz yüzünden bloke edilen topluluk sahibi kazancı';
GRANT SELECT, INSERT, UPDATE ON chargeback, chargeback_hold TO magfi_app;
GRANT SELECT ON chargeback, chargeback_hold TO magfi_auditor, magfi_reporting;

-- Yalnız pozitif tutarlı satır yazar (sıfır satır deftere girmesin)
CREATE FUNCTION fn_line_if(p_je BIGINT, p_account BIGINT, p_cur CHAR(3), p_debit NUMERIC, p_credit NUMERIC, p_at TIMESTAMPTZ)
RETURNS VOID LANGUAGE plpgsql SET search_path = magfi, public AS $$
BEGIN
    IF COALESCE(p_debit, 0) > 0 OR COALESCE(p_credit, 0) > 0 THEN
        PERFORM fn_line(p_je, p_account, p_cur, COALESCE(p_debit, 0), COALESCE(p_credit, 0), p_at);
    END IF;
END $$;

CREATE FUNCTION fn_topup_chargeback(p_topup BIGINT, p_amount NUMERIC, p_reason TEXT, p_actor BIGINT)
RETURNS BIGINT LANGUAGE plpgsql SET search_path = magfi, public AS $$
DECLARE v_t RECORD; v_w RECORD; v_ow RECORD; v_p RECORD; v_max NUMERIC; v_from NUMERIC; v_debt NUMERIC; v_rem NUMERIC; v_free NUMERIC;
        v_portion NUMERIC; v_share NUMERIC; v_blk NUMERIC; v_cb BIGINT; v_txn BIGINT; v_je BIGINT;
        v_now TIMESTAMPTZ := now(); v_ent BIGINT := fn_default_entity();
BEGIN
    IF NOT fn_is_finance(p_actor) THEN
        RAISE EXCEPTION 'Ters ibrazı yalnız finans ekibi işler' USING ERRCODE = '42501';
    END IF;
    SELECT * INTO v_t FROM topup WHERE topup_id = p_topup FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'Ödeme bulunamadı' USING ERRCODE = 'P0002'; END IF;
    IF v_t.status NOT IN ('CONFIRMED', 'REFUNDED_PARTIAL') THEN
        RAISE EXCEPTION 'Ters ibraz işlenemez durum: %', v_t.status USING ERRCODE = 'MG035';
    END IF;
    v_max := v_t.amount - fn_topup_refunded(p_topup);   -- kart sahibi ödediği tutarın iade edilmemiş kısmını geri alır
    p_amount := fn_round_money(COALESCE(p_amount, v_max), v_t.currency_code);
    IF p_amount <= 0 THEN RAISE EXCEPTION 'Tutar pozitif olmalı' USING ERRCODE = '22023'; END IF;
    IF p_amount > v_max THEN RAISE EXCEPTION 'Ters ibraz % > %', p_amount, v_max USING ERRCODE = 'MG036'; END IF;

    SELECT * INTO v_w FROM wallet WHERE wallet_id = v_t.wallet_id FOR UPDATE;
    v_from := least(p_amount, v_w.available_balance);
    v_debt := p_amount - v_from;

    INSERT INTO financial_transaction (occurred_at, transaction_type, advertiser_id, topup_id, amount, currency_code, billing_entity_id)
    VALUES (v_now, 'CHARGEBACK', v_w.crm_account_id, p_topup, p_amount, v_t.currency_code, v_ent)
    RETURNING transaction_id INTO v_txn;
    INSERT INTO journal_entry (legal_entity_id, entry_date, entry_type, description, source_transaction_id, source_transaction_at, created_by)
    VALUES (v_ent, fn_entity_today(v_ent), 'CHARGEBACK',
            format('Ters ibraz: yükleme #%s (%s)%s', p_topup, v_t.psp_reference, COALESCE(' — ' || NULLIF(trim(p_reason), ''), '')),
            v_txn, v_now, p_actor)
    RETURNING journal_entry_id INTO v_je;
    PERFORM fn_line(v_je, fn_sys_account('PSP_CLEARING', v_t.currency_code), v_t.currency_code, 0, p_amount, v_now);
    PERFORM fn_line_if(v_je, v_w.available_account_id, v_t.currency_code, v_from, 0, v_now);
    PERFORM fn_line_if(v_je, v_w.receivable_account_id, v_t.currency_code, v_debt, 0, v_now);
    UPDATE wallet SET available_balance = available_balance - v_from, receivable_balance = receivable_balance + v_debt
     WHERE wallet_id = v_w.wallet_id;

    INSERT INTO chargeback (topup_id, transaction_id, transaction_at, amount, currency_code, from_wallet, advertiser_debt,
                            reason, opened_by)
    VALUES (p_topup, v_txn, v_now, p_amount, v_t.currency_code, v_from, v_debt, NULLIF(trim(p_reason), ''), p_actor)
    RETURNING chargeback_id INTO v_cb;

    -- Karşılanamayan kısım: bu yüklemeden sonra yapılan yayın ödemelerinin sahip payı, en eskisinden başlayarak bloke
    v_rem := v_debt;
    FOR v_p IN
        SELECT f.transaction_id, f.amount, f.amount_local, f.commission_rate, f.withholding_amount, f.community_owner_id,
               COALESCE(f.local_currency_code, f.currency_code) AS owner_currency
          FROM financial_transaction f
         WHERE f.advertiser_id = v_w.crm_account_id AND f.transaction_type = 'PAYOUT' AND f.status = 'POSTED'
           AND f.currency_code = v_t.currency_code AND f.occurred_at >= v_t.created_at
         ORDER BY f.occurred_at, f.transaction_id
    LOOP
        EXIT WHEN v_rem <= 0;
        -- Aynı ödeme başka bir ters ibrazın karşılığı olarak zaten bloke edildiyse o kısım bir daha sayılmaz
        v_free := v_p.amount - COALESCE((SELECT sum(payout_portion) FROM chargeback_hold
                                           WHERE payout_transaction_id = v_p.transaction_id AND status <> 'RELEASED'), 0);
        CONTINUE WHEN v_free <= 0;
        v_portion := least(v_rem, v_free);
        v_share := fn_round_money(COALESCE(v_p.amount_local,
                       v_p.amount * (1 - COALESCE(v_p.commission_rate, 0)) - v_p.withholding_amount) * v_portion / v_p.amount,
                   v_p.owner_currency);
        v_rem := v_rem - v_portion;
        CONTINUE WHEN v_share <= 0;
        SELECT * INTO v_ow FROM wallet WHERE crm_account_id = v_p.community_owner_id AND currency_code = v_p.owner_currency FOR UPDATE;
        CONTINUE WHEN NOT FOUND;
        v_blk := least(v_share, v_ow.available_balance);
        PERFORM fn_line_if(v_je, v_ow.available_account_id, v_p.owner_currency, v_blk, 0, v_now);
        PERFORM fn_line_if(v_je, v_ow.receivable_account_id, v_p.owner_currency, v_share - v_blk, 0, v_now);
        PERFORM fn_line(v_je, v_ow.held_account_id, v_p.owner_currency, 0, v_share, v_now);
        UPDATE wallet SET available_balance = available_balance - v_blk, held_balance = held_balance + v_share,
                          receivable_balance = receivable_balance + (v_share - v_blk)
         WHERE wallet_id = v_ow.wallet_id;
        INSERT INTO chargeback_hold (chargeback_id, wallet_id, payout_transaction_id, payout_portion, share_amount, debt_amount, currency_code)
        VALUES (v_cb, v_ow.wallet_id, v_p.transaction_id, v_portion, v_share, v_share - v_blk, v_p.owner_currency);
        PERFORM fn_notify(v_ow.crm_account_id, 'CHARGEBACK_HOLD',
            jsonb_build_object('amount', v_share, 'currency', v_p.owner_currency), 'TOPUP', p_topup);
    END LOOP;

    PERFORM fn_transition_state('TOPUP', p_topup, 'CHARGEBACK', p_actor, COALESCE(NULLIF(trim(p_reason), ''), 'Ters ibraz'));
    PERFORM fn_notify(v_w.crm_account_id, 'CHARGEBACK_NOTICE',
        jsonb_build_object('amount', p_amount, 'taken', v_from, 'debt', v_debt, 'currency', v_t.currency_code), 'TOPUP', p_topup);
    RETURN v_cb;
END $$;

CREATE FUNCTION fn_chargeback_resolve(p_chargeback BIGINT, p_won BOOLEAN, p_note TEXT, p_actor BIGINT)
RETURNS VOID LANGUAGE plpgsql SET search_path = magfi, public AS $$
DECLARE v_c RECORD; v_t RECORD; v_w RECORD; v_h RECORD; v_ow RECORD; v_je BIGINT; v_blk NUMERIC;
        v_now TIMESTAMPTZ := now(); v_ent BIGINT := fn_default_entity();
BEGIN
    IF NOT fn_is_finance(p_actor) THEN
        RAISE EXCEPTION 'Ters ibrazı yalnız finans ekibi sonuçlandırır' USING ERRCODE = '42501';
    END IF;
    SELECT * INTO v_c FROM chargeback WHERE chargeback_id = p_chargeback FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'Ters ibraz bulunamadı' USING ERRCODE = 'P0002'; END IF;
    IF v_c.status <> 'OPEN' THEN RAISE EXCEPTION 'Ters ibraz zaten sonuçlandı' USING ERRCODE = 'MG035'; END IF;
    SELECT * INTO v_t FROM topup WHERE topup_id = v_c.topup_id;
    SELECT * INTO v_w FROM wallet WHERE wallet_id = v_t.wallet_id FOR UPDATE;

    PERFORM fn_transition_state('TOPUP', v_c.topup_id, 'CHARGEBACK_DISPUTE', p_actor, 'İnceleme sonuçlandı');
    PERFORM fn_transition_state('TOPUP', v_c.topup_id, CASE WHEN p_won THEN 'CHARGEBACK_WON' ELSE 'CHARGEBACK_LOST' END,
                                p_actor, COALESCE(NULLIF(trim(p_note), ''), CASE WHEN p_won THEN 'İtiraz kazanıldı' ELSE 'İtiraz kaybedildi' END));

    -- Kaybedilen, tamamı reklamverenin bakiyesinden karşılanmış ters ibrazda deftere yazılacak bir şey kalmaz
    -- (satırsız yevmiye kaydı açılmaz).
    IF p_won OR v_c.advertiser_debt > 0
       OR EXISTS (SELECT 1 FROM chargeback_hold WHERE chargeback_id = p_chargeback AND status = 'HELD') THEN
        INSERT INTO journal_entry (legal_entity_id, entry_date, entry_type, description, source_transaction_id, source_transaction_at, created_by)
        VALUES (v_ent, fn_entity_today(v_ent), 'CHARGEBACK',
                format('Ters ibraz #%s %s: yükleme #%s', p_chargeback, CASE WHEN p_won THEN 'kazanıldı' ELSE 'kaybedildi' END, v_c.topup_id),
                v_c.transaction_id, v_c.transaction_at, p_actor)
        RETURNING journal_entry_id INTO v_je;
    END IF;

    IF p_won THEN
        -- PSP parayı geri verdi: reklamverenin düşülen bakiyesi ve borcu geri açılır
        PERFORM fn_line(v_je, fn_sys_account('PSP_CLEARING', v_c.currency_code), v_c.currency_code, v_c.amount, 0, v_now);
        PERFORM fn_line_if(v_je, v_w.available_account_id, v_c.currency_code, 0, v_c.from_wallet, v_now);
        PERFORM fn_line_if(v_je, v_w.receivable_account_id, v_c.currency_code, 0, v_c.advertiser_debt, v_now);
        UPDATE wallet SET available_balance = available_balance + v_c.from_wallet,
                          receivable_balance = receivable_balance - v_c.advertiser_debt WHERE wallet_id = v_w.wallet_id;
    ELSE
        -- Para kart sahibinde kaldı: reklamverenin karşılanamayan borcu silinir (zarar), bloke kazanç zararı karşılar
        PERFORM fn_line_if(v_je, fn_sys_account('WRITE_OFF', v_c.currency_code), v_c.currency_code, v_c.advertiser_debt, 0, v_now);
        PERFORM fn_line_if(v_je, v_w.receivable_account_id, v_c.currency_code, 0, v_c.advertiser_debt, v_now);
        UPDATE wallet SET receivable_balance = receivable_balance - v_c.advertiser_debt WHERE wallet_id = v_w.wallet_id;
    END IF;

    FOR v_h IN SELECT * FROM chargeback_hold WHERE chargeback_id = p_chargeback AND status = 'HELD' ORDER BY chargeback_hold_id LOOP
        SELECT * INTO v_ow FROM wallet WHERE wallet_id = v_h.wallet_id FOR UPDATE;
        PERFORM fn_line(v_je, v_ow.held_account_id, v_h.currency_code, v_h.share_amount, 0, v_now);
        IF p_won THEN
            v_blk := v_h.share_amount - v_h.debt_amount;
            PERFORM fn_line_if(v_je, v_ow.available_account_id, v_h.currency_code, 0, v_blk, v_now);
            PERFORM fn_line_if(v_je, v_ow.receivable_account_id, v_h.currency_code, 0, v_h.debt_amount, v_now);
            UPDATE wallet SET held_balance = held_balance - v_h.share_amount, available_balance = available_balance + v_blk,
                              receivable_balance = receivable_balance - v_h.debt_amount WHERE wallet_id = v_ow.wallet_id;
        ELSE
            -- Bloke tutar platforma geçer; bakiyesi yetmeyen kısım sahibin borcu olarak kalır (tahsil edilene kadar)
            PERFORM fn_line(v_je, fn_sys_account('WRITE_OFF', v_h.currency_code), v_h.currency_code, 0, v_h.share_amount, v_now);
            UPDATE wallet SET held_balance = held_balance - v_h.share_amount WHERE wallet_id = v_ow.wallet_id;
        END IF;
        UPDATE chargeback_hold SET status = CASE WHEN p_won THEN 'RELEASED' ELSE 'COLLECTED' END, resolved_at = v_now
         WHERE chargeback_hold_id = v_h.chargeback_hold_id;
        PERFORM fn_notify(v_ow.crm_account_id, CASE WHEN p_won THEN 'CHARGEBACK_RELEASED' ELSE 'CHARGEBACK_COLLECTED' END,
            jsonb_build_object('amount', v_h.share_amount, 'currency', v_h.currency_code), 'TOPUP', v_c.topup_id);
    END LOOP;

    UPDATE chargeback SET status = CASE WHEN p_won THEN 'WON' ELSE 'LOST' END, resolved_by = p_actor, resolved_at = v_now,
                          resolution_note = NULLIF(trim(p_note), '')
     WHERE chargeback_id = p_chargeback;
    PERFORM fn_notify(v_w.crm_account_id, CASE WHEN p_won THEN 'CHARGEBACK_WON' ELSE 'CHARGEBACK_LOST' END,
        jsonb_build_object('amount', v_c.amount, 'currency', v_c.currency_code), 'TOPUP', v_c.topup_id);
END $$;
