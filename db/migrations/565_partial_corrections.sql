-- 565 · Kısmi düzeltme, ters ibrazda vergi ve fatura düzeltmesi, borç mahsubu (FR-49, FR-11, S20 a)
--   · fn_payout_correct: yayın ödemesinin bir kısmı geri alınır (ör. 10.000'in 2.000'i). Aynı işlemde: özgün yevmiyenin her
--     satırının oranı kadar ters kayıt, ters vergi satırları (reverses_tax_line_id), faturaya bağlı düzeltme belgesi (serideki
--     sıradaki numara). Özgün kayıt, vergi satırı ve fatura değişmez.
--   · Yuvarlama birikimlidir: her satırda (yeni toplam oran) − (önceki toplam oran); bütün parçalar düzeltilince satır tam
--     sıfırlanır. Para biriminin kuruş artığı en büyük satıra yazılır, borç = alacak kalır (NFR-02).
--   · Kaybedilen ters ibrazda bloke edilen harcamanın komisyonu, vergisi ve faturası da düzeltilir (FR-11).
--   · Topluluk sahibinin borcu yeni hakedişten mahsup edilir (FR-11): fn_wallet_debt_offset.
SET search_path = magfi, public;

INSERT INTO error_code (sqlstate, name, category, http_status, is_retryable, message_tr, message_en) VALUES
 ('MG070','PAYOUT_CORRECTION_NOT_ALLOWED','BUSINESS',409,FALSE,
  'Bu ödeme böyle düzeltilemez: tutar, ödemenin henüz düzeltilmemiş kısmını aşamaz. Kısmen düzeltilmiş ya da serbest bırakılmış ödemede ters kayıt yerine kısmi düzeltmeyi kullanın.',
  'This payout cannot be corrected this way: the amount cannot exceed the part not yet corrected. For a partly corrected or released payout, use a partial correction instead of a reversal.');
INSERT INTO notification_template (template_code, description) VALUES
 ('PAYOUT_CORRECTED', 'Yayın ödemesinin bir kısmı geri alındı'),
 ('DEBT_OFFSET', 'Borç yeni hakedişten mahsup edildi');

ALTER TABLE financial_transaction ADD COLUMN corrected_amount NUMERIC(19,4) NOT NULL DEFAULT 0;
ALTER TABLE financial_transaction ADD CONSTRAINT ft_corrected CHECK (corrected_amount BETWEEN 0 AND amount);

CREATE TABLE payout_correction (
    payout_correction_id BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    transaction_id    BIGINT        NOT NULL,
    transaction_at    TIMESTAMPTZ   NOT NULL,
    correction_type   TEXT          NOT NULL CHECK (correction_type IN ('CANCELLATION','CHARGEBACK')),
    amount            NUMERIC(19,4) NOT NULL CHECK (amount > 0),        -- harcamanın para biriminde, brüt
    share_escrow      NUMERIC(19,4) NOT NULL DEFAULT 0,                 -- bunun sahip payı, harcamanın para biriminde
    share_amount      NUMERIC(19,4) NOT NULL DEFAULT 0,                 -- sahip payı, sahibin para biriminde
    debt_amount       NUMERIC(19,4) NOT NULL DEFAULT 0,                 -- bakiyesi yetmeyip borca yazılan kısım
    reason_text       TEXT          NOT NULL CHECK (length(btrim(reason_text)) >= 5),
    journal_entry_id  BIGINT        NOT NULL UNIQUE REFERENCES journal_entry(journal_entry_id),
    chargeback_id     BIGINT        REFERENCES chargeback(chargeback_id),
    created_by        BIGINT        REFERENCES crm_account(crm_account_id),
    created_at        TIMESTAMPTZ   NOT NULL DEFAULT now(),
    FOREIGN KEY (transaction_id, transaction_at) REFERENCES financial_transaction(transaction_id, occurred_at),
    CHECK ((correction_type = 'CHARGEBACK') = (chargeback_id IS NOT NULL))
);
CREATE INDEX payout_correction_txn_ix ON payout_correction (transaction_id);
CREATE TRIGGER payout_correction_append_only BEFORE UPDATE OR DELETE ON payout_correction FOR EACH ROW EXECUTE FUNCTION fn_append_only();

-- Bir faturaya birden çok kısmi düzeltme belgesi düzenlenebilir; toplamları faturayı aşamaz (fn_credit_note_issue, faturayı kilitler)
DROP INDEX credit_note_one_active_ix;
CREATE INDEX credit_note_invoice_ix ON credit_note (original_invoice_id) WHERE status = 'ISSUED';

DROP FUNCTION fn_credit_note_issue(BIGINT, TEXT, BIGINT);
-- p_net verilmezse faturanın düzeltilmemiş kalanı; düzeltilecek bir şey kalmadıysa NULL
CREATE FUNCTION fn_credit_note_issue(p_invoice BIGINT, p_reason TEXT, p_journal_entry BIGINT, p_net NUMERIC DEFAULT NULL,
                                     p_tax NUMERIC DEFAULT NULL) RETURNS BIGINT
LANGUAGE plpgsql SET search_path = magfi, public AS $$
DECLARE i RECORD; c RECORD; v_net NUMERIC; v_tax NUMERIC; v_series BIGINT; v_no BIGINT; v_today DATE; v_id BIGINT;
BEGIN
    SELECT * INTO i FROM invoice WHERE invoice_id = p_invoice FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'Fatura bulunamadı' USING ERRCODE = 'P0002'; END IF;
    SELECT COALESCE(sum(net_amount), 0) AS net, COALESCE(sum(tax_amount), 0) AS tax INTO c
      FROM credit_note WHERE original_invoice_id = p_invoice AND status = 'ISSUED';
    v_net := COALESCE(p_net, i.net_amount - c.net);
    v_tax := CASE WHEN p_net IS NULL THEN i.tax_amount - c.tax ELSE COALESCE(p_tax, 0) END;
    IF i.status <> 'ISSUED' OR v_net <= 0 THEN RETURN NULL; END IF;
    IF v_tax < 0 OR c.net + v_net > i.net_amount OR c.tax + v_tax > i.tax_amount THEN
        RAISE EXCEPTION 'Düzeltme belgeleri faturayı aşıyor: % + % > %', c.net, v_net, i.net_amount USING ERRCODE = 'MG033';
    END IF;
    v_series := fn_document_series(i.legal_entity_id, (SELECT jurisdiction_id FROM invoice_series WHERE invoice_series_id = i.invoice_series_id),
                                   'CREDIT_NOTE', 'I');
    v_no := fn_next_document_number(v_series);
    v_today := fn_entity_today(i.legal_entity_id);
    INSERT INTO credit_note (invoice_series_id, credit_note_no, credit_note_number, original_invoice_id, reason, issue_date,
                             net_amount, tax_amount, journal_entry_id)
    SELECT v_series, v_no, prefix || to_char(v_today, 'YYYY') || lpad(v_no::TEXT, 9, '0'), p_invoice, p_reason, v_today,
           v_net, v_tax, p_journal_entry
      FROM invoice_series WHERE invoice_series_id = v_series
    RETURNING credit_note_id INTO v_id;
    RETURN v_id;
END $$;

-- Topluluk sahibinin borcu yeni hakedişten mahsup edilir; mahsup edilen tutarı döndürür
CREATE FUNCTION fn_wallet_debt_offset(p_wallet BIGINT, p_limit NUMERIC, p_actor BIGINT) RETURNS NUMERIC
LANGUAGE plpgsql SET search_path = magfi, public AS $$
DECLARE w RECORD; v_x NUMERIC; v_je BIGINT; v_ent BIGINT := fn_default_entity(); v_now TIMESTAMPTZ := now();
BEGIN
    SELECT * INTO w FROM wallet WHERE wallet_id = p_wallet FOR UPDATE;
    v_x := least(p_limit, w.receivable_balance, w.available_balance);
    IF COALESCE(v_x, 0) <= 0 THEN RETURN 0; END IF;
    INSERT INTO journal_entry (legal_entity_id, entry_date, entry_type, description, created_by)
    VALUES (v_ent, fn_entity_today(v_ent), 'PAYOUT', format('Borç mahsubu: cüzdan #%s, yeni hakedişten', p_wallet), p_actor)
    RETURNING journal_entry_id INTO v_je;
    PERFORM fn_line(v_je, w.available_account_id, w.currency_code, v_x, 0, v_now);
    PERFORM fn_line(v_je, w.receivable_account_id, w.currency_code, 0, v_x, v_now);
    PERFORM fn_apply_entry_to_balances(v_je);
    PERFORM fn_notify(w.crm_account_id, 'DEBT_OFFSET', jsonb_build_object('amount', v_x, 'currency', w.currency_code), 'WALLET', p_wallet);
    RETURN v_x;
