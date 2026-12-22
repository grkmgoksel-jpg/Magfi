-- =====================================================================
-- 415 · Hakediş bekleme süresi, itiraz ve geri alma (FR-54, S25(a))
--   · Bekleme süresi yargı alanı ve/veya segment bazında, geçerlilik tarihli veridir (payout_hold_rule).
--     En özel kural seçilir: ülke + segment > ülke > segment > genel. Kural yoksa süre 0: hakediş doğrudan kullanılabilir.
--   · Süre > 0 ise yayın ödemesi topluluk sahibinin BLOKE bakiyesine yazılır ve payout_hold'da izlenir.
--   · Süre içinde itiraz (geçersiz trafik, kampanya iptali …) hakedişi kısmen ya da tamamen geri alır:
--     ters yönlü yeni yevmiye kaydı (bloke → kampanya emaneti) ve değiştirilemez payout_dispute satırı, gerekçesiyle.
--     Para birimi farklıysa emanete ödemedeki dönüşümle orantılı tutar döner (aynı kur; yeni kur farkı doğmaz).
--   · Süresi dolan hakediş fn_payout_release_due ile kullanılabilir bakiyeye geçer (bildirim işçisi saatte bir çağırır).
--   · Komisyon, vergi ve stopaj itirazla değişmez; yalnız topluluk sahibinin payı geri alınır (README 9).
-- =====================================================================
SET search_path = magfi, public;

CREATE TABLE payout_hold_rule (
    hold_rule_id     BIGINT      GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    jurisdiction_id  BIGINT      REFERENCES jurisdiction(jurisdiction_id),   -- NULL: bütün ülkeler
    segment          TEXT,                                                    -- NULL: bütün segmentler
    hold_days        INT         NOT NULL CHECK (hold_days BETWEEN 0 AND 180),
    valid_period     DATERANGE   NOT NULL CHECK (NOT isempty(valid_period)),
    created_by       BIGINT      REFERENCES crm_account(crm_account_id),
    created_at       TIMESTAMPTZ NOT NULL DEFAULT now(),
    CONSTRAINT payout_hold_no_overlap EXCLUDE USING gist (
        (COALESCE(jurisdiction_id, 0)) WITH =, (COALESCE(segment, '')) WITH =, valid_period WITH &&)
);
CREATE TRIGGER payout_hold_rule_audit AFTER INSERT OR UPDATE OR DELETE ON payout_hold_rule
    FOR EACH ROW EXECUTE FUNCTION fn_audit_row('hold_rule_id');

CREATE TABLE payout_hold (
    payout_hold_id   BIGINT        GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    transaction_id   BIGINT        NOT NULL UNIQUE,
    journal_entry_id BIGINT        NOT NULL REFERENCES journal_entry(journal_entry_id),
    wallet_id        BIGINT        NOT NULL REFERENCES wallet(wallet_id),
    crm_account_id   BIGINT        NOT NULL REFERENCES crm_account(crm_account_id),
    campaign_id      BIGINT        NOT NULL REFERENCES campaign(campaign_id),
    community_id     BIGINT        NOT NULL REFERENCES community(community_id),
    hold_rule_id     BIGINT        NOT NULL REFERENCES payout_hold_rule(hold_rule_id),
    amount           NUMERIC(19,4) NOT NULL CHECK (amount > 0),          -- sahibin para biriminde
    currency_code    CHAR(3)       NOT NULL REFERENCES currency(currency_code),
    escrow_amount    NUMERIC(19,4) NOT NULL CHECK (escrow_amount > 0),   -- aynı payın kampanya para birimindeki karşılığı
    escrow_currency  CHAR(3)       NOT NULL REFERENCES currency(currency_code),
    fx_rate_id       BIGINT        REFERENCES fx_rate(fx_rate_id),
    remaining        NUMERIC(19,4) NOT NULL CHECK (remaining >= 0),
    held_at          TIMESTAMPTZ   NOT NULL DEFAULT now(),
    release_at       TIMESTAMPTZ   NOT NULL,
    status           TEXT          NOT NULL DEFAULT 'HELD' CHECK (status IN ('HELD','RELEASED','REVERSED')),
    released_at      TIMESTAMPTZ,
    release_entry_id BIGINT        REFERENCES journal_entry(journal_entry_id),
    CONSTRAINT payout_hold_remaining CHECK (remaining <= amount),
    CONSTRAINT payout_hold_closed CHECK ((status = 'HELD') = (released_at IS NULL)
                                         AND (status <> 'REVERSED' OR remaining = 0))
);
CREATE INDEX payout_hold_due ON payout_hold (release_at) WHERE status = 'HELD';
CREATE INDEX payout_hold_owner ON payout_hold (crm_account_id, status);

