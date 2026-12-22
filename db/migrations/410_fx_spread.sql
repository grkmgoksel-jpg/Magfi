-- =====================================================================
-- 410 · Kur makası (FR-19, S11)
--   · Makas yüzdesi ülke ve/veya segment bazında, geçerlilik tarihli veridir (fx_spread_rule).
--     En özel kural seçilir: ülke + segment > ülke > segment > genel. Kural yoksa makas 0.
--   · Dönüşümde topluluk sahibi müşteri kuruyla alır: referans kur × (1 − makas).
--   · Fark kambiyo geliridir: FX_SPREAD_INCOME hesabına ve fx_ledger'a kind = 'SPREAD' satırı yazılır.
--     Gerçekleşen kur farkı (FR-18) referans kurla hesaplandığı için ondan ayrı kalır.
--   · Yayın ödemesinde (fn_payout_quote / fn_campaign_payout) ve çekimde (fn_withdrawal_set_target /
--     fn_withdrawal_complete) uygulanır. Ters kayıtta 370'teki tetikleyici SPREAD satırını da ters çevirir.
-- =====================================================================
SET search_path = magfi, public;

CREATE TABLE fx_spread_rule (
    spread_rule_id   BIGINT       GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    jurisdiction_id  BIGINT       REFERENCES jurisdiction(jurisdiction_id),   -- NULL: bütün ülkeler
    segment          TEXT,                                                     -- NULL: bütün segmentler
    rate             NUMERIC(9,6) NOT NULL CHECK (rate >= 0 AND rate < 0.1),
    valid_period     DATERANGE    NOT NULL CHECK (NOT isempty(valid_period)),
    created_by       BIGINT       REFERENCES crm_account(crm_account_id),
    created_at       TIMESTAMPTZ  NOT NULL DEFAULT now(),
    CONSTRAINT fx_spread_no_overlap EXCLUDE USING gist (
        (COALESCE(jurisdiction_id, 0)) WITH =, (COALESCE(segment, '')) WITH =, valid_period WITH &&)
);
CREATE TRIGGER fx_spread_rule_audit AFTER INSERT OR UPDATE OR DELETE ON fx_spread_rule
    FOR EACH ROW EXECUTE FUNCTION fn_audit_row('spread_rule_id');

ALTER TABLE fx_ledger ADD COLUMN spread_rule_id BIGINT REFERENCES fx_spread_rule(spread_rule_id);
ALTER TABLE withdrawal ADD COLUMN spread_rule_id BIGINT REFERENCES fx_spread_rule(spread_rule_id),
                       ADD COLUMN spread_rate    NUMERIC(9,6)  NOT NULL DEFAULT 0,
                       ADD COLUMN spread_amount  NUMERIC(19,4) NOT NULL DEFAULT 0 CHECK (spread_amount >= 0);

-- Geçerli makas: en özel kural
CREATE FUNCTION fn_fx_spread(p_jurisdiction BIGINT, p_segment TEXT, p_date DATE)
RETURNS TABLE (spread_rule_id BIGINT, rate NUMERIC)
LANGUAGE sql STABLE SET search_path = magfi, public AS $$
    SELECT r.spread_rule_id, r.rate FROM fx_spread_rule r
     WHERE r.valid_period @> p_date
       AND (r.jurisdiction_id IS NULL OR r.jurisdiction_id = p_jurisdiction)
       AND (r.segment IS NULL OR r.segment = p_segment)
     ORDER BY (r.jurisdiction_id IS NOT NULL) DESC, (r.segment IS NOT NULL) DESC
     LIMIT 1;
$$;