END $$;

-- Düzeltmenin kendisi. CANCELLATION: bütün satırlar (emanet, komisyon, vergi, sahip payı). CHARGEBACK: sahip payı bloke hesabından
-- zaten tahsil edildiği için yalnız komisyon ve vergi; karşılığı ters ibraz zararını azaltır.
CREATE FUNCTION fn_payout_correction_post(p_txn BIGINT, p_amount NUMERIC, p_type TEXT, p_reason TEXT, p_actor BIGINT,
                                          p_chargeback BIGINT DEFAULT NULL) RETURNS BIGINT
LANGUAGE plpgsql SET search_path = magfi, public AS $$
DECLARE f RECORD; e RECORD; h payout_hold; w RECORD; l RECORD; i RECORD;
        v_amount NUMERIC; v_free NUMERIC; v_old NUMERIC; v_new NUMERIC; v_je BIGINT; v_id BIGINT; v_today DATE; v_now TIMESTAMPTZ := now();
        v_share NUMERIC := 0; v_share_esc NUMERIC := 0; v_debt NUMERIC := 0; v_loss NUMERIC := 0; v_acc BIGINT; v_net NUMERIC; v_tax NUMERIC;
BEGIN
    SELECT * INTO f FROM financial_transaction WHERE transaction_id = p_txn AND transaction_type = 'PAYOUT' FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'Yayın ödemesi bulunamadı' USING ERRCODE = 'P0002'; END IF;
    v_amount := fn_round_money(p_amount, f.currency_code);
    v_free := f.amount - f.corrected_amount;
    IF p_type = 'CANCELLATION' THEN   -- ters ibraza konu kısım o yoldan düzeltilir
        v_free := v_free - COALESCE((SELECT sum(ch.payout_portion) FROM chargeback_hold ch
                                      WHERE ch.payout_transaction_id = p_txn AND ch.status <> 'RELEASED'
                                        AND NOT EXISTS (SELECT 1 FROM payout_correction pc WHERE pc.transaction_id = p_txn
                                                           AND pc.chargeback_id = ch.chargeback_id)), 0);
    END IF;
    IF f.status <> 'POSTED' OR v_amount IS NULL OR v_amount <= 0 OR v_amount > v_free THEN
        RAISE EXCEPTION 'Düzeltme % > % (durum %)', p_amount, v_free, f.status USING ERRCODE = 'MG070';
    END IF;
    v_old := f.corrected_amount;
    v_new := v_old + v_amount;
    SELECT * INTO STRICT e FROM journal_entry j
     WHERE j.source_transaction_id = p_txn AND j.source_transaction_at = f.occurred_at AND j.entry_type = 'PAYOUT'
       AND NOT EXISTS (SELECT 1 FROM payout_correction pc WHERE pc.journal_entry_id = j.journal_entry_id);
    v_today := fn_entity_today(e.legal_entity_id);
    SELECT * INTO h FROM payout_hold WHERE transaction_id = p_txn FOR UPDATE;
    SELECT * INTO w FROM wallet WHERE crm_account_id = f.community_owner_id
       AND currency_code = COALESCE(f.local_currency_code, f.currency_code) FOR UPDATE;

    INSERT INTO journal_entry (legal_entity_id, entry_date, entry_type, description, source_transaction_id, source_transaction_at, created_by)
    VALUES (e.legal_entity_id, v_today, CASE p_type WHEN 'CHARGEBACK' THEN 'CHARGEBACK' ELSE 'PAYOUT' END,
            format('Kısmi ters kayıt #%s: %s %s / %s — %s', e.journal_entry_id, v_amount, f.currency_code, f.amount, btrim(p_reason)),
            p_txn, f.occurred_at, p_actor)
    RETURNING journal_entry_id INTO v_je;

    FOR l IN
        WITH o AS (
            SELECT ll.*, ac.account_type,
                   fn_round_money((ll.debit + ll.credit) * v_new / f.amount, ll.currency_code)
                 - fn_round_money((ll.debit + ll.credit) * v_old / f.amount, ll.currency_code) AS part,
                   row_number() OVER (PARTITION BY ll.currency_code
                                      ORDER BY (ac.account_type = 'ESCROW'), ll.debit + ll.credit DESC, ll.line_no) AS rn
              FROM ledger_line ll JOIN account ac USING (account_id) WHERE ll.journal_entry_id = e.journal_entry_id
        ), b AS (SELECT o.*, sum(CASE WHEN debit > 0 THEN part ELSE -part END) OVER (PARTITION BY currency_code) AS residual FROM o)
        SELECT b.*, part + CASE WHEN rn <> 1 THEN 0 WHEN debit > 0 THEN -residual ELSE residual END AS x FROM b ORDER BY line_no
    LOOP
        IF p_type = 'CHARGEBACK' THEN
            CONTINUE WHEN l.account_type NOT IN ('COMMISSION_INCOME','TAX_PAYABLE');
            v_loss := v_loss + l.x;
        ELSIF l.account_id IN (w.held_account_id, w.available_account_id) THEN
            v_share := l.x;
            IF l.currency_code = f.currency_code THEN v_share_esc := l.x; END IF;
            IF h.status = 'HELD' THEN
                IF h.remaining < l.x THEN
                    RAISE EXCEPTION 'Bekleyen hakediş yetmiyor: % < %', h.remaining, l.x USING ERRCODE = 'MG070';
                END IF;
                PERFORM fn_line(v_je, w.held_account_id, l.currency_code, l.x, 0, v_now, l.fx_rate_id);
            ELSE   -- kullanılabilir bakiye eksiye düşmez; yetmeyen kısım borçtur (FR-02)
                v_debt := l.x - least(l.x, w.available_balance);
                PERFORM fn_line(v_je, w.available_account_id, l.currency_code, l.x - v_debt, 0, v_now, l.fx_rate_id);
                PERFORM fn_line(v_je, w.receivable_account_id, l.currency_code, v_debt, 0, v_now, l.fx_rate_id);
            END IF;
            CONTINUE;
        ELSIF l.account_type = 'FX_CLEARING' AND l.currency_code = f.currency_code THEN
            v_share_esc := l.x;
        END IF;
        v_acc := l.account_id;
        IF l.account_type = 'ESCROW' AND NOT EXISTS (SELECT 1 FROM campaign WHERE campaign_id = f.campaign_id
                                                        AND status IN ('DRAFT','ACTIVE','PAUSED')) THEN
            SELECT available_account_id INTO STRICT v_acc FROM wallet   -- kampanya kapandıysa para reklamverenin cüzdanına döner
             WHERE crm_account_id = f.advertiser_id AND currency_code = f.currency_code;
        END IF;
        PERFORM fn_line(v_je, v_acc, l.currency_code, CASE WHEN l.credit > 0 THEN l.x ELSE 0 END,
                        CASE WHEN l.debit > 0 THEN l.x ELSE 0 END, v_now, l.fx_rate_id, l.tax_rule_id);
    END LOOP;
    IF v_loss > 0 THEN
        PERFORM fn_line(v_je, fn_sys_account('WRITE_OFF', f.currency_code), f.currency_code, 0, v_loss, v_now);
    END IF;
    PERFORM fn_apply_entry_to_balances(v_je);

    IF p_type = 'CANCELLATION' THEN
        IF h.status = 'HELD' THEN
            UPDATE payout_hold SET remaining = remaining - v_share,
                   status = CASE WHEN remaining = v_share THEN 'REVERSED' ELSE status END,
                   released_at = CASE WHEN remaining = v_share THEN v_now END WHERE payout_hold_id = h.payout_hold_id;
        END IF;
        INSERT INTO fx_ledger (legal_entity_id, journal_entry_id, period_month, kind, functional_currency, amount, fx_rate_id,
                               source_currency, source_amount, carrying_rate, settlement_rate, reverses_fx_ledger_id, position_type)
        SELECT x.legal_entity_id, v_je, date_trunc('month', v_today)::DATE, x.kind, x.functional_currency,
               fn_round_money(x.amount * v_old / f.amount, x.functional_currency) - fn_round_money(x.amount * v_new / f.amount, x.functional_currency),
               x.fx_rate_id, x.source_currency, -x.source_amount * v_amount / f.amount, x.carrying_rate, x.settlement_rate, x.fx_ledger_id, x.position_type
          FROM fx_ledger x WHERE x.journal_entry_id = e.journal_entry_id AND x.reverses_fx_ledger_id IS NULL;
    END IF;

    -- DR-12: vergi satırları, düzeltilen oran kadar ters satırla
    INSERT INTO tax_line (transaction_occurred_at, transaction_id, legal_entity_id, jurisdiction_id, tax_rule_id, tax_type,
        tax_class, tax_point_date, taxable_base, rate, tax_amount, currency_code, tax_amount_local, local_currency_code,
        fx_rate_id, liable_party, reason_code, is_input_vat, reverses_tax_line_id)
    SELECT t.transaction_occurred_at, t.transaction_id, t.legal_entity_id, t.jurisdiction_id, t.tax_rule_id, t.tax_type, t.tax_class, v_today,
           fn_round_money(t.taxable_base * v_old / f.amount, t.currency_code) - fn_round_money(t.taxable_base * v_new / f.amount, t.currency_code), t.rate,
           fn_round_money(t.tax_amount * v_old / f.amount, t.currency_code) - fn_round_money(t.tax_amount * v_new / f.amount, t.currency_code), t.currency_code,
           fn_round_money(t.tax_amount_local * v_old / f.amount, t.local_currency_code) - fn_round_money(t.tax_amount_local * v_new / f.amount, t.local_currency_code),
           t.local_currency_code, t.fx_rate_id, t.liable_party, t.reason_code, FALSE, t.tax_line_id
      FROM tax_line t
     WHERE t.transaction_id = p_txn AND t.transaction_occurred_at = f.occurred_at AND t.reverses_tax_line_id IS NULL AND NOT t.is_input_vat;

    -- FR-49: işlemin her belgesine (komisyon faturası, sahip adına belge) oranı kadar düzeltme belgesi
    FOR i IN SELECT DISTINCT inv.invoice_id, inv.net_amount, inv.tax_amount, inv.currency_code
               FROM invoice_line il JOIN invoice inv USING (invoice_id)
              WHERE il.transaction_id = p_txn AND il.transaction_occurred_at = f.occurred_at AND inv.status = 'ISSUED'
              ORDER BY inv.invoice_id LOOP
        v_net := fn_round_money(i.net_amount * v_new / f.amount, i.currency_code) - fn_round_money(i.net_amount * v_old / f.amount, i.currency_code);
        SELECT COALESCE(sum(fn_round_money(t.tax_amount * v_new / f.amount, t.currency_code) - fn_round_money(t.tax_amount * v_old / f.amount, t.currency_code)), 0)
          INTO v_tax FROM tax_line t
         WHERE i.tax_amount > 0 AND t.transaction_id = p_txn AND t.transaction_occurred_at = f.occurred_at AND t.tax_type <> 'WHT'
           AND t.reverses_tax_line_id IS NULL AND NOT t.is_input_vat AND NOT t.is_correction;
        PERFORM fn_credit_note_issue(i.invoice_id, p_type, v_je, v_net, v_tax);
    END LOOP;

    INSERT INTO payout_correction (transaction_id, transaction_at, correction_type, amount, share_escrow, share_amount, debt_amount,
                                   reason_text, journal_entry_id, chargeback_id, created_by)
    VALUES (p_txn, f.occurred_at, p_type, v_amount, v_share_esc, v_share, v_debt, btrim(p_reason), v_je, p_chargeback, p_actor)
    RETURNING payout_correction_id INTO v_id;
    UPDATE financial_transaction SET corrected_amount = v_new,
           status = CASE WHEN v_new = f.amount AND p_type = 'CANCELLATION' THEN 'REVERSED' ELSE status END
     WHERE transaction_id = p_txn AND occurred_at = f.occurred_at;
    IF p_type = 'CANCELLATION' AND v_share > 0 THEN
        PERFORM fn_notify(f.community_owner_id, 'PAYOUT_CORRECTED', jsonb_build_object('amount', v_share, 'currency', w.currency_code,
            'community', (SELECT title FROM community WHERE community_id = f.community_id), 'note', btrim(p_reason)), 'TRANSACTION', p_txn);
    END IF;
    RETURN v_id;
