-- =====================================================================
-- 210 · Ülkeye göre vergi (FR-10, FR-15, FR-16, FR-17, FR-19, FR-28, FR-T1, FR-T3, FR-T5; S2–S5)
--   Eskiden her ödemede Magfi'nin kayıtlı olduğu ülkenin (TR) KDV'si uygulanıyordu. Artık kural, reklamın
--   yayınlandığı topluluğun ülkesinden seçilir; ülke ve oran yalnız veridir.
--   · Komisyonun içindeki vergiler (KDV, ISS, PIS, COFINS): komisyon = net + vergiler; her vergi ayrı satırdır.
--   · Ters yükümlülük: doğrulanmış KDV numarası olan B2B müşteride KDV 0, beyan müşteriye aittir.
--   · Stopaj: topluluk sahibinin brüt payından kesilir; yalnız Magfi o ülkede stopaj sorumlusu ise uygulanır.
--   · Dönemsel vergi (DHV): işlemden kesilmez; v_periodic_tax aylık hasılat ve eşikten hesaplar.
--   Geçmiş işlemler ve vergi satırları değişmez. Oranlar gereksinim raporundan alınmıştır, ÖRNEKTİR.
-- =====================================================================
SET search_path = magfi, public;

-- ---------- Kuralın hangi ülkeye göre seçildiği ----------
ALTER TABLE tax_rule ALTER COLUMN place_of_supply_basis SET DEFAULT 'COMMUNITY_COUNTRY';
UPDATE tax_rule SET place_of_supply_basis = 'COMMUNITY_COUNTRY' WHERE place_of_supply_basis = 'ADVERTISER_COUNTRY';

INSERT INTO tax_rule (rule_code, version, jurisdiction_id, tax_type, tax_class, customer_status, rate, base_method,
                      liable_party, reason_code, valid_period)
SELECT v.code, 1, j.jurisdiction_id, v.tax_type, 'LINE', v.status, v.rate, v.base, v.liable, v.reason, daterange(v.since::date, NULL)
  FROM (VALUES
    ('BR', 'BR-ISS',     'ISS',    'ANY', 0.03,   'NET',      'MAGFI',    'STANDARD',       '2025-01-01'),
    ('BR', 'BR-PIS',     'PIS',    'ANY', 0.0165, 'NET',      'MAGFI',    'STANDARD',       '2025-01-01'),
    ('BR', 'BR-COFINS',  'COFINS', 'ANY', 0.076,  'NET',      'MAGFI',    'STANDARD',       '2025-01-01'),
    ('RO', 'RO-TVA',     'VAT',    'ANY', 0.21,   'NET',      'MAGFI',    'STANDARD',       '2025-08-01'),
    ('RO', 'RO-TVA-RC',  'VAT',    'B2B', 0,      'NET',      'CUSTOMER', 'REVERSE_CHARGE', '2025-01-01'),
    ('KZ', 'KZ-QQS',     'VAT',    'ANY', 0.16,   'NET',      'MAGFI',    'STANDARD',       '2026-01-01'),
    ('SA', 'SA-VAT',     'VAT',    'ANY', 0.15,   'NET',      'MAGFI',    'STANDARD',       '2020-07-01'),
    ('TR', 'TR-STOPAJ',  'WHT',    'ANY', 0.15,   'GROSS_UP', 'MAGFI',    'STANDARD',       '2019-01-01'),
    ('TR', 'TR-STOPAJ-KURUM','WHT', 'B2B', 0,   'GROSS_UP', 'MAGFI',    'STANDARD',       '2019-01-01'),  -- 476 sayılı Karar: tam mükellef kurum %0
    ('BR', 'BR-IRRF',    'WHT',    'ANY', 0.15,   'GROSS_UP', 'MAGFI',    'STANDARD',       '2025-01-01'),
    ('RO', 'RO-WHT',     'WHT',    'ANY', 0.16,   'GROSS_UP', 'MAGFI',    'STANDARD',       '2025-01-01'),
    ('KZ', 'KZ-WHT',     'WHT',    'ANY', 0.15,   'GROSS_UP', 'MAGFI',    'STANDARD',       '2026-01-01'),
    ('SA', 'SA-WHT',     'WHT',    'ANY', 0.20,   'GROSS_UP', 'MAGFI',    'STANDARD',       '2025-01-01')
  ) AS v(iso, code, tax_type, status, rate, base, liable, reason, since)
  JOIN jurisdiction j ON j.iso_country_code = v.iso AND j.level = 'COUNTRY'
