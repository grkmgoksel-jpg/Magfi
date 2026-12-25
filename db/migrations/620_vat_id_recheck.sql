-- FR-29, FR-49 (S3): yanıtlanmayan KDV numarası doğrulaması kuyruğa girer; sonuç "geçerli" gelince arada kesilen standart KDV düzeltilir.
--   · Kuyruk: UNAVAILABLE sonucu hesabı tax_id_check_queue'ya yazar; arka plan işçisi artan aralıklarla yeniden sorar (NFR-10).
--     Süresi üç gün içinde dolacak geçerli doğrulamalar da kuyruğa alınır.
--   · Düzeltme: numara doğrulanamadığı için standart KDV kesilmiş ödemelerde vergi satırı ters satırla kapanır, %0 REVERSE_CHARGE
--     satırı yazılır, KDV müşteriye geri döner; fatura düzeltme belgesiyle kapanır ve yerine ters yükümlülük faturası kesilir.
SET search_path = magfi, public;

INSERT INTO notification_template (template_code, description) VALUES
 ('VAT_CORRECTED', 'KDV numarası doğrulandı; kesilen KDV geri verildi'),
 ('BUDGET_SHORT',  'Kampanya bütçesi açık tekliflerin vergisini karşılamıyor');

CREATE TABLE tax_id_check_queue (
    crm_account_id   BIGINT PRIMARY KEY REFERENCES crm_account,
    requested_at     TIMESTAMPTZ NOT NULL DEFAULT now(),
    attempts         INT         NOT NULL DEFAULT 0 CHECK (attempts >= 0),
    next_attempt_at  TIMESTAMPTZ NOT NULL DEFAULT now()
);
CREATE INDEX tax_id_check_queue_due_ix ON tax_id_check_queue (next_attempt_at);
COMMENT ON TABLE tax_id_check_queue IS 'Yeniden sorulacak vergi numaraları (FR-29). Numara burada tutulmaz, hesabın şifreli alanından okunur.';

CREATE TABLE reverse_charge_correction (
    transaction_id    BIGINT        PRIMARY KEY,
    transaction_at    TIMESTAMPTZ   NOT NULL,
    tax_line_id       BIGINT        NOT NULL UNIQUE,   -- ters çevrilen standart KDV satırı
    new_tax_line_id   BIGINT        NOT NULL UNIQUE,   -- REVERSE_CHARGE satırı
    tax_rule_id       BIGINT        NOT NULL REFERENCES tax_rule,   -- ters çevrilen satırın kuralı
    validation_id     BIGINT        NOT NULL REFERENCES tax_id_validation_history,
    corrected_before  NUMERIC(19,4) NOT NULL,          -- düzeltme anında ödemenin zaten iptal edilmiş kısmı
    tax_amount        NUMERIC(19,4) NOT NULL CHECK (tax_amount > 0),
    refunded_amount   NUMERIC(19,4) NOT NULL,          -- müşteriye dönen, refund_currency ile
    refund_currency   CHAR(3)       NOT NULL REFERENCES currency,
    refund_rate       NUMERIC(20,10) NOT NULL,
    journal_entry_id  BIGINT        NOT NULL UNIQUE REFERENCES journal_entry,
    credit_note_id    BIGINT        REFERENCES credit_note,
    new_invoice_id    BIGINT        REFERENCES invoice,
    created_at        TIMESTAMPTZ   NOT NULL DEFAULT now(),
    FOREIGN KEY (transaction_id, transaction_at) REFERENCES financial_transaction (transaction_id, occurred_at)
);
CREATE TRIGGER reverse_charge_correction_append_only BEFORE UPDATE OR DELETE ON reverse_charge_correction FOR EACH ROW EXECUTE FUNCTION fn_append_only();
CREATE TRIGGER reverse_charge_correction_audit AFTER INSERT ON reverse_charge_correction FOR EACH ROW EXECUTE FUNCTION fn_audit_row('transaction_id');

