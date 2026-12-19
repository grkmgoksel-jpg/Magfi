-- =====================================================================
-- 150 · Gerçek Stored Procedure'ler (FR-11, FR-12, FR-55) ve
--       para birimi hassasiyetine duyarlı fn_payout_quote (NFR-02)
--
-- Kapsam:
--   1. fn_apply_account_balance_delta : cüzdan / emanet bakiye senkronizasyonu
--   2. sp_reverse_journal_entry       : ters kayıt prosedürü (FR-11, NFR-04)
--   3. sp_create_manual_adjustment    : maker-checker manuel düzeltme (FR-12, FR-55)
--   4. fn_payout_quote (güncelleme)   : currency.minor_unit ile half-up yuvarlama (NFR-02)
--   5. error_code güvence kayıtları   : eksik kod varsa idempotent tamamlanır
--
-- Not: Yeni tablo eklenmez; mevcut 54 + 1 (ad_offer) mantıksal tablo yapısı korunur.
-- =====================================================================
SET search_path = magfi, public;

-- ---------------------------------------------------------------------
-- 1. Yardımcı fonksiyon: yevmiye satırının cüzdan / emanet bakiyesine etkisi
--    v_recon_wallet_ledger ve v_recon_escrow görünümleriyle birebir uyumludur:
--      · WALLET_AVAILABLE / WALLET_HELD / ESCROW : normal taraf CREDIT (credit - debit)
--      · WALLET_RECEIVABLE                       : normal taraf DEBIT  (debit - credit)
--    Sonuç negatif olacaksa CHECK ihlali yerine anlamlı MG001 hatası fırlatılır.
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION magfi.fn_apply_account_balance_delta(
    p_account_id BIGINT,
    p_debit      NUMERIC,
    p_credit     NUMERIC
) RETURNS VOID
LANGUAGE plpgsql
SET search_path = magfi, public AS $$
DECLARE
    v_type  TEXT;
    v_delta NUMERIC;
    v_w     RECORD;
    v_e     RECORD;
BEGIN
    SELECT a.account_type INTO v_type
      FROM account a
     WHERE a.account_id = p_account_id;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Hesap bulunamadı: %', p_account_id USING ERRCODE = 'P0002';
    END IF;

    IF v_type = 'WALLET_AVAILABLE' THEN
        v_delta := COALESCE(p_credit, 0) - COALESCE(p_debit, 0);
        SELECT * INTO v_w
          FROM wallet
         WHERE available_account_id = p_account_id
           FOR UPDATE;
        IF FOUND THEN
            IF v_w.available_balance + v_delta < 0 THEN
                RAISE EXCEPTION 'Kullanılabilir bakiye negatif olamaz (cüzdan=%, mevcut=%, değişim=%)',
                      v_w.wallet_id, v_w.available_balance, v_delta
                    USING ERRCODE = 'MG001';
            END IF;
            UPDATE wallet
               SET available_balance = available_balance + v_delta
             WHERE wallet_id = v_w.wallet_id;
        END IF;

    ELSIF v_type = 'WALLET_HELD' THEN
        v_delta := COALESCE(p_credit, 0) - COALESCE(p_debit, 0);
        SELECT * INTO v_w
          FROM wallet
         WHERE held_account_id = p_account_id
           FOR UPDATE;
        IF FOUND THEN
            IF v_w.held_balance + v_delta < 0 THEN
                RAISE EXCEPTION 'Blokeli bakiye negatif olamaz (cüzdan=%, mevcut=%, değişim=%)',
                      v_w.wallet_id, v_w.held_balance, v_delta
                    USING ERRCODE = 'MG001';
            END IF;
            UPDATE wallet
               SET held_balance = held_balance + v_delta
             WHERE wallet_id = v_w.wallet_id;
        END IF;

    ELSIF v_type = 'WALLET_RECEIVABLE' THEN
        -- Alacak hesabı borç karakterlidir (bkz. v_recon_wallet_ledger)
        v_delta := COALESCE(p_debit, 0) - COALESCE(p_credit, 0);
        SELECT * INTO v_w
          FROM wallet
         WHERE receivable_account_id = p_account_id
           FOR UPDATE;
        IF FOUND THEN
            IF v_w.receivable_balance + v_delta < 0 THEN
                RAISE EXCEPTION 'Alacak bakiyesi negatif olamaz (cüzdan=%, mevcut=%, değişim=%)',
                      v_w.wallet_id, v_w.receivable_balance, v_delta
                    USING ERRCODE = 'MG001';
            END IF;
            UPDATE wallet
               SET receivable_balance = receivable_balance + v_delta
             WHERE wallet_id = v_w.wallet_id;
        END IF;

    ELSIF v_type = 'ESCROW' THEN
        v_delta := COALESCE(p_credit, 0) - COALESCE(p_debit, 0);
        SELECT * INTO v_e
          FROM escrow_account
         WHERE account_id = p_account_id
           FOR UPDATE;
        IF FOUND THEN
            IF v_e.balance + v_delta < 0 THEN
                RAISE EXCEPTION 'Emanet bakiyesi negatif olamaz (emanet=%, mevcut=%, değişim=%)',
                      v_e.escrow_account_id, v_e.balance, v_delta
                    USING ERRCODE = 'MG001';
            END IF;
            UPDATE escrow_account
               SET balance = balance + v_delta
             WHERE escrow_account_id = v_e.escrow_account_id;
        END IF;
    END IF;