ON CONFLICT DO NOTHING;

-- Daha önce kurulmuş veritabanları: ülke bazında sorumluluk (yeni kurulumda demo.sql yazar)
UPDATE entity_jurisdiction_obligation o SET is_withholding_agent = TRUE, registration_status = 'REGISTERED'
  FROM jurisdiction j WHERE j.jurisdiction_id = o.jurisdiction_id AND j.iso_country_code = 'TR';
INSERT INTO entity_jurisdiction_obligation (legal_entity_id, jurisdiction_id, is_withholding_agent, registration_status, valid_period)
SELECT le.legal_entity_id, j.jurisdiction_id, j.iso_country_code = 'SA', 'REGISTERED', daterange('2025-01-01', NULL)
  FROM (SELECT min(legal_entity_id) AS legal_entity_id FROM legal_entity HAVING count(*) > 0) le, jurisdiction j
 WHERE j.level = 'COUNTRY' AND j.iso_country_code IN ('BR','RO','KZ','SA','MX')
ON CONFLICT DO NOTHING;

-- ---------- KDV numarası doğrulaması (FR-28) ----------
ALTER TABLE jurisdiction ADD COLUMN tax_id_service TEXT CHECK (tax_id_service IN ('VIES'));  -- boşsa ters yükümlülük için doğrulama yok
UPDATE jurisdiction SET tax_id_service = 'VIES' WHERE iso_country_code = 'RO' AND level = 'COUNTRY';
ALTER TABLE crm_account ADD COLUMN tax_number_hash CHAR(64);
ALTER TABLE tax_id_validation_history ADD COLUMN tax_number_hash CHAR(64);   -- sonuç hangi numaraya ait

CREATE FUNCTION fn_tax_id_record(p_account BIGINT, p_number TEXT, p_service TEXT, p_result TEXT, p_ref TEXT) RETURNS VOID
LANGUAGE plpgsql SET search_path = magfi, public AS $$
DECLARE v_no TEXT := upper(regexp_replace(p_number, '[^A-Za-z0-9]', '', 'g')); v_hash TEXT;
BEGIN
    IF v_no !~ '^[A-Z0-9]{4,20}$' THEN RAISE EXCEPTION 'Vergi numarası geçersiz' USING ERRCODE = '22023'; END IF;
    v_hash := encode(digest(v_no, 'sha256'), 'hex');
    UPDATE crm_account SET tax_number_enc = pgp_sym_encrypt(v_no, fn_data_key()), tax_number_hash = v_hash WHERE crm_account_id = p_account;
    IF NOT FOUND THEN RAISE EXCEPTION 'Hesap bulunamadı' USING ERRCODE = 'P0002'; END IF;
    INSERT INTO tax_id_validation_history (crm_account_id, service, result, valid_until, response_ref, tax_number_hash)
    VALUES (p_account, p_service, p_result, CASE WHEN p_result = 'VALID' THEN now() + INTERVAL '30 days' END, p_ref, v_hash);
END $$;

