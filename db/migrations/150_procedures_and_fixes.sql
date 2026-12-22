-- =====================================================================
-- 150 · Saklı yordamlar (CREATE PROCEDURE / CALL) ve para birimine göre yuvarlama
--   · sp_reverse_journal_entry    (NFR-04, DR-07) ters kayıt
--   · sp_create_manual_adjustment (FR-12, FR-55)  çift onaylı (maker-checker) düzeltme
--   · fn_payout_quote             (NFR-02)        sabit 2/4 hane yerine currency.minor_unit
-- İki yordam da transaction'ı kendisi kapatmaz; denge ve dönem kontrolü çağıranın commit'inde çalışır.
-- =====================================================================
SET search_path = magfi, public;

INSERT INTO error_code (sqlstate, name, category, http_status, is_retryable, message_tr, message_en) VALUES
 ('MG024','ALREADY_REVERSED','BUSINESS',409,FALSE,'Bu yevmiye kaydı daha önce ters çevrilmiş.','This journal entry has already been reversed.'),
 ('MG025','NOT_REVERSIBLE','BUSINESS',409,FALSE,'Bu kayıt türü ters kayıtla düzeltilemez.','This entry type cannot be reversed.'),
 ('MG026','BALANCE_WOULD_GO_NEGATIVE','BUSINESS',422,FALSE,'Bu kayıt bir cüzdanı veya emaneti eksi bakiyeye düşürür.','This entry would make a wallet or escrow balance negative.'),
 ('MG027','MAKER_CHECKER','SECURITY',403,FALSE,'Düzeltmeyi, oluşturandan farklı bir finans veya yönetici kullanıcısı onaylamalıdır.','A different finance or admin user must approve the adjustment.')
ON CONFLICT (sqlstate) DO NOTHING;

-- ---------- Yardımcılar ----------
-- Para biriminin alt birimine yuvarlar: JPY 0, USD/TRY 2, KWD 3 hane. NUMERIC round() yarımı sıfırdan uzağa (half-up) yuvarlar.
CREATE FUNCTION fn_round_money(p_amount NUMERIC, p_currency CHAR(3)) RETURNS NUMERIC
LANGUAGE sql STABLE SET search_path = magfi, public AS $$
    SELECT round(p_amount, minor_unit) FROM currency WHERE currency_code = p_currency;
$$;

-- Yevmiye satırlarını, defterden türeyen bakiye sütunlarına (cüzdan, emanet) yansıtır; mutabakat 0 satır kalır.
CREATE FUNCTION fn_apply_entry_to_balances(p_entry BIGINT) RETURNS VOID
LANGUAGE plpgsql SET search_path = magfi, public AS $$
DECLARE r RECORD;
BEGIN
    FOR r IN SELECT account_id, SUM(credit - debit) AS delta FROM ledger_line
              WHERE journal_entry_id = p_entry GROUP BY account_id ORDER BY account_id LOOP
        UPDATE wallet SET available_balance  = available_balance  + r.delta WHERE available_account_id  = r.account_id;
        UPDATE wallet SET held_balance       = held_balance       + r.delta WHERE held_account_id       = r.account_id;
        UPDATE wallet SET receivable_balance = receivable_balance - r.delta WHERE receivable_account_id = r.account_id;
        UPDATE escrow_account SET balance = balance + r.delta WHERE account_id = r.account_id;
    END LOOP;
EXCEPTION WHEN check_violation THEN
    RAISE EXCEPTION 'Bakiye eksiye düşer: yevmiye %', p_entry USING ERRCODE = 'MG026';
END $$;

CREATE FUNCTION fn_is_finance(p_account BIGINT) RETURNS BOOLEAN
LANGUAGE sql STABLE SET search_path = magfi, public AS $$
    SELECT EXISTS (SELECT 1 FROM crm_account WHERE crm_account_id = p_account AND role IN ('FINANCE','PLATFORM_ADMIN'));
$$;

