-- =====================================================================
-- 430 · DAC7 ve AB B2B raporlama verisi (FR-42 [C], S3)
--   · DAC7 kapsamı yıl bazında açılıp kapatılır (dac7_scope). Kapsam analizi uygulanacağını gösterirse
--     finans ekibi o yılı açar; kapalı yılda satıcı raporu boş döner, dış sisteme gönderim reddedilir (MG053).
--   · AB'de yerleşik topluluk sahibi: vergi mukimliği (yoksa kayıt ülkesi) residency_region = 'EU' olan ülke.
--     AB üyeliği ülke listesine sabit yazılmaz; jurisdiction tablosundan okunur.
--   · Satıcı verisi (fn_dac7_sellers): ad ve vergi numarası şifreli alanlardan çözülür; çeyrek bazında kazanç
--     (DAC7 "consideration": ödenen tutardan komisyon ve kesilen vergi düşülmüş net tutar) ve işlem sayısı.
--     DAC7 alt sınırı: yılda 30'dan az işlem ve 2.000 EUR'dan az kazanç raporlanmaz (raporlanir sütunu).
--   · AB B2B raporu (v_eu_b2b_reverse_charge): REVERSE_CHARGE gerekçeli vergi satırı olan AB ülkesindeki B2B işlemler.
--   · Dış sisteme gönderim (fn_dac7_enqueue): raporlanacak her satıcı için external_compliance_queue'ya
--     target_system = 'DAC7' satırı; yük şifreli saklanır. Aynı yıl ikinci kez kuyruğa alınamaz (MG054).
-- =====================================================================
SET search_path = magfi, public;

INSERT INTO error_code (sqlstate, name, category, http_status, is_retryable, message_tr, message_en) VALUES
 ('MG053','DAC7_OUT_OF_SCOPE','BUSINESS',409,FALSE,
  'Bu yıl DAC7 kapsamında değil; önce kapsam kararını açın.',
  'This year is not within DAC7 scope; enable the scope decision first.'),
 ('MG054','DAC7_ALREADY_QUEUED','BUSINESS',409,FALSE,
  'Bu yılın DAC7 verisi zaten gönderim kuyruğunda.',
  'DAC7 data for this year is already in the submission queue.');

-- ---------------------------------------------------------------------
-- Kapsam parametresi: yıl başına tek karar; değişiklik denetim izine (audit_log) düşer
-- ---------------------------------------------------------------------
CREATE TABLE dac7_scope (
    reporting_year   INT         PRIMARY KEY CHECK (reporting_year BETWEEN 2023 AND 2100),   -- DAC7 ilk raporlama yılı 2023
    in_scope         BOOLEAN     NOT NULL,
    note             TEXT        NOT NULL CHECK (length(trim(note)) > 0),                    -- kapsam analizinin özeti
    decided_by       BIGINT      NOT NULL REFERENCES crm_account(crm_account_id),
    decided_at       TIMESTAMPTZ NOT NULL DEFAULT now()
);
CREATE TRIGGER dac7_scope_audit AFTER INSERT OR UPDATE OR DELETE ON dac7_scope
    FOR EACH ROW EXECUTE FUNCTION fn_audit_row('reporting_year');

CREATE FUNCTION fn_dac7_in_scope(p_year INT) RETURNS BOOLEAN
LANGUAGE sql STABLE SET search_path = magfi, public AS $$
    SELECT COALESCE((SELECT in_scope FROM dac7_scope WHERE reporting_year = p_year), FALSE);
$$;

CREATE FUNCTION fn_dac7_set_scope(p_year INT, p_in_scope BOOLEAN, p_note TEXT, p_actor BIGINT) RETURNS VOID
LANGUAGE plpgsql SET search_path = magfi, public AS $$
BEGIN
    IF NOT fn_is_finance(p_actor) THEN
        RAISE EXCEPTION 'DAC7 kapsam kararı yetkisi yok' USING ERRCODE = '42501';
    END IF;
    IF NULLIF(trim(p_note), '') IS NULL THEN
        RAISE EXCEPTION 'Kapsam kararının gerekçesi zorunludur' USING ERRCODE = '22023';
    END IF;
    INSERT INTO dac7_scope (reporting_year, in_scope, note, decided_by) VALUES (p_year, p_in_scope, trim(p_note), p_actor)
    ON CONFLICT (reporting_year) DO UPDATE
       SET in_scope = EXCLUDED.in_scope, note = EXCLUDED.note, decided_by = EXCLUDED.decided_by, decided_at = now();