END $$;

-- ---------------------------------------------------------------------
-- 2. FR-11, NFR-04: Ters kayıt Stored Procedure (CALL ile çalıştırılır)
--    · Yalnız FINANCE veya PLATFORM_ADMIN çağırabilir (aksi halde 42501).
--    · Gerekçe boş olamaz (22023).
--    · Kayıt yoksa P0002; zaten REVERSAL ise veya daha önce terslenmişse MG003.
--    · Açık dönemde yeni REVERSAL yevmiyesi oluşturur (kapalı dönem -> MG002).
--    · Tüm ledger_line satırlarını borç <-> alacak tersleyerek kopyalar.
--    · İlgili wallet / escrow_account bakiyelerini tutarlı günceller (mutabakat 0 satır).
--    · Bağlı financial_transaction varsa status='REVERSED' yapar ve
--      ilgili tax_line satırları için negatif ters vergi satırları ekler.
-- ---------------------------------------------------------------------
CREATE OR REPLACE PROCEDURE magfi.sp_reverse_journal_entry(
    p_entry_id                BIGINT,
    p_actor                   BIGINT,
    p_reason                  TEXT,
    INOUT p_reversal_entry_id BIGINT DEFAULT NULL
)
LANGUAGE plpgsql
SET search_path = magfi, public AS $$
DECLARE
    v_orig       RECORD;
    v_line       RECORD;
    v_acc_agg    RECORD;
    v_now        TIMESTAMPTZ := now();
    v_today      DATE;
    v_line_count INTEGER := 0;