-- İtirazlar değiştirilemez; her biri kendi ters yönlü yevmiye kaydını taşır
CREATE TABLE payout_dispute (
    payout_dispute_id BIGINT        GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    payout_hold_id    BIGINT        NOT NULL REFERENCES payout_hold(payout_hold_id),
    amount            NUMERIC(19,4) NOT NULL CHECK (amount > 0),
    escrow_amount     NUMERIC(19,4) NOT NULL CHECK (escrow_amount > 0),
    reason_code       TEXT          NOT NULL CHECK (reason_code IN ('INVALID_TRAFFIC','CAMPAIGN_CANCELLED','OTHER')),
    reason_text       TEXT          NOT NULL CHECK (length(btrim(reason_text)) >= 10),
    journal_entry_id  BIGINT        NOT NULL UNIQUE REFERENCES journal_entry(journal_entry_id),
    created_by        BIGINT        NOT NULL REFERENCES crm_account(crm_account_id),
    created_at        TIMESTAMPTZ   NOT NULL DEFAULT now()
);
CREATE TRIGGER payout_dispute_append_only BEFORE UPDATE OR DELETE ON payout_dispute
    FOR EACH ROW EXECUTE FUNCTION fn_append_only();
CREATE TRIGGER payout_dispute_no_truncate BEFORE TRUNCATE ON payout_dispute
    FOR EACH STATEMENT EXECUTE FUNCTION fn_append_only();

-- Geçerli bekleme kuralı: en özel kural
CREATE FUNCTION fn_payout_hold_rule(p_jurisdiction BIGINT, p_segment TEXT, p_date DATE)
RETURNS TABLE (hold_rule_id BIGINT, hold_days INT)
LANGUAGE sql STABLE SET search_path = magfi, public AS $$
    SELECT r.hold_rule_id, r.hold_days FROM payout_hold_rule r
     WHERE r.valid_period @> p_date
       AND (r.jurisdiction_id IS NULL OR r.jurisdiction_id = p_jurisdiction)
       AND (r.segment IS NULL OR r.segment = p_segment)
     ORDER BY (r.jurisdiction_id IS NOT NULL) DESC, (r.segment IS NOT NULL) DESC
     LIMIT 1;
$$;

-- Yeni süre: aynı kapsamdaki süresiz kural başlangıç gününde kapanır; bekleyen hakedişlerin tarihi değişmez
CREATE FUNCTION fn_payout_hold_rule_set(p_jurisdiction BIGINT, p_segment TEXT, p_days INT, p_from DATE, p_actor BIGINT)
RETURNS BIGINT LANGUAGE plpgsql SET search_path = magfi, public AS $$
DECLARE v_seg TEXT := nullif(upper(trim(p_segment)), ''); v_id BIGINT;
BEGIN
    IF NOT EXISTS (SELECT 1 FROM crm_account WHERE crm_account_id = p_actor AND role IN ('FINANCE','PLATFORM_ADMIN')) THEN
        RAISE EXCEPTION 'Bekleme süresini yalnız finans veya yönetici tanımlar' USING ERRCODE = '42501';
    END IF;
    IF p_days IS NULL OR p_days < 0 OR p_days > 180 OR p_from IS NULL OR p_from < current_date THEN
        RAISE EXCEPTION 'Bekleme süresi 0–180 gün olmalı ve bugünden başlamalı' USING ERRCODE = 'MG048';
    END IF;
    UPDATE payout_hold_rule SET valid_period = daterange(lower(valid_period), p_from)
     WHERE COALESCE(jurisdiction_id, 0) = COALESCE(p_jurisdiction, 0) AND COALESCE(segment, '') = COALESCE(v_seg, '')
       AND upper_inf(valid_period) AND lower(valid_period) < p_from;
    INSERT INTO payout_hold_rule (jurisdiction_id, segment, hold_days, valid_period, created_by)
    VALUES (p_jurisdiction, v_seg, p_days, daterange(p_from, NULL), p_actor)
    RETURNING hold_rule_id INTO v_id;
    RETURN v_id;