END $$;

-- ---------------------------------------------------------------------
-- DAC7 alt sınırı ve EUR karşılığı
-- ---------------------------------------------------------------------
-- Kazancın EUR karşılığı bulunamazsa satıcı ihtiyatlı olarak raporlanır.
CREATE FUNCTION fn_dac7_reportable(p_activities NUMERIC, p_consideration_eur NUMERIC) RETURNS BOOLEAN
LANGUAGE sql IMMUTABLE AS $$
    SELECT p_activities >= 30 OR p_consideration_eur IS NULL OR p_consideration_eur >= 2000;
$$;

-- Yıl sonundaki TCMB alış kurlarıyla X → EUR (X/TRY ÷ EUR/TRY). Kur yoksa NULL.
CREATE FUNCTION fn_to_eur(p_amount NUMERIC, p_currency CHAR(3), p_at TIMESTAMPTZ) RETURNS NUMERIC
LANGUAGE sql STABLE SET search_path = magfi, public AS $$
    SELECT CASE
        WHEN p_amount IS NULL THEN NULL
        WHEN p_currency = 'EUR' THEN p_amount
        WHEN p_currency = 'TRY' THEN round(p_amount / (SELECT rate FROM fn_fx_rate_at('EUR', 'TRY', p_at)), 4)
        ELSE round(p_amount * (SELECT rate FROM fn_fx_rate_at(p_currency, 'TRY', p_at))
                            / (SELECT rate FROM fn_fx_rate_at('EUR', 'TRY', p_at)), 4)
    END;
$$;

-- ---------------------------------------------------------------------
-- Satıcı verisi (yıllık). Kapsam kapalıysa boş döner; ekran "kapsam dışı" bilgisini ayrıca gösterir.
-- Tutarlar işlemin para birimindedir (kampanya parası); para birimi başına bir satır.
-- ---------------------------------------------------------------------
CREATE FUNCTION fn_dac7_sellers(p_year INT)
RETURNS TABLE (crm_account_id BIGINT, seller_name TEXT, party_type TEXT, tax_number TEXT, address_country CHAR(2),
               tax_residence CHAR(2), currency_code CHAR(3),
               q1_consideration NUMERIC, q2_consideration NUMERIC, q3_consideration NUMERIC, q4_consideration NUMERIC,
               q1_activities BIGINT, q2_activities BIGINT, q3_activities BIGINT, q4_activities BIGINT,
               total_consideration NUMERIC, total_activities BIGINT, fees NUMERIC, taxes_withheld NUMERIC,
               consideration_eur NUMERIC, reportable BOOLEAN)
