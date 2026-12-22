-- =====================================================================
-- 260 · FR-10 Kısmi ve tam iade
--   Reklamveren onaylanmış bir yüklemeden harcanmamış bakiyesini aynı ödeme yöntemine geri ister.
--   - İade edilebilir tutar = yüklenen tutar − yüklemede kesilen hizmet bedeli − önceki iadeler.
--     Hizmet bedeli (platformun işlem ücreti) iade edilmez; ekranda ayrıca gösterilir.
--   - Cüzdandaki kullanılabilir bakiyeden fazlası iade edilemez (kampanyaya ayrılmış para emanettedir).
--   - Defter: cüzdan (B) / PSP takas (A). Yükleme REFUNDED_PARTIAL ya da REFUNDED_FULL olur (FR-08);
--     birden çok kısmi iade alınabilir.
--   - Aynı istek iki kez gelirse iade bir kez yapılır (idempotency anahtarı).
-- =====================================================================
SET search_path = magfi, public;

INSERT INTO error_code (sqlstate, name, category, http_status, is_retryable, message_tr, message_en) VALUES
 ('MG033','REFUND_EXCEEDS','BUSINESS',422,FALSE,
  'İade tutarı bu ödemeden iade edilebilecek tutarı aşıyor (hizmet bedeli ve önceki iadeler düşülür).',
  'The refund exceeds the refundable amount of this payment (service fee and earlier refunds are deducted).'),
 ('MG034','REFUND_NOT_ALLOWED','BUSINESS',409,FALSE,
  'Bu ödeme iade edilemez: yalnız onaylanmış ve tamamı iade edilmemiş ödemeler iade edilir.',
  'This payment cannot be refunded: only confirmed, not fully refunded payments can be refunded.')
ON CONFLICT (sqlstate) DO NOTHING;

ALTER TABLE notification DROP CONSTRAINT notification_template_code_check;
ALTER TABLE notification ADD CONSTRAINT notification_template_code_check CHECK (template_code IN (
    'OTP_WITHDRAWAL','OTP_CONTACT_VERIFY','WITHDRAWAL_STATUS','CHARGEBACK_NOTICE','WHT_CERT_OVERDUE',
    'RESIDENCY_EXPIRING','REGISTRATION_DEADLINE','PERIOD_CLOSE_REMINDER','EXPORT_READY',
    'TOPUP_CONFIRMED','CAMPAIGN_FUNDED','PAYOUT_RECEIVED','TELEGRAM_LINKED','WELCOME',
    'OFFER_RECEIVED','OFFER_ACCEPTED','OFFER_REJECTED','OFFER_CANCELLED','OFFER_PUBLISHED',
    'COMMUNITY_APPROVED','COMMUNITY_REJECTED','REFUND_COMPLETED'));

-- Bir yüklemeden şimdiye kadar iade edilen tutar
CREATE FUNCTION fn_topup_refunded(p_topup BIGINT) RETURNS NUMERIC
LANGUAGE sql STABLE SET search_path = magfi, public AS $$
    SELECT COALESCE(sum(amount), 0) FROM financial_transaction
     WHERE topup_id = p_topup AND transaction_type = 'REFUND' AND status = 'POSTED'
$$;

CREATE FUNCTION fn_topup_refund(p_source TEXT, p_key TEXT, p_topup BIGINT, p_amount NUMERIC, p_reason TEXT, p_actor BIGINT)
RETURNS BIGINT LANGUAGE plpgsql SET search_path = magfi, public AS $$
DECLARE v_idem RECORD; v_t RECORD; v_w RECORD; v_refunded NUMERIC; v_left NUMERIC; v_to TEXT;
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

    INSERT INTO financial_transaction (occurred_at, transaction_type, idempotency_key_id, advertiser_id, topup_id,
                                       amount, currency_code, billing_entity_id)
    VALUES (v_now, 'REFUND', v_idem.key_id, v_w.crm_account_id, p_topup, p_amount, v_t.currency_code, v_ent)
    RETURNING transaction_id INTO v_txn;
    INSERT INTO journal_entry (legal_entity_id, entry_date, entry_type, description, source_transaction_id, source_transaction_at, created_by)
    VALUES (v_ent, fn_entity_today(v_ent), 'REFUND',
            format('İade: yükleme #%s (%s)%s', p_topup, v_t.psp_reference, COALESCE(' — ' || NULLIF(trim(p_reason), ''), '')),
            v_txn, v_now, p_actor)
    RETURNING journal_entry_id INTO v_je;
    PERFORM fn_line(v_je, v_w.available_account_id, v_t.currency_code, p_amount, 0, v_now);
    PERFORM fn_line(v_je, fn_sys_account('PSP_CLEARING', v_t.currency_code), v_t.currency_code, 0, p_amount, v_now);
    UPDATE wallet SET available_balance = available_balance - p_amount WHERE wallet_id = v_w.wallet_id;

    -- Durum: tamamı iade edildiyse REFUNDED_FULL. Kısmi iadenin ardından gelen kısmi iade durumu değiştirmez
    -- (aynı duruma geçiş tanımlı değildir); her iade ayrı bir REFUND işlemi olarak defterde ve geçmişte görünür.
    v_to := CASE WHEN p_amount = v_left THEN 'REFUNDED_FULL' ELSE 'REFUNDED_PARTIAL' END;
    IF v_to <> v_t.status THEN
        PERFORM fn_transition_state('TOPUP', p_topup, v_to, p_actor,
            format('İade %s %s%s', p_amount, v_t.currency_code, COALESCE(': ' || NULLIF(trim(p_reason), ''), '')));
    END IF;
    PERFORM fn_notify(v_w.crm_account_id, 'REFUND_COMPLETED',
        jsonb_build_object('amount', p_amount, 'currency', v_t.currency_code, 'topup', p_topup,
                           'method', v_t.payment_method), 'TOPUP', p_topup);
    UPDATE idempotency_key SET status = 'COMPLETED', response = jsonb_build_object('transaction_id', v_txn)
     WHERE idempotency_key_id = v_idem.key_id;
    RETURN v_txn;
END $$;

GRANT EXECUTE ON FUNCTION fn_topup_refunded(BIGINT), fn_topup_refund(TEXT, TEXT, BIGINT, NUMERIC, TEXT, BIGINT) TO magfi_app;
