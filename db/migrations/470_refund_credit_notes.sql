-- =====================================================================
-- 470 · İadenin düzeltme belgesiyle belgelenmesi (FR-10, FR-49)
--   · Onaylanan her yüklemede reklamverene bakiye yükleme belgesi (document_type PREPAYMENT, ISSUED_BY_MAGFI)
--     düzenlenir: iki satır, cüzdana geçen bakiye ve hizmet bedeli. Ayrı, boşluksuz seriden (önek: fatura serisinin
--     ilk iki harfi + B). Yükleme kaydıyla aynı işlemde (journal_entry tetikleyicisi). Fatura serisi tanımlı
--     olmayan tüzel kişilik belge düzenlemez.
--   · Her iade (tam ya da kısmi) bu belgeye bağlı bir düzeltme belgesi (credit_note, reason REFUND) üretir; tutar
--     iade edilen tutardır. Bir belgeye birden çok kısmi iade düzeltmesi bağlanabilir, toplamı belgeyi aşamaz.
--   · Ön ödeme bir hizmet teslimi olmadığından bakiye kısmında KDV yoktur; hizmet bedeli iade edilmez (260).
-- =====================================================================
SET search_path = magfi, public;

ALTER TABLE invoice_series DROP CONSTRAINT invoice_series_document_kind_check;
ALTER TABLE invoice_series ADD CONSTRAINT invoice_series_document_kind_check
    CHECK (document_kind IN ('INVOICE','CREDIT_NOTE','SELF_BILLED','EXPENSE_VOUCHER','PREPAYMENT'));
ALTER TABLE invoice DROP CONSTRAINT invoice_document_type_check;
ALTER TABLE invoice ADD CONSTRAINT invoice_document_type_check
    CHECK (document_type IN ('INVOICE','SELF_BILLED','EXPENSE_VOUCHER','PREPAYMENT'));
ALTER TABLE invoice DROP CONSTRAINT invoice_direction_type;
ALTER TABLE invoice ADD CONSTRAINT invoice_direction_type CHECK (
    (document_type IN ('INVOICE','PREPAYMENT') AND direction IN ('ISSUED_BY_MAGFI','ISSUED_BY_COUNTERPARTY'))
    OR (document_type IN ('SELF_BILLED','EXPENSE_VOUCHER') AND direction = 'ISSUED_ON_BEHALF'));
ALTER TABLE invoice ADD COLUMN topup_id BIGINT REFERENCES topup(topup_id);
CREATE UNIQUE INDEX invoice_topup_uq ON invoice (topup_id) WHERE topup_id IS NOT NULL;

-- Kısmi iadelerde bir belgeye birden çok düzeltme; diğer nedenlerde belge başına tek etkin düzeltme kalır
DROP INDEX credit_note_one_active_ix;
CREATE UNIQUE INDEX credit_note_one_active_ix ON credit_note (original_invoice_id) WHERE status = 'ISSUED' AND reason <> 'REFUND';
ALTER TABLE credit_note ADD COLUMN refund_transaction_id BIGINT;

-- Belgenin tüzel kişilik + ülke + tür serisi; yoksa açılır
CREATE FUNCTION fn_document_series(p_entity BIGINT, p_juris BIGINT, p_kind TEXT, p_suffix TEXT) RETURNS BIGINT
LANGUAGE plpgsql SET search_path = magfi, public AS $$
DECLARE v_id BIGINT; v_prefix TEXT;
BEGIN
    SELECT invoice_series_id INTO v_id FROM invoice_series
     WHERE legal_entity_id = p_entity AND jurisdiction_id = p_juris AND document_kind = p_kind ORDER BY invoice_series_id LIMIT 1;
    IF v_id IS NOT NULL THEN RETURN v_id; END IF;
    SELECT left(prefix, 2) INTO v_prefix FROM invoice_series
     WHERE legal_entity_id = p_entity AND document_kind = 'INVOICE' ORDER BY invoice_series_id LIMIT 1;
    INSERT INTO invoice_series (legal_entity_id, jurisdiction_id, document_kind, prefix)
    VALUES (p_entity, p_juris, p_kind, COALESCE(v_prefix, 'MG') || p_suffix) ON CONFLICT DO NOTHING;
    SELECT invoice_series_id INTO v_id FROM invoice_series
     WHERE legal_entity_id = p_entity AND jurisdiction_id = p_juris AND document_kind = p_kind ORDER BY invoice_series_id LIMIT 1;
    RETURN v_id;
END $$;

-- Yükleme kaydı açılınca bakiye yükleme belgesi; iade kaydı açılınca o belgeye bağlı düzeltme belgesi
CREATE FUNCTION fn_topup_documents() RETURNS TRIGGER LANGUAGE plpgsql SET search_path = magfi, public AS $$
DECLARE f RECORD; t RECORD; w RECORD; v_juris BIGINT; v_series BIGINT; s RECORD; v_no BIGINT; v_inv RECORD; v_id BIGINT;
        v_today DATE;