-- Kayıtlı numaranın son kesin sonucu geçerli ve süresi dolmamış mı? (servis yanıt vermediyse önceki sonuç korunur)
CREATE FUNCTION fn_has_valid_tax_id(p_account BIGINT) RETURNS BOOLEAN
LANGUAGE sql STABLE SET search_path = magfi, public AS $$
    SELECT COALESCE((SELECT h.result = 'VALID' AND h.valid_until > now()
                       FROM crm_account c JOIN tax_id_validation_history h USING (crm_account_id)
                      WHERE c.crm_account_id = p_account AND h.tax_number_hash = c.tax_number_hash AND h.result <> 'UNAVAILABLE'
                      ORDER BY h.checked_at DESC, h.tax_id_validation_id DESC LIMIT 1), FALSE);
$$;

CREATE FUNCTION fn_tax_number(p_account BIGINT) RETURNS TEXT
LANGUAGE sql STABLE SET search_path = magfi, public AS $$
    SELECT pgp_sym_decrypt(tax_number_enc, fn_data_key()) FROM crm_account WHERE crm_account_id = p_account AND tax_number_enc IS NOT NULL;
$$;

-- ---------- Uygulanacak kurallar ----------
-- Her vergi türü için bir kural: önce ters yükümlülük (koşulu sağlanıyorsa), sonra müşteri statüsüne özel, sonra genel.
CREATE FUNCTION fn_applicable_taxes(p_owner BIGINT, p_country BIGINT, p_on DATE) RETURNS SETOF tax_rule
LANGUAGE sql STABLE SET search_path = magfi, public AS $$
    SELECT DISTINCT ON (t.tax_type) t.*
      FROM tax_rule t JOIN crm_account o ON o.crm_account_id = p_owner
     WHERE t.jurisdiction_id = p_country AND t.valid_period @> p_on AND t.tax_class = 'LINE'
       AND t.place_of_supply_basis = 'COMMUNITY_COUNTRY' AND t.service_type = 'ADVERTISING' AND t.entity_tax_regime = 'ANY'
       AND t.customer_status IN (o.b2b_status, 'ANY')
       AND (t.reason_code <> 'REVERSE_CHARGE' OR fn_has_valid_tax_id(p_owner))
       AND (t.tax_type <> 'WHT' OR EXISTS (
             SELECT 1 FROM entity_jurisdiction_obligation e
              WHERE e.legal_entity_id = fn_default_entity() AND e.jurisdiction_id = p_country
                AND e.is_withholding_agent AND e.valid_period @> p_on))
     ORDER BY t.tax_type, (t.reason_code = 'REVERSE_CHARGE') DESC, (t.customer_status = o.b2b_status) DESC;
$$;

-- FR-16: net tutardan brüt tutar (TR: brüt = net ÷ 0,85)
CREATE FUNCTION fn_gross_up(p_net NUMERIC, p_rate NUMERIC, p_currency CHAR(3)) RETURNS NUMERIC
LANGUAGE sql STABLE SET search_path = magfi, public AS $$ SELECT fn_round_money(p_net / (1 - p_rate), p_currency) $$;

-- ---------- Ödeme hesabı ----------
-- Dönüş sütunları değiştiği için yeniden kurulur. taxes: uygulanan her kural için bir nesne.
-- share_gross = komisyon sonrası pay; share = stopaj kesildikten sonra topluluk sahibine geçen.
DROP FUNCTION fn_payout_quote(BIGINT, BIGINT, NUMERIC);
CREATE FUNCTION fn_payout_quote(p_campaign BIGINT, p_community BIGINT, p_gross NUMERIC,
    OUT cur CHAR(3), OUT local_cur CHAR(3), OUT commission_rule_id BIGINT, OUT commission_rate NUMERIC,
    OUT commission NUMERIC, OUT tax NUMERIC, OUT net_commission NUMERIC,
    OUT share_gross NUMERIC, OUT withholding NUMERIC, OUT share NUMERIC, OUT taxes JSONB,
    OUT fx_rate_id BIGINT, OUT fx_rate NUMERIC, OUT share_local NUMERIC)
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
        share_local := fn_round_money(share * fx_rate, local_cur);
    ELSE
        share_local := share;
    END IF;
END $$;