-- ---------------------------------------------------------------------
-- 1. Düzeltme. p_validation: "geçerli" sonucunun kaydı; ondan önceki son sonuç UNAVAILABLE ise vergi belirsizlikte kesilmiştir
-- ---------------------------------------------------------------------
CREATE FUNCTION fn_reverse_charge_correct(p_account BIGINT, p_validation BIGINT) RETURNS INT
LANGUAGE plpgsql SET search_path = magfi, public AS $$
DECLARE f RECORD; t RECORD; r tax_rule; i invoice; v_hash TEXT; v_je BIGINT; v_ent BIGINT; v_now TIMESTAMPTZ := now(); v_n INT := 0;
        v_tax NUMERIC; v_base NUMERIC; v_local NUMERIC; v_new BIGINT; v_cn BIGINT; v_inv BIGINT; v_no BIGINT; v_acc BIGINT; v_wal BIGINT;
        v_cur CHAR(3); v_rate NUMERIC; v_back NUMERIC; v_net NUMERIC; v_left NUMERIC; v_day DATE;
BEGIN
    SELECT tax_number_hash INTO v_hash FROM tax_id_validation_history WHERE tax_id_validation_id = p_validation AND crm_account_id = p_account AND result = 'VALID';
    IF NOT FOUND THEN RETURN 0; END IF;
    FOR f IN SELECT ft.*, (ft.occurred_at AT TIME ZONE j.time_zone)::DATE AS local_day, j.jurisdiction_id AS juris
               FROM financial_transaction ft
               JOIN jurisdiction j ON j.jurisdiction_id = CASE WHEN ft.advertiser_billed THEN ft.advertiser_country_id ELSE ft.owner_country_id END
              WHERE ft.transaction_type = 'PAYOUT' AND ft.status = 'POSTED' AND ft.corrected_amount < ft.amount
                AND CASE WHEN ft.advertiser_billed THEN ft.advertiser_id ELSE ft.community_owner_id END = p_account
                AND (SELECT h.result FROM tax_id_validation_history h WHERE h.crm_account_id = p_account AND h.tax_number_hash = v_hash
                        AND h.tax_id_validation_id < p_validation AND h.checked_at <= ft.occurred_at
                      ORDER BY h.checked_at DESC, h.tax_id_validation_id DESC LIMIT 1) = 'UNAVAILABLE'
                AND NOT EXISTS (SELECT 1 FROM reverse_charge_correction c WHERE c.transaction_id = ft.transaction_id)
              ORDER BY ft.occurred_at FOR UPDATE OF ft LOOP
        SELECT l.*, k.base_method INTO t FROM tax_line l JOIN tax_rule k USING (tax_rule_id)
         WHERE l.transaction_id = f.transaction_id AND l.transaction_occurred_at = f.occurred_at AND l.tax_type = 'VAT' AND l.tax_class = 'LINE'
           AND l.reason_code = 'STANDARD' AND l.liable_party = 'MAGFI' AND l.tax_amount > 0 AND l.reverses_tax_line_id IS NULL AND NOT l.is_input_vat AND NOT l.is_correction
         ORDER BY l.tax_line_id LIMIT 1;
        CONTINUE WHEN NOT FOUND;
        r := NULL;
        IF f.advertiser_billed THEN
            SELECT * INTO r FROM fn_sale_rules(p_account, f.billing_entity_id, f.local_day, FALSE, f.service_date) x WHERE x.tax_type = 'VAT' AND x.reason_code = 'REVERSE_CHARGE';
        ELSE
            SELECT * INTO r FROM fn_applicable_taxes(p_account, f.owner_country_id, f.local_day, f.billing_entity_id, f.payout_entity_id, f.service_date) x
             WHERE x.tax_type = 'VAT' AND x.reason_code = 'REVERSE_CHARGE';
        END IF;
        CONTINUE WHEN r.tax_rule_id IS NULL;
        -- kısmi iptallerden kalan
        SELECT t.tax_amount + COALESCE(sum(x.tax_amount), 0), t.taxable_base + COALESCE(sum(x.taxable_base), 0), t.tax_amount_local + COALESCE(sum(x.tax_amount_local), 0)
          INTO v_tax, v_base, v_local FROM tax_line x WHERE x.reverses_tax_line_id = t.tax_line_id AND x.transaction_id = f.transaction_id;
        CONTINUE WHEN v_tax <= 0;
        SELECT legal_entity_id INTO STRICT v_ent FROM journal_entry WHERE source_transaction_id = f.transaction_id AND source_transaction_at = f.occurred_at
           AND entry_type = 'PAYOUT' ORDER BY journal_entry_id LIMIT 1;
        v_day := fn_entity_today(v_ent);

        INSERT INTO journal_entry (legal_entity_id, entry_date, entry_type, description, source_transaction_id, source_transaction_at)
        VALUES (v_ent, v_day, 'TAX', format('KDV düzeltmesi: vergi numarası doğrulandı, ters yükümlülük (ödeme #%s)', f.transaction_id), f.transaction_id, f.occurred_at)
        RETURNING journal_entry_id INTO v_je;
        PERFORM fn_line(v_je, fn_sys_account('TAX_PAYABLE', f.currency_code), f.currency_code, v_tax, 0, v_now, NULL, t.tax_rule_id);
        v_cur := f.currency_code; v_rate := 1; v_back := v_tax;
        IF f.advertiser_billed AND t.base_method IN ('INCLUDING_ISS','EXCLUDING_ISS') THEN   -- fiyatın içindeki KDV müşteriden ayrıca alınmamıştı
            v_back := 0;
            PERFORM fn_line(v_je, fn_sys_account('SALES_TAX_EXPENSE', v_cur), v_cur, 0, v_tax, v_now, NULL, t.tax_rule_id);
        ELSIF f.advertiser_billed THEN   -- kampanya açıksa bütçesine, kapandıysa cüzdana
            SELECT e.account_id INTO v_acc FROM escrow_account e JOIN campaign c USING (campaign_id)
             WHERE e.campaign_id = f.campaign_id AND c.status IN ('DRAFT','ACTIVE','PAUSED');
            IF NOT FOUND THEN SELECT available_account_id INTO v_acc FROM wallet WHERE wallet_id = fn_open_wallet(p_account, v_cur); END IF;
            PERFORM fn_line(v_je, v_acc, v_cur, 0, v_tax, v_now);
        ELSE   -- komisyonun içindeki KDV topluluk sahibine, ödemedeki kurla
            v_cur := COALESCE(f.local_currency_code, f.currency_code);
            v_wal := fn_open_wallet(p_account, v_cur);
            SELECT available_account_id INTO v_acc FROM wallet WHERE wallet_id = v_wal;
            IF f.fx_rate_id IS NOT NULL THEN
                SELECT CASE WHEN x.base_currency = f.currency_code THEN x.rate ELSE round(1 / x.rate, 10) END INTO v_rate FROM fx_rate x WHERE x.fx_rate_id = f.fx_rate_id;
                v_back := fn_round_money(v_tax * v_rate, v_cur);
                PERFORM fn_line(v_je, fn_sys_account('FX_CLEARING', f.currency_code), f.currency_code, 0, v_tax, v_now, f.fx_rate_id);
                PERFORM fn_line(v_je, fn_sys_account('FX_CLEARING', v_cur), v_cur, v_back, 0, v_now, f.fx_rate_id);
            END IF;
            PERFORM fn_line(v_je, v_acc, v_cur, 0, v_back, v_now, f.fx_rate_id);
        END IF;
        PERFORM fn_apply_entry_to_balances(v_je);

        INSERT INTO tax_line (transaction_occurred_at, transaction_id, legal_entity_id, jurisdiction_id, tax_rule_id, tax_type, tax_class, tax_point_date,
            taxable_base, rate, tax_amount, currency_code, tax_amount_local, local_currency_code, fx_rate_id, liable_party, reason_code, reverses_tax_line_id)
        VALUES (f.occurred_at, f.transaction_id, t.legal_entity_id, t.jurisdiction_id, t.tax_rule_id, t.tax_type, t.tax_class, v_day,
            -v_base, t.rate, -v_tax, t.currency_code, -v_local, t.local_currency_code, t.fx_rate_id, t.liable_party, t.reason_code, t.tax_line_id);
        INSERT INTO tax_line (transaction_occurred_at, transaction_id, legal_entity_id, jurisdiction_id, tax_rule_id, tax_type, tax_class, tax_point_date,
            taxable_base, rate, tax_amount, currency_code, tax_amount_local, local_currency_code, fx_rate_id, liable_party, reason_code, is_correction)
        VALUES (f.occurred_at, f.transaction_id, t.legal_entity_id, r.jurisdiction_id, r.tax_rule_id, r.tax_type, r.tax_class, v_day,
            v_base, r.rate, 0, t.currency_code, 0, t.local_currency_code, t.fx_rate_id, r.liable_party, r.reason_code, TRUE)
        RETURNING tax_line_id INTO v_new;

        -- FR-49: eski fatura düzeltme belgesiyle kapanır, yerine KDV'siz fatura aynı seriden numara alır
        v_cn := NULL; v_inv := NULL;
        SELECT inv.* INTO i FROM invoice inv JOIN invoice_line il USING (invoice_id) WHERE il.transaction_id = f.transaction_id AND il.transaction_occurred_at = f.occurred_at
           AND inv.document_type = 'INVOICE' AND inv.direction = 'ISSUED_BY_MAGFI' AND inv.status = 'ISSUED' ORDER BY inv.invoice_id LIMIT 1;
        IF FOUND THEN
            v_cn := fn_credit_note_issue(i.invoice_id, 'TAX_CORRECTION', v_je);
            SELECT net_amount, tax_amount - v_tax INTO v_net, v_left FROM credit_note WHERE credit_note_id = v_cn;
            v_no := fn_next_document_number(i.invoice_series_id);
            INSERT INTO invoice (invoice_series_id, invoice_no, invoice_number, legal_entity_id, jurisdiction_id, counterparty_id, document_type, direction,
                                 issue_date, currency_code, net_amount, tax_amount, gross_amount, residency_region, replaces_invoice_id)
            SELECT i.invoice_series_id, v_no, s.prefix || to_char(fn_entity_today(i.legal_entity_id), 'YYYY') || lpad(v_no::TEXT, 9, '0'), i.legal_entity_id, i.jurisdiction_id,
                   i.counterparty_id, 'INVOICE', 'ISSUED_BY_MAGFI', fn_entity_today(i.legal_entity_id), i.currency_code, v_net, greatest(v_left, 0),
                   v_net + greatest(v_left, 0), i.residency_region, i.invoice_id FROM invoice_series s WHERE s.invoice_series_id = i.invoice_series_id
            RETURNING invoice_id INTO v_inv;
            INSERT INTO invoice_line (invoice_id, line_no, transaction_id, transaction_occurred_at, description, net_amount, tax_amount)
            SELECT v_inv, 1, f.transaction_id, f.occurred_at, il.description, v_net, greatest(v_left, 0) FROM invoice_line il WHERE il.invoice_id = i.invoice_id ORDER BY il.line_no LIMIT 1;
        END IF;
        INSERT INTO reverse_charge_correction (transaction_id, transaction_at, tax_line_id, new_tax_line_id, tax_rule_id, validation_id, corrected_before,
            tax_amount, refunded_amount, refund_currency, refund_rate, journal_entry_id, credit_note_id, new_invoice_id)
        VALUES (f.transaction_id, f.occurred_at, t.tax_line_id, v_new, t.tax_rule_id, p_validation, f.corrected_amount, v_tax, v_back, v_cur, v_rate, v_je, v_cn, v_inv);
        IF v_back > 0 THEN
            PERFORM fn_notify(p_account, 'VAT_CORRECTED', jsonb_build_object('amount', v_back, 'currency', v_cur), 'TRANSACTION', f.transaction_id);
        END IF;
        v_n := v_n + 1;
    END LOOP;
    RETURN v_n;