-- Yeni oran: aynı kapsamdaki süresiz kural başlangıç gününde kapanır, yeni kural o günden süresiz geçerli olur.
-- Eski işlemler kendi kural kimliğini taşıdığı için değişmez.
CREATE FUNCTION fn_fx_spread_rule_set(p_jurisdiction BIGINT, p_segment TEXT, p_rate NUMERIC, p_from DATE, p_actor BIGINT)
RETURNS BIGINT LANGUAGE plpgsql SET search_path = magfi, public AS $$
DECLARE v_seg TEXT := nullif(upper(trim(p_segment)), ''); v_id BIGINT;
BEGIN
    IF NOT EXISTS (SELECT 1 FROM crm_account WHERE crm_account_id = p_actor AND role IN ('FINANCE','PLATFORM_ADMIN')) THEN
        RAISE EXCEPTION 'Makas kuralını yalnız finans veya yönetici tanımlar' USING ERRCODE = '42501';
    END IF;
    IF p_rate IS NULL OR p_rate < 0 OR p_rate >= 0.1 THEN
        RAISE EXCEPTION 'Makas %% 0 ile %% 10 arasında olmalı' USING ERRCODE = 'MG047';
    END IF;
    IF p_from IS NULL OR p_from < current_date THEN
        RAISE EXCEPTION 'Makas geçmiş tarihten başlatılamaz' USING ERRCODE = 'MG047';
    END IF;
    UPDATE fx_spread_rule SET valid_period = daterange(lower(valid_period), p_from)
     WHERE COALESCE(jurisdiction_id, 0) = COALESCE(p_jurisdiction, 0) AND COALESCE(segment, '') = COALESCE(v_seg, '')
       AND upper_inf(valid_period) AND lower(valid_period) < p_from;
    INSERT INTO fx_spread_rule (jurisdiction_id, segment, rate, valid_period, created_by)
    VALUES (p_jurisdiction, v_seg, p_rate, daterange(p_from, NULL), p_actor)
    RETURNING spread_rule_id INTO v_id;
    RETURN v_id;
END $$;

-- Makas gelirini kayda geçirir: dönüşümün yapıldığı para biriminde gelir satırı (kur kimliği yok: dönüşüm hacmini
-- şişirmez) ve fx_ledger'da fonksiyonel para birimine çevrilmiş SPREAD satırı
CREATE FUNCTION fn_fx_spread_book(p_je BIGINT, p_currency CHAR(3), p_amount NUMERIC, p_rule BIGINT,
                                  p_reference_rate NUMERIC, p_customer_rate NUMERIC, p_fx_rate_id BIGINT)
RETURNS VOID LANGUAGE plpgsql SET search_path = magfi, public AS $$
DECLARE je RECORD; v_fc CHAR(3); v_amount_fc NUMERIC; r RECORD;
BEGIN
    IF COALESCE(p_amount, 0) <= 0 THEN RETURN; END IF;
    SELECT * INTO je FROM journal_entry WHERE journal_entry_id = p_je;
    SELECT functional_currency INTO v_fc FROM legal_entity WHERE legal_entity_id = je.legal_entity_id;
    PERFORM fn_line(p_je, fn_sys_account('FX_SPREAD_INCOME', p_currency), p_currency, 0, p_amount, now());
    IF p_currency = v_fc THEN
        v_amount_fc := p_amount;
    ELSE
        SELECT * INTO r FROM fn_fx_rate_at(p_currency, v_fc, now());
        IF r.rate IS NULL THEN RETURN; END IF;   -- gelir defterde; fonksiyonel karşılığı kur gelince raporda
        v_amount_fc := fn_round_money(p_amount * r.rate, v_fc);
    END IF;
    INSERT INTO fx_ledger (legal_entity_id, journal_entry_id, period_month, kind, functional_currency, amount, fx_rate_id,
                           source_currency, source_amount, carrying_rate, settlement_rate, spread_rule_id)
    VALUES (je.legal_entity_id, p_je, date_trunc('month', je.entry_date)::DATE, 'SPREAD', v_fc, v_amount_fc, p_fx_rate_id,
            p_currency, p_amount, round(p_reference_rate, 10), round(p_customer_rate, 10), p_rule);
END $$;