BEGIN
    -- Yetki kontrolü: yalnız FINANCE veya PLATFORM_ADMIN
    IF NOT EXISTS (
        SELECT 1
          FROM crm_account
         WHERE crm_account_id = p_actor
           AND role IN ('FINANCE', 'PLATFORM_ADMIN')
    ) THEN
        RAISE EXCEPTION 'Ters kayıt oluşturma yetkiniz yok (yalnız FINANCE veya PLATFORM_ADMIN)'
            USING ERRCODE = '42501';
    END IF;

    -- Gerekçe kontrolü
    IF p_reason IS NULL OR length(trim(p_reason)) = 0 THEN
        RAISE EXCEPTION 'Ters kayıt gerekçesi zorunludur'
            USING ERRCODE = '22023';
    END IF;

    -- Aynı yevmiye üzerinde eşzamanlı çifte terslemeyi engellemek için işlem bazlı kilit
    -- (journal_entry üzerinde UPDATE yetkisi olmayan magfi_app ile uyumludur)
    PERFORM pg_advisory_xact_lock(715001, (p_entry_id % 2147483647)::INTEGER);

    -- Orijinal yevmiye kaydı
    SELECT * INTO v_orig
      FROM journal_entry
     WHERE journal_entry_id = p_entry_id;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Terslenecek yevmiye kaydı bulunamadı: %', p_entry_id
            USING ERRCODE = 'P0002';
    END IF;

    -- Zaten ters kayıt veya daha önce terslenmiş kayıt tekrar terslenemez
    IF v_orig.entry_type = 'REVERSAL'
       OR EXISTS (SELECT 1 FROM journal_entry WHERE reverses_entry_id = p_entry_id) THEN
        RAISE EXCEPTION 'Bu yevmiye kaydı zaten ters kayıt veya daha önce terslenmiş: %', p_entry_id
            USING ERRCODE = 'MG003';
    END IF;

    -- Açık dönemde (tüzel kişilik yerel tarihi) yeni ters yevmiye oluştur
    -- Kapalı dönem ise journal_entry_period_open tetikleyicisi MG002 ile reddeder.
    v_today := fn_entity_today(v_orig.legal_entity_id);

    INSERT INTO journal_entry (
        legal_entity_id, entry_date, posted_at, entry_type, description,
        reverses_entry_id, source_transaction_id, source_transaction_at, created_by
    )
    VALUES (
        v_orig.legal_entity_id, v_today, v_now, 'REVERSAL', trim(p_reason),
        p_entry_id, v_orig.source_transaction_id, v_orig.source_transaction_at, p_actor
    )
    RETURNING journal_entry_id INTO p_reversal_entry_id;

    -- Orijinal defter satırlarını borç <-> alacak tersleyerek kopyala
    FOR v_line IN
        SELECT line_no, account_id, currency_code, debit, credit,
               amount_local, local_currency_code, fx_rate_id, tax_rule_id
          FROM ledger_line
         WHERE journal_entry_id = p_entry_id
         ORDER BY line_no
    LOOP
        INSERT INTO ledger_line (
            posted_at, journal_entry_id, line_no, account_id, currency_code,
            debit, credit, amount_local, local_currency_code, fx_rate_id, tax_rule_id
        )
        VALUES (
            v_now, p_reversal_entry_id, v_line.line_no, v_line.account_id, v_line.currency_code,
            v_line.credit, v_line.debit, v_line.amount_local, v_line.local_currency_code,
            v_line.fx_rate_id, v_line.tax_rule_id
        );
        v_line_count := v_line_count + 1;
    END LOOP;

    IF v_line_count < 2 THEN
        RAISE EXCEPTION 'Terslenecek yevmiye kaydında yeterli defter satırı bulunamadı: %', p_entry_id
            USING ERRCODE = 'MG004';
    END IF;

    -- Cüzdan ve emanet bakiyelerini hesap bazında artan sırada kilitleyerek güncelle
    -- (v_recon_wallet_ledger ve v_recon_escrow mutabakatı 0 satır kalır)
    FOR v_acc_agg IN
        SELECT account_id, SUM(debit) AS total_debit, SUM(credit) AS total_credit
          FROM ledger_line
         WHERE journal_entry_id = p_reversal_entry_id
         GROUP BY account_id
         ORDER BY account_id
    LOOP
        PERFORM fn_apply_account_balance_delta(
            v_acc_agg.account_id, v_acc_agg.total_debit, v_acc_agg.total_credit
        );
    END LOOP;

    -- Bağlı finansal işlem varsa durumunu REVERSED yap ve vergi satırlarını tersle
    IF v_orig.source_transaction_id IS NOT NULL THEN
        UPDATE financial_transaction
           SET status = 'REVERSED'
         WHERE transaction_id = v_orig.source_transaction_id
           AND occurred_at    = v_orig.source_transaction_at;

        INSERT INTO tax_line (
            transaction_occurred_at, transaction_id, legal_entity_id, jurisdiction_id,
            tax_rule_id, tax_type, tax_class, tax_point_date,
            taxable_base, rate, tax_amount, currency_code,
            tax_amount_local, local_currency_code, fx_rate_id,
            liable_party, reason_code, is_input_vat, is_deductible,
            purchase_doc_no, purchase_doc_date, supplier_tax_no,
            reverses_tax_line_id
        )
        SELECT
            tl.transaction_occurred_at, tl.transaction_id, tl.legal_entity_id, tl.jurisdiction_id,
            tl.tax_rule_id, tl.tax_type, tl.tax_class, v_today,
            -tl.taxable_base, tl.rate, -tl.tax_amount, tl.currency_code,
            CASE WHEN tl.tax_amount_local IS NOT NULL THEN -tl.tax_amount_local ELSE NULL END,
            tl.local_currency_code, tl.fx_rate_id,
            tl.liable_party, tl.reason_code, tl.is_input_vat, tl.is_deductible,
            tl.purchase_doc_no, tl.purchase_doc_date, tl.supplier_tax_no,
            tl.tax_line_id
          FROM tax_line tl
         WHERE tl.transaction_id          = v_orig.source_transaction_id
           AND tl.transaction_occurred_at = v_orig.source_transaction_at
           AND tl.reverses_tax_line_id IS NULL;
    END IF;
