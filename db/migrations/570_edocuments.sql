-- 570 · Beyana hazır veri ve e-belge kuyruğu (FR-41, FR-33, FR-49, S8, S13)
--   · Belge verisi (fn_edocument_data) bütün ülkeler için aynıdır; ülkenin biçimini uygulamadaki eklenti üretir (app/services/edoc/).
--     Yeni biçim: bir eklenti dosyası + edocument_format satırı. Eklentisi olmayan biçimin belgesi kuyrukta bekler (S8).
--   · Hangi belgenin üretileceği tüzel kişilik–yargı alanı yükümlülüğünden gelir (einvoice_required, einvoice_format); ülke adı
--     kodda aranmaz. Fatura ve düzeltme belgesi, ödemeyle aynı işlemde yükü ve yükün özetiyle kuyruğa yazılır.
--   · Beyan verisi (stopaj, SAF-T) aylık üretilir; değişen dönem yeni sürümle yeniden kuyruğa yazılır (düzeltme beyanı).
SET search_path = magfi, public;

INSERT INTO error_code (sqlstate, name, category, http_status, is_retryable, message_tr, message_en) VALUES
 ('MG071','OBLIGATION_INVALID','VALIDATION',400,FALSE,
  'Yükümlülük geçersiz: başlangıç bugünden önce olamaz, e-belge yükümlülüğü için biçim seçilmelidir.',
  'Invalid obligation: the start date cannot be in the past, and an e-document obligation needs a format.'),
 ('MG072','DECLARATION_NOT_ALLOWED','BUSINESS',409,FALSE,
  'Beyan kuyruğa yazılamadı: ay bitmiş olmalı, tüzel kişiliğin o ülkede yükümlülüğü bulunmalı ve veri son gönderimden beri değişmiş olmalıdır.',
  'The declaration was not queued: the month must be over, the entity must have the obligation there, and the data must have changed since the last submission.'),
 ('MG073','EDOCUMENT_NOT_RETRYABLE','BUSINESS',409,FALSE,
  'Belge yeniden gönderilemez: yalnız elle incelemedeki ve yükümlülüğü süren belge yeniden gönderilir.',
  'The document cannot be resent: only documents in manual review with an active obligation can be resent.');

INSERT INTO external_service (service_code, description) VALUES
 ('GIB_BEYAN',     'GİB stopaj beyanı (FR-41)'),
 ('ANAF_EFACTURA', 'Romanya RO e-Factura gönderimi (FR-41)'),
 ('ANAF_SAFT',     'Romanya SAF-T D406 gönderimi (FR-41)'),
 ('IS_ESF',        'Kazakistan IS ESF gönderimi (FR-41)'),
 ('ZATCA_FATOORA', 'Suudi Arabistan FATOORA gönderimi (FR-41)');

CREATE TABLE edocument_format (
    format_code  TEXT    PRIMARY KEY CHECK (format_code ~ '^[A-Z0-9-]{2,20}$'),
    country_code CHAR(2) NOT NULL,
    kind         TEXT    NOT NULL CHECK (kind IN ('INVOICE','WITHHOLDING','LEDGER')),
    service_code TEXT    NOT NULL REFERENCES external_service(service_code),
    description  TEXT    NOT NULL,
    parameters   JSONB   NOT NULL DEFAULT '{}'::JSONB      -- biçimin sabitleri: belediye ve hizmet kodu gibi
);
INSERT INTO edocument_format VALUES
 ('UBL-TR',      'TR', 'INVOICE',     'GIB_EFATURA',   'e-Fatura / e-Arşiv Fatura (UBL-TR)', '{}'),
 ('TR-MUHTASAR', 'TR', 'WITHHOLDING', 'GIB_BEYAN',     'Stopaj beyanı (muhtasar)', '{}'),
 ('NFS-E',       'BR', 'INVOICE',     'NFSE',          'NFS-e ulusal standart (DPS)', '{"municipality": "3550308", "service_code": "170601"}'),
 ('RO-CIUS',     'RO', 'INVOICE',     'ANAF_EFACTURA', 'RO e-Factura (UBL 2.1, CIUS-RO)', '{}'),
 ('RO-SAFT',     'RO', 'LEDGER',      'ANAF_SAFT',     'SAF-T (D406)', '{}'),
 ('ESF',         'KZ', 'INVOICE',     'IS_ESF',        'IS ESF elektronik fatura', '{}'),
 ('FATOORA',     'SA', 'INVOICE',     'ZATCA_FATOORA', 'FATOORA (UBL 2.1, ZATCA)', '{}');

ALTER TABLE data_exchange_job DROP CONSTRAINT data_exchange_job_job_type_check;
ALTER TABLE data_exchange_job ADD CONSTRAINT data_exchange_job_job_type_check CHECK (job_type IN (
    'PSP_STATEMENT','FX_RATES_TCMB','REPORT_XLSX','EINVOICE_UBL_TR','EINVOICE_NFSE','EINVOICE_RO','DSR_EXPORT','EDOCUMENT'));

ALTER TABLE legal_entity ADD COLUMN address JSONB;   -- {street, city, region, postal_code}; bazı biçimlerde zorunlu
ALTER TABLE external_compliance_queue ADD COLUMN document_format TEXT;
ALTER TABLE external_compliance_queue ADD COLUMN document_hash CHAR(64);   -- gönderilen dosyanın özeti
ALTER TABLE external_compliance_queue ADD COLUMN superseded_by BIGINT;     -- yerine yazılan kaydın numarası (fn_edocument_retry)
-- Yerine yenisi yazılan kayıt sapma sayılmaz; açık iş yeni kayıttır.
CREATE OR REPLACE VIEW v_recon_outbox AS
SELECT q.queue_id, q.target_system, q.reference_type, q.reference_id, q.status, q.attempts,
       now() - q.created_at AS age
  FROM external_compliance_queue q
 WHERE q.superseded_by IS NULL
   AND (q.status IN ('MANUAL_REVIEW','REJECTED')
        OR (q.status IN ('PENDING','SENT') AND q.created_at < now() - INTERVAL '24 hours'));
