-- =====================================================================
-- 455 · İşlemi yapan tüzel kişilik seçim kuralı (FR-52, S22, AS-2)
--   · entity_selection_rule: komisyon faturasını kesen (BILLING) ve topluluk sahibine ödemeyi yapan (PAYOUT)
--     tüzel kişilik ayrı ayrı, geçerlilik tarihli kuralla belirlenir. Ölçütler: reklamverenin ülkesi, topluluk sahibinin
--     (topluluğun) ülkesi, ilgili tarafın statüsü (B2B/B2C), para birimi, hizmet türü. Boş ölçüt "hepsi" demektir;
--     en çok ölçütü dolu kural kazanır. Aynı kapsamda çakışan iki kural olamaz.
--   · Kural satırı değiştirilmez: yeni kural eskisini başlangıç gününde kapatır (fn_entity_rule_set). İşlem kaydı
--     seçilen tüzel kişiliği ve kural kimliğini (sürüm) taşır; kural değişince eski işlemler değişmez.
--   · Eşleşen kural yoksa varsayılan tüzel kişilik kullanılır, kural kimliği boş kalır (tek tüzel kişilikli kurulum).
--   · Fatura seçilen tüzel kişiliğin serisinden numara alır; serisi yoksa ödeme MG059 ile durur.
-- =====================================================================
SET search_path = magfi, public;

CREATE TABLE entity_selection_rule (
    entity_rule_id         BIGINT      GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    role                   TEXT        NOT NULL CHECK (role IN ('BILLING','PAYOUT')),
    advertiser_country_id  BIGINT      REFERENCES jurisdiction(jurisdiction_id),
    owner_country_id       BIGINT      REFERENCES jurisdiction(jurisdiction_id),
    party_status           TEXT        CHECK (party_status IN ('B2B','B2C')),
    currency_code          CHAR(3)     REFERENCES currency(currency_code),
    service_type           TEXT        CHECK (service_type IN ('AD_PLACEMENT')),
    legal_entity_id        BIGINT      NOT NULL REFERENCES legal_entity(legal_entity_id),
    valid_period           DATERANGE   NOT NULL CHECK (NOT isempty(valid_period) AND NOT lower_inf(valid_period)),
    note                   TEXT,
    created_by             BIGINT      REFERENCES crm_account(crm_account_id),
    created_at             TIMESTAMPTZ NOT NULL DEFAULT now(),
    CONSTRAINT entity_rule_no_overlap EXCLUDE USING gist (
        role WITH =, (COALESCE(advertiser_country_id, 0)) WITH =, (COALESCE(owner_country_id, 0)) WITH =,
        (COALESCE(party_status, '')) WITH =, (COALESCE(currency_code, '')) WITH =, (COALESCE(service_type, '')) WITH =,
        valid_period WITH &&)
);
CREATE TRIGGER entity_selection_rule_audit AFTER INSERT OR UPDATE ON entity_selection_rule
    FOR EACH ROW EXECUTE FUNCTION fn_audit_row('entity_rule_id');
-- Kural satırında yalnız geçerlilik bitişi değişebilir (kapanış); geçmiş seçimlerin dayanağı korunur
CREATE FUNCTION fn_entity_rule_guard() RETURNS TRIGGER LANGUAGE plpgsql AS $$
BEGIN
    IF TG_OP = 'DELETE' THEN
        RAISE EXCEPTION 'Tüzel kişilik seçim kuralı silinemez' USING ERRCODE = 'MG005';
    END IF;
    IF (NEW.role, NEW.advertiser_country_id, NEW.owner_country_id, NEW.party_status, NEW.currency_code, NEW.service_type,
        NEW.legal_entity_id, lower(NEW.valid_period)) IS DISTINCT FROM
       (OLD.role, OLD.advertiser_country_id, OLD.owner_country_id, OLD.party_status, OLD.currency_code, OLD.service_type,
        OLD.legal_entity_id, lower(OLD.valid_period)) THEN
        RAISE EXCEPTION 'Kural değiştirilemez; yeni kural tanımlayın' USING ERRCODE = 'MG005';
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER entity_selection_rule_guard BEFORE UPDATE OR DELETE ON entity_selection_rule
    FOR EACH ROW EXECUTE FUNCTION fn_entity_rule_guard();