END $$;

-- ---------------------------------------------------------------------
-- 3. FR-12, FR-55: Maker-Checker Manuel Düzeltme / Terkin Stored Procedure
--    · p_entry_type yalnız 'ADJUSTMENT' veya 'WRITE_OFF' olabilir (22023).
--    · p_created_by ve p_approved_by farklı ve ikisi de FINANCE/PLATFORM_ADMIN olmalı.
--    · p_description ve p_ticket_ref boş olamaz; p_amount > 0 olmalı.
--    · Dengeli 2 satırlı yevmiye yazar; cüzdan/emanet hesabına dokunuyorsa bakiyeyi günceller.
-- ---------------------------------------------------------------------
CREATE OR REPLACE PROCEDURE magfi.sp_create_manual_adjustment(
    p_legal_entity_id        BIGINT,
    p_debit_account_id       BIGINT,
    p_credit_account_id      BIGINT,
    p_currency               CHAR(3),
    p_amount                 NUMERIC,
    p_entry_type             TEXT,
    p_description            TEXT,
    p_ticket_ref             TEXT,
    p_created_by             BIGINT,
    p_approved_by            BIGINT,
    INOUT p_journal_entry_id BIGINT DEFAULT NULL
)
LANGUAGE plpgsql
SET search_path = magfi, public AS $$
DECLARE
    v_now      TIMESTAMPTZ := now();
    v_today    DATE;
    v_dr_acc   RECORD;
    v_cr_acc   RECORD;
