-- =====================================================================
-- 130 · Yayın ödemesi hesabı tek yerde: fn_payout_quote
--
-- Önceden komisyon/KDV/kur hesabı iki yerdeydi: fn_campaign_payout (gerçek ödeme) ve
-- app/routes/advertiser.py (ekrandaki önizleme). İkisi zaten ayrışmıştı:
--   · önizleme komisyonu 2 haneye, ödeme 4 haneye yuvarlıyordu
--   · müşteriye özel ve 'ANY' KDV kuralı birlikte varsa önizleme rastgele birini seçiyordu
--   · önizleme sunucu tarihini, ödeme tüzel kişiliğin yerel tarihini (fn_entity_today) kullanıyordu
-- Artık ikisi de fn_payout_quote'u çağırır; ekranda görülen tutar ödenen tutardır.
-- =====================================================================
SET search_path = magfi, public;

CREATE FUNCTION fn_payout_quote(p_campaign BIGINT, p_community BIGINT, p_gross NUMERIC,
    OUT cur CHAR(3), OUT local_cur CHAR(3),
    OUT commission_rule_id BIGINT, OUT commission_rate NUMERIC,
    OUT tax_rule_id BIGINT, OUT vat_rate NUMERIC,
    OUT commission NUMERIC, OUT vat NUMERIC, OUT net_commission NUMERIC, OUT share NUMERIC,
    OUT fx_rate_id BIGINT, OUT fx_rate NUMERIC, OUT share_local NUMERIC)
LANGUAGE plpgsql SET search_path = magfi, public AS $$
#variable_conflict use_column
DECLARE
    v_c RECORD; v_cm RECORD; v_owner RECORD; v_cr RECORD; v_tr RECORD;
    v_ent BIGINT := fn_default_entity(); v_today DATE := fn_entity_today(fn_default_entity()); v_juris BIGINT;
BEGIN
    IF p_gross IS NULL OR p_gross <= 0 THEN RAISE EXCEPTION 'Tutar pozitif olmalı' USING ERRCODE = '22023'; END IF;
    SELECT * INTO v_c FROM campaign c WHERE c.campaign_id = p_campaign;
    IF NOT FOUND THEN RAISE EXCEPTION 'Kampanya bulunamadı' USING ERRCODE = 'P0002'; END IF;
    SELECT * INTO v_cm FROM community cm WHERE cm.community_id = p_community AND cm.is_active;
    IF NOT FOUND THEN RAISE EXCEPTION 'Topluluk bulunamadı' USING ERRCODE = 'P0002'; END IF;
    SELECT * INTO v_owner FROM crm_account a WHERE a.crm_account_id = v_cm.owner_id;
    cur := v_c.currency_code;
    local_cur := v_cm.currency_code;

    -- komisyon kuralı (FR-06): topluluk ülkesine özel kural genel kurala tercih edilir
    commission := 0;
    SELECT * INTO v_cr FROM commission_rule r
     WHERE r.applies_to = 'COMMUNITY_OWNER' AND r.segment = v_owner.segment AND r.valid_period @> v_today
       AND r.volume_range @> p_gross AND (r.jurisdiction_id IS NULL OR r.jurisdiction_id = v_cm.country_id)
     ORDER BY r.jurisdiction_id NULLS LAST LIMIT 1;
    IF FOUND THEN
        commission_rule_id := v_cr.commission_rule_id;
        commission_rate := v_cr.rate;
        commission := round(p_gross * v_cr.rate, 4);
    END IF;

    -- KDV (FR-22): komisyonun içinde; müşteri statüsüne özel kural 'ANY'ye tercih edilir
    vat := 0;
    SELECT le.registration_country_id INTO v_juris FROM legal_entity le WHERE le.legal_entity_id = v_ent;
    SELECT * INTO v_tr FROM tax_rule t
     WHERE t.jurisdiction_id = v_juris AND t.tax_type = 'VAT' AND t.tax_class = 'LINE' AND t.valid_period @> v_today
       AND t.customer_status IN (v_owner.b2b_status, 'ANY')
     ORDER BY (t.customer_status = v_owner.b2b_status) DESC LIMIT 1;
    IF FOUND THEN
        tax_rule_id := v_tr.tax_rule_id;
        vat_rate := v_tr.rate;
        IF commission > 0 THEN vat := round(commission * v_tr.rate / (1 + v_tr.rate), 4); END IF;
    END IF;
    net_commission := commission - vat;
    share := p_gross - commission;

    -- topluluk para birimine dönüşüm (FR-15–17)
    IF v_cm.currency_code <> v_c.currency_code THEN
        SELECT r.rate_id, r.rate INTO fx_rate_id, fx_rate FROM fn_fx_rate(v_c.currency_code, v_cm.currency_code) r;
        share_local := round(share * fx_rate, 2);
    ELSE
        share_local := share;
    END IF;
