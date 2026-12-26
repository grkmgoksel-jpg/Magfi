-- =====================================================================
-- 800 · FR-43, DR-25: Magfi'nin düzenlediği belgenin iptali
--   Yalnız topluluk sahibinin faturası iptal edilebiliyordu. Artık finans, hatalı düzenlenen kendi belgemizi de gerekçeyle iptal eder:
--   · Numara silinmez, belge CANCELLED olarak kalır; yerine aynı içerikle, aynı serinin sıradaki numarasıyla yenisi düzenlenir
--     (reissues_invoice_id). İşlem ve vergisi değişmez. Tutarı düzeltmenin yolu yine düzeltme belgesidir (FR-49).
--   · Resmî sisteme iletilmiş, düzeltme belgesi almış ya da kapalı dönemde kalmış belge iptal edilemez (MG092, MG002).
--   · İptal geri alınamaz, belgenin numarası değiştirilemez (MG092); durum değişikliği denetim izine yazılır.
-- =====================================================================
SET search_path = magfi, public;

INSERT INTO error_code (sqlstate, name, category, http_status, is_retryable, message_tr, message_en) VALUES
 ('MG092', 'INVOICE_NOT_CANCELLABLE', 'BUSINESS', 409, FALSE,
  'Belge iptal edilemez: resmî sisteme iletilmiş, düzeltme belgesi almış ya da zaten iptal edilmiş. Değişiklik için düzeltme belgesi kullanın.',
  'The document cannot be cancelled: it was already submitted, has a credit note, or is already cancelled. Use a credit note instead.');

ALTER TABLE invoice ADD COLUMN reissues_invoice_id BIGINT UNIQUE REFERENCES invoice(invoice_id);
COMMENT ON COLUMN invoice.reissues_invoice_id IS 'FR-43: iptal edilen hangi belgenin yerine düzenlendiği (replaces_invoice_id KDV düzeltmesi içindir)';

-- Yükleme başına tek geçerli belge
DROP INDEX invoice_topup_uq;
CREATE UNIQUE INDEX invoice_topup_uq ON invoice (topup_id) WHERE topup_id IS NOT NULL AND status = 'ISSUED';

CREATE FUNCTION fn_invoice_guard() RETURNS trigger LANGUAGE plpgsql SET search_path = magfi, public AS $$
BEGIN
    IF OLD.status = 'CANCELLED' AND NEW.status = 'ISSUED' THEN
        RAISE EXCEPTION 'İptal edilen belge geri alınamaz: %', OLD.invoice_number USING ERRCODE = 'MG092';
    END IF;
    IF (NEW.invoice_series_id, NEW.invoice_no, NEW.invoice_number) IS DISTINCT FROM (OLD.invoice_series_id, OLD.invoice_no, OLD.invoice_number) THEN
        RAISE EXCEPTION 'Belge numarası değiştirilemez: %', OLD.invoice_number USING ERRCODE = 'MG092';
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER invoice_guard BEFORE UPDATE ON invoice FOR EACH ROW EXECUTE FUNCTION fn_invoice_guard();
CREATE TRIGGER invoice_status_audit AFTER UPDATE ON invoice FOR EACH ROW
    WHEN (OLD.status IS DISTINCT FROM NEW.status AND NEW.direction <> 'ISSUED_BY_COUNTERPARTY') EXECUTE FUNCTION fn_audit_row('invoice_id');