BEGIN
    -- Tür, tutar, açıklama ve bilet referansı doğrulamaları
    IF p_entry_type IS NULL OR p_entry_type NOT IN ('ADJUSTMENT', 'WRITE_OFF') THEN
        RAISE EXCEPTION 'Geçersiz düzeltme türü: % (yalnız ADJUSTMENT veya WRITE_OFF)', p_entry_type
            USING ERRCODE = '22023';
    END IF;

    IF p_amount IS NULL OR p_amount <= 0 THEN
        RAISE EXCEPTION 'Düzeltme tutarı pozitif olmalıdır'
            USING ERRCODE = '22023';
    END IF;

    IF p_description IS NULL OR length(trim(p_description)) = 0 THEN
        RAISE EXCEPTION 'Düzeltme açıklaması zorunludur'
            USING ERRCODE = '22023';
    END IF;

    IF p_ticket_ref IS NULL OR length(trim(p_ticket_ref)) = 0 THEN
        RAISE EXCEPTION 'Bilet / onay referansı zorunludur'
            USING ERRCODE = '22023';
    END IF;

    IF p_debit_account_id IS NULL OR p_credit_account_id IS NULL
       OR p_debit_account_id = p_credit_account_id THEN
        RAISE EXCEPTION 'Borç ve alacak hesapları tanımlı ve birbirinden farklı olmalıdır'
            USING ERRCODE = '22023';
    END IF;

    -- Maker-checker kontrolü (FR-12, FR-55)
    IF p_created_by IS NULL OR p_approved_by IS NULL OR p_created_by = p_approved_by THEN
        RAISE EXCEPTION 'Maker-checker kuralı: oluşturan ve onaylayan farklı kişiler olmalıdır'
            USING ERRCODE = '22023';
    END IF;

    IF NOT EXISTS (
        SELECT 1 FROM crm_account
         WHERE crm_account_id = p_created_by
           AND role IN ('FINANCE', 'PLATFORM_ADMIN')
    ) THEN
        RAISE EXCEPTION 'Oluşturan kullanıcının düzeltme yetkisi yok: %', p_created_by
            USING ERRCODE = '42501';
    END IF;

    IF NOT EXISTS (
        SELECT 1 FROM crm_account
         WHERE crm_account_id = p_approved_by
           AND role IN ('FINANCE', 'PLATFORM_ADMIN')
    ) THEN
        RAISE EXCEPTION 'Onaylayan kullanıcının düzeltme yetkisi yok: %', p_approved_by
            USING ERRCODE = '42501';
    END IF;

    -- Tüzel kişilik ve hesap tutarlılığı
    IF NOT EXISTS (SELECT 1 FROM legal_entity WHERE legal_entity_id = p_legal_entity_id) THEN
        RAISE EXCEPTION 'Tüzel kişilik bulunamadı: %', p_legal_entity_id
            USING ERRCODE = 'P0002';
    END IF;

    SELECT * INTO v_dr_acc FROM account WHERE account_id = p_debit_account_id;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Borç hesabı bulunamadı: %', p_debit_account_id
            USING ERRCODE = 'P0002';
    END IF;

    SELECT * INTO v_cr_acc FROM account WHERE account_id = p_credit_account_id;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Alacak hesabı bulunamadı: %', p_credit_account_id
            USING ERRCODE = 'P0002';
    END IF;

    IF v_dr_acc.currency_code <> p_currency OR v_cr_acc.currency_code <> p_currency THEN
        RAISE EXCEPTION 'Hesap para birimleri (%) işlem para birimiyle (%) uyuşmuyor',
              v_dr_acc.currency_code || '/' || v_cr_acc.currency_code, p_currency
            USING ERRCODE = '22023';
    END IF;

    IF v_dr_acc.owner_legal_entity_id <> p_legal_entity_id
       OR v_cr_acc.owner_legal_entity_id <> p_legal_entity_id THEN
        RAISE EXCEPTION 'Hesaplar seçilen tüzel kişiliğe (%) ait değil', p_legal_entity_id
            USING ERRCODE = '22023';
    END IF;

    -- Yevmiye kaydı ve dengeli 2 defter satırı
    v_today := fn_entity_today(p_legal_entity_id);

    INSERT INTO journal_entry (
        legal_entity_id, entry_date, posted_at, entry_type,
        description, ticket_ref, created_by, approved_by
    )
    VALUES (
        p_legal_entity_id, v_today, v_now, p_entry_type,
        trim(p_description), trim(p_ticket_ref), p_created_by, p_approved_by
    )
    RETURNING journal_entry_id INTO p_journal_entry_id;

    INSERT INTO ledger_line (
        posted_at, journal_entry_id, line_no, account_id, currency_code, debit, credit
    )
    VALUES
        (v_now, p_journal_entry_id, 1, p_debit_account_id,  p_currency, p_amount, 0),
        (v_now, p_journal_entry_id, 2, p_credit_account_id, p_currency, 0, p_amount);

    -- Cüzdan / emanet hesaplarına dokunuyorsa bakiyeyi deterministik kilit sırasıyla güncelle
    IF p_debit_account_id < p_credit_account_id THEN
        PERFORM fn_apply_account_balance_delta(p_debit_account_id,  p_amount, 0);
        PERFORM fn_apply_account_balance_delta(p_credit_account_id, 0, p_amount);
    ELSE
        PERFORM fn_apply_account_balance_delta(p_credit_account_id, 0, p_amount);
        PERFORM fn_apply_account_balance_delta(p_debit_account_id,  p_amount, 0);
    END IF;
END $$;

