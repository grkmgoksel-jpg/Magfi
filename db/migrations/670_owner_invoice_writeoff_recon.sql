-- FR-48: topluluk sahibinin kestiği fatura; FR-55: mahsup edilemeyen borcun onaylı silinmesi;
-- FR-56, DR-28: ekstrenin çekim, iade, ters ibraz ve ücretlerle de eşleşmesi, defterde olup ekstrede olmayanlar, farkın düzeltilmesi.
SET search_path = magfi, public;

INSERT INTO error_code (sqlstate, name, category, http_status, is_retryable, message_tr, message_en) VALUES
 ('MG086', 'owner_invoice_invalid', 'VALIDATION', 422, FALSE, 'Fatura kaydedilemedi: fatura numarası, tarihi ve aynı para birimindeki bekleyen ödemeler gerekli.', 'The invoice could not be recorded: number, date and pending payouts in one currency are required.'),
 ('MG087', 'owner_invoice_duplicate', 'BUSINESS', 409, FALSE, 'Bu fatura numarası zaten kayıtlı.', 'This invoice number is already recorded.'),
 ('MG088', 'write_off_invalid', 'BUSINESS', 409, FALSE, 'Silinecek tutar açık borçtan fazla olamaz; kullanılabilir bakiye varsa önce mahsup edilir.', 'The amount cannot exceed the open debt; any available balance is offset first.'),
 ('MG089', 'recon_already_resolved', 'BUSINESS', 409, FALSE, 'Bu mutabakat farkı kapatılmış ya da artık fark değil.', 'This reconciliation difference is already closed.');

-- ---------- FR-48: sahibin faturası ----------
ALTER TABLE invoice ALTER COLUMN invoice_series_id DROP NOT NULL, ALTER COLUMN invoice_no DROP NOT NULL,
    ADD COLUMN document_file_id BIGINT REFERENCES document_file (document_file_id) ON DELETE SET NULL,
    ADD CONSTRAINT invoice_own_series CHECK ((direction = 'ISSUED_BY_COUNTERPARTY') = (invoice_series_id IS NULL AND invoice_no IS NULL));
COMMENT ON CONSTRAINT invoice_own_series ON invoice IS 'FR-48: sahibin faturası kendi numarasını taşır; Magfi serisinden numara almaz';
CREATE UNIQUE INDEX invoice_counterparty_number_uq ON invoice (counterparty_id, upper(regexp_replace(invoice_number, '\s', '', 'g')))
    WHERE direction = 'ISSUED_BY_COUNTERPARTY' AND status = 'ISSUED';

-- Belge türü 'NONE' olan her yayın ödemesi için sahibin keseceği fatura beklenir
CREATE TABLE owner_invoice_due (
    transaction_id      BIGINT PRIMARY KEY,
    transaction_at      TIMESTAMPTZ NOT NULL,
    crm_account_id      BIGINT NOT NULL REFERENCES crm_account (crm_account_id),
    legal_entity_id     BIGINT NOT NULL REFERENCES legal_entity (legal_entity_id),
    due_date            DATE NOT NULL,
    currency_code       CHAR(3) NOT NULL REFERENCES currency (currency_code),
    amount              NUMERIC(19,4) NOT NULL CHECK (amount > 0),
    description         TEXT NOT NULL,
    invoice_id          BIGINT REFERENCES invoice (invoice_id),
    FOREIGN KEY (transaction_id, transaction_at) REFERENCES financial_transaction (transaction_id, occurred_at)
);
CREATE INDEX owner_invoice_due_open_ix ON owner_invoice_due (crm_account_id) WHERE invoice_id IS NULL;
CREATE INDEX owner_invoice_due_invoice_ix ON owner_invoice_due (invoice_id) WHERE invoice_id IS NOT NULL;

-- Faturası bekleyen ödemeler; geri alınan kısım düşülür
CREATE VIEW v_owner_invoice_due AS
SELECT d.transaction_id, d.crm_account_id, c.display_name AS owner, d.legal_entity_id, e.legal_name, d.due_date, d.currency_code, d.description,
       fn_round_money(d.amount * (1 - f.corrected_amount / f.amount), d.currency_code) AS amount
  FROM owner_invoice_due d JOIN financial_transaction f ON f.transaction_id = d.transaction_id AND f.occurred_at = d.transaction_at
  JOIN crm_account c ON c.crm_account_id = d.crm_account_id JOIN legal_entity e ON e.legal_entity_id = d.legal_entity_id
 WHERE d.invoice_id IS NULL AND f.status = 'POSTED' AND f.corrected_amount < f.amount;