ALTER TABLE financial_transaction
    ADD COLUMN billing_rule_id BIGINT REFERENCES entity_selection_rule(entity_rule_id),
    ADD COLUMN payout_rule_id  BIGINT REFERENCES entity_selection_rule(entity_rule_id);

-- Seçim: en çok ölçütü dolu geçerli kural; yoksa varsayılan tüzel kişilik (kural kimliği boş)
CREATE FUNCTION fn_select_entity(p_role TEXT, p_adv_country BIGINT, p_owner_country BIGINT, p_status TEXT,
                                 p_currency CHAR(3), p_service TEXT, p_date DATE)
RETURNS TABLE (legal_entity_id BIGINT, entity_rule_id BIGINT)
LANGUAGE sql STABLE SET search_path = magfi, public AS $$
    SELECT * FROM (
        SELECT r.legal_entity_id, r.entity_rule_id FROM entity_selection_rule r
          JOIN legal_entity le ON le.legal_entity_id = r.legal_entity_id AND le.is_active
         WHERE r.role = p_role AND r.valid_period @> p_date
           AND (r.advertiser_country_id IS NULL OR r.advertiser_country_id = p_adv_country)
           AND (r.owner_country_id IS NULL OR r.owner_country_id = p_owner_country)
           AND (r.party_status IS NULL OR r.party_status = p_status)
           AND (r.currency_code IS NULL OR r.currency_code = p_currency)
           AND (r.service_type IS NULL OR r.service_type = p_service)
         ORDER BY (r.advertiser_country_id IS NOT NULL)::int + (r.owner_country_id IS NOT NULL)::int
                + (r.party_status IS NOT NULL)::int + (r.currency_code IS NOT NULL)::int + (r.service_type IS NOT NULL)::int DESC,
                  r.entity_rule_id DESC
         LIMIT 1) m
    UNION ALL
    SELECT fn_default_entity(), NULL::BIGINT
     WHERE NOT EXISTS (SELECT 1 FROM entity_selection_rule r
                         JOIN legal_entity le ON le.legal_entity_id = r.legal_entity_id AND le.is_active
                        WHERE r.role = p_role AND r.valid_period @> p_date
                          AND (r.advertiser_country_id IS NULL OR r.advertiser_country_id = p_adv_country)
                          AND (r.owner_country_id IS NULL OR r.owner_country_id = p_owner_country)
                          AND (r.party_status IS NULL OR r.party_status = p_status)
                          AND (r.currency_code IS NULL OR r.currency_code = p_currency)
                          AND (r.service_type IS NULL OR r.service_type = p_service));
$$;

-- Yeni kural: aynı kapsamdaki süresiz kural başlangıç gününde kapanır. Yalnız finans veya yönetici; geçmişe yazılmaz.
CREATE FUNCTION fn_entity_rule_set(p_role TEXT, p_adv_country BIGINT, p_owner_country BIGINT, p_status TEXT,
                                   p_currency CHAR(3), p_service TEXT, p_entity BIGINT, p_from DATE, p_actor BIGINT,
                                   p_note TEXT DEFAULT NULL)
RETURNS BIGINT LANGUAGE plpgsql SET search_path = magfi, public AS $$
DECLARE v_status TEXT := nullif(upper(trim(p_status)), ''); v_cur CHAR(3) := nullif(upper(trim(p_currency)), '');
        v_svc TEXT := nullif(upper(trim(p_service)), ''); v_id BIGINT;