END $$;

-- ---------------------------------------------------------------------
-- 2. Sonucun kaydı ve kuyruk
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION fn_tax_id_record(p_account BIGINT, p_number TEXT, p_service TEXT, p_result TEXT, p_ref TEXT) RETURNS VOID
LANGUAGE plpgsql SET search_path = magfi, public AS $$
DECLARE v_no TEXT := upper(regexp_replace(p_number, '[^A-Za-z0-9]', '', 'g')); v_hash TEXT; v_id BIGINT;
BEGIN
    IF v_no !~ '^[A-Z0-9]{4,20}$' THEN RAISE EXCEPTION 'Vergi numarası geçersiz' USING ERRCODE = '22023'; END IF;
    v_hash := encode(digest(v_no, 'sha256'), 'hex');
    UPDATE crm_account SET tax_number_enc = pgp_sym_encrypt(v_no, fn_data_key()), tax_number_hash = v_hash WHERE crm_account_id = p_account;
    IF NOT FOUND THEN RAISE EXCEPTION 'Hesap bulunamadı' USING ERRCODE = 'P0002'; END IF;
    INSERT INTO tax_id_validation_history (crm_account_id, service, result, valid_until, response_ref, tax_number_hash)
    VALUES (p_account, p_service, p_result, CASE WHEN p_result = 'VALID' THEN now() + INTERVAL '30 days' END, p_ref, v_hash)
    RETURNING tax_id_validation_id INTO v_id;
    IF p_result = 'UNAVAILABLE' THEN
        INSERT INTO tax_id_check_queue AS q (crm_account_id, attempts, next_attempt_at) VALUES (p_account, 1, now() + fn_retry_delay(p_service, 1))
        ON CONFLICT (crm_account_id) DO UPDATE SET attempts = q.attempts + 1, next_attempt_at = now() + fn_retry_delay(p_service, q.attempts + 1);
    ELSE
        DELETE FROM tax_id_check_queue WHERE crm_account_id = p_account;
        IF p_result = 'VALID' THEN PERFORM fn_reverse_charge_correct(p_account, v_id); END IF;
    END IF;