-- ---------------------------------------------------------------------
-- 4. NFR-02: fn_payout_quote yuvarlamasının currency.minor_unit ile uyumlu hale getirilmesi
--    · Mevcut imza (OUT parametre adları ve sırası) 130_payout_quote.sql ile %100 aynıdır.
--    · Sabit round(..., 2) yerine ilgili para biriminin currency.minor_unit değeri kullanılır
--      (ör. JPY/KRW = 0, TRY/USD/EUR = 2, KWD = 3).
--    · Komisyon half-up yuvarlanır; topluluk sahibi kalan tutarı alır (share := p_gross - commission).
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION magfi.fn_payout_quote(
    p_campaign BIGINT, p_community BIGINT, p_gross NUMERIC,
    OUT cur CHAR(3), OUT local_cur CHAR(3),
    OUT commission_rule_id BIGINT, OUT commission_rate NUMERIC,
    OUT tax_rule_id BIGINT, OUT vat_rate NUMERIC,
    OUT commission NUMERIC, OUT vat NUMERIC, OUT net_commission NUMERIC, OUT share NUMERIC,
    OUT fx_rate_id BIGINT, OUT fx_rate NUMERIC, OUT share_local NUMERIC
)
LANGUAGE plpgsql SET search_path = magfi, public AS $$
#variable_conflict use_column
DECLARE
    v_c           RECORD;
    v_cm          RECORD;
    v_owner       RECORD;
    v_cr          RECORD;
    v_tr          RECORD;
    v_ent         BIGINT := fn_default_entity();
    v_today       DATE   := fn_entity_today(fn_default_entity());
    v_juris       BIGINT;
    v_cur_minor   INTEGER := 2;
    v_local_minor INTEGER := 2;
BEGIN
    IF p_gross IS NULL OR p_gross <= 0 THEN
        RAISE EXCEPTION 'Tutar pozitif olmalı' USING ERRCODE = '22023';
    END IF;

    SELECT * INTO v_c FROM campaign c WHERE c.campaign_id = p_campaign;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Kampanya bulunamadı' USING ERRCODE = 'P0002';
    END IF;

    SELECT * INTO v_cm FROM community cm WHERE cm.community_id = p_community AND cm.is_active;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Topluluk bulunamadı' USING ERRCODE = 'P0002';
    END IF;

    SELECT * INTO v_owner FROM crm_account a WHERE a.crm_account_id = v_cm.owner_id;

    cur       := v_c.currency_code;
    local_cur := v_cm.currency_code;

    -- Para birimi alt birim hassasiyetlerini currency tablosundan oku (NFR-02)
    SELECT COALESCE(c.minor_unit, 2)::INTEGER INTO v_cur_minor
      FROM currency c WHERE c.currency_code = v_c.currency_code;
    SELECT COALESCE(c.minor_unit, 2)::INTEGER INTO v_local_minor
      FROM currency c WHERE c.currency_code = v_cm.currency_code;

    -- Komisyon kuralı (FR-06): topluluk ülkesine özel kural genel kurala tercih edilir
    -- NFR-02: komisyon para birimi hassasiyetine half-up yuvarlanır; topluluk sahibi kalanı alır
    commission := 0;
    SELECT * INTO v_cr FROM commission_rule r
     WHERE r.applies_to = 'COMMUNITY_OWNER'
       AND r.segment = v_owner.segment
       AND r.valid_period @> v_today
       AND r.volume_range @> p_gross
       AND (r.jurisdiction_id IS NULL OR r.jurisdiction_id = v_cm.country_id)
     ORDER BY r.jurisdiction_id NULLS LAST
     LIMIT 1;
    IF FOUND THEN
        commission_rule_id := v_cr.commission_rule_id;
        commission_rate    := v_cr.rate;
        commission         := round(p_gross * v_cr.rate, v_cur_minor);
    END IF;

    -- KDV (FR-22): komisyonun içinde; müşteri statüsüne özel kural 'ANY'ye tercih edilir
    vat := 0;
    SELECT le.registration_country_id INTO v_juris
      FROM legal_entity le WHERE le.legal_entity_id = v_ent;
    SELECT * INTO v_tr FROM tax_rule t
     WHERE t.jurisdiction_id = v_juris
       AND t.tax_type = 'VAT'
       AND t.tax_class = 'LINE'
       AND t.valid_period @> v_today
       AND t.customer_status IN (v_owner.b2b_status, 'ANY')
     ORDER BY (t.customer_status = v_owner.b2b_status) DESC
     LIMIT 1;
    IF FOUND THEN
        tax_rule_id := v_tr.tax_rule_id;
        vat_rate    := v_tr.rate;
        IF commission > 0 THEN
            vat := round(commission * v_tr.rate / (1 + v_tr.rate), v_cur_minor);
        END IF;
    END IF;

    net_commission := commission - vat;
    share          := p_gross - commission;

    -- Topluluk para birimine dönüşüm (FR-15–17, NFR-02)
    IF v_cm.currency_code <> v_c.currency_code THEN
        SELECT r.rate_id, r.rate INTO fx_rate_id, fx_rate
          FROM fn_fx_rate(v_c.currency_code, v_cm.currency_code) r;
        share_local := round(share * fx_rate, v_local_minor);
    ELSE
        share_local := share;
    END IF;