END $$;

GRANT EXECUTE ON FUNCTION fn_payout_quote(BIGINT, BIGINT, NUMERIC) TO magfi_app;

-- Gerçek ödeme aynı hesabı kullanır. Gövdenin geri kalanı (kontroller, defter, vergi satırı,
-- fatura, outbox, bildirim) 110_app_core.sql ile aynıdır.
CREATE OR REPLACE FUNCTION fn_campaign_payout(p_source TEXT, p_key TEXT, p_campaign BIGINT, p_community BIGINT,
                                              p_gross NUMERIC, p_actor BIGINT) RETURNS BIGINT
LANGUAGE plpgsql SET search_path = magfi, public AS $$
DECLARE
    v_idem RECORD; v_c RECORD; v_e RECORD; v_cm RECORD; v_owner RECORD; v_ow RECORD; q RECORD;
    v_ent BIGINT := fn_default_entity(); v_now TIMESTAMPTZ := now(); v_today DATE;
    v_txn BIGINT; v_je BIGINT; v_series RECORD; v_no BIGINT; v_inv BIGINT; v_tr_juris BIGINT;
BEGIN
    SELECT * INTO v_idem FROM fn_idem_begin(p_source, p_key, encode(digest(concat_ws('|', p_campaign, p_community, p_gross), 'sha256'), 'hex'));
    IF v_idem.key_id IS NULL THEN RETURN (v_idem.prev ->> 'transaction_id')::BIGINT; END IF;
    IF p_gross IS NULL OR p_gross <= 0 THEN RAISE EXCEPTION 'Tutar pozitif olmalı' USING ERRCODE = '22023'; END IF;
    v_today := fn_entity_today(v_ent);

    SELECT * INTO v_c FROM campaign WHERE campaign_id = p_campaign;
    IF NOT FOUND THEN RAISE EXCEPTION 'Kampanya bulunamadı' USING ERRCODE = 'P0002'; END IF;
    IF v_c.advertiser_id <> p_actor AND NOT EXISTS (SELECT 1 FROM crm_account WHERE crm_account_id = p_actor AND role IN ('PLATFORM_ADMIN','FINANCE')) THEN
        RAISE EXCEPTION 'Kampanya size ait değil' USING ERRCODE = 'MG018';
    END IF;
    IF v_c.status <> 'ACTIVE' THEN RAISE EXCEPTION 'Kampanya aktif değil' USING ERRCODE = 'MG019'; END IF;
    SELECT * INTO v_e FROM escrow_account WHERE campaign_id = p_campaign FOR UPDATE;
    IF v_e.balance < p_gross THEN
        RAISE EXCEPTION 'Emanet yetersiz: % < %', v_e.balance, p_gross USING ERRCODE = 'MG014';
    END IF;
    SELECT * INTO v_cm FROM community WHERE community_id = p_community AND is_active;
    IF NOT FOUND THEN RAISE EXCEPTION 'Topluluk bulunamadı' USING ERRCODE = 'P0002'; END IF;
    SELECT * INTO v_owner FROM crm_account WHERE crm_account_id = v_cm.owner_id;
    SELECT registration_country_id INTO v_tr_juris FROM legal_entity WHERE legal_entity_id = v_ent;

    -- komisyon, KDV, kur ve topluluk payı: önizlemeyle aynı fonksiyon
    SELECT * INTO q FROM fn_payout_quote(p_campaign, p_community, p_gross);
    SELECT * INTO v_ow FROM wallet WHERE wallet_id = fn_open_wallet(v_owner.crm_account_id, v_cm.currency_code) FOR UPDATE;

    INSERT INTO financial_transaction (occurred_at, transaction_type, idempotency_key_id, advertiser_id, community_owner_id,
        community_id, campaign_id, owner_country_id, owner_status, place_of_supply_id, tax_point_date, billing_entity_id,
        payout_entity_id, amount, currency_code, amount_local, local_currency_code, fx_rate_id, commission_rule_id, commission_rate)
    VALUES (v_now, 'PAYOUT', v_idem.key_id, v_c.advertiser_id, v_owner.crm_account_id, p_community, p_campaign,
        v_cm.country_id, v_owner.b2b_status, v_cm.country_id, v_today, v_ent, v_ent, p_gross, v_c.currency_code,
        CASE WHEN q.fx_rate_id IS NOT NULL THEN q.share_local END, CASE WHEN q.fx_rate_id IS NOT NULL THEN v_cm.currency_code END,
        q.fx_rate_id, q.commission_rule_id, q.commission_rate)
    RETURNING transaction_id INTO v_txn;

    INSERT INTO journal_entry (legal_entity_id, entry_date, entry_type, description, source_transaction_id, source_transaction_at, created_by)
    VALUES (v_ent, v_today, 'PAYOUT', format('Yayın ödemesi: kampanya %s → topluluk %s', p_campaign, p_community), v_txn, v_now, p_actor)
    RETURNING journal_entry_id INTO v_je;
    PERFORM fn_line(v_je, v_e.account_id, v_c.currency_code, p_gross, 0, v_now);
    PERFORM fn_line(v_je, fn_sys_account('COMMISSION_INCOME', v_c.currency_code), v_c.currency_code, 0, q.net_commission, v_now);
    PERFORM fn_line(v_je, fn_sys_account('TAX_PAYABLE', v_c.currency_code), v_c.currency_code, 0, q.vat, v_now, NULL, q.tax_rule_id);
    IF q.fx_rate_id IS NULL THEN
        PERFORM fn_line(v_je, v_ow.available_account_id, v_c.currency_code, 0, q.share, v_now);
    ELSE
        PERFORM fn_line(v_je, fn_sys_account('FX_CLEARING', v_c.currency_code), v_c.currency_code, 0, q.share, v_now, q.fx_rate_id);
        PERFORM fn_line(v_je, fn_sys_account('FX_CLEARING', v_cm.currency_code), v_cm.currency_code, q.share_local, 0, v_now, q.fx_rate_id);
        PERFORM fn_line(v_je, v_ow.available_account_id, v_cm.currency_code, 0, q.share_local, v_now, q.fx_rate_id);
    END IF;

    IF q.vat > 0 THEN
        INSERT INTO tax_line (transaction_occurred_at, transaction_id, legal_entity_id, jurisdiction_id, tax_rule_id, tax_type,
            tax_class, tax_point_date, taxable_base, rate, tax_amount, currency_code, liable_party, reason_code)
        VALUES (v_now, v_txn, v_ent, v_tr_juris, q.tax_rule_id, 'VAT', 'LINE', v_today, q.net_commission, q.vat_rate, q.vat,
                v_c.currency_code, 'MAGFI', 'STANDARD');
    END IF;

    UPDATE escrow_account SET balance = balance - p_gross WHERE escrow_account_id = v_e.escrow_account_id;
    UPDATE wallet SET available_balance = available_balance + q.share_local WHERE wallet_id = v_ow.wallet_id;

    -- komisyon faturası (FR-43 boşluksuz numara) + e-Fatura outbox (FR-41, FR-67)
    IF q.commission > 0 THEN
        SELECT * INTO v_series FROM invoice_series WHERE legal_entity_id = v_ent AND document_kind = 'INVOICE' ORDER BY invoice_series_id LIMIT 1;
        v_no := fn_next_document_number(v_series.invoice_series_id);
        INSERT INTO invoice (invoice_series_id, invoice_no, invoice_number, legal_entity_id, jurisdiction_id, counterparty_id,
            document_type, direction, issue_date, currency_code, net_amount, tax_amount, gross_amount, residency_region)
        VALUES (v_series.invoice_series_id, v_no, v_series.prefix || to_char(v_today, 'YYYY') || lpad(v_no::text, 9, '0'),
            v_ent, v_tr_juris, v_owner.crm_account_id, 'INVOICE', 'ISSUED_BY_MAGFI', v_today, v_c.currency_code,
            q.net_commission, q.vat, q.commission, v_owner.residency_region)
        RETURNING invoice_id INTO v_inv;
        INSERT INTO invoice_line (invoice_id, line_no, transaction_id, transaction_occurred_at, description, net_amount, tax_amount)
        VALUES (v_inv, 1, v_txn, v_now, format('Reklam aracılık komisyonu – %s', v_c.title), q.net_commission, q.vat);
        INSERT INTO external_compliance_queue (target_system, reference_type, reference_id, payload_hash, residency_region)
        VALUES ('GIB_EFATURA', 'INVOICE', v_inv, encode(digest('INVOICE:' || v_inv, 'sha256'), 'hex'), 'TR');
    END IF;

    PERFORM fn_notify(v_owner.crm_account_id, 'PAYOUT_RECEIVED',
        jsonb_build_object('amount', q.share_local, 'currency', v_cm.currency_code, 'community', v_cm.title), 'TRANSACTION', v_txn);
    UPDATE idempotency_key SET status = 'COMPLETED', response = jsonb_build_object('transaction_id', v_txn, 'invoice_id', v_inv)
     WHERE idempotency_key_id = v_idem.key_id;
    RETURN v_txn;
END $$;