END $$;

-- Sırası gelen hesaplar. Süresi dolmak üzere olan geçerli doğrulamalar da eklenir; böylece kesinti süresince eski sonuç geçerli kalır.
CREATE FUNCTION fn_tax_id_due(p_limit INT DEFAULT 20) RETURNS TABLE (crm_account_id BIGINT, country CHAR(2))
LANGUAGE plpgsql SET search_path = magfi, public AS $$
#variable_conflict use_column
BEGIN
    INSERT INTO tax_id_check_queue (crm_account_id)
    SELECT a.crm_account_id FROM crm_account a JOIN jurisdiction j ON j.jurisdiction_id = a.country_id AND j.tax_id_service = 'VIES'
      JOIN LATERAL (SELECT h.result, h.valid_until FROM tax_id_validation_history h WHERE h.crm_account_id = a.crm_account_id AND h.tax_number_hash = a.tax_number_hash
                       AND h.result <> 'UNAVAILABLE' ORDER BY h.checked_at DESC, h.tax_id_validation_id DESC LIMIT 1) h ON h.result = 'VALID'
     WHERE a.b2b_status = 'B2B' AND h.valid_until > now() AND h.valid_until < now() + INTERVAL '3 days'
    ON CONFLICT (crm_account_id) DO NOTHING;
    RETURN QUERY SELECT q.crm_account_id, j.iso_country_code FROM tax_id_check_queue q JOIN crm_account a USING (crm_account_id)
      JOIN jurisdiction j ON j.jurisdiction_id = a.country_id
     WHERE q.next_attempt_at <= now() AND a.tax_number_hash IS NOT NULL AND a.b2b_status = 'B2B' ORDER BY q.next_attempt_at LIMIT p_limit;