END $$;

-- Yayın ödemesi (410'daki tanım; hakedişin yazıldığı hesap ve bekleme kaydı eklendi; sahibin o para biriminde
-- cüzdanı yoksa ödeme NULL hesapla düşüyordu, cüzdan artık önce açılıp sonra okunur)
CREATE OR REPLACE FUNCTION fn_campaign_payout(p_source TEXT, p_key TEXT, p_campaign BIGINT, p_community BIGINT,
                                              p_gross NUMERIC, p_actor BIGINT) RETURNS BIGINT
LANGUAGE plpgsql SET search_path = magfi, public AS $$
DECLARE
    v_idem RECORD; v_c RECORD; v_e RECORD; v_cm RECORD; v_owner RECORD; v_ow RECORD; q RECORD; x RECORD;
    v_ent BIGINT := fn_default_entity(); v_now TIMESTAMPTZ := now(); v_today DATE;
    v_txn BIGINT; v_je BIGINT; v_series RECORD; v_no BIGINT; v_inv BIGINT; v_issuer BIGINT;
    v_hold RECORD; v_dest BIGINT;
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
    -- Cüzdan önce açılır, sonra okunur: fn_open_wallet WHERE içinde çağrılınca yeni açılan cüzdan aynı sorguda görünmez
    v_dest := fn_open_wallet(v_owner.crm_account_id, v_cm.currency_code);
    SELECT * INTO v_ow FROM wallet WHERE wallet_id = v_dest FOR UPDATE;
    -- FR-54: bekleme süresi varsa hakediş bloke bakiyeye yazılır
    SELECT * INTO v_hold FROM fn_payout_hold_rule(v_cm.country_id, v_owner.segment, v_today);
    v_dest := CASE WHEN COALESCE(v_hold.hold_days, 0) > 0 THEN v_ow.held_account_id ELSE v_ow.available_account_id END;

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

-- Süresi dolan (ya da yetkilinin erken serbest bıraktığı) hakedişin kalanı kullanılabilir bakiyeye geçer
CREATE FUNCTION fn_payout_release(p_hold BIGINT, p_actor BIGINT DEFAULT NULL) RETURNS BIGINT
LANGUAGE plpgsql SET search_path = magfi, public AS $$
DECLARE h RECORD; w RECORD; v_je BIGINT; v_ent BIGINT := fn_default_entity(); v_now TIMESTAMPTZ := now();
BEGIN
    SELECT * INTO h FROM payout_hold WHERE payout_hold_id = p_hold FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'Hakediş bulunamadı' USING ERRCODE = 'P0002'; END IF;
    IF h.status <> 'HELD' THEN RAISE EXCEPTION 'Hakediş beklemede değil' USING ERRCODE = 'MG049'; END IF;
    IF h.release_at > v_now AND NOT EXISTS (SELECT 1 FROM crm_account WHERE crm_account_id = p_actor
                                                AND role IN ('FINANCE','PLATFORM_ADMIN')) THEN
        RAISE EXCEPTION 'Bekleme süresi dolmadı' USING ERRCODE = 'MG049';
    END IF;
    SELECT * INTO w FROM wallet WHERE wallet_id = h.wallet_id FOR UPDATE;
    INSERT INTO journal_entry (legal_entity_id, entry_date, entry_type, description, created_by)
    VALUES (v_ent, fn_entity_today(v_ent), 'PAYOUT', format('Hakediş #%s bekleme süresi doldu: serbest bırakıldı', p_hold), p_actor)
    RETURNING journal_entry_id INTO v_je;
    PERFORM fn_line(v_je, w.held_account_id, h.currency_code, h.remaining, 0, v_now);
    PERFORM fn_line(v_je, w.available_account_id, h.currency_code, 0, h.remaining, v_now);
    PERFORM fn_apply_entry_to_balances(v_je);
    UPDATE payout_hold SET status = 'RELEASED', released_at = v_now, release_entry_id = v_je WHERE payout_hold_id = p_hold;
    RETURN v_je;
