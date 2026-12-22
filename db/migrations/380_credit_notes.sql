-- =====================================================================
-- 380 · Düzeltme belgesi / iade faturası (FR-49, DR-25)
--   Kesilmiş bir faturanın dayandığı işlem ters çevrildiğinde (sp_reverse_journal_entry → REVERSAL kaydı) o faturaya
--   bağlı düzeltme belgesi (credit_note) otomatik düzenlenir. Numara fatura serisinden ayrı CREDIT_NOTE serisinden,
--   fn_next_document_number ile aynı transaction içinde satır kilitlenerek verilir: işlem geri alınırsa numara da geri
--   döner, boşluk oluşmaz (FR-43). Belge özgün faturaya (original_invoice_id) ve ters kayda (journal_entry_id) bağlıdır.
--   Fatura silinmez ve durumu değişmez; düzeltme belgesi onu karşılar. Belge de silinemez (080 fn_append_only).
-- =====================================================================
SET search_path = magfi, public;

-- Fatura serisi olan her tüzel kişilik ve ülke için düzeltme belgesi serisi (önek: serinin ilk iki harfi + "I", ör. MGI)
INSERT INTO invoice_series (legal_entity_id, jurisdiction_id, document_kind, prefix)
SELECT DISTINCT legal_entity_id, jurisdiction_id, 'CREDIT_NOTE', left(prefix, 2) || 'I'
  FROM invoice_series WHERE document_kind = 'INVOICE'
ON CONFLICT DO NOTHING;

CREATE UNIQUE INDEX credit_note_one_active_ix ON credit_note (original_invoice_id) WHERE status = 'ISSUED';
CREATE INDEX credit_note_entry_ix ON credit_note (journal_entry_id);

-- Faturanın tamamı için düzeltme belgesi. Döner: credit_note_id; tutarı sıfır olan ya da zaten karşılanmış faturada NULL.
CREATE FUNCTION fn_credit_note_issue(p_invoice BIGINT, p_reason TEXT, p_journal_entry BIGINT)
RETURNS BIGINT LANGUAGE plpgsql SET search_path = magfi, public AS $$
DECLARE i RECORD; s RECORD; v_series BIGINT; v_no BIGINT; v_today DATE; v_id BIGINT;
BEGIN
    SELECT * INTO i FROM invoice WHERE invoice_id = p_invoice FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'Fatura bulunamadı' USING ERRCODE = 'P0002'; END IF;
    IF i.status <> 'ISSUED' OR i.net_amount <= 0
       OR EXISTS (SELECT 1 FROM credit_note WHERE original_invoice_id = p_invoice AND status = 'ISSUED') THEN
        RETURN NULL;
    END IF;
    SELECT * INTO s FROM invoice_series WHERE invoice_series_id = i.invoice_series_id;
    SELECT invoice_series_id INTO v_series FROM invoice_series
     WHERE legal_entity_id = i.legal_entity_id AND jurisdiction_id = s.jurisdiction_id AND document_kind = 'CREDIT_NOTE'
     ORDER BY invoice_series_id LIMIT 1;
    IF v_series IS NULL THEN   -- yeni tüzel kişilik / ülke: seri ilk belgede açılır
        INSERT INTO invoice_series (legal_entity_id, jurisdiction_id, document_kind, prefix)
        VALUES (i.legal_entity_id, s.jurisdiction_id, 'CREDIT_NOTE', left(s.prefix, 2) || 'I')
        ON CONFLICT DO NOTHING RETURNING invoice_series_id INTO v_series;
        IF v_series IS NULL THEN
            SELECT invoice_series_id INTO v_series FROM invoice_series
             WHERE legal_entity_id = i.legal_entity_id AND jurisdiction_id = s.jurisdiction_id AND document_kind = 'CREDIT_NOTE'
             ORDER BY invoice_series_id LIMIT 1;
        END IF;
    END IF;
    v_no := fn_next_document_number(v_series);
    v_today := fn_entity_today(i.legal_entity_id);
    INSERT INTO credit_note (invoice_series_id, credit_note_no, credit_note_number, original_invoice_id, reason, issue_date,
                             net_amount, tax_amount, journal_entry_id)
    SELECT v_series, v_no, prefix || to_char(v_today, 'YYYY') || lpad(v_no::TEXT, 9, '0'), p_invoice, p_reason, v_today,
           i.net_amount, i.tax_amount, p_journal_entry
      FROM invoice_series WHERE invoice_series_id = v_series
    RETURNING credit_note_id INTO v_id;
    RETURN v_id;
END $$;

-- Ters kayıt açıldığında: kaynak işleme bağlı her kesilmiş fatura için düzeltme belgesi
CREATE FUNCTION fn_credit_note_on_reversal() RETURNS trigger LANGUAGE plpgsql SET search_path = magfi, public AS $$
DECLARE r RECORD;
BEGIN
    FOR r IN SELECT DISTINCT l.invoice_id FROM invoice_line l
              WHERE l.transaction_id = NEW.source_transaction_id AND l.transaction_occurred_at = NEW.source_transaction_at
              ORDER BY l.invoice_id LOOP
        PERFORM fn_credit_note_issue(r.invoice_id, 'CANCELLATION', NEW.journal_entry_id);
    END LOOP;
    RETURN NULL;
END $$;
CREATE TRIGGER journal_entry_credit_note AFTER INSERT ON journal_entry
    FOR EACH ROW WHEN (NEW.reverses_entry_id IS NOT NULL AND NEW.source_transaction_id IS NOT NULL)
    EXECUTE FUNCTION fn_credit_note_on_reversal();

GRANT EXECUTE ON FUNCTION fn_credit_note_issue(BIGINT, TEXT, BIGINT) TO magfi_app;
GRANT SELECT, INSERT ON credit_note TO magfi_app;
GRANT SELECT ON credit_note TO magfi_auditor, magfi_reporting;