END $$;

-- ---------------------------------------------------------------------
-- 3. Düzeltilmiş ödemenin sonradan iptali, ters ibrazı ve belgeleri
-- ---------------------------------------------------------------------
DO $do$ DECLARE v_def TEXT; v_a TEXT; p RECORD; BEGIN
    FOR p IN SELECT * FROM (VALUES
        -- geri verilmiş KDV ikinci kez geri verilmez: TAX_PAYABLE yerine müşteriye dönen tutar azaltılır
        ('fn_payout_correction_post', 1, 'v_net NUMERIC; v_tax NUMERIC;',
            'v_net NUMERIC; v_tax NUMERIC; tc reverse_charge_correction; v_skip NUMERIC := 0; v_back NUMERIC; v_esc BIGINT; v_part NUMERIC;'),
        ('fn_payout_correction_post', 1, '    v_old := f.corrected_amount;', $b$    SELECT * INTO tc FROM reverse_charge_correction WHERE transaction_id = p_txn;
    v_old := f.corrected_amount;$b$),
        ('fn_payout_correction_post', 1, $a$        IF p_type = 'CHARGEBACK' THEN
            CONTINUE WHEN$a$, $b$        IF l.tax_rule_id = tc.tax_rule_id AND l.account_type IN ('TAX_PAYABLE','SALES_TAX_EXPENSE') THEN
            v_skip := v_skip + CASE WHEN l.credit > 0 THEN l.x ELSE -l.x END;
            CONTINUE;
        END IF;
        IF p_type = 'CHARGEBACK' THEN
            CONTINUE WHEN$b$),
        ('fn_payout_correction_post', 1, '        PERFORM fn_line(v_je, v_acc, l.currency_code, CASE WHEN l.credit > 0', $b$        IF l.account_type = 'ESCROW' THEN v_esc := v_acc; END IF;
        PERFORM fn_line(v_je, v_acc, l.currency_code, CASE WHEN l.credit > 0$b$),
        ('fn_payout_correction_post', 1, '    IF v_loss <> 0 THEN', $b$    IF v_skip <> 0 AND p_type = 'CANCELLATION' THEN
        IF f.advertiser_billed THEN
            PERFORM fn_line(v_je, v_esc, f.currency_code, v_skip, 0, v_now);
        ELSE   -- komisyon faturası: sahibe verilen KDV sahibinden geri alınır, yetmeyen kısım borçtur
            v_back := v_skip;
            IF tc.refund_currency <> f.currency_code THEN
                v_back := fn_round_money(v_skip * tc.refund_rate, tc.refund_currency);
                PERFORM fn_line(v_je, fn_sys_account('FX_CLEARING', f.currency_code), f.currency_code, v_skip, 0, v_now, f.fx_rate_id);
                PERFORM fn_line(v_je, fn_sys_account('FX_CLEARING', tc.refund_currency), tc.refund_currency, 0, v_back, v_now, f.fx_rate_id);
            END IF;
            v_part := least(v_back, greatest(w.available_balance - CASE WHEN h.status = 'HELD' THEN 0 ELSE v_share - v_debt END, 0));
            PERFORM fn_line(v_je, w.available_account_id, tc.refund_currency, v_part, 0, v_now, f.fx_rate_id);
            PERFORM fn_line(v_je, w.receivable_account_id, tc.refund_currency, v_back - v_part, 0, v_now, f.fx_rate_id);
        END IF;
    END IF;
    IF v_loss <> 0 THEN$b$),
        ('fn_payout_correction_post', 1, $a$fn_round_money(t.taxable_base * v_old / f.amount, t.currency_code) - fn_round_money(t.taxable_base * v_new / f.amount, t.currency_code), t.rate,$a$,
            $b$CASE WHEN t.tax_line_id = tc.new_tax_line_id
                THEN fn_round_money(t.taxable_base * (v_old - tc.corrected_before) / (f.amount - tc.corrected_before), t.currency_code)
                   - fn_round_money(t.taxable_base * (v_new - tc.corrected_before) / (f.amount - tc.corrected_before), t.currency_code)
                ELSE fn_round_money(t.taxable_base * v_old / f.amount, t.currency_code) - fn_round_money(t.taxable_base * v_new / f.amount, t.currency_code) END, t.rate,$b$),
        ('fn_payout_correction_post', 1, 'AND t.reverses_tax_line_id IS NULL AND NOT t.is_input_vat;',
            'AND t.reverses_tax_line_id IS NULL AND NOT t.is_input_vat AND t.tax_line_id IS DISTINCT FROM tc.tax_line_id;'),
        ('fn_payout_correction_post', 1, 'AND NOT t.is_input_vat AND NOT t.is_correction;',
            'AND NOT t.is_input_vat AND NOT t.is_correction AND t.tax_line_id IS DISTINCT FROM tc.tax_line_id;'),
        ('fn_payout_correction_post', 1, 'SELECT DISTINCT inv.invoice_id, inv.net_amount,', 'SELECT DISTINCT inv.invoice_id, COALESCE(o.net_amount, inv.net_amount) AS net_amount,'),
        ('fn_payout_correction_post', 1, 'FROM invoice_line il JOIN invoice inv USING (invoice_id)', 'FROM invoice_line il JOIN invoice inv USING (invoice_id) LEFT JOIN invoice o ON o.invoice_id = inv.replaces_invoice_id'),
        ('fn_payout_correction_post', 1, $a$AND inv.status = 'ISSUED'$a$, $b$AND inv.status = 'ISSUED'
                AND NOT EXISTS (SELECT 1 FROM invoice n WHERE n.replaces_invoice_id = inv.invoice_id)$b$),
        ('sp_reverse_journal_entry', 1, 'IF EXISTS (SELECT 1 FROM payout_correction WHERE transaction_id = v_je.source_transaction_id)',
            'IF EXISTS (SELECT 1 FROM payout_correction WHERE transaction_id = v_je.source_transaction_id)
           OR EXISTS (SELECT 1 FROM reverse_charge_correction WHERE transaction_id = v_je.source_transaction_id)'),
        -- belge verisi: kapanan fatura standart KDV satırını, yerine kesilen ters yükümlülük satırını taşır
        ('fn_edocument_data', 1, 'v_at TIMESTAMPTZ;', 'v_at TIMESTAMPTZ; tc reverse_charge_correction;'),
        ('fn_edocument_data', 1, $a$    v_new := COALESCE(f.amount, 1);$a$, $b$    v_new := COALESCE(f.amount, 1);
    SELECT * INTO tc FROM reverse_charge_correction WHERE transaction_id = f.transaction_id;
    IF p_type = 'CREDIT_NOTE' AND n.reason = 'TAX_CORRECTION' THEN v_old := COALESCE(tc.corrected_before, 0); END IF;$b$),
        ('fn_edocument_data', 1, '            v_old := v_new - pc.amount;', $b$            v_old := v_new - pc.amount;
            IF i.replaces_invoice_id IS NOT NULL THEN   -- yeni fatura, kapanan kısımdan sonrasını kapsar
                v_new := f.amount * (v_new - tc.corrected_before) / (f.amount - tc.corrected_before);
                v_old := f.amount * (v_old - tc.corrected_before) / (f.amount - tc.corrected_before);
            END IF;$b$),
        ('fn_edocument_data', 1, 'AND t.reverses_tax_line_id IS NULL AND NOT t.is_input_vat AND NOT t.is_correction)',
            $b$AND t.reverses_tax_line_id IS NULL AND NOT t.is_input_vat
           AND CASE WHEN i.replaces_invoice_id IS NULL THEN NOT t.is_correction
                    ELSE t.tax_line_id = tc.new_tax_line_id OR (NOT t.is_correction AND t.tax_line_id <> tc.tax_line_id) END)$b$),
        ('fn_dac7_sellers', 1, $a$AND inv.document_type = 'INVOICE') i$a$,
            $b$AND inv.document_type = 'INVOICE' AND NOT EXISTS (SELECT 1 FROM invoice n WHERE n.replaces_invoice_id = inv.invoice_id)) i$b$)
      ) AS x(fn, n, a, b) LOOP
        SELECT pg_get_functiondef(f.oid) INTO STRICT v_def FROM pg_proc f WHERE f.proname = p.fn AND f.pronamespace = 'magfi'::regnamespace;
        v_def := replace(v_def, chr(13), '');
        v_a := replace(p.a, chr(13), '');
        IF (length(v_def) - length(replace(v_def, v_a, ''))) / length(v_a) <> p.n THEN
            RAISE EXCEPTION '620: % içinde beklenen parça bulunamadı: %', p.fn, p.a;
        END IF;
        EXECUTE replace(v_def, v_a, replace(p.b, chr(13), ''));
    END LOOP;