UPDATE external_compliance_queue SET document_format = 'UBL-TR' WHERE target_system = 'GIB_EFATURA';
CREATE INDEX ecq_reference_ix ON external_compliance_queue (reference_type, reference_id);

-- Belgenin ortak verisi. p_country: hangi ülkeye verileceği (yerel tutarlar o ülkenin raporlama para birimiyle).
-- Düzeltme belgesinde "taxes" düzeltilen kısım, "after" faturadan geriye kalandır.
CREATE FUNCTION fn_edocument_data(p_type TEXT, p_id BIGINT, p_country BIGINT) RETURNS JSONB
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = magfi, public AS $$
DECLARE i RECORD; n credit_note; f RECORD; c RECORD; e RECORD; pc RECORD; v_cur CHAR(3); v_rate NUMERIC; v_old NUMERIC := 0; v_new NUMERIC;
        v_taxes JSONB; v_after JSONB; v_lines JSONB; v_tax_l NUMERIC; v_after_l NUMERIC; v_done RECORD; v_at TIMESTAMPTZ;
BEGIN
    IF p_type = 'CREDIT_NOTE' THEN
        SELECT * INTO n FROM credit_note WHERE credit_note_id = p_id;
        IF NOT FOUND THEN RAISE EXCEPTION 'Düzeltme belgesi bulunamadı: %', p_id USING ERRCODE = 'P0002'; END IF;
    END IF;
    SELECT * INTO i FROM invoice WHERE invoice_id = CASE WHEN p_type = 'CREDIT_NOTE' THEN n.original_invoice_id ELSE p_id END;
    IF NOT FOUND THEN RAISE EXCEPTION 'Fatura bulunamadı: %', p_id USING ERRCODE = 'P0002'; END IF;
    SELECT ft.* INTO f FROM invoice_line il JOIN financial_transaction ft ON ft.transaction_id = il.transaction_id
       AND ft.occurred_at = il.transaction_occurred_at WHERE il.invoice_id = i.invoice_id ORDER BY il.line_no LIMIT 1;
    SELECT a.*, j.iso_country_code AS iso, j.name AS country_name INTO c FROM crm_account a JOIN jurisdiction j ON j.jurisdiction_id = a.country_id
     WHERE a.crm_account_id = i.counterparty_id;
    SELECT le.*, j.iso_country_code AS iso, j.name AS country_name INTO e FROM legal_entity le
      JOIN jurisdiction j ON j.jurisdiction_id = le.registration_country_id WHERE le.legal_entity_id = i.legal_entity_id;
    SELECT reporting_currency INTO v_cur FROM jurisdiction WHERE jurisdiction_id = p_country;
    v_at := COALESCE(f.occurred_at, i.issue_date::TIMESTAMPTZ);
    IF v_cur = i.currency_code THEN v_rate := 1;
    ELSE
        SELECT rate INTO v_rate FROM fn_fx_rate_at(i.currency_code, v_cur, v_at);
        IF v_rate IS NULL THEN   -- doğrudan kur yoksa ters ya da TRY üzerinden çapraz
            SELECT round(1 / rate, 10) INTO v_rate FROM fn_fx_rate_at(v_cur, i.currency_code, v_at);
        END IF;
        IF v_rate IS NULL THEN
            SELECT round(a.rate / b.rate, 10) INTO v_rate FROM fn_fx_rate_at(i.currency_code, 'TRY', v_at) a, fn_fx_rate_at(v_cur, 'TRY', v_at) b;
        END IF;
    END IF;

    v_new := COALESCE(f.amount, 1);
    IF p_type = 'CREDIT_NOTE' THEN
        SELECT * INTO pc FROM payout_correction WHERE journal_entry_id = n.journal_entry_id;
        IF FOUND THEN
            SELECT sum(amount) INTO v_new FROM payout_correction WHERE transaction_id = pc.transaction_id
               AND payout_correction_id <= pc.payout_correction_id;
            v_old := v_new - pc.amount;
        END IF;
    END IF;
    WITH t AS (
        SELECT t.tax_type, t.rate, t.reason_code, t.currency_code AS cur,
               fn_round_money(t.taxable_base * v_new / f.amount, t.currency_code) - fn_round_money(t.taxable_base * v_old / f.amount, t.currency_code) AS base,
               fn_round_money(t.tax_amount * v_new / f.amount, t.currency_code) - fn_round_money(t.tax_amount * v_old / f.amount, t.currency_code) AS amount,
               t.taxable_base - fn_round_money(t.taxable_base * v_new / f.amount, t.currency_code) AS base_after,
               t.tax_amount - fn_round_money(t.tax_amount * v_new / f.amount, t.currency_code) AS amount_after
          FROM tax_line t
         WHERE t.transaction_id = f.transaction_id AND t.transaction_occurred_at = f.occurred_at AND t.tax_type <> 'WHT'
           AND t.reverses_tax_line_id IS NULL AND NOT t.is_input_vat AND NOT t.is_correction)
    SELECT COALESCE(jsonb_agg(jsonb_build_object('type', tax_type, 'rate', rate, 'reason', reason_code, 'base', base, 'amount', amount,
                              'base_local', fn_round_money(base * v_rate, v_cur), 'amount_local', fn_round_money(amount * v_rate, v_cur)) ORDER BY tax_type), '[]'),
           COALESCE(jsonb_agg(jsonb_build_object('type', tax_type, 'rate', rate, 'reason', reason_code, 'base', base_after, 'amount', amount_after,
                              'base_local', fn_round_money(base_after * v_rate, v_cur), 'amount_local', fn_round_money(amount_after * v_rate, v_cur)) ORDER BY tax_type), '[]'),
           COALESCE(sum(fn_round_money(amount * v_rate, v_cur)), 0), COALESCE(sum(fn_round_money(amount_after * v_rate, v_cur)), 0)
      INTO v_taxes, v_after, v_tax_l, v_after_l FROM t;
    SELECT COALESCE(sum(net_amount), 0) AS net, COALESCE(sum(tax_amount), 0) AS tax INTO v_done FROM credit_note
     WHERE original_invoice_id = i.invoice_id AND status = 'ISSUED' AND p_type = 'CREDIT_NOTE' AND credit_note_id <= p_id;
    SELECT jsonb_agg(jsonb_build_object('no', line_no, 'description', description, 'net', net_amount, 'tax', tax_amount) ORDER BY line_no)
      INTO v_lines FROM invoice_line WHERE invoice_id = i.invoice_id;

    RETURN jsonb_build_object(
        'document', p_type, 'id', p_id,
        'number', CASE WHEN p_type = 'CREDIT_NOTE' THEN n.credit_note_number ELSE i.invoice_number END,
        'sequence', CASE WHEN p_type = 'CREDIT_NOTE' THEN n.credit_note_no ELSE i.invoice_no END,
        'issue_date', CASE WHEN p_type = 'CREDIT_NOTE' THEN n.issue_date ELSE i.issue_date END,
        'issued_at', to_char(CASE WHEN p_type = 'CREDIT_NOTE' THEN (SELECT posted_at FROM journal_entry WHERE journal_entry_id = n.journal_entry_id)
                                  ELSE v_at END AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"'),
        'currency', i.currency_code,
        'net', CASE WHEN p_type = 'CREDIT_NOTE' THEN n.net_amount ELSE i.net_amount END,
        'tax', CASE WHEN p_type = 'CREDIT_NOTE' THEN n.tax_amount ELSE i.tax_amount END,
        'gross', CASE WHEN p_type = 'CREDIT_NOTE' THEN n.net_amount + n.tax_amount ELSE i.gross_amount END,
        'taxes', v_taxes,
        'lines', CASE WHEN p_type = 'CREDIT_NOTE' THEN jsonb_build_array(jsonb_build_object('no', 1, 'net', n.net_amount, 'tax', n.tax_amount,
                      'description', v_lines -> 0 ->> 'description')) ELSE v_lines END,
        'local', CASE WHEN v_rate IS NOT NULL THEN jsonb_build_object('currency', v_cur, 'rate', v_rate,
                      'net', fn_round_money(CASE WHEN p_type = 'CREDIT_NOTE' THEN n.net_amount ELSE i.net_amount END * v_rate, v_cur), 'tax', v_tax_l) END,
        'supplier', jsonb_build_object('name', e.legal_name, 'tax_number', e.tax_number, 'country', e.iso, 'country_name', e.country_name,
                                       'address', COALESCE(e.address, '{}'::JSONB)),
        'customer', jsonb_strip_nulls(jsonb_build_object('ref', c.public_ref, 'name', c.display_name, 'status', c.b2b_status, 'party_type', c.party_type,
                      'country', c.iso, 'country_name', c.country_name, 'tax_id_valid', fn_has_valid_tax_id(c.crm_account_id),
                      'tax_number', pgp_sym_decrypt(fn_pii(c.tax_number_enc), fn_data_key()),
                      'address', pgp_sym_decrypt(fn_pii(c.address_enc), fn_data_key()))))
    || CASE WHEN p_type = 'CREDIT_NOTE' THEN jsonb_build_object('reason', n.reason,
        'original', jsonb_build_object('id', i.invoice_id, 'number', i.invoice_number, 'sequence', i.invoice_no, 'issue_date', i.issue_date),
        'after', jsonb_build_object('net', i.net_amount - v_done.net, 'tax', i.tax_amount - v_done.tax, 'taxes', v_after,
                                    'net_local', fn_round_money((i.net_amount - v_done.net) * v_rate, v_cur), 'tax_local', v_after_l))
       ELSE '{}'::JSONB END;
END $$;

-- Belge, yükümlülüğü olan her yargı alanının kuyruğuna yazılır; yükümlülük yoksa kuyruğa yazılmaz (veri yine indirilebilir).
CREATE FUNCTION fn_edocument_enqueue(p_type TEXT, p_id BIGINT) RETURNS INT
LANGUAGE plpgsql SECURITY DEFINER SET search_path = magfi, public AS $$
DECLARE i RECORD; o RECORD; v_date DATE; v_data TEXT; v_n INT := 0;
BEGIN
    SELECT inv.*, (SELECT ft.place_of_supply_id FROM invoice_line il JOIN financial_transaction ft ON ft.transaction_id = il.transaction_id
                      AND ft.occurred_at = il.transaction_occurred_at WHERE il.invoice_id = inv.invoice_id ORDER BY il.line_no LIMIT 1) AS supply_id
      INTO i FROM invoice inv
     WHERE inv.invoice_id = CASE WHEN p_type = 'CREDIT_NOTE' THEN (SELECT original_invoice_id FROM credit_note WHERE credit_note_id = p_id) ELSE p_id END;
    IF i.document_type <> 'INVOICE' OR i.direction <> 'ISSUED_BY_MAGFI' THEN RETURN 0; END IF;
    v_date := CASE WHEN p_type = 'CREDIT_NOTE' THEN (SELECT issue_date FROM credit_note WHERE credit_note_id = p_id) ELSE i.issue_date END;
    FOR o IN SELECT ob.jurisdiction_id, ob.einvoice_format, j.residency_region, COALESCE(ef.service_code, ob.einvoice_format) AS target
               FROM entity_jurisdiction_obligation ob JOIN jurisdiction j USING (jurisdiction_id)
               LEFT JOIN edocument_format ef ON ef.format_code = ob.einvoice_format
              WHERE ob.legal_entity_id = i.legal_entity_id AND ob.jurisdiction_id IN (i.jurisdiction_id, i.supply_id)
                AND ob.einvoice_required AND ob.valid_period @> v_date ORDER BY ob.jurisdiction_id LOOP
        CONTINUE WHEN EXISTS (SELECT 1 FROM external_compliance_queue q WHERE q.reference_type = p_type AND q.reference_id = p_id
                                 AND q.document_format = o.einvoice_format AND q.status <> 'REJECTED');
        BEGIN
            v_data := fn_edocument_data(p_type, p_id, o.jurisdiction_id)::TEXT;
            INSERT INTO external_compliance_queue (target_system, reference_type, reference_id, payload_hash, payload_enc, residency_region, document_format)
            VALUES (o.target, p_type, p_id, encode(digest(v_data, 'sha256'), 'hex'), pgp_sym_encrypt(v_data, fn_data_key()), o.residency_region, o.einvoice_format);
        EXCEPTION WHEN SQLSTATE 'MG064' THEN
            -- Kişisel verinin bölge düğümü kapalı: ödeme durmaz. Kayıt yüksüz bekler, işçi yükü düğüm açılınca üretir (NFR-10).
            INSERT INTO external_compliance_queue (target_system, reference_type, reference_id, payload_hash, residency_region, document_format)
            VALUES (o.target, p_type, p_id, encode(digest(p_type || ':' || p_id, 'sha256'), 'hex'), o.residency_region, o.einvoice_format);
        END;
        v_n := v_n + 1;
    END LOOP;
    RETURN v_n;
END $$;

-- İşlemin sonunda çalışır: satırlar, vergi satırları ve düzeltme kaydı o anda tamamdır.
CREATE FUNCTION fn_edocument_queue() RETURNS TRIGGER LANGUAGE plpgsql SET search_path = magfi, public AS $$
BEGIN
    IF TG_TABLE_NAME = 'invoice' THEN PERFORM fn_edocument_enqueue('INVOICE', NEW.invoice_id);
    ELSE PERFORM fn_edocument_enqueue('CREDIT_NOTE', NEW.credit_note_id); END IF;
    RETURN NULL;
END $$;
CREATE CONSTRAINT TRIGGER invoice_edocument AFTER INSERT ON invoice DEFERRABLE INITIALLY DEFERRED
    FOR EACH ROW WHEN (NEW.document_type = 'INVOICE' AND NEW.direction = 'ISSUED_BY_MAGFI') EXECUTE FUNCTION fn_edocument_queue();
CREATE CONSTRAINT TRIGGER credit_note_edocument AFTER INSERT ON credit_note DEFERRABLE INITIALLY DEFERRED
    FOR EACH ROW EXECUTE FUNCTION fn_edocument_queue();

-- İşçinin okuduğu yük: kuyruktaki yük; yüksüz (eski ya da düğüm kapalıyken yazılmış) kayıtta canlı veri.
-- chain: aynı biçimde daha önce gönderilen belge sayısı ve sonuncusunun özeti; previous_*: aynı faturanın önceki belgesi.
CREATE FUNCTION fn_edocument_job(p_queue BIGINT) RETURNS JSONB
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = magfi, public AS $$
DECLARE q RECORD; v JSONB; v_inv BIGINT; p RECORD; v_ent BIGINT; v_count BIGINT; v_hash TEXT;
BEGIN
    SELECT * INTO q FROM external_compliance_queue WHERE queue_id = p_queue;
    IF NOT FOUND THEN RAISE EXCEPTION 'Outbox kaydı bulunamadı' USING ERRCODE = 'P0002'; END IF;
    v := fn_outbox_payload(p_queue)::JSONB;
    IF q.reference_type NOT IN ('INVOICE','CREDIT_NOTE') THEN RETURN v; END IF;
    IF v IS NULL THEN
        v := fn_edocument_data(q.reference_type, q.reference_id, (SELECT j.jurisdiction_id FROM edocument_format ef
                JOIN jurisdiction j ON j.iso_country_code = ef.country_code AND j.level = 'COUNTRY' WHERE ef.format_code = q.document_format));
    END IF;
    v_inv := COALESCE((v #>> '{original,id}')::BIGINT, q.reference_id);
    SELECT legal_entity_id INTO v_ent FROM invoice WHERE invoice_id = v_inv;
    IF q.reference_type = 'CREDIT_NOTE' THEN
        SELECT x.status, x.external_ref INTO p FROM external_compliance_queue x
         WHERE x.document_format = q.document_format AND x.queue_id <> q.queue_id AND x.status <> 'REJECTED'
           AND (x.reference_type = 'INVOICE' OR x.reference_id < q.reference_id)
           AND ((x.reference_type = 'INVOICE' AND x.reference_id = v_inv)
             OR (x.reference_type = 'CREDIT_NOTE' AND x.reference_id IN (SELECT credit_note_id FROM credit_note WHERE original_invoice_id = v_inv)))
         ORDER BY (x.reference_type = 'CREDIT_NOTE') DESC, x.reference_id DESC LIMIT 1;   -- en son düzeltme, yoksa fatura
        v := v || jsonb_build_object('previous_status', p.status, 'previous_ref', p.external_ref);
    END IF;
    IF q.document_format = 'FATOORA' THEN   -- yalnız zincirli biçimde gerekir; diğerlerinde sayım yapılmaz
        SELECT count(*), (array_agg(x.document_hash ORDER BY x.queue_id DESC))[1] INTO v_count, v_hash
          FROM external_compliance_queue x
         WHERE x.document_format = q.document_format AND x.queue_id < q.queue_id AND x.document_hash IS NOT NULL
           AND v_ent = (SELECT inv.legal_entity_id FROM invoice inv WHERE inv.invoice_id = CASE WHEN x.reference_type = 'INVOICE' THEN x.reference_id
                          ELSE (SELECT original_invoice_id FROM credit_note WHERE credit_note_id = x.reference_id) END);
        v := v || jsonb_build_object('chain', jsonb_build_object('count', v_count, 'hash', v_hash));
    END IF;
    RETURN v;
END $$;

-- Elle incelemeye düşen belge, eksik tamamlanınca (ör. adres, kur) güncel veriyle yeni kayıt olarak kuyruğa yazılır; eskisi iz olarak kalır.
CREATE FUNCTION fn_edocument_retry(p_queue BIGINT, p_actor BIGINT) RETURNS BIGINT
LANGUAGE plpgsql SECURITY DEFINER SET search_path = magfi, public AS $$
DECLARE q RECORD; v_id BIGINT;
BEGIN
    IF NOT fn_is_finance(p_actor) THEN RAISE EXCEPTION 'e-Belge yetkisi yok' USING ERRCODE = '42501'; END IF;
    SELECT * INTO q FROM external_compliance_queue WHERE queue_id = p_queue AND reference_type IN ('INVOICE','CREDIT_NOTE') FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'e-Belge kaydı bulunamadı' USING ERRCODE = 'P0002'; END IF;
    IF q.status <> 'MANUAL_REVIEW' THEN RAISE EXCEPTION 'Kayıt elle incelemede değil: %', q.status USING ERRCODE = 'MG073'; END IF;
    UPDATE external_compliance_queue SET status = 'REJECTED', updated_at = now() WHERE queue_id = p_queue;
    PERFORM fn_edocument_enqueue(q.reference_type, q.reference_id);
    SELECT queue_id INTO v_id FROM external_compliance_queue WHERE reference_type = q.reference_type AND reference_id = q.reference_id
       AND document_format = q.document_format AND status = 'PENDING';
    IF v_id IS NULL THEN RAISE EXCEPTION 'Yükümlülük artık yok' USING ERRCODE = 'MG073'; END IF;
    UPDATE external_compliance_queue SET superseded_by = v_id WHERE queue_id = p_queue;
    RETURN v_id;
END $$;

-- Aylık beyan verisi. WITHHOLDING: kesilen stopaj, alıcı ve kural bazında. LEDGER: hesaplar, yevmiye ve satış belgeleri.
CREATE FUNCTION fn_declaration_data(p_format TEXT, p_entity BIGINT, p_month DATE) RETURNS JSONB
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = magfi, public AS $$
DECLARE ef RECORD; j RECORD; e RECORD; v JSONB; v_from DATE := date_trunc('month', p_month)::DATE; v_to DATE; v_cur CHAR(3); v_open TIMESTAMPTZ; v_close TIMESTAMPTZ;
BEGIN
    v_to := (v_from + INTERVAL '1 month')::DATE;
    SELECT * INTO ef FROM edocument_format WHERE format_code = p_format AND kind <> 'INVOICE';
    IF NOT FOUND THEN RAISE EXCEPTION 'Beyan biçimi bulunamadı: %', p_format USING ERRCODE = 'P0002'; END IF;
    SELECT * INTO j FROM jurisdiction WHERE iso_country_code = ef.country_code AND level = 'COUNTRY';
    SELECT le.*, c.iso_country_code AS iso INTO e FROM legal_entity le JOIN jurisdiction c ON c.jurisdiction_id = le.registration_country_id
     WHERE le.legal_entity_id = p_entity;
    IF NOT FOUND THEN RAISE EXCEPTION 'Tüzel kişilik bulunamadı: %', p_entity USING ERRCODE = 'P0002'; END IF;
    v_cur := j.reporting_currency;
    v := jsonb_build_object('format', p_format, 'period', to_char(v_from, 'YYYY-MM'), 'from', v_from, 'to', v_to - 1, 'currency', v_cur, 'country', ef.country_code,
         'supplier', jsonb_build_object('id', p_entity, 'name', e.legal_name, 'tax_number', e.tax_number, 'country', e.iso, 'address', COALESCE(e.address, '{}'::JSONB)));
    IF ef.kind = 'WITHHOLDING' THEN
        RETURN v || (WITH l AS (
            SELECT f.community_owner_id AS owner, r.rule_code, t.rate, t.taxable_base, t.tax_amount, t.currency_code,
                   CASE WHEN t.currency_code = v_cur THEN 1 WHEN t.local_currency_code = v_cur AND t.tax_amount <> 0 THEN t.tax_amount_local / t.tax_amount
                        ELSE (SELECT rate FROM fn_fx_rate_at(t.currency_code, v_cur, t.transaction_occurred_at)) END AS fx
              FROM tax_line t JOIN tax_rule r USING (tax_rule_id)
              JOIN financial_transaction f ON f.transaction_id = t.transaction_id AND f.occurred_at = t.transaction_occurred_at
             WHERE t.legal_entity_id = p_entity AND t.jurisdiction_id = j.jurisdiction_id AND t.tax_type = 'WHT'
               AND t.tax_point_date >= v_from AND t.tax_point_date < v_to
        ), g AS (
            SELECT owner, rule_code, rate, sum(fn_round_money(taxable_base * fx, v_cur)) AS base, sum(fn_round_money(tax_amount * fx, v_cur)) AS amount,
                   bool_or(fx IS NULL) AS no_rate
              FROM l GROUP BY owner, rule_code, rate)
            SELECT jsonb_build_object('lines', COALESCE(jsonb_agg(jsonb_strip_nulls(jsonb_build_object('ref', a.public_ref, 'name', a.display_name, 'party_type', a.party_type,
                       'tax_number', pgp_sym_decrypt(fn_pii(a.tax_number_enc), fn_data_key()), 'rule', g.rule_code, 'rate', g.rate,
                       'base', g.base, 'amount', g.amount)) ORDER BY a.crm_account_id, g.rule_code, g.rate), '[]'),
                   'base', COALESCE(sum(g.base), 0), 'amount', COALESCE(sum(g.amount), 0), 'missing_rate', COALESCE(bool_or(g.no_rate), FALSE))
              FROM g JOIN crm_account a ON a.crm_account_id = g.owner);
    END IF;
    -- LEDGER: tutarlar yerel para birimine çevrilir; bakiye dönem başı ve sonu kuruyla, yevmiye satırı işlem kuruyla
    v_open := v_from::TIMESTAMPTZ; v_close := v_to::TIMESTAMPTZ;
    RETURN v || jsonb_build_object(
        'accounts', (SELECT COALESCE(jsonb_agg(jsonb_build_object('code', b.account_code, 'type', b.account_type, 'side', b.normal_side,
                        'opening', fn_round_money(b.opening * COALESCE(ro.rate, 1), v_cur), 'closing', fn_round_money(b.closing * COALESCE(rc.rate, 1), v_cur)) ORDER BY b.account_code), '[]')
             FROM (SELECT a.account_code, a.account_type, a.normal_side, a.currency_code,
                          COALESCE(sum(l.debit - l.credit) FILTER (WHERE je.entry_date < v_from), 0) AS opening, sum(l.debit - l.credit) AS closing
                     FROM journal_entry je JOIN ledger_line l USING (journal_entry_id) JOIN account a USING (account_id)
                    WHERE je.legal_entity_id = p_entity AND je.entry_date < v_to
                    GROUP BY a.account_id) b
             LEFT JOIN LATERAL (SELECT rate FROM fn_fx_rate_at(b.currency_code, v_cur, v_open) WHERE b.currency_code <> v_cur) ro ON TRUE
             LEFT JOIN LATERAL (SELECT rate FROM fn_fx_rate_at(b.currency_code, v_cur, v_close) WHERE b.currency_code <> v_cur) rc ON TRUE),
        'entries', (SELECT COALESCE(jsonb_agg(x.o ORDER BY x.id), '[]') FROM (
             SELECT je.journal_entry_id AS id, jsonb_build_object('id', je.journal_entry_id, 'date', je.entry_date, 'type', je.entry_type,
                    'description', COALESCE(je.description, je.entry_type),
                    'lines', jsonb_agg(jsonb_build_object('no', l.line_no, 'account', a.account_code, 'currency', l.currency_code, 'debit', l.debit, 'credit', l.credit,
                        'debit_local', fn_round_money(l.debit * COALESCE(r.rate, 1), v_cur), 'credit_local', fn_round_money(l.credit * COALESCE(r.rate, 1), v_cur)) ORDER BY l.line_no)) AS o
               FROM journal_entry je JOIN ledger_line l USING (journal_entry_id) JOIN account a USING (account_id)
               LEFT JOIN LATERAL (SELECT rate FROM fn_fx_rate_at(l.currency_code, v_cur, l.posted_at) WHERE l.currency_code <> v_cur) r ON TRUE
              WHERE je.legal_entity_id = p_entity AND je.entry_date >= v_from AND je.entry_date < v_to
              GROUP BY je.journal_entry_id) x),
        'documents', (SELECT COALESCE(jsonb_agg(fn_edocument_data(d.t, d.id, j.jurisdiction_id) ORDER BY d.t DESC, d.id), '[]') FROM (
             SELECT 'INVOICE' AS t, invoice_id AS id FROM invoice WHERE legal_entity_id = p_entity AND document_type = 'INVOICE'
                AND direction = 'ISSUED_BY_MAGFI' AND issue_date >= v_from AND issue_date < v_to
             UNION ALL
             SELECT 'CREDIT_NOTE', cn.credit_note_id FROM credit_note cn JOIN invoice i ON i.invoice_id = cn.original_invoice_id
              WHERE i.legal_entity_id = p_entity AND i.document_type = 'INVOICE' AND cn.issue_date >= v_from AND cn.issue_date < v_to) d));
END $$;

CREATE TABLE tax_declaration (
    tax_declaration_id BIGINT      GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    format_code        TEXT        NOT NULL REFERENCES edocument_format(format_code),
    legal_entity_id    BIGINT      NOT NULL REFERENCES legal_entity(legal_entity_id),
    period_month       DATE        NOT NULL CHECK (EXTRACT(DAY FROM period_month) = 1),
    revision           INT         NOT NULL CHECK (revision > 0),       -- 2 ve sonrası: düzeltme beyanı
    data_hash          CHAR(64)    NOT NULL,
    created_by         BIGINT      NOT NULL REFERENCES crm_account(crm_account_id),
    created_at         TIMESTAMPTZ NOT NULL DEFAULT now(),
    CONSTRAINT tax_declaration_revision_uq UNIQUE (format_code, legal_entity_id, period_month, revision)
);
CREATE TRIGGER tax_declaration_append_only BEFORE UPDATE OR DELETE ON tax_declaration FOR EACH ROW EXECUTE FUNCTION fn_append_only();

CREATE FUNCTION fn_declaration_enqueue(p_format TEXT, p_entity BIGINT, p_month DATE, p_actor BIGINT) RETURNS BIGINT
LANGUAGE plpgsql SECURITY DEFINER SET search_path = magfi, public AS $$
DECLARE ef RECORD; j RECORD; v_from DATE := date_trunc('month', p_month)::DATE; v_data TEXT; v_hash TEXT; d RECORD; v_id BIGINT; v_queue BIGINT;
BEGIN
    IF NOT fn_is_finance(p_actor) THEN RAISE EXCEPTION 'Beyan yetkisi yok' USING ERRCODE = '42501'; END IF;
    SELECT * INTO ef FROM edocument_format WHERE format_code = p_format AND kind <> 'INVOICE';
    IF NOT FOUND THEN RAISE EXCEPTION 'Beyan biçimi bulunamadı: %', p_format USING ERRCODE = 'P0002'; END IF;
    SELECT * INTO j FROM jurisdiction WHERE iso_country_code = ef.country_code AND level = 'COUNTRY';
    IF v_from IS NULL OR v_from + INTERVAL '1 month' > fn_entity_today(p_entity) OR NOT EXISTS (
           SELECT 1 FROM entity_jurisdiction_obligation o WHERE o.legal_entity_id = p_entity AND o.jurisdiction_id = j.jurisdiction_id
              AND o.valid_period && daterange(v_from, (v_from + INTERVAL '1 month')::DATE)
              AND CASE ef.kind WHEN 'WITHHOLDING' THEN o.is_withholding_agent ELSE o.einvoice_required END) THEN
        RAISE EXCEPTION 'Beyan kuyruğa yazılamaz: % % %', p_format, p_entity, v_from USING ERRCODE = 'MG072';
    END IF;
    PERFORM pg_advisory_xact_lock(hashtext('tax_declaration'), p_entity::INT);
    v_data := fn_declaration_data(p_format, p_entity, v_from)::TEXT;
    v_hash := encode(digest(v_data, 'sha256'), 'hex');
    SELECT * INTO d FROM tax_declaration WHERE format_code = p_format AND legal_entity_id = p_entity AND period_month = v_from
     ORDER BY revision DESC LIMIT 1;
    IF d.data_hash = v_hash THEN RAISE EXCEPTION 'Beyan verisi değişmedi: % %', p_format, v_from USING ERRCODE = 'MG072'; END IF;
    INSERT INTO tax_declaration (format_code, legal_entity_id, period_month, revision, data_hash, created_by)
    VALUES (p_format, p_entity, v_from, COALESCE(d.revision, 0) + 1, v_hash, p_actor) RETURNING tax_declaration_id INTO v_id;
    INSERT INTO external_compliance_queue (target_system, reference_type, reference_id, payload_hash, payload_enc, residency_region, document_format)
    VALUES (ef.service_code, 'TAX_DECLARATION', v_id, v_hash, pgp_sym_encrypt(v_data, fn_data_key()), j.residency_region, p_format)
    RETURNING queue_id INTO v_queue;
    RETURN v_queue;
END $$;

-- FR-33: yükümlülük geçerlilik tarihiyle tanımlanır; değişiklik yeni satırdır, geçmiş değişmez. Kayıt (FR-32) bilgisi taşınır.
CREATE FUNCTION fn_obligation_set(p_entity BIGINT, p_jurisdiction BIGINT, p_tax_agent BOOLEAN, p_withholding BOOLEAN, p_local_rep BOOLEAN,
    p_einvoice BOOLEAN, p_format TEXT, p_filing TEXT, p_interest TEXT, p_from DATE, p_actor BIGINT) RETURNS BIGINT
LANGUAGE plpgsql SET search_path = magfi, public AS $$
DECLARE o entity_jurisdiction_obligation; v_id BIGINT; v_format TEXT := NULLIF(upper(btrim(COALESCE(p_format, ''))), ''); v_next DATE;
BEGIN
    IF NOT fn_is_finance(p_actor) THEN RAISE EXCEPTION 'Yükümlülük tanımlama yetkisi yok' USING ERRCODE = '42501'; END IF;
    IF p_from IS NULL OR p_from < fn_entity_today(p_entity) OR (p_einvoice AND v_format IS NULL)
       OR v_format !~ '^[A-Z0-9-]{2,20}$' OR EXISTS (SELECT 1 FROM edocument_format ef WHERE ef.format_code = v_format AND ef.kind <> 'INVOICE') THEN
        RAISE EXCEPTION 'Yükümlülük geçersiz: başlangıç %, biçim %', p_from, v_format USING ERRCODE = 'MG071';
    END IF;
    SELECT * INTO o FROM entity_jurisdiction_obligation WHERE legal_entity_id = p_entity AND jurisdiction_id = p_jurisdiction
       AND valid_period @> p_from FOR UPDATE;
    IF o.obligation_id IS NOT NULL AND lower(o.valid_period) = p_from THEN   -- henüz başlamış sürüm yerinde düzeltilir
        UPDATE entity_jurisdiction_obligation SET is_tax_agent = p_tax_agent, is_withholding_agent = p_withholding, needs_local_representative = p_local_rep,
               einvoice_required = p_einvoice, einvoice_format = v_format, filing_method = p_filing, interest_policy = p_interest
         WHERE obligation_id = o.obligation_id;
        RETURN o.obligation_id;
    END IF;
    SELECT min(lower(valid_period)) INTO v_next FROM entity_jurisdiction_obligation
     WHERE legal_entity_id = p_entity AND jurisdiction_id = p_jurisdiction AND lower(valid_period) > p_from;
    IF o.obligation_id IS NOT NULL THEN
        UPDATE entity_jurisdiction_obligation SET valid_period = daterange(lower(o.valid_period), p_from) WHERE obligation_id = o.obligation_id;
    END IF;
    INSERT INTO entity_jurisdiction_obligation (legal_entity_id, jurisdiction_id, tax_regime, is_tax_agent, is_withholding_agent, needs_local_representative,
        einvoice_required, einvoice_format, filing_method, interest_policy, registration_trigger, registration_threshold, registration_deadline,
        registration_status, registered_on, threshold_currency, threshold_reached_on, registration_due_on, valid_period)
    VALUES (p_entity, p_jurisdiction, o.tax_regime, p_tax_agent, p_withholding, p_local_rep, p_einvoice, v_format, p_filing, p_interest,
        COALESCE(o.registration_trigger, 'NONE'), o.registration_threshold, o.registration_deadline, COALESCE(o.registration_status, 'NOT_REQUIRED'),
        o.registered_on, o.threshold_currency, o.threshold_reached_on, o.registration_due_on, daterange(p_from, v_next))
    RETURNING obligation_id INTO v_id;
    RETURN v_id;
END $$;

CREATE FUNCTION fn_legal_entity_address_set(p_entity BIGINT, p_street TEXT, p_city TEXT, p_region TEXT, p_postal TEXT, p_actor BIGINT) RETURNS VOID
LANGUAGE plpgsql SET search_path = magfi, public AS $$
BEGIN
    IF NOT fn_is_finance(p_actor) THEN RAISE EXCEPTION 'Adres yetkisi yok' USING ERRCODE = '42501'; END IF;
    IF NULLIF(btrim(p_street), '') IS NULL OR NULLIF(btrim(p_city), '') IS NULL THEN
        RAISE EXCEPTION 'Sokak ve şehir zorunludur' USING ERRCODE = '22023';
    END IF;
    UPDATE legal_entity SET address = jsonb_strip_nulls(jsonb_build_object('street', btrim(p_street), 'city', btrim(p_city),
           'region', NULLIF(btrim(p_region), ''), 'postal_code', NULLIF(btrim(p_postal), ''))) WHERE legal_entity_id = p_entity;
    IF NOT FOUND THEN RAISE EXCEPTION 'Tüzel kişilik bulunamadı' USING ERRCODE = 'P0002'; END IF;
END $$;

REVOKE ALL ON FUNCTION fn_edocument_data(TEXT, BIGINT, BIGINT), fn_edocument_enqueue(TEXT, BIGINT), fn_edocument_job(BIGINT),
    fn_edocument_retry(BIGINT, BIGINT), fn_declaration_data(TEXT, BIGINT, DATE), fn_declaration_enqueue(TEXT, BIGINT, DATE, BIGINT) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION fn_edocument_data(TEXT, BIGINT, BIGINT), fn_edocument_enqueue(TEXT, BIGINT), fn_edocument_job(BIGINT),
    fn_edocument_retry(BIGINT, BIGINT), fn_declaration_data(TEXT, BIGINT, DATE), fn_declaration_enqueue(TEXT, BIGINT, DATE, BIGINT), fn_edocument_queue(),
    fn_obligation_set(BIGINT, BIGINT, BOOLEAN, BOOLEAN, BOOLEAN, BOOLEAN, TEXT, TEXT, TEXT, DATE, BIGINT),
    fn_legal_entity_address_set(BIGINT, TEXT, TEXT, TEXT, TEXT, BIGINT) TO magfi_app;
GRANT SELECT ON edocument_format, tax_declaration TO magfi_app, magfi_auditor, magfi_reporting;
GRANT UPDATE (address) ON legal_entity TO magfi_app;

-- Yayın ödemesi: e-belge kuyruğu artık fatura tetikleyicisinden yazılır; ülke koşulu fonksiyondan çıktı
CREATE OR REPLACE FUNCTION magfi.fn_campaign_payout(p_source text, p_key text, p_campaign bigint, p_community bigint, p_gross numeric, p_actor bigint)
 RETURNS bigint
 LANGUAGE plpgsql
 SET search_path TO 'magfi', 'public'
AS $function$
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
        PERFORM fn_wallet_debt_offset(v_ow.wallet_id, q.share_local, p_actor);   -- FR-11
    END IF;

    -- komisyon faturası (FR-43 boşluksuz numara); e-belge kuyruğuna invoice_edocument tetikleyicisi yazar (FR-41)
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
    END IF;

    -- FR-48: topluluk sahibi adına belge (gider pusulası / alıcı adına fatura), kurala göre; ödemeyi yapan tüzel kişilik adına
    PERFORM fn_payout_document_issue(v_txn, v_now, v_pay.legal_entity_id, v_owner.crm_account_id, v_cm.country_id,
                                     v_owner.b2b_status, v_c.currency_code, q.share_gross, q.withholding, v_c.title, v_today);

    PERFORM fn_notify(v_owner.crm_account_id, 'PAYOUT_RECEIVED',
        jsonb_build_object('amount', q.share_local, 'currency', v_cm.currency_code, 'community', v_cm.title), 'TRANSACTION', v_txn);
    UPDATE idempotency_key SET status = 'COMPLETED', response = jsonb_build_object('transaction_id', v_txn, 'invoice_id', v_inv)
     WHERE idempotency_key_id = v_idem.key_id;
    RETURN v_txn;
END $function$;