END $$;

CREATE FUNCTION fn_payout_correct(p_txn BIGINT, p_amount NUMERIC, p_reason TEXT, p_actor BIGINT) RETURNS BIGINT
LANGUAGE plpgsql SET search_path = magfi, public AS $$
BEGIN
    IF NOT fn_is_finance(p_actor) THEN RAISE EXCEPTION 'Düzeltme yetkisi yok' USING ERRCODE = '42501'; END IF;
    IF length(btrim(COALESCE(p_reason, ''))) < 5 THEN RAISE EXCEPTION 'Gerekçe zorunludur' USING ERRCODE = '22023'; END IF;
    RETURN fn_payout_correction_post(p_txn, p_amount, 'CANCELLATION', p_reason, p_actor);
END $$;

GRANT SELECT ON payout_correction TO magfi_app, magfi_auditor, magfi_reporting;
GRANT INSERT ON payout_correction TO magfi_app;
GRANT UPDATE (corrected_amount) ON financial_transaction TO magfi_app;
GRANT EXECUTE ON FUNCTION fn_credit_note_issue(BIGINT, TEXT, BIGINT, NUMERIC, NUMERIC), fn_wallet_debt_offset(BIGINT, NUMERIC, BIGINT),
    fn_payout_correction_post(BIGINT, NUMERIC, TEXT, TEXT, BIGINT, BIGINT), fn_payout_correct(BIGINT, NUMERIC, TEXT, BIGINT) TO magfi_app;

-- Tam ters kayıt: beklemedeki hakediş de kapanır; kısmen düzeltilmiş ödemede reddedilir
CREATE OR REPLACE PROCEDURE magfi.sp_reverse_journal_entry(IN p_entry bigint, IN p_actor bigint, IN p_reason text, INOUT p_reversal_id bigint DEFAULT NULL::bigint)
 LANGUAGE plpgsql
 SET search_path TO 'magfi', 'public'
AS $procedure$
DECLARE v_je RECORD; h payout_hold; v_posted BOOLEAN; v_now TIMESTAMPTZ := now(); v_today DATE;
BEGIN
    IF NOT fn_is_finance(p_actor) THEN
        RAISE EXCEPTION 'Ters kayıt yetkisi yok' USING ERRCODE = '42501';
    END IF;
    IF NULLIF(trim(p_reason), '') IS NULL THEN
        RAISE EXCEPTION 'Ters kayıt gerekçesi zorunludur' USING ERRCODE = '22023';
    END IF;
    SELECT * INTO v_je FROM journal_entry WHERE journal_entry_id = p_entry;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Yevmiye kaydı bulunamadı: %', p_entry USING ERRCODE = 'P0002';
    END IF;
    -- Çekimin kendi durum makinesi ve iptal akışı var; para bankaya gittikten sonra defteri geri almak bakiyeyi bozar.
    IF v_je.entry_type IN ('REVERSAL','WITHDRAWAL') THEN
        RAISE EXCEPTION 'Ters çevrilemeyen kayıt türü: %', v_je.entry_type USING ERRCODE = 'MG025';
    END IF;

    IF v_je.source_transaction_id IS NOT NULL THEN
        SELECT status = 'POSTED' INTO v_posted FROM financial_transaction
         WHERE transaction_id = v_je.source_transaction_id AND occurred_at = v_je.source_transaction_at FOR UPDATE;
        -- Kısmen düzeltilmiş ya da bekletmeden çıkmış (veya itiraz edilmiş) ödeme satır satır geri çevrilemez: kalan, fn_payout_correct ile
        SELECT * INTO h FROM payout_hold WHERE journal_entry_id = p_entry FOR UPDATE;
        IF EXISTS (SELECT 1 FROM payout_correction WHERE transaction_id = v_je.source_transaction_id)
           OR h.status = 'RELEASED' OR h.remaining < h.amount THEN
            RAISE EXCEPTION 'Ödeme satır satır ters çevrilemez: yevmiye %', p_entry USING ERRCODE = 'MG070';
        END IF;
    END IF;
    v_today := fn_entity_today(v_je.legal_entity_id);
    BEGIN   -- aynı kaydı iki kişi aynı anda ters çevirirse reverses_entry_id UNIQUE kısıtı ikincisini durdurur
        INSERT INTO journal_entry (legal_entity_id, entry_date, posted_at, entry_type, description, reverses_entry_id,
                                   source_transaction_id, source_transaction_at, created_by)
        VALUES (v_je.legal_entity_id, v_today, v_now, 'REVERSAL', format('Ters kayıt #%s: %s', p_entry, trim(p_reason)), p_entry,
                v_je.source_transaction_id, v_je.source_transaction_at, p_actor)
        RETURNING journal_entry_id INTO p_reversal_id;
    EXCEPTION WHEN unique_violation THEN
        RAISE EXCEPTION 'Kayıt zaten ters çevrilmiş: %', p_entry USING ERRCODE = 'MG024';
    END;

    INSERT INTO ledger_line (posted_at, journal_entry_id, line_no, account_id, currency_code, debit, credit,
                             amount_local, local_currency_code, fx_rate_id, tax_rule_id)
    SELECT v_now, p_reversal_id, line_no, account_id, currency_code, credit, debit,
           amount_local, local_currency_code, fx_rate_id, tax_rule_id
      FROM ledger_line WHERE journal_entry_id = p_entry;
    PERFORM fn_apply_entry_to_balances(p_reversal_id);

    IF h.payout_hold_id IS NOT NULL THEN
        UPDATE payout_hold SET status = 'REVERSED', remaining = 0, released_at = v_now WHERE payout_hold_id = h.payout_hold_id;
    END IF;
    IF v_je.source_transaction_id IS NOT NULL AND v_posted THEN   -- işlemin vergi satırları bir kez ters çevrilir
        INSERT INTO tax_line (transaction_occurred_at, transaction_id, legal_entity_id, jurisdiction_id, tax_rule_id, tax_type,
            tax_class, tax_point_date, taxable_base, rate, tax_amount, currency_code, tax_amount_local, local_currency_code,
            fx_rate_id, liable_party, reason_code, is_input_vat, is_deductible, purchase_doc_no, purchase_doc_date,
            supplier_tax_no, supplier_tax_no_enc, deduction_reason_code, reverses_tax_line_id)
        SELECT transaction_occurred_at, transaction_id, legal_entity_id, jurisdiction_id, tax_rule_id, tax_type,
            tax_class, v_today, -taxable_base, rate, -tax_amount, currency_code, -tax_amount_local, local_currency_code,
            fx_rate_id, liable_party, reason_code, is_input_vat, is_deductible, purchase_doc_no, purchase_doc_date,
            supplier_tax_no, supplier_tax_no_enc, deduction_reason_code, tax_line_id
          FROM tax_line
         WHERE transaction_id = v_je.source_transaction_id AND transaction_occurred_at = v_je.source_transaction_at
           AND reverses_tax_line_id IS NULL;
        UPDATE financial_transaction SET status = 'REVERSED'
         WHERE transaction_id = v_je.source_transaction_id AND occurred_at = v_je.source_transaction_at;
    END IF;