-- ---------- NFR-04, DR-07: ters kayıt ----------
-- Özgün kayda dokunulmaz (NFR-04): borç/alacağı yer değiştirmiş yeni kayıt bugünün tarihiyle eklenir,
-- vergi satırları eksi tutarla ters çevrilir, bakiyeler düzeltilir, kaynak işlem REVERSED olur.
CREATE PROCEDURE sp_reverse_journal_entry(p_entry BIGINT, p_actor BIGINT, p_reason TEXT, INOUT p_reversal_id BIGINT DEFAULT NULL)
LANGUAGE plpgsql SET search_path = magfi, public AS $$
DECLARE v_je RECORD; v_now TIMESTAMPTZ := now(); v_today DATE;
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

    IF v_je.source_transaction_id IS NOT NULL THEN
        INSERT INTO tax_line (transaction_occurred_at, transaction_id, legal_entity_id, jurisdiction_id, tax_rule_id, tax_type,
            tax_class, tax_point_date, taxable_base, rate, tax_amount, currency_code, tax_amount_local, local_currency_code,
            fx_rate_id, liable_party, reason_code, is_input_vat, is_deductible, purchase_doc_no, purchase_doc_date,
            supplier_tax_no, reverses_tax_line_id)
        SELECT transaction_occurred_at, transaction_id, legal_entity_id, jurisdiction_id, tax_rule_id, tax_type,
            tax_class, v_today, -taxable_base, rate, -tax_amount, currency_code, -tax_amount_local, local_currency_code,
            fx_rate_id, liable_party, reason_code, is_input_vat, is_deductible, purchase_doc_no, purchase_doc_date,
            supplier_tax_no, tax_line_id
          FROM tax_line
         WHERE transaction_id = v_je.source_transaction_id AND transaction_occurred_at = v_je.source_transaction_at
           AND reverses_tax_line_id IS NULL;
        UPDATE financial_transaction SET status = 'REVERSED'
         WHERE transaction_id = v_je.source_transaction_id AND occurred_at = v_je.source_transaction_at;
    END IF;
END $$;

-- ---------- FR-12, FR-55: manuel düzeltme (maker-checker) ----------
-- p_key: aynı formun iki kez gönderilmesi ikinci kayıt oluşturmaz (FR-13).
-- Onaylayanın kimliğini uygulama doğrular (kendi şifresiyle); burada rol ve "oluşturan ≠ onaylayan" kuralı denetlenir.
CREATE PROCEDURE sp_create_manual_adjustment(p_key TEXT, p_debit_account BIGINT, p_credit_account BIGINT, p_amount NUMERIC,
                                             p_reason TEXT, p_ticket TEXT, p_maker BIGINT, p_checker BIGINT,
                                             INOUT p_entry_id BIGINT DEFAULT NULL)
LANGUAGE plpgsql SET search_path = magfi, public AS $$
DECLARE v_idem RECORD; v_d RECORD; v_c RECORD; v_now TIMESTAMPTZ := now();
BEGIN
    IF NOT fn_is_finance(p_maker) THEN
        RAISE EXCEPTION 'Düzeltme yetkisi yok' USING ERRCODE = '42501';
    END IF;
    IF p_checker IS NULL OR p_checker = p_maker OR NOT fn_is_finance(p_checker) THEN
        RAISE EXCEPTION 'Geçersiz onaylayan' USING ERRCODE = 'MG027';
    END IF;
    IF NULLIF(trim(p_reason), '') IS NULL OR NULLIF(trim(p_ticket), '') IS NULL THEN
        RAISE EXCEPTION 'Gerekçe ve bilet numarası zorunludur' USING ERRCODE = '22023';
    END IF;
    SELECT * INTO v_idem FROM fn_idem_begin('ADJUSTMENT', p_key, encode(digest(
        concat_ws('|', p_debit_account, p_credit_account, p_amount, p_reason, p_ticket, p_maker, p_checker), 'sha256'), 'hex'));
    IF v_idem.key_id IS NULL THEN
        p_entry_id := (v_idem.prev ->> 'journal_entry_id')::BIGINT;
        RETURN;
    END IF;

    SELECT * INTO v_d FROM account WHERE account_id = p_debit_account AND status = 'ACTIVE';
    IF NOT FOUND THEN RAISE EXCEPTION 'Borç hesabı bulunamadı' USING ERRCODE = 'P0002'; END IF;
    SELECT * INTO v_c FROM account WHERE account_id = p_credit_account AND status = 'ACTIVE';
    IF NOT FOUND THEN RAISE EXCEPTION 'Alacak hesabı bulunamadı' USING ERRCODE = 'P0002'; END IF;
    IF v_d.account_id = v_c.account_id OR v_d.currency_code <> v_c.currency_code
       OR v_d.owner_legal_entity_id <> v_c.owner_legal_entity_id THEN
        RAISE EXCEPTION 'Hesaplar farklı, para birimi ve tüzel kişilik aynı olmalı' USING ERRCODE = '22023';
    END IF;
    IF p_amount IS NULL OR p_amount <= 0 OR p_amount <> fn_round_money(p_amount, v_d.currency_code) THEN
        RAISE EXCEPTION 'Tutar pozitif ve para biriminin hane sayısına uygun olmalı' USING ERRCODE = '22023';
    END IF;

    INSERT INTO journal_entry (legal_entity_id, entry_date, posted_at, entry_type, description, ticket_ref, created_by, approved_by)
    VALUES (v_d.owner_legal_entity_id, fn_entity_today(v_d.owner_legal_entity_id), v_now, 'ADJUSTMENT',
            trim(p_reason), trim(p_ticket), p_maker, p_checker)
    RETURNING journal_entry_id INTO p_entry_id;
    PERFORM fn_line(p_entry_id, p_debit_account,  v_d.currency_code, p_amount, 0, v_now);
    PERFORM fn_line(p_entry_id, p_credit_account, v_d.currency_code, 0, p_amount, v_now);
    PERFORM fn_apply_entry_to_balances(p_entry_id);
    UPDATE idempotency_key SET status = 'COMPLETED', response = jsonb_build_object('journal_entry_id', p_entry_id)
     WHERE idempotency_key_id = v_idem.key_id;
