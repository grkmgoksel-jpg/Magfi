-- =====================================================================
-- 370 · Gerçekleşen kur farkı (FR-18, DR-13)
--   Çapraz kurlu yayın ödemesinde ve çekimde kaynak para biriminin "taşıma kuru" ile dönüşüm anındaki kur arasındaki
--   fark, tüzel kişiliğin fonksiyonel para biriminde hesaplanır ve ana işlemden ayrı bir muhasebe kalemi olarak yazılır:
--     kâr:   B FX_REVALUATION / A FX_GAIN_LOSS      zarar: B FX_GAIN_LOSS / A FX_REVALUATION
--   Satırlar dönüşüm kaydının kendisine eklenir (journal_entry bağı), kendi içinde dengelidir ve FX_CLEARING'e
--   dokunmaz; bu yüzden açık pozisyonu güncel kurla değerleyen v_fx_difference (gerçekleşmemiş fark) değişmez.
--   Taşıma kuru: paranın cüzdana girdiği tarihlerdeki kurların tutarla ağırlıklı ortalaması
--     · yayın ödemesi → reklamverenin kampanya para birimindeki cüzdanına giren tutarlar (yükleme tarihleri)
--     · çekim          → topluluk sahibinin cüzdanına giren tutarlar (kazancın geldiği tarihler)
--   Kaynak para birimi fonksiyonel para birimiyse fark yoktur. Kuru bulunamayan bacak için kayıt yazılmaz (rapordaki gibi).
--   Ters kayıtta (sp_reverse_journal_entry) satırlar zaten ters çevrilir; fx_ledger'a da eksi işaretli kayıt düşülür.
-- =====================================================================
SET search_path = magfi, public;

ALTER TABLE account DROP CONSTRAINT account_account_type_check;
ALTER TABLE account ADD CONSTRAINT account_account_type_check CHECK (account_type IN (
    'WALLET_AVAILABLE','WALLET_HELD','WALLET_RECEIVABLE','ESCROW',
    'COMMISSION_INCOME','FX_SPREAD_INCOME','FEE_INCOME','FEE_EXPENSE',
    'TAX_PAYABLE','TAX_RECEIVABLE','FX_GAIN_LOSS','FX_CLEARING','ROUNDING',
    'CASH','PSP_CLEARING','WRITE_OFF','PROMOTION_EXPENSE',
    'FX_REVALUATION'));   -- yabancı para pozisyonlarının fonksiyonel para birimindeki değer düzeltmesi

-- DR-13'ün istediği alanlara ek olarak farkın nasıl hesaplandığı da saklanır (denetlenebilir)
ALTER TABLE fx_ledger
    ADD COLUMN source_currency CHAR(3)       REFERENCES currency(currency_code),
    ADD COLUMN source_amount   NUMERIC(19,4),
    ADD COLUMN carrying_rate   NUMERIC(20,10),
    ADD COLUMN settlement_rate NUMERIC(20,10),
    ADD COLUMN reverses_fx_ledger_id BIGINT REFERENCES fx_ledger(fx_ledger_id),
    ADD COLUMN recorded_at     TIMESTAMPTZ   NOT NULL DEFAULT now();
CREATE INDEX fx_ledger_period_ix ON fx_ledger (legal_entity_id, period_month, kind);
CREATE INDEX fx_ledger_entry_ix ON fx_ledger (journal_entry_id);
GRANT SELECT, INSERT ON fx_ledger TO magfi_app;
GRANT SELECT ON fx_ledger TO magfi_auditor, magfi_reporting;

CREATE OR REPLACE FUNCTION fn_sys_account(p_type TEXT, p_currency CHAR(3)) RETURNS BIGINT LANGUAGE plpgsql AS $$
DECLARE v_id BIGINT; v_code TEXT := 'SYS-' || p_type || '-' || p_currency;
BEGIN
    SELECT account_id INTO v_id FROM account WHERE account_code = v_code;
    IF v_id IS NULL THEN
        INSERT INTO account (account_code, account_type, normal_side, owner_legal_entity_id, currency_code)
        VALUES (v_code, p_type,
                CASE WHEN p_type IN ('CASH','PSP_CLEARING','TAX_RECEIVABLE','FEE_EXPENSE','PROMOTION_EXPENSE','WRITE_OFF','FX_REVALUATION')
                     THEN 'DEBIT' ELSE 'CREDIT' END,
                fn_default_entity(), p_currency)
        ON CONFLICT (account_code) DO NOTHING
        RETURNING account_id INTO v_id;
        IF v_id IS NULL THEN SELECT account_id INTO v_id FROM account WHERE account_code = v_code; END IF;
    END IF;
    RETURN v_id;
END $$;

