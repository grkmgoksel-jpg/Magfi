-- =====================================================================
-- 635 · Beyan ve fonksiyonel para birimindeki tutarlar, DHV'nin dünya geneli eşiği, segment raporu
--   · FR-26, DR-12: vergi satırının ikinci tutarı, topluluğun değil verginin ait olduğu ülkenin beyan para birimindedir.
--   · DR-11: defter satırı, tüzel kişiliğin fonksiyonel para birimindeki karşılığını ve kullanılan kuru taşır.
--   · FR-25: dönemsel verginin ikinci (dünya geneli) hasılat eşiği ve grubun yıllık hasılatı veridir.
--   · FR-40: komisyon raporu, uygulanan kuralın segmentine göre dökülür.
--   · DR-10: tutar sütunlarının hepsi NUMERIC(19,4).
-- =====================================================================
SET search_path = magfi, public;

ALTER TABLE chargeback ALTER COLUMN amount TYPE NUMERIC(19,4), ALTER COLUMN from_wallet TYPE NUMERIC(19,4), ALTER COLUMN advertiser_debt TYPE NUMERIC(19,4);
ALTER TABLE chargeback_hold ALTER COLUMN payout_portion TYPE NUMERIC(19,4), ALTER COLUMN share_amount TYPE NUMERIC(19,4), ALTER COLUMN debt_amount TYPE NUMERIC(19,4);
ALTER TABLE kyc_withdrawal_threshold ALTER COLUMN amount TYPE NUMERIC(19,4);
ALTER TABLE withholding_certificate ALTER COLUMN taxable_base TYPE NUMERIC(19,4), ALTER COLUMN tax_amount TYPE NUMERIC(19,4);
ALTER TABLE withdrawal ALTER COLUMN target_amount TYPE NUMERIC(19,4);

INSERT INTO error_code (sqlstate, name, category, http_status, is_retryable, message_tr, message_en) VALUES
 ('MG085','GROUP_REVENUE_INVALID','VALIDATION',400,FALSE,
  'Grup hasılatı geçersiz: yıl, eksi olmayan tutar, para birimi ve dayanak belge gerekir.', 'The group revenue entry is invalid.');

-- ---------------------------------------------------------------------
-- 1. Vergi satırı: beyan para birimindeki tutar (FR-26). Satırı hangi akış yazarsa yazsın aynı kural uygulanır.
-- ---------------------------------------------------------------------
CREATE FUNCTION fn_tax_line_local() RETURNS TRIGGER
LANGUAGE plpgsql SET search_path = magfi, public AS $$
DECLARE v_cur CHAR(3); v_country BIGINT; r RECORD; o RECORD;
BEGIN
    v_country := fn_country_of(NEW.jurisdiction_id);   -- eyalet ya da belediye vergisi de ülkenin para biriminde beyan edilir
    SELECT reporting_currency INTO v_cur FROM jurisdiction WHERE jurisdiction_id = v_country;
    IF v_cur IS NULL OR (NEW.local_currency_code = v_cur AND NEW.tax_amount_local IS NOT NULL) THEN RETURN NEW; END IF;
    NEW.local_currency_code := v_cur;
    IF NEW.currency_code = v_cur THEN
        NEW.tax_amount_local := NEW.tax_amount; NEW.fx_rate_id := NULL;
        RETURN NEW;
    END IF;
    IF NEW.reverses_tax_line_id IS NOT NULL THEN   -- ters satır, aslının kuruyla
        SELECT t.tax_amount, t.tax_amount_local, t.fx_rate_id INTO o FROM tax_line t
         WHERE t.tax_line_id = NEW.reverses_tax_line_id AND t.transaction_occurred_at = NEW.transaction_occurred_at AND t.local_currency_code = v_cur;
        IF FOUND AND o.tax_amount <> 0 THEN
            NEW.tax_amount_local := fn_round_money(NEW.tax_amount * o.tax_amount_local / o.tax_amount, v_cur, v_country);
            NEW.fx_rate_id := o.fx_rate_id;
            RETURN NEW;
        END IF;
    END IF;
    -- Güncel kur yoksa aynı para birimli ödeme bu yüzden durmaz (NFR-10): bilinen son kur, o da yoksa beyanda çevrilir (fn_declaration_data)
    IF (fn_fx_pick(NEW.currency_code, v_cur, v_country, 'TAX_REPORTING', now())).rate IS NOT NULL THEN
        SELECT * INTO r FROM fn_fx_rate(NEW.currency_code, v_cur, v_country, 'TAX_REPORTING');
    ELSE
        SELECT * INTO r FROM fn_fx_rate_at(NEW.currency_code, v_cur, now());
    END IF;
    IF r.rate IS NULL THEN
        NEW.tax_amount_local := NULL; NEW.local_currency_code := NULL; NEW.fx_rate_id := NULL;
        RETURN NEW;
    END IF;
    NEW.tax_amount_local := fn_round_money(NEW.tax_amount * r.rate, v_cur, v_country);
    NEW.fx_rate_id := r.rate_id;
    RETURN NEW;