BEGIN
    SELECT * INTO f FROM financial_transaction
     WHERE transaction_id = NEW.source_transaction_id AND occurred_at = NEW.source_transaction_at;
    IF NOT FOUND OR f.topup_id IS NULL OR f.transaction_type NOT IN ('TOPUP','REFUND') THEN RETURN NULL; END IF;
    SELECT * INTO t FROM topup WHERE topup_id = f.topup_id;
    SELECT * INTO w FROM wallet WHERE wallet_id = t.wallet_id;
    SELECT registration_country_id INTO v_juris FROM legal_entity WHERE legal_entity_id = NEW.legal_entity_id;
    v_today := fn_entity_today(NEW.legal_entity_id);

    IF f.transaction_type = 'TOPUP' THEN
        IF EXISTS (SELECT 1 FROM invoice WHERE topup_id = t.topup_id) THEN RETURN NULL; END IF;
        -- belge numaralandırması tanımlı olmayan tüzel kişilik (fatura serisi yok) belge düzenlemez
        IF NOT EXISTS (SELECT 1 FROM invoice_series WHERE legal_entity_id = NEW.legal_entity_id AND document_kind = 'INVOICE') THEN
            RETURN NULL;
        END IF;
        v_series := fn_document_series(NEW.legal_entity_id, v_juris, 'PREPAYMENT', 'B');
        SELECT * INTO s FROM invoice_series WHERE invoice_series_id = v_series;
        v_no := fn_next_document_number(v_series);
        INSERT INTO invoice (invoice_series_id, invoice_no, invoice_number, legal_entity_id, jurisdiction_id, counterparty_id,
            document_type, direction, issue_date, currency_code, net_amount, tax_amount, gross_amount, residency_region, topup_id)
        VALUES (v_series, v_no, s.prefix || to_char(v_today, 'YYYY') || lpad(v_no::text, 9, '0'), NEW.legal_entity_id, v_juris,
            w.crm_account_id, 'PREPAYMENT', 'ISSUED_BY_MAGFI', v_today, t.currency_code, t.amount, 0, t.amount,
            (SELECT residency_region FROM crm_account WHERE crm_account_id = w.crm_account_id), t.topup_id)
        RETURNING invoice_id INTO v_id;
        INSERT INTO invoice_line (invoice_id, line_no, transaction_id, transaction_occurred_at, description, net_amount, tax_amount)
        VALUES (v_id, 1, f.transaction_id, f.occurred_at, format('Bakiye yükleme #%s', t.topup_id), t.amount - t.fee_amount, 0);
        IF t.fee_amount > 0 THEN
            INSERT INTO invoice_line (invoice_id, line_no, transaction_id, transaction_occurred_at, description, net_amount, tax_amount)
            VALUES (v_id, 2, f.transaction_id, f.occurred_at, 'Hizmet bedeli (iade edilmez)', t.fee_amount, 0);
        END IF;
    ELSE
        SELECT * INTO v_inv FROM invoice WHERE topup_id = t.topup_id;
        IF NOT FOUND THEN RETURN NULL; END IF;   -- 470'ten önceki yükleme: belgesi yok
        IF f.amount + COALESCE((SELECT sum(net_amount) FROM credit_note WHERE original_invoice_id = v_inv.invoice_id
                                   AND reason = 'REFUND' AND status = 'ISSUED'), 0) > v_inv.net_amount THEN
            RAISE EXCEPTION 'İade düzeltmeleri belgeyi aşıyor' USING ERRCODE = 'MG033';
        END IF;
        v_series := fn_document_series(v_inv.legal_entity_id, v_inv.jurisdiction_id, 'CREDIT_NOTE', 'I');
        v_no := fn_next_document_number(v_series);
        INSERT INTO credit_note (invoice_series_id, credit_note_no, credit_note_number, original_invoice_id, reason, issue_date,
                                 net_amount, tax_amount, journal_entry_id, refund_transaction_id)
        SELECT v_series, v_no, prefix || to_char(v_today, 'YYYY') || lpad(v_no::TEXT, 9, '0'), v_inv.invoice_id, 'REFUND',
               v_today, f.amount, 0, NEW.journal_entry_id, f.transaction_id
          FROM invoice_series WHERE invoice_series_id = v_series;
    END IF;
    RETURN NULL;
END $$;
CREATE TRIGGER journal_entry_topup_documents AFTER INSERT ON journal_entry
    FOR EACH ROW WHEN (NEW.entry_type IN ('TOPUP','REFUND') AND NEW.source_transaction_id IS NOT NULL AND NEW.reverses_entry_id IS NULL)
    EXECUTE FUNCTION fn_topup_documents();

GRANT UPDATE (topup_id) ON invoice TO magfi_app;
GRANT EXECUTE ON FUNCTION fn_document_series(BIGINT, BIGINT, TEXT, TEXT) TO magfi_app;
