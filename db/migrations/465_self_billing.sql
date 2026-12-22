-- =====================================================================
-- 465 · Belge yönü ve alıcı adına belge (FR-48, S22, AS-6)
--   · payout_document_rule: topluluk sahibine yapılan ödemede hangi belgenin kullanılacağı yargı alanı ve sahibin
--     statüsüne (B2B/B2C) göre geçerlilik tarihli veridir:
--       EXPENSE_VOUCHER  gider pusulası (ör. Türkiye'de fatura düzenlemeyen bireysel sahip)
--       SELF_BILLED      alıcı adına fatura (sahip adına Magfi düzenler)
--       NONE             Magfi belge düzenlemez; sahip kendi faturasını keser
--     En özel kural seçilir (ülke + statü > ülke > statü > genel). Kural yoksa belge düzenlenmez (eski davranış).
--   · Belge ödemeyle aynı işlemde, ödemeyi yapan tüzel kişilik (FR-52) adına düzenlenir: direction = ISSUED_ON_BEHALF,
--     karşı taraf topluluk sahibi, tutar sahibin brüt payı; stopaj satır açıklamasında. Numara her tür için ayrı,
--     boşluksuz seriden (FR-43); seri yoksa ilk belgede açılır (önek: fatura serisinin ilk iki harfi + S / G).
--   · Komisyon faturası (ISSUED_BY_MAGFI) değişmez; işlem başına belge yönü kayıtta görünür.
-- =====================================================================
SET search_path = magfi, public;

ALTER TABLE invoice_series DROP CONSTRAINT invoice_series_document_kind_check;
ALTER TABLE invoice_series ADD CONSTRAINT invoice_series_document_kind_check
    CHECK (document_kind IN ('INVOICE','CREDIT_NOTE','SELF_BILLED','EXPENSE_VOUCHER'));
-- Belge türü ile yön tutarlı olmalı: alıcı adına belgeyi Magfi sahip adına düzenler
ALTER TABLE invoice ADD CONSTRAINT invoice_direction_type CHECK (
    (document_type = 'INVOICE' AND direction IN ('ISSUED_BY_MAGFI','ISSUED_BY_COUNTERPARTY'))
    OR (document_type IN ('SELF_BILLED','EXPENSE_VOUCHER') AND direction = 'ISSUED_ON_BEHALF'));

CREATE TABLE payout_document_rule (
    payout_document_rule_id BIGINT      GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    jurisdiction_id         BIGINT      REFERENCES jurisdiction(jurisdiction_id),
    party_status            TEXT        CHECK (party_status IN ('B2B','B2C')),
    document_type           TEXT        NOT NULL CHECK (document_type IN ('EXPENSE_VOUCHER','SELF_BILLED','NONE')),
    valid_period            DATERANGE   NOT NULL CHECK (NOT isempty(valid_period) AND NOT lower_inf(valid_period)),
    created_by              BIGINT      REFERENCES crm_account(crm_account_id),
    created_at              TIMESTAMPTZ NOT NULL DEFAULT now(),
    CONSTRAINT payout_document_rule_no_overlap EXCLUDE USING gist (
        (COALESCE(jurisdiction_id, 0)) WITH =, (COALESCE(party_status, '')) WITH =, valid_period WITH &&)
);
CREATE TRIGGER payout_document_rule_audit AFTER INSERT OR UPDATE OR DELETE ON payout_document_rule
    FOR EACH ROW EXECUTE FUNCTION fn_audit_row('payout_document_rule_id');

ALTER TABLE financial_transaction ADD COLUMN payout_document_rule_id BIGINT REFERENCES payout_document_rule(payout_document_rule_id);

CREATE FUNCTION fn_payout_document_rule(p_jurisdiction BIGINT, p_status TEXT, p_date DATE)
RETURNS TABLE (payout_document_rule_id BIGINT, document_type TEXT)
LANGUAGE sql STABLE SET search_path = magfi, public AS $$
    SELECT r.payout_document_rule_id, r.document_type FROM payout_document_rule r
     WHERE r.valid_period @> p_date
       AND (r.jurisdiction_id IS NULL OR r.jurisdiction_id = p_jurisdiction)
       AND (r.party_status IS NULL OR r.party_status = p_status)
     ORDER BY (r.jurisdiction_id IS NOT NULL) DESC, (r.party_status IS NOT NULL) DESC
     LIMIT 1;
$$;

-- Yeni kural: aynı kapsamdaki süresiz kural başlangıç gününde kapanır. Yalnız finans veya yönetici; geçmişe yazılmaz.
CREATE FUNCTION fn_payout_document_rule_set(p_jurisdiction BIGINT, p_status TEXT, p_type TEXT, p_from DATE, p_actor BIGINT)
RETURNS BIGINT LANGUAGE plpgsql SET search_path = magfi, public AS $$
DECLARE v_status TEXT := nullif(upper(trim(p_status)), ''); v_id BIGINT;
BEGIN
    IF NOT EXISTS (SELECT 1 FROM crm_account WHERE crm_account_id = p_actor AND role IN ('FINANCE','PLATFORM_ADMIN')) THEN
        RAISE EXCEPTION 'Belge kuralını yalnız finans veya yönetici tanımlar' USING ERRCODE = '42501';
    END IF;
    IF p_type NOT IN ('EXPENSE_VOUCHER','SELF_BILLED','NONE') OR p_from IS NULL OR p_from < current_date THEN
        RAISE EXCEPTION 'Belge kuralı geçersiz' USING ERRCODE = 'MG060';
    END IF;
    UPDATE payout_document_rule SET valid_period = daterange(lower(valid_period), p_from)
     WHERE COALESCE(jurisdiction_id, 0) = COALESCE(p_jurisdiction, 0) AND COALESCE(party_status, '') = COALESCE(v_status, '')
       AND upper_inf(valid_period) AND lower(valid_period) < p_from;
    INSERT INTO payout_document_rule (jurisdiction_id, party_status, document_type, valid_period, created_by)
    VALUES (p_jurisdiction, v_status, p_type, daterange(p_from, NULL), p_actor)
    RETURNING payout_document_rule_id INTO v_id;
    RETURN v_id;
END $$;

-- Ödeme için alıcı adına belge; kural yoksa ya da NONE ise NULL. Döner: invoice_id
CREATE FUNCTION fn_payout_document_issue(p_txn BIGINT, p_at TIMESTAMPTZ, p_entity BIGINT, p_owner BIGINT, p_country BIGINT,
                                         p_status TEXT, p_currency CHAR(3), p_share_gross NUMERIC, p_withholding NUMERIC,
                                         p_campaign_title TEXT, p_date DATE)
RETURNS BIGINT LANGUAGE plpgsql SET search_path = magfi, public AS $$
DECLARE r RECORD; v_series RECORD; v_prefix TEXT; v_no BIGINT; v_id BIGINT; v_region TEXT; v_juris BIGINT;
BEGIN
    SELECT * INTO r FROM fn_payout_document_rule(p_country, p_status, p_date);
    IF NOT FOUND THEN RETURN NULL; END IF;
    UPDATE financial_transaction SET payout_document_rule_id = r.payout_document_rule_id
     WHERE transaction_id = p_txn AND occurred_at = p_at;
    IF r.document_type = 'NONE' OR COALESCE(p_share_gross, 0) <= 0 THEN RETURN NULL; END IF;

    SELECT registration_country_id INTO v_juris FROM legal_entity WHERE legal_entity_id = p_entity;
    SELECT * INTO v_series FROM invoice_series
     WHERE legal_entity_id = p_entity AND jurisdiction_id = v_juris AND document_kind = r.document_type
     ORDER BY invoice_series_id LIMIT 1;
    IF NOT FOUND THEN   -- yeni tür / tüzel kişilik: seri ilk belgede açılır
        SELECT left(prefix, 2) INTO v_prefix FROM invoice_series
         WHERE legal_entity_id = p_entity AND document_kind = 'INVOICE' ORDER BY invoice_series_id LIMIT 1;
        INSERT INTO invoice_series (legal_entity_id, jurisdiction_id, document_kind, prefix)
        VALUES (p_entity, v_juris, r.document_type,
                COALESCE(v_prefix, 'MG') || CASE r.document_type WHEN 'SELF_BILLED' THEN 'S' ELSE 'G' END)
        ON CONFLICT DO NOTHING;
        SELECT * INTO v_series FROM invoice_series
         WHERE legal_entity_id = p_entity AND jurisdiction_id = v_juris AND document_kind = r.document_type
         ORDER BY invoice_series_id LIMIT 1;
    END IF;
    v_no := fn_next_document_number(v_series.invoice_series_id);
    SELECT residency_region INTO v_region FROM crm_account WHERE crm_account_id = p_owner;
    INSERT INTO invoice (invoice_series_id, invoice_no, invoice_number, legal_entity_id, jurisdiction_id, counterparty_id,
        document_type, direction, issue_date, currency_code, net_amount, tax_amount, gross_amount, residency_region)
    VALUES (v_series.invoice_series_id, v_no, v_series.prefix || to_char(p_date, 'YYYY') || lpad(v_no::text, 9, '0'),
        p_entity, v_juris, p_owner, r.document_type, 'ISSUED_ON_BEHALF', p_date, p_currency, p_share_gross, 0, p_share_gross,
        v_region)
    RETURNING invoice_id INTO v_id;
    INSERT INTO invoice_line (invoice_id, line_no, transaction_id, transaction_occurred_at, description, net_amount, tax_amount)
    VALUES (v_id, 1, p_txn, p_at,
            format('Reklam yayın hizmeti – %s%s', p_campaign_title,
                   CASE WHEN COALESCE(p_withholding, 0) > 0 THEN format(' (stopaj %s %s kesildi)', p_withholding, p_currency) ELSE '' END),
            p_share_gross, 0);
    RETURN v_id;
END $$;

CREATE OR REPLACE FUNCTION fn_campaign_payout(p_source TEXT, p_key TEXT, p_campaign BIGINT, p_community BIGINT,
                                              p_gross NUMERIC, p_actor BIGINT) RETURNS BIGINT
LANGUAGE plpgsql SET search_path = magfi, public AS $$
DECLARE
    v_idem RECORD; v_c RECORD; v_e RECORD; v_cm RECORD; v_owner RECORD; v_ow RECORD; q RECORD; x RECORD;
    v_ent BIGINT := fn_default_entity(); v_now TIMESTAMPTZ := now(); v_today DATE;
    v_txn BIGINT; v_je BIGINT; v_series RECORD; v_no BIGINT; v_inv BIGINT; v_issuer BIGINT;
    v_hold RECORD; v_dest BIGINT; v_adv RECORD; v_bill RECORD; v_pay RECORD;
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
    SELECT * INTO v_adv FROM crm_account WHERE crm_account_id = v_c.advertiser_id;
    -- FR-52: faturayı kesen ve ödemeyi yapan tüzel kişilik ayrı ayrı, geçerlilik tarihli kuralla seçilir
    SELECT * INTO v_bill FROM fn_select_entity('BILLING', v_adv.country_id, v_cm.country_id, v_adv.b2b_status,
                                               v_c.currency_code, 'AD_PLACEMENT', v_today);
    SELECT * INTO v_pay FROM fn_select_entity('PAYOUT', v_adv.country_id, v_cm.country_id, v_owner.b2b_status,
                                              v_cm.currency_code, 'AD_PLACEMENT', v_today);
    v_ent := v_pay.legal_entity_id;   -- ödeme kaydı ödemeyi yapan tüzel kişiliğin defterine
    SELECT registration_country_id INTO v_issuer FROM legal_entity WHERE legal_entity_id = v_bill.legal_entity_id;

    -- komisyon, vergiler, kur ve topluluk payı: önizlemeyle aynı fonksiyon
    SELECT * INTO q FROM fn_payout_quote(p_campaign, p_community, p_gross);
    -- Cüzdan önce açılır, sonra okunur: fn_open_wallet WHERE içinde çağrılınca yeni açılan cüzdan aynı sorguda görünmez
    v_dest := fn_open_wallet(v_owner.crm_account_id, v_cm.currency_code);
    SELECT * INTO v_ow FROM wallet WHERE wallet_id = v_dest FOR UPDATE;
    -- FR-54: bekleme süresi varsa hakediş bloke bakiyeye yazılır
    SELECT * INTO v_hold FROM fn_payout_hold_rule(v_cm.country_id, v_owner.segment, v_today);
    v_dest := CASE WHEN COALESCE(v_hold.hold_days, 0) > 0 THEN v_ow.held_account_id ELSE v_ow.available_account_id END;

    INSERT INTO financial_transaction (occurred_at, transaction_type, idempotency_key_id, advertiser_id, community_owner_id,
        community_id, campaign_id, owner_country_id, owner_status, place_of_supply_id, tax_point_date, billing_entity_id,
        payout_entity_id, amount, currency_code, amount_local, local_currency_code, fx_rate_id, commission_rule_id, commission_rate,
        withholding_amount, billing_rule_id, payout_rule_id)
    VALUES (v_now, 'PAYOUT', v_idem.key_id, v_c.advertiser_id, v_owner.crm_account_id, p_community, p_campaign,
        v_cm.country_id, v_owner.b2b_status, v_cm.country_id, v_today, v_bill.legal_entity_id, v_pay.legal_entity_id, p_gross, v_c.currency_code,
        CASE WHEN q.fx_rate_id IS NOT NULL THEN q.share_local END, CASE WHEN q.fx_rate_id IS NOT NULL THEN v_cm.currency_code END,
        q.fx_rate_id, q.commission_rule_id, q.commission_rate, q.withholding, v_bill.entity_rule_id, v_pay.entity_rule_id)
    RETURNING transaction_id INTO v_txn;

    INSERT INTO journal_entry (legal_entity_id, entry_date, entry_type, description, source_transaction_id, source_transaction_at, created_by)
    VALUES (v_ent, v_today, 'PAYOUT', format('Yayın ödemesi: kampanya %s → topluluk %s', p_campaign, p_community), v_txn, v_now, p_actor)
    RETURNING journal_entry_id INTO v_je;
    PERFORM fn_line(v_je, v_e.account_id, v_c.currency_code, p_gross, 0, v_now);
    PERFORM fn_line(v_je, fn_sys_account('COMMISSION_INCOME', v_c.currency_code), v_c.currency_code, 0, q.net_commission, v_now);
    FOR x IN SELECT * FROM jsonb_to_recordset(q.taxes) AS t(tax_rule_id BIGINT, tax_type TEXT, base NUMERIC, rate NUMERIC,
                                                           amount NUMERIC, liable_party TEXT, reason_code TEXT) LOOP
        PERFORM fn_line(v_je, fn_sys_account('TAX_PAYABLE', v_c.currency_code), v_c.currency_code, 0, x.amount, v_now, NULL, x.tax_rule_id);
        -- Tutarı 0 olan ters yükümlülük satırı da yazılır: gerekçe ve sorumlu kayıtta görünmeli (FR-28)
        INSERT INTO tax_line (transaction_occurred_at, transaction_id, legal_entity_id, jurisdiction_id, tax_rule_id, tax_type,
            tax_class, tax_point_date, taxable_base, rate, tax_amount, currency_code, tax_amount_local, local_currency_code,
            fx_rate_id, liable_party, reason_code)
        VALUES (v_now, v_txn, v_bill.legal_entity_id, v_cm.country_id, x.tax_rule_id, x.tax_type, 'LINE', v_today, x.base, x.rate, x.amount,
            v_c.currency_code, fn_round_money(x.amount * COALESCE(q.fx_rate, 1), v_cm.currency_code), v_cm.currency_code,
            q.fx_rate_id, x.liable_party, x.reason_code);
    END LOOP;
    IF q.fx_rate_id IS NULL THEN
        PERFORM fn_line(v_je, v_dest, v_c.currency_code, 0, q.share, v_now);
    ELSE
        PERFORM fn_line(v_je, fn_sys_account('FX_CLEARING', v_c.currency_code), v_c.currency_code, 0, q.share, v_now, q.fx_rate_id);
        PERFORM fn_line(v_je, fn_sys_account('FX_CLEARING', v_cm.currency_code), v_cm.currency_code, q.share_local + q.spread_local, 0, v_now, q.fx_rate_id);
        PERFORM fn_line(v_je, v_dest, v_cm.currency_code, 0, q.share_local, v_now, q.fx_rate_id);
        -- FR-19: makas geliri ayrı hesapta ve fx_ledger'da SPREAD satırı
        PERFORM fn_fx_spread_book(v_je, v_cm.currency_code, q.spread_local, q.spread_rule_id, q.fx_rate, q.customer_rate, q.fx_rate_id);
    END IF;

    PERFORM fn_fx_realize(v_je);   -- FR-18 gerçekleşen kur farkı (çapraz kur yoksa satır yazılmaz)

    UPDATE escrow_account SET balance = balance - p_gross WHERE escrow_account_id = v_e.escrow_account_id;
    IF COALESCE(v_hold.hold_days, 0) > 0 AND q.share_local > 0 THEN
        UPDATE wallet SET held_balance = held_balance + q.share_local WHERE wallet_id = v_ow.wallet_id;
        INSERT INTO payout_hold (transaction_id, journal_entry_id, wallet_id, crm_account_id, campaign_id, community_id,
            hold_rule_id, amount, currency_code, escrow_amount, escrow_currency, fx_rate_id, remaining, held_at, release_at)
        VALUES (v_txn, v_je, v_ow.wallet_id, v_owner.crm_account_id, p_campaign, p_community, v_hold.hold_rule_id,
            q.share_local, v_cm.currency_code, q.share, v_c.currency_code, q.fx_rate_id, q.share_local, v_now,
            v_now + make_interval(days => v_hold.hold_days));
    ELSE
        UPDATE wallet SET available_balance = available_balance + q.share_local WHERE wallet_id = v_ow.wallet_id;
    END IF;

    -- komisyon faturası (FR-43 boşluksuz numara) + e-Fatura outbox (FR-41, FR-67)
    IF q.commission > 0 THEN
        -- fatura, seçilen tüzel kişiliğin kendi serisinden numara alır
        SELECT * INTO v_series FROM invoice_series
         WHERE legal_entity_id = v_bill.legal_entity_id AND document_kind = 'INVOICE' ORDER BY invoice_series_id LIMIT 1;
        IF NOT FOUND THEN
            RAISE EXCEPTION 'Faturayı kesecek tüzel kişiliğin (#%) fatura serisi yok', v_bill.legal_entity_id USING ERRCODE = 'MG059';
        END IF;
        v_no := fn_next_document_number(v_series.invoice_series_id);
        INSERT INTO invoice (invoice_series_id, invoice_no, invoice_number, legal_entity_id, jurisdiction_id, counterparty_id,
            document_type, direction, issue_date, currency_code, net_amount, tax_amount, gross_amount, residency_region)
        VALUES (v_series.invoice_series_id, v_no, v_series.prefix || to_char(v_today, 'YYYY') || lpad(v_no::text, 9, '0'),
            v_bill.legal_entity_id, v_issuer, v_owner.crm_account_id, 'INVOICE', 'ISSUED_BY_MAGFI', v_today, v_c.currency_code,
            q.net_commission, q.tax, q.commission, v_owner.residency_region)
        RETURNING invoice_id INTO v_inv;
        INSERT INTO invoice_line (invoice_id, line_no, transaction_id, transaction_occurred_at, description, net_amount, tax_amount)
        VALUES (v_inv, 1, v_txn, v_now, format('Reklam aracılık komisyonu – %s', v_c.title), q.net_commission, q.tax);
        -- GİB e-Fatura yalnız Türkiye'de kayıtlı tüzel kişiliğin faturası için
        IF (SELECT iso_country_code FROM jurisdiction WHERE jurisdiction_id = v_issuer) = 'TR' THEN
            INSERT INTO external_compliance_queue (target_system, reference_type, reference_id, payload_hash, residency_region)
            VALUES ('GIB_EFATURA', 'INVOICE', v_inv, encode(digest('INVOICE:' || v_inv, 'sha256'), 'hex'), 'TR');
        END IF;
    END IF;

    -- FR-48: topluluk sahibi adına belge (gider pusulası / alıcı adına fatura), kurala göre; ödemeyi yapan tüzel kişilik adına
    PERFORM fn_payout_document_issue(v_txn, v_now, v_pay.legal_entity_id, v_owner.crm_account_id, v_cm.country_id,
                                     v_owner.b2b_status, v_c.currency_code, q.share_gross, q.withholding, v_c.title, v_today);

    PERFORM fn_notify(v_owner.crm_account_id, 'PAYOUT_RECEIVED',
        jsonb_build_object('amount', q.share_local, 'currency', v_cm.currency_code, 'community', v_cm.title), 'TRANSACTION', v_txn);
    UPDATE idempotency_key SET status = 'COMPLETED', response = jsonb_build_object('transaction_id', v_txn, 'invoice_id', v_inv)
     WHERE idempotency_key_id = v_idem.key_id;
    RETURN v_txn;
END $$;

INSERT INTO error_code (sqlstate, name, category, http_status, is_retryable, message_tr, message_en) VALUES
 ('MG060','PAYOUT_DOCUMENT_RULE_INVALID','VALIDATION',422,FALSE,
  'Belge kuralı geçersiz: belge türü gider pusulası, alıcı adına fatura ya da "belge yok" olmalı ve kural bugünden ya da ileri bir tarihten başlamalı.',
  'Invalid document rule: the type must be expense voucher, self-billed invoice or none, and the rule must start today or later.');

GRANT SELECT ON payout_document_rule TO magfi_app, magfi_auditor, magfi_reporting;
GRANT INSERT, UPDATE (valid_period) ON payout_document_rule TO magfi_app;
GRANT UPDATE (payout_document_rule_id) ON financial_transaction TO magfi_app;
GRANT EXECUTE ON FUNCTION fn_payout_document_rule(BIGINT, TEXT, DATE), fn_payout_document_rule_set(BIGINT, TEXT, TEXT, DATE, BIGINT),
    fn_payout_document_issue(BIGINT, TIMESTAMPTZ, BIGINT, BIGINT, BIGINT, TEXT, CHAR, NUMERIC, NUMERIC, TEXT, DATE) TO magfi_app;