END $$;
CREATE TRIGGER tax_line_local BEFORE INSERT ON tax_line FOR EACH ROW EXECUTE FUNCTION fn_tax_line_local();

DO $do$   -- ödeme akışı ikinci tutarı topluluğun para biriminde hesaplıyordu; artık tetikleyici yazar
DECLARE v_def TEXT; p RECORD;
BEGIN
    SELECT pg_get_functiondef('fn_campaign_payout'::regproc) INTO v_def;
    FOR p IN SELECT * FROM (VALUES
($a$    SELECT NULL::BIGINT AS rate_id, 1::NUMERIC AS rate INTO tr;
    IF v_cm.currency_code <> v_c.currency_code AND jsonb_array_length(q.taxes) > 0 THEN   -- FR-16: beyan amacının kaynağı
        SELECT * INTO tr FROM fn_fx_rate(v_c.currency_code, v_cm.currency_code, v_cm.country_id, 'TAX_REPORTING');
    END IF;
$a$, ''),
($a$fn_round_money(x.amount * tr.rate, v_cm.currency_code, v_cm.country_id), v_cm.currency_code,
            tr.rate_id,$a$, $b$NULL, NULL,   -- beyan para birimindeki tutar ve kur: fn_tax_line_local (FR-26)
            NULL,$b$),
('s RECORD; tr RECORD; v_borne', 's RECORD; v_borne')) v(old, new) LOOP
        IF position(p.old IN v_def) = 0 THEN RAISE EXCEPTION 'fn_campaign_payout beklenen biçimde değil: %', left(p.old, 60); END IF;
        v_def := replace(v_def, p.old, p.new);
    END LOOP;
    EXECUTE v_def;
END $do$;

-- ---------------------------------------------------------------------
-- 2. Defter satırı: fonksiyonel para birimindeki karşılık (DR-11)
-- ---------------------------------------------------------------------
ALTER TABLE ledger_line ADD COLUMN local_fx_rate_id BIGINT REFERENCES fx_rate(fx_rate_id);
COMMENT ON COLUMN ledger_line.amount_local IS 'Satır tutarının (borç ya da alacak) tüzel kişiliğin fonksiyonel para birimindeki karşılığı';
COMMENT ON COLUMN ledger_line.local_fx_rate_id IS 'amount_local için kullanılan kur; fx_rate_id ise dönüşüm satırında uygulanan kurdur';

CREATE FUNCTION fn_ledger_line_local() RETURNS TRIGGER
LANGUAGE plpgsql SET search_path = magfi, public AS $$
DECLARE v_fc CHAR(3); v_country BIGINT; v_amount NUMERIC := NEW.debit + NEW.credit; x RECORD; r RECORD;
BEGIN
    IF NEW.amount_local IS NOT NULL THEN RETURN NEW; END IF;   -- ters kayıt aslının tutarını taşır
    SELECT e.functional_currency, e.registration_country_id INTO v_fc, v_country
      FROM journal_entry j JOIN legal_entity e USING (legal_entity_id) WHERE j.journal_entry_id = NEW.journal_entry_id;
    IF NEW.currency_code = v_fc THEN
        NEW.amount_local := v_amount; NEW.local_currency_code := v_fc;
        RETURN NEW;
    END IF;
    SELECT * INTO x FROM fn_fx_pick(NEW.currency_code, v_fc, v_country, 'TRANSACTION', NEW.posted_at);
    IF x.rate IS NOT NULL AND x.pivot IS NOT NULL AND NEW.posted_at = now() THEN   -- çapraz kur da kayda bağlanır
        SELECT * INTO r FROM fn_fx_rate(NEW.currency_code, v_fc, v_country, 'TRANSACTION');
    ELSIF x.rate IS NOT NULL THEN
        SELECT x.rate_id AS rate_id, x.rate AS rate INTO r;
    ELSE   -- güncel kur yok: kayıt durmaz, bilinen son kurla değerlenir; dönem sonunda FR-20 yeniden değerler
        SELECT * INTO r FROM fn_fx_rate_at(NEW.currency_code, v_fc, NEW.posted_at);
    END IF;
    IF r.rate IS NULL THEN RETURN NEW; END IF;
    NEW.amount_local := fn_round_money(v_amount * r.rate, v_fc);
    NEW.local_currency_code := v_fc;
    NEW.local_fx_rate_id := r.rate_id;
    RETURN NEW;