END $procedure$
;

-- Ters ibraz: iptalle düzeltilmiş kısım bloke edilmez
CREATE OR REPLACE FUNCTION magfi.fn_topup_chargeback(p_topup bigint, p_amount numeric, p_reason text, p_actor bigint)
 RETURNS bigint
 LANGUAGE plpgsql
 SET search_path TO 'magfi', 'public'
AS $function$
DECLARE v_t RECORD; v_w RECORD; v_ow RECORD; v_p RECORD; v_max NUMERIC; v_from NUMERIC; v_debt NUMERIC; v_rem NUMERIC; v_free NUMERIC;
        v_portion NUMERIC; v_share NUMERIC; v_blk NUMERIC; v_cb BIGINT; v_txn BIGINT; v_je BIGINT;
        v_now TIMESTAMPTZ := now(); v_ent BIGINT := fn_default_entity();
BEGIN
    IF NOT fn_is_finance(p_actor) THEN
        RAISE EXCEPTION 'Ters ibrazı yalnız finans ekibi işler' USING ERRCODE = '42501';
    END IF;
    SELECT * INTO v_t FROM topup WHERE topup_id = p_topup FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'Ödeme bulunamadı' USING ERRCODE = 'P0002'; END IF;
    IF v_t.status NOT IN ('CONFIRMED', 'REFUNDED_PARTIAL') THEN
        RAISE EXCEPTION 'Ters ibraz işlenemez durum: %', v_t.status USING ERRCODE = 'MG035';
    END IF;
    v_max := v_t.amount - fn_topup_refunded(p_topup);   -- kart sahibi ödediği tutarın iade edilmemiş kısmını geri alır
    p_amount := fn_round_money(COALESCE(p_amount, v_max), v_t.currency_code);
    IF p_amount <= 0 THEN RAISE EXCEPTION 'Tutar pozitif olmalı' USING ERRCODE = '22023'; END IF;
    IF p_amount > v_max THEN RAISE EXCEPTION 'Ters ibraz % > %', p_amount, v_max USING ERRCODE = 'MG036'; END IF;

    SELECT * INTO v_w FROM wallet WHERE wallet_id = v_t.wallet_id FOR UPDATE;
    v_from := least(p_amount, v_w.available_balance);
    v_debt := p_amount - v_from;

    INSERT INTO financial_transaction (occurred_at, transaction_type, advertiser_id, topup_id, amount, currency_code, billing_entity_id)
    VALUES (v_now, 'CHARGEBACK', v_w.crm_account_id, p_topup, p_amount, v_t.currency_code, v_ent)
    RETURNING transaction_id INTO v_txn;
    INSERT INTO journal_entry (legal_entity_id, entry_date, entry_type, description, source_transaction_id, source_transaction_at, created_by)
    VALUES (v_ent, fn_entity_today(v_ent), 'CHARGEBACK',
            format('Ters ibraz: yükleme #%s (%s)%s', p_topup, v_t.psp_reference, COALESCE(' — ' || NULLIF(trim(p_reason), ''), '')),
            v_txn, v_now, p_actor)
    RETURNING journal_entry_id INTO v_je;
    PERFORM fn_line(v_je, fn_sys_account('PSP_CLEARING', v_t.currency_code), v_t.currency_code, 0, p_amount, v_now);
    PERFORM fn_line_if(v_je, v_w.available_account_id, v_t.currency_code, v_from, 0, v_now);
    PERFORM fn_line_if(v_je, v_w.receivable_account_id, v_t.currency_code, v_debt, 0, v_now);
    UPDATE wallet SET available_balance = available_balance - v_from, receivable_balance = receivable_balance + v_debt
     WHERE wallet_id = v_w.wallet_id;

    INSERT INTO chargeback (topup_id, transaction_id, transaction_at, amount, currency_code, from_wallet, advertiser_debt,
                            reason, opened_by)
    VALUES (p_topup, v_txn, v_now, p_amount, v_t.currency_code, v_from, v_debt, NULLIF(trim(p_reason), ''), p_actor)
    RETURNING chargeback_id INTO v_cb;

    -- Karşılanamayan kısım: bu yüklemeden sonra yapılan yayın ödemelerinin sahip payı, en eskisinden başlayarak bloke
    v_rem := v_debt;
    FOR v_p IN
        SELECT f.transaction_id, f.amount, f.amount_local, f.commission_rate, f.withholding_amount, f.community_owner_id,
               COALESCE(f.local_currency_code, f.currency_code) AS owner_currency
          FROM financial_transaction f
         WHERE f.advertiser_id = v_w.crm_account_id AND f.transaction_type = 'PAYOUT' AND f.status = 'POSTED'
           AND f.currency_code = v_t.currency_code AND f.occurred_at >= v_t.created_at
         ORDER BY f.occurred_at, f.transaction_id
    LOOP
        EXIT WHEN v_rem <= 0;
        -- Aynı ödeme başka bir ters ibrazın karşılığı olarak zaten bloke edildiyse o kısım bir daha sayılmaz
        v_free := v_p.amount - COALESCE((SELECT sum(payout_portion) FROM chargeback_hold
                                           WHERE payout_transaction_id = v_p.transaction_id AND status <> 'RELEASED'), 0)
                             - COALESCE((SELECT sum(amount) FROM payout_correction
                                           WHERE transaction_id = v_p.transaction_id AND chargeback_id IS NULL), 0);
        CONTINUE WHEN v_free <= 0;
        v_portion := least(v_rem, v_free);
        v_share := fn_round_money(COALESCE(v_p.amount_local,
                       v_p.amount * (1 - COALESCE(v_p.commission_rate, 0)) - v_p.withholding_amount) * v_portion / v_p.amount,
                   v_p.owner_currency);
        v_rem := v_rem - v_portion;
        CONTINUE WHEN v_share <= 0;
        SELECT * INTO v_ow FROM wallet WHERE crm_account_id = v_p.community_owner_id AND currency_code = v_p.owner_currency FOR UPDATE;
        CONTINUE WHEN NOT FOUND;
        v_blk := least(v_share, v_ow.available_balance);
        PERFORM fn_line_if(v_je, v_ow.available_account_id, v_p.owner_currency, v_blk, 0, v_now);
        PERFORM fn_line_if(v_je, v_ow.receivable_account_id, v_p.owner_currency, v_share - v_blk, 0, v_now);
        PERFORM fn_line(v_je, v_ow.held_account_id, v_p.owner_currency, 0, v_share, v_now);
        UPDATE wallet SET available_balance = available_balance - v_blk, held_balance = held_balance + v_share,
                          receivable_balance = receivable_balance + (v_share - v_blk)
         WHERE wallet_id = v_ow.wallet_id;
        INSERT INTO chargeback_hold (chargeback_id, wallet_id, payout_transaction_id, payout_portion, share_amount, debt_amount, currency_code)
        VALUES (v_cb, v_ow.wallet_id, v_p.transaction_id, v_portion, v_share, v_share - v_blk, v_p.owner_currency);
        PERFORM fn_notify(v_ow.crm_account_id, 'CHARGEBACK_HOLD',
            jsonb_build_object('amount', v_share, 'currency', v_p.owner_currency), 'TOPUP', p_topup);
    END LOOP;

    PERFORM fn_transition_state('TOPUP', p_topup, 'CHARGEBACK', p_actor, COALESCE(NULLIF(trim(p_reason), ''), 'Ters ibraz'));
    PERFORM fn_notify(v_w.crm_account_id, 'CHARGEBACK_NOTICE',
        jsonb_build_object('amount', p_amount, 'taken', v_from, 'debt', v_debt, 'currency', v_t.currency_code), 'TOPUP', p_topup);
    RETURN v_cb;