END $$;

REVOKE EXECUTE ON PROCEDURE sp_reverse_journal_entry(BIGINT, BIGINT, TEXT, BIGINT),
    sp_create_manual_adjustment(TEXT, BIGINT, BIGINT, NUMERIC, TEXT, TEXT, BIGINT, BIGINT, BIGINT) FROM PUBLIC;
GRANT EXECUTE ON PROCEDURE sp_reverse_journal_entry(BIGINT, BIGINT, TEXT, BIGINT),
    sp_create_manual_adjustment(TEXT, BIGINT, BIGINT, NUMERIC, TEXT, TEXT, BIGINT, BIGINT, BIGINT) TO magfi_app;
GRANT EXECUTE ON FUNCTION fn_round_money(NUMERIC, CHAR), fn_apply_entry_to_balances(BIGINT), fn_is_finance(BIGINT) TO magfi_app;

-- ---------- NFR-02: yuvarlama ----------
-- İmza ve hesap 130 ile aynı; yalnız üç yuvarlama para biriminin minor_unit değerini kullanır.
CREATE OR REPLACE FUNCTION fn_payout_quote(p_campaign BIGINT, p_community BIGINT, p_gross NUMERIC,
    OUT cur CHAR(3), OUT local_cur CHAR(3),
    OUT commission_rule_id BIGINT, OUT commission_rate NUMERIC,
    OUT tax_rule_id BIGINT, OUT vat_rate NUMERIC,
    OUT commission NUMERIC, OUT vat NUMERIC, OUT net_commission NUMERIC, OUT share NUMERIC,
    OUT fx_rate_id BIGINT, OUT fx_rate NUMERIC, OUT share_local NUMERIC)
LANGUAGE plpgsql SET search_path = magfi, public AS $$
#variable_conflict use_column
DECLARE
    v_c RECORD; v_cm RECORD; v_owner RECORD; v_cr RECORD; v_tr RECORD;
    v_ent BIGINT := fn_default_entity(); v_today DATE := fn_entity_today(fn_default_entity()); v_juris BIGINT;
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

    -- KDV (FR-22): komisyonun içinde; müşteri statüsüne özel kural 'ANY'ye tercih edilir
    vat := 0;
    SELECT le.registration_country_id INTO v_juris FROM legal_entity le WHERE le.legal_entity_id = v_ent;
    SELECT * INTO v_tr FROM tax_rule t
     WHERE t.jurisdiction_id = v_juris AND t.tax_type = 'VAT' AND t.tax_class = 'LINE' AND t.valid_period @> v_today
       AND t.customer_status IN (v_owner.b2b_status, 'ANY')
     ORDER BY (t.customer_status = v_owner.b2b_status) DESC LIMIT 1;
    IF FOUND THEN
        tax_rule_id := v_tr.tax_rule_id;
        vat_rate := v_tr.rate;
        IF commission > 0 THEN vat := fn_round_money(commission * v_tr.rate / (1 + v_tr.rate), cur); END IF;
    END IF;
    net_commission := commission - vat;
    share := p_gross - commission;

    -- topluluk para birimine dönüşüm (FR-15–17)
    IF v_cm.currency_code <> v_c.currency_code THEN
        SELECT r.rate_id, r.rate INTO fx_rate_id, fx_rate FROM fn_fx_rate(v_c.currency_code, v_cm.currency_code) r;
        share_local := fn_round_money(share * fx_rate, local_cur);
    ELSE
        share_local := share;
    END IF;
END $$;