END $$;
CREATE TRIGGER ledger_line_local BEFORE INSERT ON ledger_line FOR EACH ROW EXECUTE FUNCTION fn_ledger_line_local();

DO $do$
DECLARE v_def TEXT; v_old TEXT := 'amount_local, local_currency_code, fx_rate_id, tax_rule_id';
BEGIN
    SELECT pg_get_functiondef('sp_reverse_journal_entry'::regproc) INTO v_def;
    IF (length(v_def) - length(replace(v_def, v_old, ''))) / length(v_old) <> 2 THEN RAISE EXCEPTION 'sp_reverse_journal_entry beklenen biçimde değil'; END IF;
    EXECUTE replace(v_def, v_old, 'amount_local, local_currency_code, local_fx_rate_id, fx_rate_id, tax_rule_id');
END $do$;

-- ---------------------------------------------------------------------
-- 3. Dönemsel verginin dünya geneli eşiği (FR-25; Türkiye DHV: 750 milyon avro)
-- ---------------------------------------------------------------------
ALTER TABLE tax_rule ADD COLUMN global_threshold_amount NUMERIC(19,4) CHECK (global_threshold_amount >= 0),
                     ADD COLUMN global_threshold_currency CHAR(3) REFERENCES currency,
                     ADD CONSTRAINT tax_rule_global_threshold_ck CHECK ((global_threshold_amount IS NULL) = (global_threshold_currency IS NULL)
                         AND (global_threshold_amount IS NULL OR tax_class = 'PERIODIC'));
UPDATE tax_rule t SET global_threshold_amount = 750000000, global_threshold_currency = 'EUR'
  FROM jurisdiction j WHERE j.jurisdiction_id = t.jurisdiction_id AND j.iso_country_code = 'TR' AND t.tax_type = 'DST';

CREATE TABLE group_revenue (   -- grubun konsolide dijital hizmet hasılatı: Magfi defterinde olmayan şirketleri de kapsar, finans girer
    fiscal_year   INT           PRIMARY KEY CHECK (fiscal_year BETWEEN 2000 AND 2100),
    amount        NUMERIC(19,4) NOT NULL CHECK (amount >= 0),
    currency_code CHAR(3)       NOT NULL REFERENCES currency,
    source_ref    TEXT          NOT NULL CHECK (length(btrim(source_ref)) BETWEEN 3 AND 200),
    entered_by    BIGINT        NOT NULL REFERENCES crm_account(crm_account_id),
    entered_at    TIMESTAMPTZ   NOT NULL DEFAULT now()
);
CREATE TRIGGER group_revenue_audit AFTER INSERT OR DELETE OR UPDATE ON group_revenue FOR EACH ROW EXECUTE FUNCTION fn_audit_row('fiscal_year');
CREATE FUNCTION fn_group_revenue_set(p_year INT, p_amount NUMERIC, p_currency TEXT, p_source TEXT, p_actor BIGINT) RETURNS VOID
LANGUAGE plpgsql SECURITY DEFINER SET search_path = magfi, public AS $$
BEGIN
    IF NOT fn_is_finance(p_actor) THEN RAISE EXCEPTION 'Grup hasılatını yalnız finans girer' USING ERRCODE = '42501'; END IF;
    IF p_year IS NULL OR p_year NOT BETWEEN 2000 AND extract(year FROM current_date)::int OR p_amount IS NULL OR p_amount < 0
       OR length(btrim(COALESCE(p_source, ''))) NOT BETWEEN 3 AND 200 OR NOT EXISTS (SELECT 1 FROM currency WHERE currency_code = upper(btrim(p_currency))) THEN
        RAISE EXCEPTION 'Grup hasılatı geçersiz: %', p_year USING ERRCODE = 'MG085';
    END IF;
    PERFORM set_config('magfi.actor_id', p_actor::TEXT, true);
    INSERT INTO group_revenue (fiscal_year, amount, currency_code, source_ref, entered_by) VALUES (p_year, p_amount, upper(btrim(p_currency)), btrim(p_source), p_actor)
    ON CONFLICT (fiscal_year) DO UPDATE SET amount = EXCLUDED.amount, currency_code = EXCLUDED.currency_code, source_ref = EXCLUDED.source_ref,
        entered_by = EXCLUDED.entered_by, entered_at = now();