END $function$
;

-- Kaybedilen ters ibraz: vergi satırı ve fatura düzeltmesi (FR-11)
CREATE OR REPLACE FUNCTION magfi.fn_chargeback_resolve(p_chargeback bigint, p_won boolean, p_note text, p_actor bigint)
 RETURNS void
 LANGUAGE plpgsql
 SET search_path TO 'magfi', 'public'
AS $function$
DECLARE v_c RECORD; v_t RECORD; v_w RECORD; v_h RECORD; v_ow RECORD; v_je BIGINT; v_blk NUMERIC;
        v_now TIMESTAMPTZ := now(); v_ent BIGINT := fn_default_entity();
BEGIN
    IF NOT fn_is_finance(p_actor) THEN
        RAISE EXCEPTION 'Ters ibrazı yalnız finans ekibi sonuçlandırır' USING ERRCODE = '42501';
    END IF;
    SELECT * INTO v_c FROM chargeback WHERE chargeback_id = p_chargeback FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'Ters ibraz bulunamadı' USING ERRCODE = 'P0002'; END IF;
    IF v_c.status <> 'OPEN' THEN RAISE EXCEPTION 'Ters ibraz zaten sonuçlandı' USING ERRCODE = 'MG035'; END IF;
    SELECT * INTO v_t FROM topup WHERE topup_id = v_c.topup_id;
    SELECT * INTO v_w FROM wallet WHERE wallet_id = v_t.wallet_id FOR UPDATE;

    PERFORM fn_transition_state('TOPUP', v_c.topup_id, 'CHARGEBACK_DISPUTE', p_actor, 'İnceleme sonuçlandı');
    PERFORM fn_transition_state('TOPUP', v_c.topup_id, CASE WHEN p_won THEN 'CHARGEBACK_WON' ELSE 'CHARGEBACK_LOST' END,
                                p_actor, COALESCE(NULLIF(trim(p_note), ''), CASE WHEN p_won THEN 'İtiraz kazanıldı' ELSE 'İtiraz kaybedildi' END));

    -- Kaybedilen, tamamı reklamverenin bakiyesinden karşılanmış ters ibrazda deftere yazılacak bir şey kalmaz
    -- (satırsız yevmiye kaydı açılmaz).
    IF p_won OR v_c.advertiser_debt > 0
       OR EXISTS (SELECT 1 FROM chargeback_hold WHERE chargeback_id = p_chargeback AND status = 'HELD') THEN
        INSERT INTO journal_entry (legal_entity_id, entry_date, entry_type, description, source_transaction_id, source_transaction_at, created_by)
        VALUES (v_ent, fn_entity_today(v_ent), 'CHARGEBACK',
                format('Ters ibraz #%s %s: yükleme #%s', p_chargeback, CASE WHEN p_won THEN 'kazanıldı' ELSE 'kaybedildi' END, v_c.topup_id),
                v_c.transaction_id, v_c.transaction_at, p_actor)
        RETURNING journal_entry_id INTO v_je;
    END IF;

    IF p_won THEN
        -- PSP parayı geri verdi: reklamverenin düşülen bakiyesi ve borcu geri açılır
        PERFORM fn_line(v_je, fn_sys_account('PSP_CLEARING', v_c.currency_code), v_c.currency_code, v_c.amount, 0, v_now);
        PERFORM fn_line_if(v_je, v_w.available_account_id, v_c.currency_code, 0, v_c.from_wallet, v_now);
        PERFORM fn_line_if(v_je, v_w.receivable_account_id, v_c.currency_code, 0, v_c.advertiser_debt, v_now);
        UPDATE wallet SET available_balance = available_balance + v_c.from_wallet,
                          receivable_balance = receivable_balance - v_c.advertiser_debt WHERE wallet_id = v_w.wallet_id;
    ELSE
        -- Para kart sahibinde kaldı: reklamverenin karşılanamayan borcu silinir (zarar), bloke kazanç zararı karşılar
        PERFORM fn_line_if(v_je, fn_sys_account('WRITE_OFF', v_c.currency_code), v_c.currency_code, v_c.advertiser_debt, 0, v_now);
        PERFORM fn_line_if(v_je, v_w.receivable_account_id, v_c.currency_code, 0, v_c.advertiser_debt, v_now);
        UPDATE wallet SET receivable_balance = receivable_balance - v_c.advertiser_debt WHERE wallet_id = v_w.wallet_id;
    END IF;

    FOR v_h IN SELECT * FROM chargeback_hold WHERE chargeback_id = p_chargeback AND status = 'HELD' ORDER BY chargeback_hold_id LOOP
        SELECT * INTO v_ow FROM wallet WHERE wallet_id = v_h.wallet_id FOR UPDATE;
        PERFORM fn_line(v_je, v_ow.held_account_id, v_h.currency_code, v_h.share_amount, 0, v_now);
        IF p_won THEN
            -- borcun bir kısmı sonraki hakedişten mahsup edildiyse o kısım kullanılabilir bakiyeye döner
            v_h.debt_amount := least(v_h.debt_amount, v_ow.receivable_balance);
            v_blk := v_h.share_amount - v_h.debt_amount;
            PERFORM fn_line_if(v_je, v_ow.available_account_id, v_h.currency_code, 0, v_blk, v_now);
            PERFORM fn_line_if(v_je, v_ow.receivable_account_id, v_h.currency_code, 0, v_h.debt_amount, v_now);
            UPDATE wallet SET held_balance = held_balance - v_h.share_amount, available_balance = available_balance + v_blk,
                              receivable_balance = receivable_balance - v_h.debt_amount WHERE wallet_id = v_ow.wallet_id;
        ELSE
            -- Bloke tutar platforma geçer; bakiyesi yetmeyen kısım sahibin borcu olarak kalır (tahsil edilene kadar)
            PERFORM fn_line(v_je, fn_sys_account('WRITE_OFF', v_h.currency_code), v_h.currency_code, 0, v_h.share_amount, v_now);
            UPDATE wallet SET held_balance = held_balance - v_h.share_amount WHERE wallet_id = v_ow.wallet_id;
            -- FR-11: harcamanın komisyonu, vergi satırları ve faturası ters kayıt ve düzeltme belgesiyle düzeltilir
            PERFORM fn_payout_correction_post(v_h.payout_transaction_id, v_h.payout_portion, 'CHARGEBACK',
                                              format('Ters ibraz #%s kaybedildi', p_chargeback), p_actor, p_chargeback);
        END IF;
        UPDATE chargeback_hold SET status = CASE WHEN p_won THEN 'RELEASED' ELSE 'COLLECTED' END, resolved_at = v_now
         WHERE chargeback_hold_id = v_h.chargeback_hold_id;
        PERFORM fn_notify(v_ow.crm_account_id, CASE WHEN p_won THEN 'CHARGEBACK_RELEASED' ELSE 'CHARGEBACK_COLLECTED' END,
            jsonb_build_object('amount', v_h.share_amount, 'currency', v_h.currency_code), 'TOPUP', v_c.topup_id);
    END LOOP;

    UPDATE chargeback SET status = CASE WHEN p_won THEN 'WON' ELSE 'LOST' END, resolved_by = p_actor, resolved_at = v_now,
                          resolution_note = NULLIF(trim(p_note), '')
     WHERE chargeback_id = p_chargeback;
    PERFORM fn_notify(v_w.crm_account_id, CASE WHEN p_won THEN 'CHARGEBACK_WON' ELSE 'CHARGEBACK_LOST' END,
        jsonb_build_object('amount', v_c.amount, 'currency', v_c.currency_code), 'TOPUP', v_c.topup_id);