CREATE FUNCTION fn_invoice_cancel(p_invoice BIGINT, p_reason TEXT, p_actor BIGINT) RETURNS BIGINT
LANGUAGE plpgsql SECURITY DEFINER SET search_path = magfi, public, pg_temp AS $$
DECLARE i invoice; v_no BIGINT; v_day DATE; v_new BIGINT; q RECORD; v_next BIGINT;
BEGIN
    IF NOT fn_is_finance(p_actor) THEN RAISE EXCEPTION 'Belgeyi yalnız finans iptal eder' USING ERRCODE = '42501'; END IF;
    IF length(btrim(COALESCE(p_reason, ''))) < 5 THEN RAISE EXCEPTION 'Gerekçe zorunlu' USING ERRCODE = '23514'; END IF;
    SELECT * INTO i FROM invoice WHERE invoice_id = p_invoice AND direction <> 'ISSUED_BY_COUNTERPARTY' FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'Fatura bulunamadı' USING ERRCODE = 'P0002'; END IF;
    PERFORM 1 FROM external_compliance_queue WHERE reference_type = 'INVOICE' AND reference_id = p_invoice FOR UPDATE;
    IF i.status <> 'ISSUED' OR i.replaces_invoice_id IS NOT NULL
       OR EXISTS (SELECT 1 FROM credit_note WHERE original_invoice_id = p_invoice)
       OR EXISTS (SELECT 1 FROM external_compliance_queue WHERE reference_type = 'INVOICE' AND reference_id = p_invoice AND status IN ('SENT','ACCEPTED')) THEN
        RAISE EXCEPTION 'Belge iptal edilemez: %', i.invoice_number USING ERRCODE = 'MG092';
    END IF;
    IF EXISTS (SELECT 1 FROM accounting_period WHERE legal_entity_id = i.legal_entity_id AND status = 'CLOSED' AND period @> i.issue_date) THEN
        RAISE EXCEPTION 'Belgenin dönemi kapalı: %', i.issue_date USING ERRCODE = 'MG002';
    END IF;
    PERFORM set_config('magfi.actor_id', p_actor::TEXT, TRUE), set_config('magfi.reason', btrim(p_reason), TRUE);
    UPDATE invoice SET status = 'CANCELLED' WHERE invoice_id = p_invoice;

    v_no := fn_next_document_number(i.invoice_series_id);
    v_day := fn_entity_today(i.legal_entity_id);
    INSERT INTO invoice (invoice_series_id, invoice_no, invoice_number, legal_entity_id, jurisdiction_id, counterparty_id, document_type, direction,
                         issue_date, currency_code, net_amount, tax_amount, gross_amount, residency_region, topup_id, reissues_invoice_id)
    SELECT i.invoice_series_id, v_no, s.prefix || to_char(v_day, 'YYYY') || lpad(v_no::TEXT, 9, '0'), i.legal_entity_id, i.jurisdiction_id, i.counterparty_id,
           i.document_type, i.direction, v_day, i.currency_code, i.net_amount, i.tax_amount, i.gross_amount, i.residency_region, i.topup_id, p_invoice
      FROM invoice_series s WHERE s.invoice_series_id = i.invoice_series_id
    RETURNING invoice_id INTO v_new;
    INSERT INTO invoice_line (invoice_id, line_no, transaction_id, transaction_occurred_at, description, net_amount, tax_amount)
    SELECT v_new, line_no, transaction_id, transaction_occurred_at, description, net_amount, tax_amount FROM invoice_line WHERE invoice_id = p_invoice;

    -- e-Belge: iletilmemiş kayıt kapanır, yerine yeni belgenin kaydı geçer
    PERFORM fn_edocument_enqueue('INVOICE', v_new);
    FOR q IN SELECT queue_id, document_format FROM external_compliance_queue
              WHERE reference_type = 'INVOICE' AND reference_id = p_invoice AND status IN ('PENDING','MANUAL_REVIEW') LOOP
        SELECT queue_id INTO v_next FROM external_compliance_queue WHERE reference_type = 'INVOICE' AND reference_id = v_new
           AND document_format IS NOT DISTINCT FROM q.document_format ORDER BY queue_id DESC LIMIT 1;
        UPDATE external_compliance_queue SET status = 'REJECTED', superseded_by = COALESCE(v_next, q.queue_id), updated_at = now() WHERE queue_id = q.queue_id;
    END LOOP;
    RETURN v_new;
END $$;
REVOKE ALL ON FUNCTION fn_invoice_cancel(BIGINT, TEXT, BIGINT) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION fn_invoice_cancel(BIGINT, TEXT, BIGINT) TO magfi_app;