END $do$;

-- 600'deki görünüm; düzeltilen ödemede yerine kesilen fatura gösterilir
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
                        AND inv.document_type = 'INVOICE' ORDER BY (inv.replaces_invoice_id IS NOT NULL) DESC, inv.invoice_id LIMIT 1) inv ON TRUE
 WHERE t.reason_code = 'REVERSE_CHARGE' AND NOT t.is_input_vat
   AND CASE WHEN f.advertiser_billed THEN f.advertiser_status ELSE f.owner_status END = 'B2B';

-- ---------------------------------------------------------------------
-- 4. Sonradan eklenen vergi açık tekliflerin toplamını bütçenin üstüne çıkarırsa reklamverene haber verilir (MG014 ödeme anında çıkmasın)
-- ---------------------------------------------------------------------
CREATE FUNCTION fn_campaign_shortfall(p_campaign BIGINT) RETURNS NUMERIC
LANGUAGE sql STABLE SET search_path = magfi, public AS $$
    SELECT greatest(fn_campaign_committed(p_campaign) - COALESCE((SELECT balance FROM escrow_account WHERE campaign_id = p_campaign), 0), 0)
$$;

CREATE FUNCTION fn_budget_short_reminders() RETURNS INT
LANGUAGE plpgsql SET search_path = magfi, public AS $$
DECLARE c RECORD; v_n INT := 0;
BEGIN
    FOR c IN SELECT x.*, fn_campaign_shortfall(x.campaign_id) AS missing FROM campaign x WHERE x.status = 'ACTIVE'
                AND EXISTS (SELECT 1 FROM ad_offer o WHERE o.campaign_id = x.campaign_id AND o.status IN ('PENDING','ACCEPTED','PUBLISHED'))
                AND NOT EXISTS (SELECT 1 FROM notification n WHERE n.crm_account_id = x.advertiser_id AND n.template_code = 'BUDGET_SHORT'
                                   AND n.related_type = 'CAMPAIGN' AND n.related_id = x.campaign_id AND n.created_at > now() - INTERVAL '7 days') LOOP
        CONTINUE WHEN c.missing <= 0;
        PERFORM fn_notify(c.advertiser_id, 'BUDGET_SHORT', jsonb_build_object('title', c.title, 'amount', c.missing, 'currency', c.currency_code), 'CAMPAIGN', c.campaign_id);
        v_n := v_n + 1;
    END LOOP;
    RETURN v_n;
END $$;

GRANT SELECT, INSERT, UPDATE, DELETE ON tax_id_check_queue TO magfi_app;
GRANT SELECT, INSERT ON reverse_charge_correction TO magfi_app;
GRANT SELECT ON tax_id_check_queue, reverse_charge_correction TO magfi_reporting, magfi_auditor;
GRANT EXECUTE ON FUNCTION fn_reverse_charge_correct(BIGINT, BIGINT), fn_tax_id_due(INT), fn_campaign_shortfall(BIGINT), fn_budget_short_reminders() TO magfi_app;