ALTER TABLE financial_transaction ADD COLUMN withholding_amount NUMERIC(19,4) NOT NULL DEFAULT 0 CHECK (withholding_amount >= 0);

-- Gövde 130 ile aynı; vergi defter satırları, vergi satırları ve stopaj yukarıdaki dökümden yazılır.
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
        -- Tutarı 0 olan ters yükümlülük satırı da yazılır: gerekçe ve sorumlu kayıtta görünmeli (FR-17, FR-T5)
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

-- ---------- Dönemsel vergi: DHV (S1) ----------
-- Matrah: o ülkedeki topluluklardan alınan net komisyon, ülke parasına işlem günündeki kurla çevrilir.
-- Eşik, önceki takvim yılının toplamı ya da bu yılın o aya kadarki toplamı aşınca dolmuş sayılır; vergi ayın tamamına uygulanır.
CREATE VIEW v_periodic_tax AS
WITH rev AS (
    SELECT t.rule_code, t.version, t.tax_type, t.rate, t.threshold_amount, j.iso_country_code, j.reporting_currency,
           date_trunc('month', f.tax_point_date)::date AS period_month,
           l.net_amount * CASE WHEN f.currency_code = j.reporting_currency THEN 1 ELSE fx.rate END AS revenue
      FROM tax_rule t JOIN jurisdiction j USING (jurisdiction_id)
      JOIN financial_transaction f ON f.owner_country_id = t.jurisdiction_id AND f.transaction_type = 'PAYOUT'
                                  AND f.status = 'POSTED' AND t.valid_period @> f.tax_point_date
      JOIN invoice_line l ON l.transaction_id = f.transaction_id AND l.transaction_occurred_at = f.occurred_at
      LEFT JOIN LATERAL (SELECT r.rate FROM fx_rate r
                          WHERE r.base_currency = f.currency_code AND r.quote_currency = j.reporting_currency AND r.rate_type = 'BUY'
                            AND r.review_status = 'ACCEPTED' AND r.valid_from <= f.occurred_at
                          ORDER BY r.valid_from DESC LIMIT 1) fx ON TRUE
     WHERE t.tax_class = 'PERIODIC'
), m AS (
    SELECT rule_code, version, tax_type, rate, threshold_amount, iso_country_code, reporting_currency, period_month,
           round(sum(revenue), 2) AS revenue, count(*) FILTER (WHERE revenue IS NULL) AS missing_rates
      FROM rev GROUP BY 1, 2, 3, 4, 5, 6, 7, 8
), y AS (
    SELECT m.*, sum(revenue) OVER (PARTITION BY iso_country_code, tax_type, date_part('year', period_month) ORDER BY period_month) AS year_to_date,
           COALESCE((SELECT sum(p.revenue) FROM m p WHERE p.iso_country_code = m.iso_country_code AND p.tax_type = m.tax_type
                       AND date_part('year', p.period_month) = date_part('year', m.period_month) - 1), 0) AS previous_year
      FROM m
)
SELECT period_month, iso_country_code, tax_type, rule_code, version, rate, reporting_currency AS currency_code, revenue, year_to_date,
       threshold_amount, GREATEST(year_to_date, previous_year) > COALESCE(threshold_amount, 0) AS is_due,
       CASE WHEN GREATEST(year_to_date, previous_year) > COALESCE(threshold_amount, 0) THEN round(revenue * rate, 2) ELSE 0 END AS tax_amount,
       missing_rates
  FROM y;

GRANT SELECT ON v_periodic_tax TO magfi_app, magfi_auditor, magfi_reporting;
GRANT EXECUTE ON FUNCTION fn_payout_quote(BIGINT, BIGINT, NUMERIC), fn_applicable_taxes(BIGINT, BIGINT, DATE), fn_has_valid_tax_id(BIGINT),
    fn_tax_id_record(BIGINT, TEXT, TEXT, TEXT, TEXT), fn_tax_number(BIGINT), fn_gross_up(NUMERIC, NUMERIC, CHAR) TO magfi_app;