LANGUAGE sql STABLE SET search_path = magfi, public AS $$
    WITH sellers AS (
        SELECT c.crm_account_id, c.party_type, c.display_name, c.full_name_enc,
               jc.iso_country_code AS address_country, jt.iso_country_code AS tax_residence
          FROM crm_account c
          JOIN jurisdiction jc ON jc.jurisdiction_id = c.country_id
          JOIN jurisdiction jt ON jt.jurisdiction_id = COALESCE(c.tax_residence_country_id, c.country_id)
         WHERE c.role = 'COMMUNITY_OWNER' AND jt.residency_region = 'EU'
    ), activity AS (
        SELECT f.community_owner_id AS crm_account_id, f.currency_code, extract(quarter FROM f.tax_point_date)::INT AS q,
               f.amount - COALESCE(i.commission, 0) - f.withholding_amount AS consideration,
               COALESCE(i.commission, 0) AS fee, f.withholding_amount AS withheld
          FROM financial_transaction f
          LEFT JOIN LATERAL (SELECT sum(il.net_amount + il.tax_amount) AS commission
                               FROM invoice_line il JOIN invoice inv USING (invoice_id)
                              WHERE il.transaction_id = f.transaction_id AND il.transaction_occurred_at = f.occurred_at
                                AND inv.document_type = 'INVOICE') i ON TRUE
         WHERE f.transaction_type = 'PAYOUT' AND f.status = 'POSTED'
           AND f.tax_point_date >= make_date(p_year, 1, 1) AND f.tax_point_date < make_date(p_year + 1, 1, 1)
    ), totals AS (
        SELECT a.crm_account_id, a.currency_code,
               COALESCE(sum(a.consideration) FILTER (WHERE q = 1), 0) AS q1c, COALESCE(sum(a.consideration) FILTER (WHERE q = 2), 0) AS q2c,
               COALESCE(sum(a.consideration) FILTER (WHERE q = 3), 0) AS q3c, COALESCE(sum(a.consideration) FILTER (WHERE q = 4), 0) AS q4c,
               count(*) FILTER (WHERE q = 1) AS q1n, count(*) FILTER (WHERE q = 2) AS q2n,
               count(*) FILTER (WHERE q = 3) AS q3n, count(*) FILTER (WHERE q = 4) AS q4n,
               sum(a.consideration) AS total, count(*) AS n, sum(a.fee) AS fees, sum(a.withheld) AS withheld
          FROM activity a GROUP BY a.crm_account_id, a.currency_code
    )
    SELECT s.crm_account_id,
           COALESCE(pgp_sym_decrypt(s.full_name_enc, fn_data_key()), s.display_name),
           s.party_type, fn_tax_number(s.crm_account_id), s.address_country, s.tax_residence, t.currency_code,
           t.q1c, t.q2c, t.q3c, t.q4c, t.q1n, t.q2n, t.q3n, t.q4n, t.total, t.n, t.fees, t.withheld,
           e.eur,
           -- alt sınır satıcının tüm para birimlerindeki toplamına göre değerlendirilir
           fn_dac7_reportable(sum(t.n) OVER w, CASE WHEN bool_and(e.eur IS NOT NULL) OVER w THEN sum(e.eur) OVER w END)
      FROM sellers s
      JOIN totals t USING (crm_account_id)
      CROSS JOIN LATERAL (SELECT fn_to_eur(t.total, t.currency_code, make_date(p_year + 1, 1, 1)::timestamptz) AS eur) e
     WHERE fn_dac7_in_scope(p_year)
    WINDOW w AS (PARTITION BY s.crm_account_id)
     ORDER BY s.address_country, s.crm_account_id, t.currency_code;
$$;

-- ---------------------------------------------------------------------
-- AB içindeki B2B ters yükümlülük işlemleri (FR-42 ikinci cümle, S3)
-- ---------------------------------------------------------------------
CREATE VIEW v_eu_b2b_reverse_charge AS
SELECT t.transaction_id, t.transaction_occurred_at AS occurred_at, t.tax_point_date,
       date_trunc('month', t.tax_point_date)::date AS period_month,
       j.iso_country_code, le.legal_name AS legal_entity,
       c.crm_account_id, c.display_name AS customer, fn_tax_number(c.crm_account_id) AS customer_vat_number,
       f.owner_status AS customer_status, t.tax_type, t.taxable_base, t.rate, t.tax_amount, t.currency_code,
       t.liable_party, inv.invoice_number,
       t.reverses_tax_line_id IS NOT NULL AS is_reversal
  FROM tax_line t
  JOIN jurisdiction j ON j.jurisdiction_id = t.jurisdiction_id AND j.residency_region = 'EU'
  JOIN legal_entity le ON le.legal_entity_id = t.legal_entity_id
  JOIN financial_transaction f ON f.transaction_id = t.transaction_id AND f.occurred_at = t.transaction_occurred_at
  JOIN crm_account c ON c.crm_account_id = f.community_owner_id
  LEFT JOIN LATERAL (SELECT inv.invoice_number FROM invoice_line il JOIN invoice inv USING (invoice_id)
                      WHERE il.transaction_id = t.transaction_id AND il.transaction_occurred_at = t.transaction_occurred_at
                        AND inv.document_type = 'INVOICE' ORDER BY inv.invoice_id LIMIT 1) inv ON TRUE
 WHERE t.reason_code = 'REVERSE_CHARGE' AND f.owner_status = 'B2B';

-- ---------------------------------------------------------------------
-- Dış sisteme gönderim (outbox). Yıl başına bir beyan (raporlanacak satıcı yoksa da: boş beyan / nil return),
-- satıcı-yıl başına bir kuyruk kaydı; yük şifreli.
-- ---------------------------------------------------------------------
CREATE TABLE dac7_filing (
    reporting_year     INT        PRIMARY KEY REFERENCES dac7_scope(reporting_year),
    seller_count       INT        NOT NULL CHECK (seller_count >= 0),
    created_by         BIGINT     NOT NULL REFERENCES crm_account(crm_account_id),
    created_at         TIMESTAMPTZ NOT NULL DEFAULT now()
);
CREATE TRIGGER dac7_filing_append_only BEFORE UPDATE OR DELETE ON dac7_filing
    FOR EACH ROW EXECUTE FUNCTION fn_append_only();