-- İptal edilen belge beyanlara, satıcı bildirimine ve iade düzeltmesine girmez
DO $do$
DECLARE p RECORD; v_def TEXT;
BEGIN
    FOR p IN SELECT * FROM (VALUES
        ('fn_dac7_sellers', $a$inv.document_type = 'INVOICE' AND$a$, $b$inv.document_type = 'INVOICE' AND inv.status = 'ISSUED' AND$b$),
        ('fn_declaration_data', $a$FROM invoice WHERE legal_entity_id = p_entity AND document_type = 'INVOICE'$a$,
            $b$FROM invoice WHERE legal_entity_id = p_entity AND document_type = 'INVOICE' AND status = 'ISSUED'$b$),
        ('fn_topup_documents', $a$IF EXISTS (SELECT 1 FROM invoice WHERE topup_id = t.topup_id) THEN$a$,
            $b$IF EXISTS (SELECT 1 FROM invoice WHERE topup_id = t.topup_id AND status = 'ISSUED') THEN$b$),
        ('fn_topup_documents', $a$SELECT * INTO v_inv FROM invoice WHERE topup_id = t.topup_id;$a$,
            $b$SELECT * INTO v_inv FROM invoice WHERE topup_id = t.topup_id AND status = 'ISSUED';$b$),
        ('fn_dsr_export', $a$'date', issue_date,$a$, $b$'date', issue_date, 'status', status,$b$)
      ) AS x(fn, a, b) LOOP
        SELECT replace(pg_get_functiondef(f.oid), chr(13), '') INTO STRICT v_def FROM pg_proc f WHERE f.proname = p.fn AND f.pronamespace = 'magfi'::regnamespace;
        IF (length(v_def) - length(replace(v_def, p.a, ''))) / length(p.a) <> 1 THEN
            RAISE EXCEPTION '800: % içinde beklenen parça bulunamadı: %', p.fn, p.a;
        END IF;
        EXECUTE replace(v_def, p.a, p.b);
    END LOOP;
END $do$;