-- Verilen andaki kur: o ana kadar yayımlanmış en son kabul edilmiş alış kuru (fn_fx_rate ve v_fx_difference gibi).
-- O tarihten önce hiç kur yoksa ilk kur alınır (demo verisinde yüklemeler ilk kur çekiminden önce olabilir).
CREATE FUNCTION fn_fx_rate_at(p_base CHAR(3), p_quote CHAR(3), p_at TIMESTAMPTZ, OUT rate_id BIGINT, OUT rate NUMERIC)
LANGUAGE sql STABLE SET search_path = magfi, public AS $$
    SELECT fx_rate_id, rate FROM fx_rate
     WHERE base_currency = p_base AND quote_currency = p_quote AND rate_type = 'BUY' AND review_status = 'ACCEPTED'
     ORDER BY (valid_from <= p_at) DESC,
              CASE WHEN valid_from <= p_at THEN valid_from END DESC NULLS LAST, valid_from
     LIMIT 1
$$;

-- Hesaba (cüzdan) giren tutarların fonksiyonel para birimindeki ağırlıklı ortalama kuru; p_exclude_je hariç
CREATE FUNCTION fn_fx_carrying_rate(p_account BIGINT, p_functional CHAR(3), p_exclude_je BIGINT DEFAULT NULL)
RETURNS NUMERIC LANGUAGE sql STABLE SET search_path = magfi, public AS $$
    SELECT CASE WHEN sum(l.credit) > 0 THEN sum(l.credit * r.rate) / sum(l.credit) END
      FROM ledger_line l
      JOIN account a USING (account_id)
      CROSS JOIN LATERAL fn_fx_rate_at(a.currency_code, p_functional, l.posted_at) r
     WHERE l.account_id = p_account AND l.credit > 0 AND r.rate IS NOT NULL
       AND l.journal_entry_id IS DISTINCT FROM p_exclude_je
$$;

-- Dönüşüm kaydındaki her kaynak bacak (FX_CLEARING alacağı) için gerçekleşen farkı hesaplar ve yazar.
-- Dönen değer: yazılan fx_ledger satırı sayısı.
CREATE FUNCTION fn_fx_realize(p_je BIGINT) RETURNS INT LANGUAGE plpgsql SET search_path = magfi, public AS $$
DECLARE je RECORD; v_fc CHAR(3); s RECORD; v_src RECORD; v_carry_acc BIGINT; v_carry NUMERIC; r RECORD;
        v_diff NUMERIC; v_now TIMESTAMPTZ := now(); v_n INT := 0;
BEGIN
    SELECT * INTO je FROM journal_entry WHERE journal_entry_id = p_je;
    SELECT functional_currency INTO v_fc FROM legal_entity WHERE legal_entity_id = je.legal_entity_id;
    FOR s IN SELECT l.currency_code, sum(l.credit) AS amount
               FROM ledger_line l JOIN account a USING (account_id)
              WHERE l.journal_entry_id = p_je AND a.account_type = 'FX_CLEARING' AND l.credit > 0
              GROUP BY 1 LOOP
        CONTINUE WHEN s.currency_code = v_fc;
        -- paranın geldiği hesap: aynı kayıtta aynı para biriminde borçlanan emanet ya da bloke cüzdan
        SELECT a.account_id, a.account_type INTO v_src
          FROM ledger_line l JOIN account a USING (account_id)
         WHERE l.journal_entry_id = p_je AND l.currency_code = s.currency_code AND l.debit > 0
           AND a.account_type IN ('ESCROW','WALLET_HELD','WALLET_AVAILABLE')
         ORDER BY l.line_no LIMIT 1;
        CONTINUE WHEN NOT FOUND;
        v_carry_acc := CASE v_src.account_type
            WHEN 'ESCROW' THEN (SELECT w.available_account_id FROM escrow_account e JOIN campaign c USING (campaign_id)
                                  JOIN wallet w ON w.crm_account_id = c.advertiser_id AND w.currency_code = e.currency_code
                                 WHERE e.account_id = v_src.account_id)
            WHEN 'WALLET_HELD' THEN (SELECT available_account_id FROM wallet WHERE held_account_id = v_src.account_id)
            ELSE v_src.account_id END;
        v_carry := fn_fx_carrying_rate(v_carry_acc, v_fc, p_je);
        SELECT * INTO r FROM fn_fx_rate_at(s.currency_code, v_fc, v_now);
        CONTINUE WHEN v_carry IS NULL OR r.rate IS NULL;
        v_diff := fn_round_money(s.amount * (r.rate - v_carry), v_fc);
        CONTINUE WHEN v_diff = 0;
        IF v_diff > 0 THEN
            PERFORM fn_line(p_je, fn_sys_account('FX_REVALUATION', v_fc), v_fc, v_diff, 0, v_now);
            PERFORM fn_line(p_je, fn_sys_account('FX_GAIN_LOSS', v_fc), v_fc, 0, v_diff, v_now);
        ELSE
            PERFORM fn_line(p_je, fn_sys_account('FX_GAIN_LOSS', v_fc), v_fc, -v_diff, 0, v_now);
            PERFORM fn_line(p_je, fn_sys_account('FX_REVALUATION', v_fc), v_fc, 0, -v_diff, v_now);
        END IF;
        INSERT INTO fx_ledger (legal_entity_id, journal_entry_id, period_month, kind, functional_currency, amount, fx_rate_id,
                               source_currency, source_amount, carrying_rate, settlement_rate)
        VALUES (je.legal_entity_id, p_je, date_trunc('month', je.entry_date)::DATE, 'REALIZED', v_fc, v_diff, r.rate_id,
                s.currency_code, s.amount, round(v_carry, 10), r.rate);
        v_n := v_n + 1;
    END LOOP;
    RETURN v_n;