END $$;

CREATE FUNCTION fn_payout_release_due() RETURNS INT LANGUAGE plpgsql SET search_path = magfi, public AS $$
DECLARE r RECORD; v_n INT := 0;
BEGIN
    FOR r IN SELECT payout_hold_id FROM payout_hold WHERE status = 'HELD' AND release_at <= now()
              ORDER BY release_at FOR UPDATE SKIP LOCKED LOOP
        PERFORM fn_payout_release(r.payout_hold_id, NULL);
        v_n := v_n + 1;
    END LOOP;
    RETURN v_n;
END $$;

-- İtiraz: bekleme süresi içinde, kalan tutarı aşmadan, gerekçeyle. Ters yönlü kayıt: sahibin blokesi → kampanya emaneti
CREATE FUNCTION fn_payout_dispute(p_hold BIGINT, p_amount NUMERIC, p_reason_code TEXT, p_reason TEXT, p_actor BIGINT)
RETURNS BIGINT LANGUAGE plpgsql SET search_path = magfi, public AS $$
DECLARE h RECORD; w RECORD; e RECORD; v_back NUMERIC; v_je BIGINT; v_id BIGINT; v_ent BIGINT := fn_default_entity();
        v_now TIMESTAMPTZ := now();
BEGIN
    SELECT * INTO h FROM payout_hold WHERE payout_hold_id = p_hold FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'Hakediş bulunamadı' USING ERRCODE = 'P0002'; END IF;
    IF NOT EXISTS (SELECT 1 FROM crm_account WHERE crm_account_id = p_actor AND role IN ('FINANCE','PLATFORM_ADMIN'))
       AND NOT EXISTS (SELECT 1 FROM campaign WHERE campaign_id = h.campaign_id AND advertiser_id = p_actor) THEN
        RAISE EXCEPTION 'Bu hakedişe itiraz edemezsiniz' USING ERRCODE = 'MG018';
    END IF;
    IF h.status <> 'HELD' OR h.release_at <= v_now THEN
        RAISE EXCEPTION 'İtiraz süresi geçti' USING ERRCODE = 'MG049';
    END IF;
    IF p_amount IS NULL OR p_amount <= 0 OR p_amount > h.remaining THEN
        RAISE EXCEPTION 'İtiraz tutarı bekleyen hakedişi aşıyor: % > %', p_amount, h.remaining USING ERRCODE = 'MG049';
    END IF;
    -- emanete dönen tutar ödemedeki dönüşümle orantılı; kalanın tamamı geri alınırsa yuvarlama artığı bırakılmaz
    IF p_amount = h.remaining THEN
        v_back := h.escrow_amount - COALESCE((SELECT sum(escrow_amount) FROM payout_dispute WHERE payout_hold_id = p_hold), 0);
    ELSE
        v_back := fn_round_money(p_amount * h.escrow_amount / h.amount, h.escrow_currency);
    END IF;
    SELECT * INTO w FROM wallet WHERE wallet_id = h.wallet_id FOR UPDATE;
    SELECT * INTO e FROM escrow_account WHERE campaign_id = h.campaign_id FOR UPDATE;
    INSERT INTO journal_entry (legal_entity_id, entry_date, entry_type, description, source_transaction_id, created_by)
    VALUES (v_ent, fn_entity_today(v_ent), 'PAYOUT',
            format('Hakediş #%s itirazla geri alındı (%s): %s', p_hold, p_reason_code, left(btrim(p_reason), 200)),
            NULL, p_actor)
    RETURNING journal_entry_id INTO v_je;
    PERFORM fn_line(v_je, w.held_account_id, h.currency_code, p_amount, 0, v_now, h.fx_rate_id);
    IF h.currency_code = h.escrow_currency THEN
        PERFORM fn_line(v_je, e.account_id, h.escrow_currency, 0, p_amount, v_now);
    ELSE
        PERFORM fn_line(v_je, fn_sys_account('FX_CLEARING', h.currency_code), h.currency_code, 0, p_amount, v_now, h.fx_rate_id);
        PERFORM fn_line(v_je, fn_sys_account('FX_CLEARING', h.escrow_currency), h.escrow_currency, v_back, 0, v_now, h.fx_rate_id);
        PERFORM fn_line(v_je, e.account_id, h.escrow_currency, 0, v_back, v_now, h.fx_rate_id);
    END IF;
    PERFORM fn_apply_entry_to_balances(v_je);
    INSERT INTO payout_dispute (payout_hold_id, amount, escrow_amount, reason_code, reason_text, journal_entry_id, created_by)
    VALUES (p_hold, p_amount, CASE WHEN h.currency_code = h.escrow_currency THEN p_amount ELSE v_back END,
            p_reason_code, btrim(p_reason), v_je, p_actor)
    RETURNING payout_dispute_id INTO v_id;
    UPDATE payout_hold SET remaining = remaining - p_amount,
           status = CASE WHEN remaining - p_amount = 0 THEN 'REVERSED' ELSE status END,
           released_at = CASE WHEN remaining - p_amount = 0 THEN v_now END
     WHERE payout_hold_id = p_hold;
    RETURN v_id;