-- Dönemsel vergi matrahı (615): iptal edilen fatura ile yerine kesilen iki kez sayılmaz
CREATE OR REPLACE VIEW v_periodic_tax_local AS
WITH rev AS (
    SELECT t.rule_code, t.version, t.tax_type, t.rate, t.threshold_amount, j.iso_country_code, j.reporting_currency,
           COALESCE(f.billing_entity_id, i.legal_entity_id) AS legal_entity_id, date_trunc('month', p.day)::DATE AS period_month,
           -- reklamverene satışta hasılat harcamanın tamamıdır, fiyatın içindeki ISS düşülmez (S27)
           (CASE WHEN f.advertiser_billed THEN f.amount - f.corrected_amount
                 ELSE l.net_amount - COALESCE((SELECT sum(cn.net_amount) FROM credit_note cn WHERE cn.original_invoice_id = l.invoice_id AND cn.status = 'ISSUED'), 0) END
            * CASE WHEN f.currency_code = j.reporting_currency THEN 1 ELSE fx.rate END * sh.share) AS revenue
      FROM tax_rule t JOIN jurisdiction j USING (jurisdiction_id)
      JOIN financial_transaction f ON f.transaction_type = 'PAYOUT' AND f.status = 'POSTED'
      JOIN invoice_line l ON l.transaction_id = f.transaction_id AND l.transaction_occurred_at = f.occurred_at
      JOIN invoice i ON i.invoice_id = l.invoice_id AND i.direction = 'ISSUED_BY_MAGFI' AND i.status = 'ISSUED'
       AND NOT EXISTS (SELECT 1 FROM invoice n WHERE n.replaces_invoice_id = i.invoice_id)   -- yerine yenisi kesilen fatura iki kez sayılmaz
      CROSS JOIN LATERAL (SELECT fn_tax_point(t.tax_point_basis, f.tax_point_date, f.service_date, i.issue_date) AS day) p
      CROSS JOIN LATERAL (SELECT fn_supply_share(t.place_of_supply_basis, t.jurisdiction_id, f.campaign_id, f.community_id,
                                                 f.owner_country_id, f.advertiser_country_id, f.billing_entity_id) AS share) sh
      LEFT JOIN LATERAL (SELECT COALESCE((SELECT k.rate FROM fn_fx_pick(f.currency_code, j.reporting_currency, t.jurisdiction_id, 'TAX_REPORTING', f.occurred_at) k),
                                         (SELECT r.rate FROM fx_rate r WHERE r.base_currency = f.currency_code AND r.quote_currency = j.reporting_currency
                                             AND r.rate_type = 'BUY' AND r.review_status = 'ACCEPTED' AND r.valid_from <= f.occurred_at
                                           ORDER BY r.valid_from DESC LIMIT 1)) AS rate
                          WHERE f.currency_code <> j.reporting_currency AND sh.share > 0) fx ON TRUE
     WHERE t.tax_class = 'PERIODIC' AND t.base_method <> 'PERIOD_PROFIT' AND t.valid_period @> p.day AND sh.share > 0
       AND t.customer_status IN ('ANY', CASE WHEN f.advertiser_billed THEN f.advertiser_status ELSE f.owner_status END)
       AND (t.entity_tax_regime = fn_entity_regime(COALESCE(f.billing_entity_id, i.legal_entity_id), t.jurisdiction_id, p.day)
            OR (t.entity_tax_regime = 'ANY' AND NOT EXISTS (   -- rejime özel kural varsa genel kural uygulanmaz
                 SELECT 1 FROM tax_rule s WHERE s.tax_class = 'PERIODIC' AND s.jurisdiction_id = t.jurisdiction_id AND s.tax_type = t.tax_type
                    AND s.service_type = t.service_type AND s.valid_period @> p.day
                    AND s.entity_tax_regime = fn_entity_regime(COALESCE(f.billing_entity_id, i.legal_entity_id), t.jurisdiction_id, p.day))))
), m AS (
    SELECT rule_code, version, tax_type, rate, threshold_amount, iso_country_code, reporting_currency, legal_entity_id, period_month,
           round(sum(revenue), 2) AS revenue, count(*) FILTER (WHERE revenue IS NULL) AS missing_rates
      FROM rev GROUP BY 1, 2, 3, 4, 5, 6, 7, 8, 9
), y AS (
    SELECT m.*, sum(m.revenue) OVER (PARTITION BY m.legal_entity_id, m.iso_country_code, m.tax_type, date_part('year', m.period_month) ORDER BY m.period_month) AS year_to_date,
           COALESCE((SELECT sum(p.revenue) FROM m p WHERE p.legal_entity_id = m.legal_entity_id AND p.iso_country_code = m.iso_country_code AND p.tax_type = m.tax_type
                        AND date_part('year', p.period_month) = date_part('year', m.period_month) - 1), 0) AS previous_year
      FROM m
), profit AS (   -- kurumlar vergisi: yılbaşından biriken kazanç üzerinden; önceki aylarda hesaplanan düşülür, zarar önceki kazancı azaltır
    SELECT t.rule_code, t.version, t.tax_type, t.rate, t.threshold_amount, j.iso_country_code, e.functional_currency, e.legal_entity_id, e.period_month,
           round(e.profit, 2) AS profit, e.missing_rates,
           round(sum(e.profit) OVER w, 2) AS ytd
      FROM v_entity_profit e JOIN legal_entity le USING (legal_entity_id) JOIN jurisdiction j ON j.jurisdiction_id = le.registration_country_id
      JOIN tax_rule t ON t.jurisdiction_id = j.jurisdiction_id AND t.tax_class = 'PERIODIC' AND t.base_method = 'PERIOD_PROFIT' AND t.valid_period @> e.period_month
       AND (t.entity_tax_regime = fn_entity_regime(e.legal_entity_id, j.jurisdiction_id, e.period_month)
            OR (t.entity_tax_regime = 'ANY' AND NOT EXISTS (SELECT 1 FROM tax_rule s WHERE s.tax_class = 'PERIODIC' AND s.jurisdiction_id = t.jurisdiction_id
                 AND s.tax_type = t.tax_type AND s.service_type = t.service_type AND s.valid_period @> e.period_month
                 AND s.entity_tax_regime = fn_entity_regime(e.legal_entity_id, j.jurisdiction_id, e.period_month))))
    WINDOW w AS (PARTITION BY e.legal_entity_id, t.tax_type, date_part('year', e.period_month) ORDER BY e.period_month)
), due AS (
    SELECT p.*, p.ytd > COALESCE(p.threshold_amount, 0) AS is_due,
           CASE WHEN p.ytd > COALESCE(p.threshold_amount, 0) THEN round(p.ytd * p.rate, 2) ELSE 0 END AS tax_ytd FROM profit p
)
SELECT y.period_month, y.iso_country_code, y.tax_type, y.rule_code, y.version, y.rate, y.reporting_currency AS currency_code, y.revenue, y.year_to_date,
       y.threshold_amount, (GREATEST(y.year_to_date, y.previous_year) > COALESCE(y.threshold_amount, 0)) AS is_due,
       CASE WHEN GREATEST(y.year_to_date, y.previous_year) > COALESCE(y.threshold_amount, 0) THEN round(y.revenue * y.rate, 2) ELSE 0 END AS tax_amount,
       y.missing_rates, y.legal_entity_id, le.legal_name AS legal_entity
  FROM y JOIN legal_entity le USING (legal_entity_id)