END $$;

-- Yılın ve önceki yılın grup hasılatından büyüğü, eşiğin para biriminde. Girilmemişse NULL (eşik aşılmış sayılmaz, raporda belirtilir).
CREATE FUNCTION fn_group_revenue(p_year INT, p_currency CHAR(3)) RETURNS NUMERIC
LANGUAGE sql STABLE SET search_path = magfi, public AS $$
    SELECT max(CASE WHEN g.currency_code = p_currency THEN g.amount
                    WHEN p_currency = 'EUR' THEN fn_to_eur(g.amount, g.currency_code, now())
                    ELSE (SELECT g.amount * k.rate FROM fn_fx_pick(g.currency_code, p_currency, NULL, 'TAX_REPORTING', now()) k) END)
      FROM group_revenue g WHERE g.fiscal_year IN (p_year, p_year - 1)
$$;

ALTER VIEW v_periodic_tax RENAME TO v_periodic_tax_local;   -- yalnız ülke içi eşikle
CREATE VIEW v_periodic_tax AS
SELECT b.period_month, b.iso_country_code, b.tax_type, b.rule_code, b.version, b.rate, b.currency_code, b.revenue, b.year_to_date, b.threshold_amount,
       (b.is_due AND g.passed) AS is_due, CASE WHEN g.passed THEN b.tax_amount ELSE 0 END AS tax_amount, b.missing_rates, b.legal_entity_id, b.legal_entity,
       t.global_threshold_amount, t.global_threshold_currency, g.revenue AS group_revenue
  FROM v_periodic_tax_local b JOIN tax_rule t ON t.rule_code = b.rule_code AND t.version = b.version
  CROSS JOIN LATERAL (SELECT x.revenue, t.global_threshold_amount IS NULL OR COALESCE(x.revenue, 0) > t.global_threshold_amount AS passed
                        FROM (SELECT CASE WHEN t.global_threshold_amount IS NOT NULL
                                          THEN fn_group_revenue(extract(year FROM b.period_month)::int, t.global_threshold_currency) END AS revenue) x) g;

-- ---------------------------------------------------------------------
-- 4. Komisyon raporu: uygulanan kuralın segmenti (FR-40)
-- ---------------------------------------------------------------------
CREATE OR REPLACE VIEW v_commission_by_segment AS
SELECT date_trunc('month', je.entry_date::timestamptz)::date AS period_month, a.owner_legal_entity_id AS legal_entity_id,
       COALESCE(cr.segment, ca.segment) AS segment, l.currency_code, sum(l.credit - l.debit) AS commission_income
  FROM ledger_line l
  JOIN account a ON a.account_id = l.account_id AND a.account_type = 'COMMISSION_INCOME'
  JOIN journal_entry je ON je.journal_entry_id = l.journal_entry_id
  LEFT JOIN financial_transaction ft ON ft.transaction_id = je.source_transaction_id AND ft.occurred_at = je.source_transaction_at
  LEFT JOIN commission_rule cr ON cr.commission_rule_id = ft.commission_rule_id
  LEFT JOIN crm_account ca ON ca.crm_account_id = ft.community_owner_id
 GROUP BY 1, 2, 3, 4;

GRANT SELECT ON group_revenue, v_periodic_tax, v_periodic_tax_local TO magfi_app, magfi_reporting, magfi_auditor;
REVOKE ALL ON FUNCTION fn_group_revenue_set(INT, NUMERIC, TEXT, TEXT, BIGINT) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION fn_group_revenue_set(INT, NUMERIC, TEXT, TEXT, BIGINT) TO magfi_app;