CREATE TABLE dac7_submission (
    dac7_submission_id BIGINT     GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    reporting_year     INT        NOT NULL REFERENCES dac7_filing(reporting_year),
    crm_account_id     BIGINT     NOT NULL REFERENCES crm_account(crm_account_id),
    queue_id           BIGINT     NOT NULL UNIQUE REFERENCES external_compliance_queue(queue_id),
    created_by         BIGINT     NOT NULL REFERENCES crm_account(crm_account_id),
    created_at         TIMESTAMPTZ NOT NULL DEFAULT now(),
    UNIQUE (reporting_year, crm_account_id)
);
CREATE TRIGGER dac7_submission_append_only BEFORE UPDATE OR DELETE ON dac7_submission
    FOR EACH ROW EXECUTE FUNCTION fn_append_only();

CREATE FUNCTION fn_dac7_enqueue(p_year INT, p_actor BIGINT) RETURNS INT
LANGUAGE plpgsql SET search_path = magfi, public AS $$
DECLARE s RECORD; v_payload JSONB; v_queue BIGINT; v_n INT := 0;
BEGIN
    IF NOT fn_is_finance(p_actor) THEN
        RAISE EXCEPTION 'DAC7 gönderim yetkisi yok' USING ERRCODE = '42501';
    END IF;
    IF NOT fn_dac7_in_scope(p_year) THEN
        RAISE EXCEPTION 'DAC7 kapsamı kapalı: %', p_year USING ERRCODE = 'MG053';
    END IF;
    PERFORM pg_advisory_xact_lock(hashtext('dac7_enqueue'), p_year);   -- aynı yıl için eşzamanlı iki gönderim olmasın
    IF EXISTS (SELECT 1 FROM dac7_filing WHERE reporting_year = p_year) THEN
        RAISE EXCEPTION 'DAC7 verisi zaten kuyrukta: %', p_year USING ERRCODE = 'MG054';
    END IF;
    -- beyan önce yazılır (satıcı kayıtları ona bağlı); raporlanacak satıcı yoksa boş beyan olarak kalır
    INSERT INTO dac7_filing (reporting_year, seller_count, created_by)
    SELECT p_year, count(DISTINCT x.crm_account_id), p_actor FROM fn_dac7_sellers(p_year) x WHERE x.reportable;
    FOR s IN SELECT x.crm_account_id, jsonb_agg(to_jsonb(x) - 'reportable' ORDER BY x.currency_code) AS rows
               FROM fn_dac7_sellers(p_year) x WHERE x.reportable GROUP BY x.crm_account_id ORDER BY x.crm_account_id LOOP
        v_payload := jsonb_build_object('reporting_year', p_year, 'seller', s.crm_account_id, 'amounts', s.rows);
        INSERT INTO external_compliance_queue (target_system, reference_type, reference_id, payload_hash, payload_enc, residency_region)
        VALUES ('DAC7', 'DAC7_SELLER_YEAR', s.crm_account_id, encode(digest(v_payload::text, 'sha256'), 'hex'),
                pgp_sym_encrypt(v_payload::text, fn_data_key()), 'EU')
        RETURNING queue_id INTO v_queue;
        INSERT INTO dac7_submission (reporting_year, crm_account_id, queue_id, created_by) VALUES (p_year, s.crm_account_id, v_queue, p_actor);
        v_n := v_n + 1;
    END LOOP;
    RETURN v_n;
END $$;

GRANT SELECT ON dac7_scope, dac7_filing, dac7_submission, v_eu_b2b_reverse_charge TO magfi_app, magfi_auditor, magfi_reporting;
GRANT INSERT, UPDATE ON dac7_scope TO magfi_app;
GRANT INSERT ON dac7_filing, dac7_submission TO magfi_app;
GRANT EXECUTE ON FUNCTION fn_dac7_in_scope(INT), fn_dac7_set_scope(INT, BOOLEAN, TEXT, BIGINT), fn_dac7_reportable(NUMERIC, NUMERIC),
                          fn_to_eur(NUMERIC, CHAR, TIMESTAMPTZ), fn_dac7_sellers(INT), fn_dac7_enqueue(INT, BIGINT) TO magfi_app;