END $function$
;

-- Hakediş kullanılabilir olunca önce borç mahsup edilir (FR-11)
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

    -- komisyon faturası (FR-43 boşluksuz numara) + e-Fatura outbox (FR-41, FR-67)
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
        -- GİB e-Fatura yalnız Türkiye'de kayıtlı tüzel kişiliğin faturası için
        IF (SELECT iso_country_code FROM jurisdiction WHERE jurisdiction_id = v_issuer) = 'TR' THEN
            INSERT INTO external_compliance_queue (target_system, reference_type, reference_id, payload_hash, residency_region)
            VALUES ('GIB_EFATURA', 'INVOICE', v_inv, encode(digest('INVOICE:' || v_inv, 'sha256'), 'hex'), 'TR');
        END IF;
    END IF;

    -- FR-48: topluluk sahibi adına belge (gider pusulası / alıcı adına fatura), kurala göre; ödemeyi yapan tüzel kişilik adına
    PERFORM fn_payout_document_issue(v_txn, v_now, v_pay.legal_entity_id, v_owner.crm_account_id, v_cm.country_id,
                                     v_owner.b2b_status, v_c.currency_code, q.share_gross, q.withholding, v_c.title, v_today);

    PERFORM fn_notify(v_owner.crm_account_id, 'PAYOUT_RECEIVED',
        jsonb_build_object('amount', q.share_local, 'currency', v_cm.currency_code, 'community', v_cm.title), 'TRANSACTION', v_txn);
    UPDATE idempotency_key SET status = 'COMPLETED', response = jsonb_build_object('transaction_id', v_txn, 'invoice_id', v_inv)
     WHERE idempotency_key_id = v_idem.key_id;
    RETURN v_txn;
END $function$
;

CREATE OR REPLACE FUNCTION magfi.fn_payout_release(p_hold bigint, p_actor bigint DEFAULT NULL::bigint)
 RETURNS bigint
 LANGUAGE plpgsql
 SET search_path TO 'magfi', 'public'
AS $function$
DECLARE h RECORD; w RECORD; v_je BIGINT; v_ent BIGINT := fn_default_entity(); v_now TIMESTAMPTZ := now();
BEGIN
    SELECT * INTO h FROM payout_hold WHERE payout_hold_id = p_hold FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'Hakediş bulunamadı' USING ERRCODE = 'P0002'; END IF;
    IF h.status <> 'HELD' THEN RAISE EXCEPTION 'Hakediş beklemede değil' USING ERRCODE = 'MG049'; END IF;
    IF h.release_at > v_now AND NOT EXISTS (SELECT 1 FROM crm_account WHERE crm_account_id = p_actor
                                                AND role IN ('FINANCE','PLATFORM_ADMIN')) THEN
        RAISE EXCEPTION 'Bekleme süresi dolmadı' USING ERRCODE = 'MG049';
    END IF;
    SELECT * INTO w FROM wallet WHERE wallet_id = h.wallet_id FOR UPDATE;
    INSERT INTO journal_entry (legal_entity_id, entry_date, entry_type, description, created_by)
    VALUES (v_ent, fn_entity_today(v_ent), 'PAYOUT', format('Hakediş #%s bekleme süresi doldu: serbest bırakıldı', p_hold), p_actor)
    RETURNING journal_entry_id INTO v_je;
    PERFORM fn_line(v_je, w.held_account_id, h.currency_code, h.remaining, 0, v_now);
    PERFORM fn_line(v_je, w.available_account_id, h.currency_code, 0, h.remaining, v_now);
    PERFORM fn_apply_entry_to_balances(v_je);
    PERFORM fn_wallet_debt_offset(h.wallet_id, h.remaining, p_actor);
    UPDATE payout_hold SET status = 'RELEASED', released_at = v_now, release_entry_id = v_je WHERE payout_hold_id = p_hold;
    RETURN v_je;
END $function$
;

-- İtirazda kalan pay: kısmi düzeltmeyle emanete dönen kısım düşülür
CREATE OR REPLACE FUNCTION magfi.fn_payout_dispute(p_hold bigint, p_amount numeric, p_reason_code text, p_reason text, p_actor bigint)
 RETURNS bigint
 LANGUAGE plpgsql
 SET search_path TO 'magfi', 'public'
AS $function$
DECLARE h RECORD; w RECORD; e RECORD; v_back NUMERIC; v_je BIGINT; v_id BIGINT; v_ent BIGINT := fn_default_entity();
        v_now TIMESTAMPTZ := now();
BEGIN
    SELECT * INTO h FROM payout_hold WHERE payout_hold_id = p_hold FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'Hakediş bulunamadı' USING ERRCODE = 'P0002'; END IF;
    IF NOT EXISTS (SELECT 1 FROM crm_account WHERE crm_account_id = p_actor AND role IN ('FINANCE','PLATFORM_ADMIN'))
       AND NOT EXISTS (SELECT 1 FROM campaign WHERE campaign_id = h.campaign_id AND advertiser_id = p_actor) THEN
        RAISE EXCEPTION 'Bu hakedişe itiraz edemezsiniz' USING ERRCODE = 'MG018';
    END IF;
    IF h.status <> 'HELD' OR h.release_at <= v_now THEN
        RAISE EXCEPTION 'İtiraz süresi geçti' USING ERRCODE = 'MG049';
    END IF;
    IF p_amount IS NULL OR p_amount <= 0 OR p_amount > h.remaining THEN
        RAISE EXCEPTION 'İtiraz tutarı bekleyen hakedişi aşıyor: % > %', p_amount, h.remaining USING ERRCODE = 'MG049';
    END IF;
    -- emanete dönen tutar ödemedeki dönüşümle orantılı; kalanın tamamı geri alınırsa yuvarlama artığı bırakılmaz
    IF p_amount = h.remaining THEN
        v_back := h.escrow_amount - COALESCE((SELECT sum(escrow_amount) FROM payout_dispute WHERE payout_hold_id = p_hold), 0)
                                  - COALESCE((SELECT sum(share_escrow) FROM payout_correction WHERE transaction_id = h.transaction_id), 0);
    ELSE
        v_back := fn_round_money(p_amount * h.escrow_amount / h.amount, h.escrow_currency);
    END IF;
    SELECT * INTO w FROM wallet WHERE wallet_id = h.wallet_id FOR UPDATE;
    SELECT * INTO e FROM escrow_account WHERE campaign_id = h.campaign_id FOR UPDATE;
    INSERT INTO journal_entry (legal_entity_id, entry_date, entry_type, description, source_transaction_id, created_by)
    VALUES (v_ent, fn_entity_today(v_ent), 'PAYOUT',
            format('Hakediş #%s itirazla geri alındı (%s): %s', p_hold, p_reason_code, left(btrim(p_reason), 200)),
            NULL, p_actor)
    RETURNING journal_entry_id INTO v_je;
    PERFORM fn_line(v_je, w.held_account_id, h.currency_code, p_amount, 0, v_now, h.fx_rate_id);
    IF h.currency_code = h.escrow_currency THEN
        PERFORM fn_line(v_je, e.account_id, h.escrow_currency, 0, p_amount, v_now);
    ELSE
        PERFORM fn_line(v_je, fn_sys_account('FX_CLEARING', h.currency_code), h.currency_code, 0, p_amount, v_now, h.fx_rate_id);
        PERFORM fn_line(v_je, fn_sys_account('FX_CLEARING', h.escrow_currency), h.escrow_currency, v_back, 0, v_now, h.fx_rate_id);
        PERFORM fn_line(v_je, e.account_id, h.escrow_currency, 0, v_back, v_now, h.fx_rate_id);
    END IF;
    PERFORM fn_apply_entry_to_balances(v_je);
    INSERT INTO payout_dispute (payout_hold_id, amount, escrow_amount, reason_code, reason_text, journal_entry_id, created_by)
    VALUES (p_hold, p_amount, CASE WHEN h.currency_code = h.escrow_currency THEN p_amount ELSE v_back END,
            p_reason_code, btrim(p_reason), v_je, p_actor)
    RETURNING payout_dispute_id INTO v_id;
    UPDATE payout_hold SET remaining = remaining - p_amount,
           status = CASE WHEN remaining - p_amount = 0 THEN 'REVERSED' ELSE status END,
           released_at = CASE WHEN remaining - p_amount = 0 THEN v_now END
     WHERE payout_hold_id = p_hold;
    RETURN v_id;