-- Önizleme ve ödeme aynı fonksiyonu kullanır (210'daki tanım; yalnız makas eklendi)
DROP FUNCTION fn_payout_quote(BIGINT, BIGINT, NUMERIC);
CREATE FUNCTION fn_payout_quote(p_campaign BIGINT, p_community BIGINT, p_gross NUMERIC,
    OUT cur CHAR(3), OUT local_cur CHAR(3), OUT commission_rule_id BIGINT, OUT commission_rate NUMERIC,
    OUT commission NUMERIC, OUT tax NUMERIC, OUT net_commission NUMERIC,
    OUT share_gross NUMERIC, OUT withholding NUMERIC, OUT share NUMERIC, OUT taxes JSONB,
    OUT fx_rate_id BIGINT, OUT fx_rate NUMERIC, OUT share_local NUMERIC,
    OUT spread_rule_id BIGINT, OUT spread_rate NUMERIC, OUT customer_rate NUMERIC, OUT spread_local NUMERIC)
LANGUAGE plpgsql SET search_path = magfi, public AS $$
#variable_conflict use_column
DECLARE
    v_c RECORD; v_cm RECORD; v_owner RECORD; v_cr RECORD; r tax_rule; v_rules tax_rule[];
    v_today DATE := fn_entity_today(fn_default_entity()); v_net NUMERIC; v_base NUMERIC; v_tax NUMERIC;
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
        commission := fn_round_money(p_gross * v_cr.rate, cur);
    END IF;

    v_rules := ARRAY(SELECT t FROM fn_applicable_taxes(v_owner.crm_account_id, v_cm.country_id, v_today) t);
    -- Komisyonun içindeki vergiler aynı net tutar üzerinden hesaplanır: net = komisyon ÷ (1 + oranlar toplamı)
    SELECT commission / (1 + COALESCE(sum(t.rate), 0)) INTO v_net FROM unnest(v_rules) t WHERE t.tax_type <> 'WHT';
    SELECT COALESCE(sum(fn_round_money(v_net * t.rate, cur)), 0) INTO tax FROM unnest(v_rules) t WHERE t.tax_type <> 'WHT';
    net_commission := commission - tax;
    share_gross := p_gross - commission;
    withholding := 0;
    taxes := '[]'::jsonb;
    FOREACH r IN ARRAY v_rules LOOP
        IF r.tax_type = 'WHT' THEN
            v_base := share_gross;
            v_tax := fn_round_money(share_gross * r.rate, cur);
            withholding := withholding + v_tax;
        ELSE
            CONTINUE WHEN commission = 0;
            v_base := net_commission;
            v_tax := fn_round_money(v_net * r.rate, cur);
        END IF;
        taxes := taxes || jsonb_build_object('tax_rule_id', r.tax_rule_id, 'tax_type', r.tax_type, 'base', v_base, 'rate', r.rate,
                                             'amount', v_tax, 'liable_party', r.liable_party, 'reason_code', r.reason_code);
    END LOOP;
    share := share_gross - withholding;

    -- topluluk para birimine dönüşüm (FR-15–17)
    IF v_cm.currency_code <> v_c.currency_code THEN
        SELECT r.rate_id, r.rate INTO fx_rate_id, fx_rate FROM fn_fx_rate(v_c.currency_code, v_cm.currency_code) r;
        -- FR-19: referans kurun üzerine makas; topluluk sahibi müşteri kuruyla alır, fark kambiyo geliridir
        SELECT s.spread_rule_id, s.rate INTO spread_rule_id, spread_rate FROM fn_fx_spread(v_cm.country_id, v_owner.segment, v_today) s;
        spread_rate := COALESCE(spread_rate, 0);
        customer_rate := round(fx_rate * (1 - spread_rate), 10);
        share_local := fn_round_money(share * fx_rate * (1 - spread_rate), local_cur);
        spread_local := fn_round_money(share * fx_rate, local_cur) - share_local;
    ELSE
        share_local := share;
        spread_rate := 0;
        spread_local := 0;
    END IF;
END $$;

-- Yayın ödemesi (370'teki tanım; yalnız dönüşüm satırlarına makas eklendi)
CREATE OR REPLACE FUNCTION fn_campaign_payout(p_source TEXT, p_key TEXT, p_campaign BIGINT, p_community BIGINT,
                                              p_gross NUMERIC, p_actor BIGINT) RETURNS BIGINT
LANGUAGE plpgsql SET search_path = magfi, public AS $$
DECLARE
    v_idem RECORD; v_c RECORD; v_e RECORD; v_cm RECORD; v_owner RECORD; v_ow RECORD; q RECORD; x RECORD;
    v_ent BIGINT := fn_default_entity(); v_now TIMESTAMPTZ := now(); v_today DATE;
    v_txn BIGINT; v_je BIGINT; v_series RECORD; v_no BIGINT; v_inv BIGINT; v_issuer BIGINT;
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
    SELECT registration_country_id INTO v_issuer FROM legal_entity WHERE legal_entity_id = v_ent;

    -- komisyon, vergiler, kur ve topluluk payı: önizlemeyle aynı fonksiyon
    SELECT * INTO q FROM fn_payout_quote(p_campaign, p_community, p_gross);
    SELECT * INTO v_ow FROM wallet WHERE wallet_id = fn_open_wallet(v_owner.crm_account_id, v_cm.currency_code) FOR UPDATE;

    INSERT INTO financial_transaction (occurred_at, transaction_type, idempotency_key_id, advertiser_id, community_owner_id,
        community_id, campaign_id, owner_country_id, owner_status, place_of_supply_id, tax_point_date, billing_entity_id,
        payout_entity_id, amount, currency_code, amount_local, local_currency_code, fx_rate_id, commission_rule_id, commission_rate,
        withholding_amount)
    VALUES (v_now, 'PAYOUT', v_idem.key_id, v_c.advertiser_id, v_owner.crm_account_id, p_community, p_campaign,
        v_cm.country_id, v_owner.b2b_status, v_cm.country_id, v_today, v_ent, v_ent, p_gross, v_c.currency_code,
        CASE WHEN q.fx_rate_id IS NOT NULL THEN q.share_local END, CASE WHEN q.fx_rate_id IS NOT NULL THEN v_cm.currency_code END,
        q.fx_rate_id, q.commission_rule_id, q.commission_rate, q.withholding)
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
        VALUES (v_now, v_txn, v_ent, v_cm.country_id, x.tax_rule_id, x.tax_type, 'LINE', v_today, x.base, x.rate, x.amount,
            v_c.currency_code, fn_round_money(x.amount * COALESCE(q.fx_rate, 1), v_cm.currency_code), v_cm.currency_code,
            q.fx_rate_id, x.liable_party, x.reason_code);
    END LOOP;
    IF q.fx_rate_id IS NULL THEN
        PERFORM fn_line(v_je, v_ow.available_account_id, v_c.currency_code, 0, q.share, v_now);
    ELSE
        PERFORM fn_line(v_je, fn_sys_account('FX_CLEARING', v_c.currency_code), v_c.currency_code, 0, q.share, v_now, q.fx_rate_id);
        PERFORM fn_line(v_je, fn_sys_account('FX_CLEARING', v_cm.currency_code), v_cm.currency_code, q.share_local + q.spread_local, 0, v_now, q.fx_rate_id);
        PERFORM fn_line(v_je, v_ow.available_account_id, v_cm.currency_code, 0, q.share_local, v_now, q.fx_rate_id);
        -- FR-19: makas geliri ayrı hesapta ve fx_ledger'da SPREAD satırı
        PERFORM fn_fx_spread_book(v_je, v_cm.currency_code, q.spread_local, q.spread_rule_id, q.fx_rate, q.customer_rate, q.fx_rate_id);
    END IF;

    PERFORM fn_fx_realize(v_je);   -- FR-18 gerçekleşen kur farkı (çapraz kur yoksa satır yazılmaz)

    UPDATE escrow_account SET balance = balance - p_gross WHERE escrow_account_id = v_e.escrow_account_id;
    UPDATE wallet SET available_balance = available_balance + q.share_local WHERE wallet_id = v_ow.wallet_id;

    -- komisyon faturası (FR-43 boşluksuz numara) + e-Fatura outbox (FR-41, FR-67)
    IF q.commission > 0 THEN
        SELECT * INTO v_series FROM invoice_series WHERE legal_entity_id = v_ent AND document_kind = 'INVOICE' ORDER BY invoice_series_id LIMIT 1;
        v_no := fn_next_document_number(v_series.invoice_series_id);
        INSERT INTO invoice (invoice_series_id, invoice_no, invoice_number, legal_entity_id, jurisdiction_id, counterparty_id,
            document_type, direction, issue_date, currency_code, net_amount, tax_amount, gross_amount, residency_region)
        VALUES (v_series.invoice_series_id, v_no, v_series.prefix || to_char(v_today, 'YYYY') || lpad(v_no::text, 9, '0'),
            v_ent, v_issuer, v_owner.crm_account_id, 'INVOICE', 'ISSUED_BY_MAGFI', v_today, v_c.currency_code,
            q.net_commission, q.tax, q.commission, v_owner.residency_region)
        RETURNING invoice_id INTO v_inv;
        INSERT INTO invoice_line (invoice_id, line_no, transaction_id, transaction_occurred_at, description, net_amount, tax_amount)
        VALUES (v_inv, 1, v_txn, v_now, format('Reklam aracılık komisyonu – %s', v_c.title), q.net_commission, q.tax);
        INSERT INTO external_compliance_queue (target_system, reference_type, reference_id, payload_hash, residency_region)
        VALUES ('GIB_EFATURA', 'INVOICE', v_inv, encode(digest('INVOICE:' || v_inv, 'sha256'), 'hex'), 'TR');
    END IF;

    PERFORM fn_notify(v_owner.crm_account_id, 'PAYOUT_RECEIVED',
        jsonb_build_object('amount', q.share_local, 'currency', v_cm.currency_code, 'community', v_cm.title), 'TRANSACTION', v_txn);
    UPDATE idempotency_key SET status = 'COMPLETED', response = jsonb_build_object('transaction_id', v_txn, 'invoice_id', v_inv)
     WHERE idempotency_key_id = v_idem.key_id;
    RETURN v_txn;
END $$;

-- Çekimde hedef para birimi (330'daki tanım; makasla sabitlenir)
CREATE OR REPLACE FUNCTION fn_withdrawal_set_target(p_withdrawal BIGINT, p_target CHAR(3), p_actor BIGINT)
RETURNS NUMERIC LANGUAGE plpgsql SET search_path = magfi, public AS $$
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
        RETURN v.amount;
    END IF;
    SELECT * INTO v_fx FROM fn_fx_rate(v.currency_code, p_target);
    -- FR-19: kur talep anında makasla sabitlenir; makas sahibin ülkesi ve segmentine göre
    SELECT * INTO v_sp FROM fn_fx_spread(v.country_id, v.segment, current_date);
    v_full := fn_round_money(v.amount * v_fx.rate, p_target);
    v_amount := fn_round_money(v.amount * v_fx.rate * (1 - COALESCE(v_sp.rate, 0)), p_target);
    IF v_amount <= 0 THEN RAISE EXCEPTION 'Dönüşen tutar sıfır' USING ERRCODE = 'MG006'; END IF;
    UPDATE withdrawal SET target_currency = p_target, target_amount = v_amount, fx_rate_id = v_fx.rate_id,
           spread_rule_id = v_sp.spread_rule_id, spread_rate = COALESCE(v_sp.rate, 0), spread_amount = v_full - v_amount
     WHERE withdrawal_id = p_withdrawal;
    RETURN v_amount;
END $$;

-- Çekimin ödenmesi (370'teki tanım; makas geliri satırı eklendi)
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
        PERFORM fn_line(v_je, fn_sys_account('FX_CLEARING', v_out_cur), v_out_cur, v_out + v.spread_amount, 0, v_now, v.fx_rate_id);
        PERFORM fn_line(v_je, fn_sys_account('PSP_CLEARING', v_out_cur), v_out_cur, 0, v_out, v_now, v.fx_rate_id);
        -- FR-19: çekimdeki makas geliri
        PERFORM fn_fx_spread_book(v_je, v_out_cur, v.spread_amount, v.spread_rule_id,
                                  (SELECT rate FROM fx_rate WHERE fx_rate_id = v.fx_rate_id), v.target_amount / v.amount, v.fx_rate_id);
    ELSE
        PERFORM fn_line(v_je, fn_sys_account('PSP_CLEARING', v.currency_code), v.currency_code, 0, v.amount, v_now);
    END IF;
    IF v_conv THEN PERFORM fn_fx_realize(v_je); END IF;   -- FR-18 gerçekleşen kur farkı
    UPDATE wallet SET held_balance = held_balance - v.amount WHERE wallet_id = v_w.wallet_id;
    PERFORM fn_notify(v_w.crm_account_id, 'WITHDRAWAL_STATUS', jsonb_build_object('amount', v_out, 'currency', v_out_cur, 'status', 'COMPLETED'), 'WITHDRAWAL', p_withdrawal);
    RETURN v_txn;
END $$;

-- Kambiyo sonucu: makas geliri ayrı sütun (gerçekleşen/gerçekleşmemiş kur farkına karışmaz)
CREATE OR REPLACE VIEW v_fx_result AS
WITH realized AS (
    SELECT period_month, legal_entity_id, functional_currency, sum(amount) AS realized, count(*) FILTER (WHERE amount > 0
           AND reverses_fx_ledger_id IS NULL) AS gains, count(*) FILTER (WHERE amount < 0 AND reverses_fx_ledger_id IS NULL) AS losses
      FROM fx_ledger WHERE kind = 'REALIZED' GROUP BY 1, 2, 3
), unrealized AS (
    SELECT period_month, legal_entity_id, functional_currency, sum(fx_difference) AS unrealized
      FROM v_fx_difference GROUP BY 1, 2, 3
), spread AS (
    SELECT period_month, legal_entity_id, functional_currency, sum(amount) AS spread
      FROM fx_ledger WHERE kind = 'SPREAD' GROUP BY 1, 2, 3
), keys AS (
    SELECT period_month, legal_entity_id, functional_currency FROM realized
    UNION SELECT period_month, legal_entity_id, functional_currency FROM unrealized
    UNION SELECT period_month, legal_entity_id, functional_currency FROM spread
)
SELECT k.period_month, k.legal_entity_id, k.functional_currency,
       COALESCE(r.realized, 0) AS realized, COALESCE(r.gains, 0) AS gains, COALESCE(r.losses, 0) AS losses,
       u.unrealized, COALESCE(r.realized, 0) + COALESCE(u.unrealized, 0) AS total,
       COALESCE(s.spread, 0) AS spread
  FROM keys k
  LEFT JOIN realized r USING (period_month, legal_entity_id, functional_currency)
  LEFT JOIN unrealized u USING (period_month, legal_entity_id, functional_currency)
  LEFT JOIN spread s USING (period_month, legal_entity_id, functional_currency);

INSERT INTO error_code (sqlstate, name, category, http_status, is_retryable, message_tr, message_en) VALUES
 ('MG047','SPREAD_INVALID','VALIDATION',422,FALSE,
  'Makas oranı %0 ile %10 arasında olmalı ve bugünden ya da ileri bir tarihten başlamalı.',
  'The spread must be between 0% and 10% and start today or later.');

GRANT SELECT ON fx_spread_rule TO magfi_app, magfi_auditor, magfi_reporting;
GRANT INSERT, UPDATE (valid_period) ON fx_spread_rule TO magfi_app;
GRANT UPDATE (spread_rule_id, spread_rate, spread_amount) ON withdrawal TO magfi_app;
GRANT SELECT ON v_fx_result TO magfi_app, magfi_auditor, magfi_reporting;
GRANT EXECUTE ON FUNCTION fn_payout_quote(BIGINT, BIGINT, NUMERIC), fn_fx_spread(BIGINT, TEXT, DATE),
                          fn_fx_spread_rule_set(BIGINT, TEXT, NUMERIC, DATE, BIGINT),
                          fn_fx_spread_book(BIGINT, CHAR, NUMERIC, BIGINT, NUMERIC, NUMERIC, BIGINT) TO magfi_app;