END $$;

-- ---------------------------------------------------------------------
-- 5. Yetkilendirme (095_roles.sql en az ayrıcalık prensibiyle uyumlu)
-- ---------------------------------------------------------------------
GRANT EXECUTE ON FUNCTION magfi.fn_apply_account_balance_delta(BIGINT, NUMERIC, NUMERIC) TO magfi_app;
GRANT EXECUTE ON FUNCTION magfi.fn_payout_quote(BIGINT, BIGINT, NUMERIC) TO magfi_app;
GRANT EXECUTE ON PROCEDURE magfi.sp_reverse_journal_entry(BIGINT, BIGINT, TEXT, INOUT BIGINT) TO magfi_app;
GRANT EXECUTE ON PROCEDURE magfi.sp_create_manual_adjustment(
    BIGINT, BIGINT, BIGINT, CHAR(3), NUMERIC, TEXT, TEXT, TEXT, BIGINT, BIGINT, INOUT BIGINT
) TO magfi_app;

-- ---------------------------------------------------------------------
-- 6. Hata kodu sözlüğü güvence kayıtları (eksik varsa eklenir, mevcutsa atlanır)
-- ---------------------------------------------------------------------
INSERT INTO error_code (sqlstate, name, category, http_status, is_retryable, message_tr, message_en) VALUES
 ('42501','INSUFFICIENT_PRIVILEGE','SECURITY',403,FALSE,'Bu işlem için yetkiniz yok.','You are not authorised for this operation.'),
 ('22023','INVALID_PARAMETER','VALIDATION',422,FALSE,'Geçersiz parametre.','Invalid parameter value.'),
 ('P0002','NOT_FOUND','VALIDATION',404,FALSE,'Kayıt bulunamadı.','Record not found.'),
 ('MG001','INSUFFICIENT_BALANCE','BUSINESS',422,FALSE,'Kullanılabilir bakiyeniz bu işlem için yetersiz.','Insufficient available balance.'),
 ('MG002','PERIOD_CLOSED','BUSINESS',409,FALSE,'Bu tarih kapalı bir döneme ait; kayıt eklenemez.','The accounting period is closed.'),
 ('MG003','INVALID_STATE_TRANSITION','BUSINESS',409,FALSE,'İşlem mevcut durumda bu adıma geçemez.','Invalid state transition.'),
 ('MG004','UNBALANCED_JOURNAL','INTEGRITY',500,FALSE,'Muhasebe kaydı dengesiz olduğu için işlem geri alındı.','Unbalanced journal entry; rolled back.'),
 ('MG005','APPEND_ONLY_VIOLATION','SECURITY',403,FALSE,'Finansal kayıtlar değiştirilemez veya silinemez; düzeltme ters kayıtla yapılır.','Financial records are append-only.')
ON CONFLICT (sqlstate) DO NOTHING;