BEGIN
    IF NOT EXISTS (SELECT 1 FROM crm_account WHERE crm_account_id = p_actor AND role IN ('FINANCE','PLATFORM_ADMIN')) THEN
        RAISE EXCEPTION 'Tüzel kişilik kuralını yalnız finans veya yönetici tanımlar' USING ERRCODE = '42501';
    END IF;
    IF p_role NOT IN ('BILLING','PAYOUT') THEN RAISE EXCEPTION 'Geçersiz rol: %', p_role USING ERRCODE = '22023'; END IF;
    IF NOT EXISTS (SELECT 1 FROM legal_entity WHERE legal_entity_id = p_entity AND is_active) THEN
        RAISE EXCEPTION 'Tüzel kişilik etkin değil' USING ERRCODE = 'MG059';
    END IF;
    IF p_role = 'BILLING' AND NOT EXISTS (SELECT 1 FROM invoice_series WHERE legal_entity_id = p_entity AND document_kind = 'INVOICE') THEN
        RAISE EXCEPTION 'Tüzel kişiliğin fatura serisi yok' USING ERRCODE = 'MG059';
    END IF;
    IF p_from IS NULL OR p_from < current_date THEN
        RAISE EXCEPTION 'Kural geçmiş tarihten başlatılamaz' USING ERRCODE = 'MG059';
    END IF;
    UPDATE entity_selection_rule SET valid_period = daterange(lower(valid_period), p_from)
     WHERE role = p_role AND COALESCE(advertiser_country_id, 0) = COALESCE(p_adv_country, 0)
       AND COALESCE(owner_country_id, 0) = COALESCE(p_owner_country, 0) AND COALESCE(party_status, '') = COALESCE(v_status, '')
       AND COALESCE(currency_code, '') = COALESCE(v_cur, '') AND COALESCE(service_type, '') = COALESCE(v_svc, '')
       AND upper_inf(valid_period) AND lower(valid_period) < p_from;
    INSERT INTO entity_selection_rule (role, advertiser_country_id, owner_country_id, party_status, currency_code, service_type,
                                       legal_entity_id, valid_period, note, created_by)
    VALUES (p_role, p_adv_country, p_owner_country, v_status, v_cur, v_svc, p_entity, daterange(p_from, NULL),
            nullif(trim(p_note), ''), p_actor)
    RETURNING entity_rule_id INTO v_id;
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

    PERFORM fn_notify(v_owner.crm_account_id, 'PAYOUT_RECEIVED',
        jsonb_build_object('amount', q.share_local, 'currency', v_cm.currency_code, 'community', v_cm.title), 'TRANSACTION', v_txn);
    UPDATE idempotency_key SET status = 'COMPLETED', response = jsonb_build_object('transaction_id', v_txn, 'invoice_id', v_inv)
     WHERE idempotency_key_id = v_idem.key_id;
    RETURN v_txn;
END $$;

INSERT INTO error_code (sqlstate, name, category, http_status, is_retryable, message_tr, message_en) VALUES
 ('MG059','ENTITY_RULE_INVALID','VALIDATION',422,FALSE,
  'Tüzel kişilik kuralı geçersiz: tüzel kişilik etkin olmalı, fatura kesecekse serisi bulunmalı ve kural bugünden ya da ileri bir tarihten başlamalı.',
  'Invalid entity rule: the entity must be active, have an invoice series if it issues invoices, and the rule must start today or later.');

GRANT SELECT ON entity_selection_rule TO magfi_app, magfi_auditor, magfi_reporting;
GRANT INSERT, UPDATE (valid_period) ON entity_selection_rule TO magfi_app;
GRANT UPDATE (billing_rule_id, payout_rule_id) ON financial_transaction TO magfi_app;
GRANT EXECUTE ON FUNCTION fn_select_entity(TEXT, BIGINT, BIGINT, TEXT, CHAR, TEXT, DATE),
                          fn_entity_rule_set(TEXT, BIGINT, BIGINT, TEXT, CHAR, TEXT, BIGINT, DATE, BIGINT, TEXT) TO magfi_app;