END $$;

-- Topluluk sahibi ve finans için bekleyen hakedişler
CREATE VIEW v_payout_hold AS
SELECT h.*, cm.title AS community_title, c.title AS campaign_title, a.display_name AS owner_name,
       (SELECT COALESCE(sum(d.amount), 0) FROM payout_dispute d WHERE d.payout_hold_id = h.payout_hold_id) AS disputed,
       (h.status = 'HELD' AND h.release_at > now()) AS disputable
  FROM payout_hold h
  JOIN community cm USING (community_id)
  JOIN campaign c USING (campaign_id)
  JOIN crm_account a ON a.crm_account_id = h.crm_account_id;

INSERT INTO error_code (sqlstate, name, category, http_status, is_retryable, message_tr, message_en) VALUES
 ('MG048','PAYOUT_HOLD_INVALID','VALIDATION',422,FALSE,
  'Bekleme süresi 0 ile 180 gün arasında olmalı ve bugünden ya da ileri bir tarihten başlamalı.',
  'The holding period must be between 0 and 180 days and start today or later.'),
 ('MG049','PAYOUT_DISPUTE_NOT_ALLOWED','BUSINESS',409,FALSE,
  'Bu hakediş için işlem yapılamaz: bekleme süresi geçmiş ya da tutar bekleyen hakedişi aşıyor.',
  'This payout cannot be changed: the holding period is over or the amount exceeds what is still held.');

GRANT SELECT ON payout_hold_rule, payout_hold, payout_dispute, v_payout_hold TO magfi_app, magfi_auditor, magfi_reporting;
GRANT INSERT, UPDATE (valid_period) ON payout_hold_rule TO magfi_app;
GRANT INSERT, UPDATE (remaining, status, released_at, release_entry_id) ON payout_hold TO magfi_app;
GRANT INSERT ON payout_dispute TO magfi_app;
GRANT EXECUTE ON FUNCTION fn_payout_hold_rule(BIGINT, TEXT, DATE), fn_payout_hold_rule_set(BIGINT, TEXT, INT, DATE, BIGINT),
                          fn_payout_release(BIGINT, BIGINT), fn_payout_release_due(),
                          fn_payout_dispute(BIGINT, NUMERIC, TEXT, TEXT, BIGINT), fn_campaign_payout(TEXT, TEXT, BIGINT, BIGINT, NUMERIC, BIGINT)
   TO magfi_app;