END $$;
GRANT EXECUTE ON FUNCTION fn_fx_rate_at(CHAR, CHAR, TIMESTAMPTZ), fn_fx_carrying_rate(BIGINT, CHAR, BIGINT),
                          fn_fx_realize(BIGINT) TO magfi_app;

-- Ters kayıt: özgün kaydın kur farkı eksi işaretle, ters kaydın dönemine yazılır (satırları sp_reverse_journal_entry çevirir)
CREATE FUNCTION fn_fx_ledger_reverse() RETURNS trigger LANGUAGE plpgsql SET search_path = magfi, public AS $$
BEGIN
    INSERT INTO fx_ledger (legal_entity_id, journal_entry_id, period_month, kind, functional_currency, amount, fx_rate_id,
                           source_currency, source_amount, carrying_rate, settlement_rate, reverses_fx_ledger_id)
    SELECT f.legal_entity_id, NEW.journal_entry_id, date_trunc('month', NEW.entry_date)::DATE, f.kind, f.functional_currency,
           -f.amount, f.fx_rate_id, f.source_currency, -f.source_amount, f.carrying_rate, f.settlement_rate, f.fx_ledger_id
      FROM fx_ledger f WHERE f.journal_entry_id = NEW.reverses_entry_id AND f.reverses_fx_ledger_id IS NULL;
    RETURN NULL;
END $$;
CREATE TRIGGER journal_entry_fx_ledger_reverse AFTER INSERT ON journal_entry
    FOR EACH ROW WHEN (NEW.reverses_entry_id IS NOT NULL) EXECUTE FUNCTION fn_fx_ledger_reverse();

-- Kambiyo sonucu: gerçekleşen (fx_ledger) ve gerçekleşmemiş (v_fx_difference) fark dönem ve tüzel kişilik bazında
CREATE VIEW v_fx_result AS
WITH realized AS (
    SELECT period_month, legal_entity_id, functional_currency, sum(amount) AS realized, count(*) FILTER (WHERE amount > 0
           AND reverses_fx_ledger_id IS NULL) AS gains, count(*) FILTER (WHERE amount < 0 AND reverses_fx_ledger_id IS NULL) AS losses
      FROM fx_ledger WHERE kind = 'REALIZED' GROUP BY 1, 2, 3
), unrealized AS (
    SELECT period_month, legal_entity_id, functional_currency, sum(fx_difference) AS unrealized
      FROM v_fx_difference GROUP BY 1, 2, 3
)
SELECT COALESCE(r.period_month, u.period_month) AS period_month,
       COALESCE(r.legal_entity_id, u.legal_entity_id) AS legal_entity_id,
       COALESCE(r.functional_currency, u.functional_currency) AS functional_currency,
       COALESCE(r.realized, 0) AS realized, COALESCE(r.gains, 0) AS gains, COALESCE(r.losses, 0) AS losses,
       u.unrealized, COALESCE(r.realized, 0) + COALESCE(u.unrealized, 0) AS total
  FROM realized r FULL JOIN unrealized u
    ON u.period_month = r.period_month AND u.legal_entity_id = r.legal_entity_id AND u.functional_currency = r.functional_currency;
GRANT SELECT ON v_fx_result TO magfi_app, magfi_auditor, magfi_reporting;

-- Yayın ödemesi ve çekim: 210 ve 330'daki tanımlar aynen, yalnız dönüşüm satırlarından sonra fn_fx_realize çağrısı eklendi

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
        PERFORM fn_line(v_je, fn_sys_account('FX_CLEARING', v_cm.currency_code), v_cm.currency_code, q.share_local, 0, v_now, q.fx_rate_id);
        PERFORM fn_line(v_je, v_ow.available_account_id, v_cm.currency_code, 0, q.share_local, v_now, q.fx_rate_id);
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
    IF v_conv THEN PERFORM fn_fx_realize(v_je); END IF;   -- FR-18 gerçekleşen kur farkı
    UPDATE wallet SET held_balance = held_balance - v.amount WHERE wallet_id = v_w.wallet_id;
    PERFORM fn_notify(v_w.crm_account_id, 'WITHDRAWAL_STATUS', jsonb_build_object('amount', v_out, 'currency', v_out_cur, 'status', 'COMPLETED'), 'WITHDRAWAL', p_withdrawal);
    RETURN v_txn;
END $$;