UNION ALL
SELECT d.period_month, d.iso_country_code, d.tax_type, d.rule_code, d.version, d.rate, d.functional_currency, d.profit, d.ytd, d.threshold_amount, d.is_due,
       d.tax_ytd - COALESCE(lag(d.tax_ytd) OVER (PARTITION BY d.legal_entity_id, d.tax_type, date_part('year', d.period_month) ORDER BY d.period_month), 0),
       d.missing_rates, d.legal_entity_id, le.legal_name
  FROM due d JOIN legal_entity le USING (legal_entity_id);

-- AB B2B raporu (620): satırda geçerli faturanın numarası görünür
CREATE OR REPLACE VIEW v_eu_b2b_reverse_charge AS
SELECT t.transaction_id, t.transaction_occurred_at AS occurred_at, t.tax_point_date,
       date_trunc('month', t.tax_point_date)::date AS period_month,
       j.iso_country_code, le.legal_name AS legal_entity,
       c.crm_account_id, c.display_name AS customer, fn_tax_number(c.crm_account_id) AS customer_vat_number,
       CASE WHEN f.advertiser_billed THEN f.advertiser_status ELSE f.owner_status END AS customer_status,
       t.tax_type, t.taxable_base, t.rate, t.tax_amount, t.currency_code,
       t.liable_party, inv.invoice_number,
       t.reverses_tax_line_id IS NOT NULL AS is_reversal
  FROM tax_line t
  JOIN jurisdiction j ON j.jurisdiction_id = t.jurisdiction_id AND j.residency_region = 'EU'
  JOIN legal_entity le ON le.legal_entity_id = t.legal_entity_id
  JOIN financial_transaction f ON f.transaction_id = t.transaction_id AND f.occurred_at = t.transaction_occurred_at
  JOIN crm_account c ON c.crm_account_id = CASE WHEN f.advertiser_billed THEN f.advertiser_id ELSE f.community_owner_id END
  LEFT JOIN LATERAL (SELECT inv.invoice_number FROM invoice_line il JOIN invoice inv USING (invoice_id)
                      WHERE il.transaction_id = t.transaction_id AND il.transaction_occurred_at = t.transaction_occurred_at
                        AND inv.document_type = 'INVOICE' ORDER BY (inv.status = 'ISSUED') DESC, (inv.replaces_invoice_id IS NOT NULL) DESC, inv.invoice_id LIMIT 1) inv ON TRUE
 WHERE t.reason_code = 'REVERSE_CHARGE' AND NOT t.is_input_vat
   AND CASE WHEN f.advertiser_billed THEN f.advertiser_status ELSE f.owner_status END = 'B2B';