END $function$
;

-- Raporlar düzeltilen kısmı saymaz
CREATE OR REPLACE FUNCTION magfi.fn_dac7_sellers(p_year integer)
 RETURNS TABLE(crm_account_id bigint, seller_name text, party_type text, tax_number text, address_country character, tax_residence character, currency_code character, q1_consideration numeric, q2_consideration numeric, q3_consideration numeric, q4_consideration numeric, q1_activities bigint, q2_activities bigint, q3_activities bigint, q4_activities bigint, total_consideration numeric, total_activities bigint, fees numeric, taxes_withheld numeric, consideration_eur numeric, reportable boolean, address text, birth_date date, registration_no text, iban text, details_complete boolean)
 LANGUAGE sql
 STABLE
 SET search_path TO 'magfi', 'public'
AS $function$
    WITH sellers AS (
        SELECT c.crm_account_id, c.party_type, c.display_name, c.full_name_enc, c.address_enc, c.birth_date_enc, c.registration_no_enc,
               jc.iso_country_code AS address_country, jt.iso_country_code AS tax_residence
          FROM crm_account c
          JOIN jurisdiction jc ON jc.jurisdiction_id = c.country_id
          JOIN jurisdiction jt ON jt.jurisdiction_id = COALESCE(c.tax_residence_country_id, c.country_id)
         WHERE c.role = 'COMMUNITY_OWNER' AND jt.residency_region = 'EU'
    ), activity AS (
        SELECT f.community_owner_id AS crm_account_id, f.currency_code, extract(quarter FROM f.tax_point_date)::INT AS q,
               fn_round_money((f.amount - COALESCE(i.commission, 0) - f.withholding_amount) * k.kept, f.currency_code) AS consideration,
               fn_round_money(COALESCE(i.commission, 0) * k.kept, f.currency_code) AS fee,
               fn_round_money(f.withholding_amount * k.kept, f.currency_code) AS withheld
          FROM financial_transaction f
          LEFT JOIN LATERAL (SELECT sum(il.net_amount + il.tax_amount) AS commission
                               FROM invoice_line il JOIN invoice inv USING (invoice_id)
                              WHERE il.transaction_id = f.transaction_id AND il.transaction_occurred_at = f.occurred_at
                                AND inv.document_type = 'INVOICE') i ON TRUE
          CROSS JOIN LATERAL (SELECT 1 - f.corrected_amount / f.amount AS kept) k   -- düzeltilen kısım kazanç değildir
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
           COALESCE(pgp_sym_decrypt(fn_pii(s.full_name_enc), fn_data_key()), s.display_name),
           s.party_type, fn_tax_number(s.crm_account_id), s.address_country, s.tax_residence, t.currency_code,
           t.q1c, t.q2c, t.q3c, t.q4c, t.q1n, t.q2n, t.q3n, t.q4n, t.total, t.n, t.fees, t.withheld,
           e.eur,
           -- alt sınır satıcının tüm para birimlerindeki toplamına göre değerlendirilir
           fn_dac7_reportable(sum(t.n) OVER w, CASE WHEN bool_and(e.eur IS NOT NULL) OVER w THEN sum(e.eur) OVER w END),
           d.address, d.birth_date, d.registration_no, d.iban,
           d.address IS NOT NULL AND d.iban IS NOT NULL
             AND CASE s.party_type WHEN 'INDIVIDUAL' THEN d.birth_date IS NOT NULL ELSE d.registration_no IS NOT NULL END
      FROM sellers s
      JOIN totals t USING (crm_account_id)
      CROSS JOIN LATERAL (SELECT fn_to_eur(t.total, t.currency_code, make_date(p_year + 1, 1, 1)::timestamptz) AS eur) e
      CROSS JOIN LATERAL (SELECT pgp_sym_decrypt(fn_pii(s.address_enc), fn_data_key()) AS address,
                                 pgp_sym_decrypt(fn_pii(s.birth_date_enc), fn_data_key())::DATE AS birth_date,
                                 pgp_sym_decrypt(fn_pii(s.registration_no_enc), fn_data_key()) AS registration_no,
                                 fn_seller_iban(s.crm_account_id) AS iban) d
     WHERE fn_dac7_in_scope(p_year)
    WINDOW w AS (PARTITION BY s.crm_account_id)
     ORDER BY s.address_country, s.crm_account_id, t.currency_code;
$function$
;

CREATE OR REPLACE FUNCTION magfi.fn_registration_sales(p_entity bigint, p_juris bigint, p_currency character)
 RETURNS numeric
 LANGUAGE plpgsql
 STABLE
 SET search_path TO 'magfi', 'public'
AS $function$
DECLARE s RECORD; v_total NUMERIC := 0; v_rate NUMERIC;
BEGIN
    FOR s IN SELECT currency_code, sum(amount - corrected_amount) AS amount FROM financial_transaction
              WHERE transaction_type = 'PAYOUT' AND status = 'POSTED' AND owner_country_id = p_juris
                AND COALESCE(billing_entity_id, fn_default_entity()) = p_entity AND occurred_at > now() - INTERVAL '12 months'
              GROUP BY currency_code LOOP
        IF s.currency_code = p_currency THEN v_total := v_total + s.amount; CONTINUE; END IF;
        BEGIN
            SELECT rate INTO v_rate FROM fn_fx_rate(s.currency_code, p_currency);
            v_total := v_total + s.amount * v_rate;
        EXCEPTION WHEN OTHERS THEN NULL;
        END;
    END LOOP;
    RETURN v_total;
END $function$
;

CREATE OR REPLACE FUNCTION magfi.fn_registration_record(p_obligation bigint, p_registered_on date, p_actor bigint)
 RETURNS integer
 LANGUAGE plpgsql
 SET search_path TO 'magfi', 'public'
AS $function$
DECLARE o RECORD; f RECORD; r tax_rule; v_rates NUMERIC; v_net NUMERIC; v_tax NUMERIC; v_je BIGINT; v_n INT := 0; v_today DATE;
BEGIN
    IF NOT EXISTS (SELECT 1 FROM crm_account WHERE crm_account_id = p_actor AND role IN ('FINANCE','PLATFORM_ADMIN')) THEN
        RAISE EXCEPTION 'Yetki yok' USING ERRCODE = 'MG018';
    END IF;
    SELECT * INTO o FROM entity_jurisdiction_obligation WHERE obligation_id = p_obligation FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'Yükümlülük bulunamadı' USING ERRCODE = 'P0002'; END IF;
    v_today := fn_entity_today(o.legal_entity_id);
    IF o.registration_status = 'REGISTERED' OR p_registered_on IS NULL OR p_registered_on > v_today
       OR p_registered_on < lower(o.valid_period) THEN
        RAISE EXCEPTION 'Kayıt girilemez (durum %, tarih %)', o.registration_status, p_registered_on USING ERRCODE = 'MG061';
    END IF;
    UPDATE entity_jurisdiction_obligation SET registration_status = 'REGISTERED', registered_on = p_registered_on
     WHERE obligation_id = p_obligation;

    -- Kayıt tarihinden bugüne yapılmış ödemeler: kayıtla devreye giren vergiler eksikse düzeltme satırı
    FOR f IN SELECT ft.*, cm.owner_id FROM financial_transaction ft JOIN community cm USING (community_id)
              WHERE ft.transaction_type = 'PAYOUT' AND ft.status = 'POSTED' AND ft.owner_country_id = o.jurisdiction_id
                AND COALESCE(ft.billing_entity_id, fn_default_entity()) = o.legal_entity_id
                AND ft.occurred_at::DATE >= p_registered_on AND COALESCE(ft.commission_rate, 0) > 0
              ORDER BY ft.occurred_at LOOP
        FOR r IN SELECT t.* FROM fn_applicable_taxes(f.owner_id, o.jurisdiction_id, f.occurred_at::DATE) t
                  WHERE t.requires_registration AND t.tax_type <> 'WHT'
                    AND NOT EXISTS (SELECT 1 FROM tax_line l WHERE l.transaction_id = f.transaction_id
                                       AND l.transaction_occurred_at = f.occurred_at AND l.tax_type = t.tax_type) LOOP
            -- komisyonun içindeki vergi: ödemedeki vergiler + bu vergi aynı net tutardan (210'daki yöntem)
            SELECT COALESCE(sum(rate), 0) INTO v_rates FROM tax_line
             WHERE transaction_id = f.transaction_id AND transaction_occurred_at = f.occurred_at AND tax_type <> 'WHT';
            v_net := fn_round_money((f.amount - f.corrected_amount) * f.commission_rate, f.currency_code) / (1 + v_rates + r.rate);
            v_tax := fn_round_money(v_net * r.rate, f.currency_code);
            CONTINUE WHEN v_tax = 0;
            INSERT INTO tax_line (transaction_occurred_at, transaction_id, legal_entity_id, jurisdiction_id, tax_rule_id, tax_type,
                tax_class, tax_point_date, taxable_base, rate, tax_amount, currency_code, liable_party, reason_code, is_correction)
            VALUES (f.occurred_at, f.transaction_id, o.legal_entity_id, o.jurisdiction_id, r.tax_rule_id, r.tax_type, 'LINE',
                v_today, fn_round_money(v_net, f.currency_code), r.rate, v_tax, f.currency_code, r.liable_party, r.reason_code, TRUE);
            INSERT INTO journal_entry (legal_entity_id, entry_date, entry_type, description, source_transaction_id, source_transaction_at, created_by)
            VALUES (o.legal_entity_id, v_today, 'TAX',
                    format('Geriye dönük vergi düzeltmesi: %s, ödeme #%s (kayıt %s)', r.rule_code, f.transaction_id, p_registered_on),
                    f.transaction_id, f.occurred_at, p_actor)
            RETURNING journal_entry_id INTO v_je;
            PERFORM fn_line(v_je, fn_sys_account('COMMISSION_INCOME', f.currency_code), f.currency_code, v_tax, 0, now());
            PERFORM fn_line(v_je, fn_sys_account('TAX_PAYABLE', f.currency_code), f.currency_code, 0, v_tax, now(), NULL, r.tax_rule_id);
            v_n := v_n + 1;
        END LOOP;
    END LOOP;
    RETURN v_n;
END $function$
;

-- Hasılat: Magfi'nin kendi faturaları, düzeltme belgeleri düşülerek (sahip adına kesilen belge hasılat değildir)
CREATE OR REPLACE VIEW v_periodic_tax AS
WITH rev AS (
         SELECT t.rule_code,
            t.version,
            t.tax_type,
            t.rate,
            t.threshold_amount,
            j.iso_country_code,
            j.reporting_currency,
            (date_trunc('month'::text, (f.tax_point_date)::timestamp with time zone))::date AS period_month,
            ((l.net_amount - COALESCE(( SELECT sum(cn.net_amount) FROM credit_note cn WHERE cn.original_invoice_id = l.invoice_id AND cn.status = 'ISSUED'), 0)) *
                CASE
                    WHEN (f.currency_code = j.reporting_currency) THEN (1)::numeric
                    ELSE fx.rate
                END) AS revenue
           FROM (((((tax_rule t
             JOIN jurisdiction j USING (jurisdiction_id))
             JOIN financial_transaction f ON (((f.owner_country_id = t.jurisdiction_id) AND (f.transaction_type = 'PAYOUT'::text) AND (f.status = 'POSTED'::text) AND (t.valid_period @> f.tax_point_date))))
             JOIN invoice_line l ON (((l.transaction_id = f.transaction_id) AND (l.transaction_occurred_at = f.occurred_at))))
             JOIN invoice i ON (((i.invoice_id = l.invoice_id) AND (i.direction = 'ISSUED_BY_MAGFI'::text))))
             LEFT JOIN LATERAL ( SELECT r.rate
                   FROM fx_rate r
                  WHERE ((r.base_currency = f.currency_code) AND (r.quote_currency = j.reporting_currency) AND (r.rate_type = 'BUY'::text) AND (r.review_status = 'ACCEPTED'::text) AND (r.valid_from <= f.occurred_at))
                  ORDER BY r.valid_from DESC
                 LIMIT 1) fx ON (true))
          WHERE (t.tax_class = 'PERIODIC'::text)
        ), m AS (
         SELECT rev.rule_code,
            rev.version,
            rev.tax_type,
            rev.rate,
            rev.threshold_amount,
            rev.iso_country_code,
            rev.reporting_currency,
            rev.period_month,
            round(sum(rev.revenue), 2) AS revenue,
            count(*) FILTER (WHERE (rev.revenue IS NULL)) AS missing_rates
           FROM rev
          GROUP BY rev.rule_code, rev.version, rev.tax_type, rev.rate, rev.threshold_amount, rev.iso_country_code, rev.reporting_currency, rev.period_month
        ), y AS (
         SELECT m.rule_code,
            m.version,
            m.tax_type,
            m.rate,
            m.threshold_amount,
            m.iso_country_code,
            m.reporting_currency,
            m.period_month,
            m.revenue,
            m.missing_rates,
            sum(m.revenue) OVER (PARTITION BY m.iso_country_code, m.tax_type, (date_part('year'::text, m.period_month)) ORDER BY m.period_month) AS year_to_date,
            COALESCE(( SELECT sum(p.revenue) AS sum
                   FROM m p
                  WHERE ((p.iso_country_code = m.iso_country_code) AND (p.tax_type = m.tax_type) AND (date_part('year'::text, p.period_month) = (date_part('year'::text, m.period_month) - (1)::double precision)))), (0)::numeric) AS previous_year
           FROM m
        )
 SELECT period_month,
    iso_country_code,
    tax_type,
    rule_code,
    version,
    rate,
    reporting_currency AS currency_code,
    revenue,
    year_to_date,
    threshold_amount,
    (GREATEST(year_to_date, previous_year) > COALESCE(threshold_amount, (0)::numeric)) AS is_due,
        CASE
            WHEN (GREATEST(year_to_date, previous_year) > COALESCE(threshold_amount, (0)::numeric)) THEN round((revenue * rate), 2)
            ELSE (0)::numeric
        END AS tax_amount,
    missing_rates
   FROM y;

-- Stopaj belgesi: kısmi düzeltmede beklenen tutar azalır
CREATE OR REPLACE FUNCTION magfi.fn_wht_certificate_track()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO 'magfi', 'public'
AS $function$
DECLARE v_owner RECORD;
BEGIN
    IF NEW.tax_amount > 0 THEN
        SELECT c.crm_account_id, c.residency_region INTO v_owner
          FROM financial_transaction f JOIN crm_account c ON c.crm_account_id = f.community_owner_id
         WHERE f.transaction_id = NEW.transaction_id AND f.occurred_at = NEW.transaction_occurred_at;
        IF NOT FOUND THEN RETURN NULL; END IF;
        INSERT INTO withholding_certificate (tax_line_id, tax_line_occurred_at, legal_entity_id, expected_by, residency_region,
                                             community_owner_id, period_month, taxable_base, tax_amount, currency_code)
        VALUES (NEW.tax_line_id, NEW.transaction_occurred_at, NEW.legal_entity_id,
                (date_trunc('month', NEW.tax_point_date) + INTERVAL '1 month 25 days')::DATE, v_owner.residency_region,
                v_owner.crm_account_id, date_trunc('month', NEW.tax_point_date)::DATE, NEW.taxable_base, NEW.tax_amount,
                NEW.currency_code);
    ELSIF NEW.tax_amount < 0 AND EXISTS (
            SELECT 1 FROM withholding_certificate WHERE tax_line_id = NEW.reverses_tax_line_id
               AND tax_line_occurred_at = NEW.transaction_occurred_at AND tax_amount > -NEW.tax_amount) THEN
        -- kısmi düzeltme: düzenlenmemiş belgenin tutarı azalır (düzenlenmiş belgeye dokunulmaz)
        UPDATE withholding_certificate SET tax_amount = tax_amount + NEW.tax_amount, taxable_base = taxable_base + NEW.taxable_base
         WHERE tax_line_id = NEW.reverses_tax_line_id AND tax_line_occurred_at = NEW.transaction_occurred_at
           AND status IN ('EXPECTED','OVERDUE');
    ELSIF NEW.tax_amount < 0 THEN
        UPDATE withholding_certificate SET status = 'CANCELLED'
         WHERE withholding_certificate_id = (
               SELECT w.withholding_certificate_id FROM withholding_certificate w
                 JOIN tax_line t ON t.tax_line_id = w.tax_line_id AND t.transaction_occurred_at = w.tax_line_occurred_at
                WHERE t.transaction_id = NEW.transaction_id AND t.transaction_occurred_at = NEW.transaction_occurred_at
                  AND w.tax_amount = -NEW.tax_amount AND w.status IN ('EXPECTED','OVERDUE')
                ORDER BY w.withholding_certificate_id LIMIT 1);
    END IF;
    RETURN NULL;
END $function$
;