DO $$
DECLARE d TEXT; o TEXT;
BEGIN
    d := pg_get_functiondef((SELECT oid FROM pg_proc WHERE proname = 'fn_payout_document_issue' AND pronamespace = 'magfi'::regnamespace));
    o := 'IF r.document_type = ''NONE'' OR COALESCE(p_share_gross, 0) <= 0 THEN RETURN NULL; END IF;';
    IF position(o IN d) = 0 THEN RAISE EXCEPTION 'fn_payout_document_issue: NONE satırı bulunamadı'; END IF;
    EXECUTE replace(d, o, 'IF r.document_type = ''NONE'' AND p_share_gross > 0 THEN   -- FR-48: faturayı sahip keser
        INSERT INTO owner_invoice_due (transaction_id, transaction_at, crm_account_id, legal_entity_id, due_date, currency_code, amount, description)
        VALUES (p_txn, p_at, p_owner, p_entity, p_date, p_currency, p_share_gross, format(''Reklam yayın hizmeti – %s'', p_campaign_title));
    END IF;
    ' || o);
END $$;

CREATE FUNCTION fn_owner_invoice_record(p_owner BIGINT, p_number TEXT, p_date DATE, p_tax NUMERIC, p_transactions BIGINT[], p_file BIGINT, p_actor BIGINT) RETURNS BIGINT
LANGUAGE plpgsql SECURITY DEFINER SET search_path = magfi, public AS $$
DECLARE v_id BIGINT; v_no TEXT := btrim(COALESCE(p_number, '')); s RECORD; v_tax NUMERIC;
BEGIN
    IF p_actor IS DISTINCT FROM p_owner AND NOT fn_is_finance(p_actor) THEN RAISE EXCEPTION 'Faturayı sahibi ya da finans kaydeder' USING ERRCODE = '42501'; END IF;
    PERFORM set_config('magfi.actor_id', p_actor::TEXT, TRUE);
    PERFORM 1 FROM owner_invoice_due WHERE transaction_id = ANY (p_transactions) ORDER BY transaction_id FOR UPDATE;
    SELECT count(*) AS n, count(DISTINCT (currency_code, legal_entity_id)) AS groups, sum(amount) AS net, min(currency_code) AS cur, min(legal_entity_id) AS ent,
           min(due_date) AS first_date INTO s FROM v_owner_invoice_due WHERE crm_account_id = p_owner AND transaction_id = ANY (p_transactions);
    v_tax := fn_round_money(COALESCE(p_tax, 0), COALESCE(s.cur, 'USD'));
    IF length(v_no) NOT BETWEEN 3 AND 50 OR p_date IS NULL OR s.groups <> 1 OR s.n <> cardinality(p_transactions) OR v_tax < 0
       OR p_date > fn_entity_today(s.ent) OR p_date < s.first_date THEN
        RAISE EXCEPTION 'Sahip faturası geçersiz' USING ERRCODE = 'MG086';
    END IF;
    IF p_file IS NOT NULL AND NOT EXISTS (SELECT 1 FROM document_file WHERE document_file_id = p_file AND crm_account_id = p_owner AND doc_kind = 'OWNER_INVOICE') THEN
        RAISE EXCEPTION 'Belge bulunamadı' USING ERRCODE = 'P0002';
    END IF;
    BEGIN
        INSERT INTO invoice (invoice_number, legal_entity_id, jurisdiction_id, counterparty_id, document_type, direction, issue_date, currency_code,
                             net_amount, tax_amount, gross_amount, residency_region, document_file_id)
        SELECT v_no, s.ent, c.country_id, p_owner, 'INVOICE', 'ISSUED_BY_COUNTERPARTY', p_date, s.cur, s.net, v_tax, s.net + v_tax, c.residency_region, p_file
          FROM crm_account c WHERE c.crm_account_id = p_owner RETURNING invoice_id INTO v_id;
    EXCEPTION WHEN unique_violation THEN RAISE EXCEPTION 'Fatura zaten kayıtlı: %', v_no USING ERRCODE = 'MG087';
    END;
    UPDATE owner_invoice_due SET invoice_id = v_id WHERE transaction_id = ANY (p_transactions);
    RETURN v_id;
END $$;

-- Hatalı kayıt finans tarafından iptal edilir; ödemeler yeniden fatura bekler
CREATE FUNCTION fn_owner_invoice_cancel(p_invoice BIGINT, p_reason TEXT, p_actor BIGINT) RETURNS VOID
LANGUAGE plpgsql SECURITY DEFINER SET search_path = magfi, public AS $$
BEGIN
    IF NOT fn_is_finance(p_actor) THEN RAISE EXCEPTION 'Faturayı yalnız finans iptal eder' USING ERRCODE = '42501'; END IF;
    IF length(btrim(COALESCE(p_reason, ''))) < 5 THEN RAISE EXCEPTION 'Gerekçe zorunlu' USING ERRCODE = '23514'; END IF;
    PERFORM set_config('magfi.actor_id', p_actor::TEXT, TRUE), set_config('magfi.reason', btrim(p_reason), TRUE);
    UPDATE invoice SET status = 'CANCELLED' WHERE invoice_id = p_invoice AND direction = 'ISSUED_BY_COUNTERPARTY' AND status = 'ISSUED';
    IF NOT FOUND THEN RAISE EXCEPTION 'Fatura bulunamadı' USING ERRCODE = 'P0002'; END IF;
    UPDATE owner_invoice_due SET invoice_id = NULL WHERE invoice_id = p_invoice;
END $$;
CREATE TRIGGER invoice_counterparty_audit AFTER INSERT OR UPDATE ON invoice FOR EACH ROW
    WHEN (NEW.direction = 'ISSUED_BY_COUNTERPARTY') EXECUTE FUNCTION fn_audit_row('invoice_id');

-- ---------- FR-55: borç silme ----------
INSERT INTO notification_template (template_code, description) VALUES ('DEBT_WRITTEN_OFF', 'Mahsup edilemeyen borç silindi');

CREATE FUNCTION fn_debt_write_off(p_wallet BIGINT, p_amount NUMERIC, p_reason TEXT, p_ticket TEXT, p_maker BIGINT, p_checker BIGINT) RETURNS BIGINT
LANGUAGE plpgsql SECURITY DEFINER SET search_path = magfi, public AS $$
DECLARE w RECORD; v_ent BIGINT := fn_default_entity(); v_now TIMESTAMPTZ := now(); v_je BIGINT; v_amount NUMERIC;
BEGIN
    IF NOT fn_is_finance(p_maker) THEN RAISE EXCEPTION 'Borç silme yetkisi yok' USING ERRCODE = '42501'; END IF;
    IF p_checker IS NULL OR p_checker = p_maker OR NOT fn_is_finance(p_checker) THEN RAISE EXCEPTION 'Geçersiz onaylayan' USING ERRCODE = 'MG027'; END IF;
    IF NULLIF(btrim(p_reason), '') IS NULL OR NULLIF(btrim(p_ticket), '') IS NULL THEN RAISE EXCEPTION 'Gerekçe ve bilet numarası zorunludur' USING ERRCODE = '22023'; END IF;
    SELECT * INTO w FROM wallet WHERE wallet_id = p_wallet FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'Cüzdan bulunamadı' USING ERRCODE = 'P0002'; END IF;
    v_amount := fn_round_money(COALESCE(p_amount, w.receivable_balance), w.currency_code);
    IF v_amount <= 0 OR v_amount > w.receivable_balance OR w.available_balance > 0 THEN
        RAISE EXCEPTION 'Silinemez: borç %, bakiye %, istenen %', w.receivable_balance, w.available_balance, v_amount USING ERRCODE = 'MG088';
    END IF;
    INSERT INTO journal_entry (legal_entity_id, entry_date, posted_at, entry_type, description, ticket_ref, created_by, approved_by)
    VALUES (v_ent, fn_entity_today(v_ent), v_now, 'WRITE_OFF', btrim(p_reason), btrim(p_ticket), p_maker, p_checker) RETURNING journal_entry_id INTO v_je;
    PERFORM fn_line(v_je, fn_sys_account('WRITE_OFF', w.currency_code), w.currency_code, v_amount, 0, v_now);
    PERFORM fn_line(v_je, w.receivable_account_id, w.currency_code, 0, v_amount, v_now);
    PERFORM fn_apply_entry_to_balances(v_je);
    PERFORM fn_notify(w.crm_account_id, 'DEBT_WRITTEN_OFF', jsonb_build_object('amount', v_amount, 'currency', w.currency_code), 'WALLET', p_wallet);
    RETURN v_je;
END $$;

-- ---------- FR-56: dış mutabakat ----------
-- Defterde ödeme kuruluşu hesabından geçen her hareket ve ekstrede görünebileceği referanslar; tutar giriş +, çıkış −
CREATE VIEW v_psp_movement AS
SELECT l.ledger_line_id, l.posted_at, je.journal_entry_id, je.entry_date, je.entry_type, je.description, l.currency_code, l.debit - l.credit AS amount,
       COALESCE(t.psp_reference, bo.bank_reference, 'CEK-' || f.withdrawal_id, 'YEV-' || je.journal_entry_id) AS psp_reference,
       array_remove(ARRAY[t.psp_reference, bo.bank_reference, 'CEK-' || f.withdrawal_id, f.withdrawal_id::TEXT, 'EMIR-' || bo.bank_order_id,
                          'IADE-' || CASE WHEN je.entry_type = 'REFUND' THEN f.transaction_id END, 'UCRET-' || pf.psp_fee_id], NULL) AS refs
  FROM ledger_line l JOIN account a ON a.account_id = l.account_id AND a.account_type = 'PSP_CLEARING'
  JOIN journal_entry je ON je.journal_entry_id = l.journal_entry_id
  LEFT JOIN financial_transaction f ON f.transaction_id = je.source_transaction_id AND f.occurred_at = je.source_transaction_at
  LEFT JOIN psp_fee pf ON pf.journal_entry_id = je.journal_entry_id
  LEFT JOIN topup t ON t.topup_id = COALESCE(f.topup_id, pf.topup_id)
  LEFT JOIN LATERAL (SELECT o.bank_order_id, o.bank_reference FROM bank_order o
                      WHERE (o.withdrawal_id = f.withdrawal_id AND f.transaction_type = 'WITHDRAWAL') OR (o.transaction_id = f.transaction_id AND je.entry_type = 'REFUND')
                      ORDER BY o.bank_order_id DESC LIMIT 1) bo ON TRUE
 WHERE je.entry_type IN ('TOPUP','WITHDRAWAL','REFUND','CHARGEBACK','FEE') OR (je.entry_type = 'REVERSAL' AND f.topup_id IS NOT NULL);

CREATE INDEX psp_statement_line_matched_ix ON psp_statement_line (matched_ledger_line_id) WHERE matched_ledger_line_id IS NOT NULL;
ALTER TABLE psp_statement_line ADD COLUMN resolution_note TEXT, ADD COLUMN resolved_by BIGINT REFERENCES crm_account (crm_account_id), ADD COLUMN resolved_at TIMESTAMPTZ;

-- Defterde olup ekstrede olmayan hareketin kapatılması
CREATE TABLE recon_missing_resolution (
    ledger_line_id      BIGINT PRIMARY KEY,
    resolution_entry_id BIGINT REFERENCES journal_entry (journal_entry_id),
    note                TEXT NOT NULL,
    resolved_by         BIGINT NOT NULL REFERENCES crm_account (crm_account_id),
    resolved_at         TIMESTAMPTZ NOT NULL DEFAULT now()
);
CREATE TRIGGER recon_missing_resolution_append_only BEFORE UPDATE OR DELETE ON recon_missing_resolution FOR EACH ROW EXECUTE FUNCTION fn_append_only();

CREATE OR REPLACE VIEW v_recon_psp AS
SELECT s.psp_code, s.statement_date, l.psp_statement_line_id, l.line_no, l.psp_reference, l.amount, l.currency_code, l.match_status,
       (SELECT m.debit - m.credit FROM ledger_line m WHERE m.ledger_line_id = l.matched_ledger_line_id AND m.posted_at = l.matched_posted_at) AS ledger_amount,
       NULL::BIGINT AS ledger_line_id
  FROM psp_statement_line l JOIN psp_statement s USING (psp_statement_id)
 WHERE l.match_status NOT IN ('MATCHED','RESOLVED')
UNION ALL
-- Aynı para biriminde ekstresi yüklenmiş dönemde defterde olup hiçbir ekstrede çıkmayan hareketler
SELECT NULL, m.entry_date, NULL, NULL, m.psp_reference, NULL::NUMERIC(19,4), m.currency_code, 'MISSING_IN_STATEMENT', m.amount, m.ledger_line_id
  FROM (SELECT l.currency_code, min(l.value_date) AS since, max(s.imported_at) AS until
          FROM psp_statement_line l JOIN psp_statement s USING (psp_statement_id) GROUP BY l.currency_code) c
  JOIN v_psp_movement m ON m.currency_code = c.currency_code AND m.posted_at <= c.until AND m.posted_at >= c.since AND m.entry_date >= c.since
 WHERE NOT EXISTS (SELECT 1 FROM psp_statement_line x WHERE x.matched_ledger_line_id = m.ledger_line_id)
   AND NOT EXISTS (SELECT 1 FROM recon_missing_resolution r WHERE r.ledger_line_id = m.ledger_line_id);

-- Ekstre satırını yazar ve defterdeki hareketle eşleştirir
CREATE FUNCTION fn_psp_statement_line_add(p_statement BIGINT, p_line INT, p_reference TEXT, p_amount NUMERIC, p_currency CHAR(3), p_value_date DATE) RETURNS TEXT
LANGUAGE plpgsql SECURITY DEFINER SET search_path = magfi, public AS $$
DECLARE m RECORD; v_status TEXT;
BEGIN
    SELECT v.*, EXISTS (SELECT 1 FROM psp_statement_line x WHERE x.matched_ledger_line_id = v.ledger_line_id AND x.psp_statement_id = p_statement) AS used,
           v.amount = p_amount AS same INTO m
      FROM v_psp_movement v
     WHERE v.currency_code = p_currency AND p_reference = ANY (v.refs) AND sign(v.amount) = sign(p_amount)
     ORDER BY EXISTS (SELECT 1 FROM psp_statement_line x WHERE x.matched_ledger_line_id = v.ledger_line_id AND x.psp_statement_id = p_statement),
              v.amount <> p_amount, EXISTS (SELECT 1 FROM psp_statement_line x WHERE x.matched_ledger_line_id = v.ledger_line_id), v.ledger_line_id LIMIT 1;
    v_status := CASE WHEN m.ledger_line_id IS NULL THEN CASE WHEN EXISTS (SELECT 1 FROM psp_statement_line x WHERE x.psp_statement_id = p_statement
                                                                 AND x.psp_reference = p_reference AND x.amount = p_amount AND x.currency_code = p_currency)
                                                             THEN 'DUPLICATE' ELSE 'MISSING_IN_LEDGER' END
                     WHEN m.used THEN 'DUPLICATE' WHEN m.same THEN 'MATCHED' ELSE 'AMOUNT_MISMATCH' END;
    INSERT INTO psp_statement_line (psp_statement_id, line_no, psp_reference, amount, currency_code, value_date, matched_ledger_line_id, matched_posted_at, match_status)
    VALUES (p_statement, p_line, p_reference, p_amount, p_currency, p_value_date, CASE WHEN v_status <> 'DUPLICATE' THEN m.ledger_line_id END,
            CASE WHEN v_status <> 'DUPLICATE' THEN m.posted_at END, v_status);
    RETURN v_status;
END $$;

-- Farkı kapatır. p_account: farkın yazılacağı hesap türü; NULL ise kayıt atılmadan kapatılır (yinelenen satır, sonraki ekstrede gelecek hareket)
CREATE FUNCTION fn_recon_resolve(p_statement_line BIGINT, p_ledger_line BIGINT, p_account TEXT, p_reason TEXT, p_ticket TEXT, p_maker BIGINT, p_checker BIGINT) RETURNS BIGINT
LANGUAGE plpgsql SECURITY DEFINER SET search_path = magfi, public AS $$
DECLARE r RECORD; v_diff NUMERIC; v_je BIGINT; v_ent BIGINT := fn_default_entity(); v_now TIMESTAMPTZ := now();
BEGIN
    IF NOT fn_is_finance(p_maker) THEN RAISE EXCEPTION 'Mutabakat farkını yalnız finans kapatır' USING ERRCODE = '42501'; END IF;
    IF p_checker IS NULL OR p_checker = p_maker OR NOT fn_is_finance(p_checker) THEN RAISE EXCEPTION 'Geçersiz onaylayan' USING ERRCODE = 'MG027'; END IF;
    IF NULLIF(btrim(p_reason), '') IS NULL OR NULLIF(btrim(p_ticket), '') IS NULL
       OR p_account NOT IN ('FEE_EXPENSE','FEE_INCOME','ROUNDING','WRITE_OFF','CASH') THEN
        RAISE EXCEPTION 'Gerekçe, bilet numarası ve geçerli hesap zorunludur' USING ERRCODE = '22023';
    END IF;
    PERFORM set_config('magfi.actor_id', p_maker::TEXT, TRUE), pg_advisory_xact_lock(hashtext('recon_resolve'));
    PERFORM 1 FROM psp_statement_line WHERE psp_statement_line_id = p_statement_line FOR UPDATE;
    SELECT * INTO r FROM v_recon_psp WHERE psp_statement_line_id = p_statement_line OR (p_statement_line IS NULL AND ledger_line_id = p_ledger_line) LIMIT 1;
    IF NOT FOUND THEN RAISE EXCEPTION 'Mutabakat farkı bulunamadı' USING ERRCODE = 'MG089'; END IF;
    v_diff := COALESCE(r.amount, 0) - COALESCE(r.ledger_amount, 0);
    IF p_account IS NOT NULL AND v_diff <> 0 THEN
        INSERT INTO journal_entry (legal_entity_id, entry_date, posted_at, entry_type, description, ticket_ref, created_by, approved_by)
        VALUES (v_ent, fn_entity_today(v_ent), v_now, 'ADJUSTMENT', format('Mutabakat farkı %s: %s', r.psp_reference, btrim(p_reason)), btrim(p_ticket), p_maker, p_checker)
        RETURNING journal_entry_id INTO v_je;
        PERFORM fn_line(v_je, fn_sys_account('PSP_CLEARING', r.currency_code), r.currency_code, greatest(v_diff, 0), greatest(-v_diff, 0), v_now);
        PERFORM fn_line(v_je, fn_sys_account(p_account, r.currency_code), r.currency_code, greatest(-v_diff, 0), greatest(v_diff, 0), v_now);
    END IF;
    IF p_statement_line IS NOT NULL THEN
        UPDATE psp_statement_line SET match_status = 'RESOLVED', resolution_entry_id = v_je, resolution_note = btrim(p_ticket) || ': ' || btrim(p_reason),
               resolved_by = p_checker, resolved_at = v_now WHERE psp_statement_line_id = p_statement_line;
    ELSE
        INSERT INTO recon_missing_resolution (ledger_line_id, resolution_entry_id, note, resolved_by)
        VALUES (p_ledger_line, v_je, btrim(p_ticket) || ': ' || btrim(p_reason), p_checker);
    END IF;
    RETURN v_je;
END $$;
CREATE TRIGGER psp_statement_line_resolve_audit AFTER UPDATE OF match_status ON psp_statement_line FOR EACH ROW
    WHEN (NEW.match_status = 'RESOLVED') EXECUTE FUNCTION fn_audit_row('psp_statement_line_id');
CREATE TRIGGER recon_missing_resolution_audit AFTER INSERT ON recon_missing_resolution FOR EACH ROW EXECUTE FUNCTION fn_audit_row('ledger_line_id');

GRANT SELECT ON owner_invoice_due, v_owner_invoice_due, v_psp_movement, recon_missing_resolution, v_recon_psp TO magfi_app, magfi_reporting, magfi_auditor;
REVOKE ALL ON FUNCTION fn_owner_invoice_record(BIGINT, TEXT, DATE, NUMERIC, BIGINT[], BIGINT, BIGINT), fn_owner_invoice_cancel(BIGINT, TEXT, BIGINT),
    fn_debt_write_off(BIGINT, NUMERIC, TEXT, TEXT, BIGINT, BIGINT), fn_psp_statement_line_add(BIGINT, INT, TEXT, NUMERIC, CHAR, DATE),
    fn_recon_resolve(BIGINT, BIGINT, TEXT, TEXT, TEXT, BIGINT, BIGINT) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION fn_owner_invoice_record(BIGINT, TEXT, DATE, NUMERIC, BIGINT[], BIGINT, BIGINT), fn_owner_invoice_cancel(BIGINT, TEXT, BIGINT),
    fn_debt_write_off(BIGINT, NUMERIC, TEXT, TEXT, BIGINT, BIGINT), fn_psp_statement_line_add(BIGINT, INT, TEXT, NUMERIC, CHAR, DATE),
    fn_recon_resolve(BIGINT, BIGINT, TEXT, TEXT, TEXT, BIGINT, BIGINT) TO magfi_app;
