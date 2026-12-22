-- FR-35: Topluluk sahibi para çekerken son 30 gündeki çekimleri eşiği aşıyorsa kimlik ve ikametgah belgesi
-- yüklemek, belgeleri de uyum ekibince onaylanmış olmak zorundadır. FR-34: KYC durum değişiklikleri
-- kyc_status_history'ye yazılır. Belgeler şifreli saklanır (NFR-07).
SET search_path = magfi, public;

INSERT INTO error_code (sqlstate, name, category, http_status, is_retryable, message_tr, message_en) VALUES
 ('MG037','KYC_REQUIRED','BUSINESS',403,FALSE,
  'Bu tutarda çekim için kimlik ve ikametgah belgeniz onaylanmış olmalı. Kimlik doğrulama sayfasından belgelerinizi yükleyin.',
  'Withdrawals of this size require approved identity and proof-of-address documents. Upload them on the identity verification page.'),
 ('MG038','KYC_DOCUMENT_INVALID','VALIDATION',422,FALSE,
  'Belge PDF, JPEG ya da PNG olmalı ve 5 MB''ı aşmamalı.',
  'The document must be a PDF, JPEG or PNG file of at most 5 MB.'),
 ('MG039','KYC_REVIEW_NOT_ALLOWED','BUSINESS',409,FALSE,
  'Bu hesap için incelenecek belge yok ya da karar zaten verildi.',
  'There are no documents to review for this account, or a decision was already made.');

ALTER TABLE notification DROP CONSTRAINT notification_template_code_check;
ALTER TABLE notification ADD CONSTRAINT notification_template_code_check CHECK (template_code IN (
    'OTP_WITHDRAWAL','OTP_CONTACT_VERIFY','WITHDRAWAL_STATUS','CHARGEBACK_NOTICE','WHT_CERT_OVERDUE',
    'RESIDENCY_EXPIRING','REGISTRATION_DEADLINE','PERIOD_CLOSE_REMINDER','EXPORT_READY',
    'TOPUP_CONFIRMED','CAMPAIGN_FUNDED','PAYOUT_RECEIVED','TELEGRAM_LINKED','WELCOME',
    'OFFER_RECEIVED','OFFER_ACCEPTED','OFFER_REJECTED','OFFER_CANCELLED','OFFER_PUBLISHED',
    'COMMUNITY_APPROVED','COMMUNITY_REJECTED','REFUND_COMPLETED',
    'CHARGEBACK_HOLD','CHARGEBACK_RELEASED','CHARGEBACK_COLLECTED','CHARGEBACK_WON','CHARGEBACK_LOST',
    'KYC_APPROVED','KYC_REJECTED'));

-- Eşik: son 30 günde (bu talep dahil) çekilen toplam. Para birimi tanımlı değilse USD eşiği kurla çevrilir.
CREATE TABLE kyc_withdrawal_threshold (
    currency_code   CHAR(3)       PRIMARY KEY REFERENCES currency(currency_code),
    amount          NUMERIC(20,4) NOT NULL CHECK (amount > 0),
    window_days     INT           NOT NULL DEFAULT 30 CHECK (window_days BETWEEN 1 AND 366)
);
INSERT INTO kyc_withdrawal_threshold (currency_code, amount) VALUES
 ('USD', 1500), ('EUR', 1400), ('GBP', 1200), ('TRY', 50000), ('RON', 7000), ('MXN', 25000),
 ('BRL', 8000), ('KZT', 750000), ('SAR', 5500);

CREATE TABLE kyc_document (
    kyc_document_id   BIGINT       GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    crm_account_id    BIGINT       NOT NULL REFERENCES crm_account(crm_account_id),
    doc_type          TEXT         NOT NULL CHECK (doc_type IN ('IDENTITY','ADDRESS')),
    file_name         TEXT         NOT NULL CHECK (length(file_name) BETWEEN 1 AND 200),
    mime_type         TEXT         NOT NULL CHECK (mime_type IN ('application/pdf','image/jpeg','image/png')),
    size_bytes        INT          NOT NULL CHECK (size_bytes BETWEEN 1 AND 5242880),
    sha256            TEXT         NOT NULL,
    content_enc       BYTEA        NOT NULL,                      -- pgp_sym_encrypt_bytea, anahtar fn_data_key()
    status            TEXT         NOT NULL DEFAULT 'PENDING'
                                   CHECK (status IN ('PENDING','ACCEPTED','REJECTED','REPLACED')),
    uploaded_at       TIMESTAMPTZ  NOT NULL DEFAULT now(),
    reviewed_by       BIGINT       REFERENCES crm_account(crm_account_id),
    reviewed_at       TIMESTAMPTZ,
    review_note       TEXT,
    CHECK (status NOT IN ('ACCEPTED','REJECTED') OR reviewed_at IS NOT NULL)
);
-- Her türden en çok bir bekleyen belge
CREATE UNIQUE INDEX kyc_document_one_pending ON kyc_document (crm_account_id, doc_type) WHERE status = 'PENDING';
CREATE INDEX kyc_document_account_idx ON kyc_document (crm_account_id, uploaded_at DESC);
CREATE INDEX withdrawal_wallet_created_idx ON withdrawal (wallet_id, created_at);

GRANT SELECT ON kyc_withdrawal_threshold TO magfi_app;
GRANT SELECT, INSERT, UPDATE ON kyc_document TO magfi_app;
GRANT SELECT ON kyc_withdrawal_threshold TO magfi_auditor, magfi_reporting;
-- Denetçi belgenin kendisini değil, yalnız kaydını görür
GRANT SELECT (kyc_document_id, crm_account_id, doc_type, file_name, mime_type, size_bytes, sha256, status,
              uploaded_at, reviewed_by, reviewed_at, review_note) ON kyc_document TO magfi_auditor;

-- KYC durumunu değiştirir ve tarihçeye yazar (FR-34)
CREATE FUNCTION fn_kyc_set_status(p_account BIGINT, p_status TEXT, p_actor BIGINT, p_reason TEXT, p_ref TEXT)
RETURNS VOID LANGUAGE plpgsql SET search_path = magfi, public AS $$
DECLARE v_old TEXT;
BEGIN
    SELECT kyc_status INTO v_old FROM crm_account WHERE crm_account_id = p_account FOR UPDATE;
    IF v_old IS DISTINCT FROM p_status THEN
        UPDATE crm_account SET kyc_status = p_status WHERE crm_account_id = p_account;
        INSERT INTO kyc_status_history (crm_account_id, old_status, new_status, changed_by, reason, document_ref)
        VALUES (p_account, v_old, p_status, p_actor, p_reason, p_ref);
    END IF;
END $$;

-- Son pencere içindeki çekimler + bu talep eşiği aşıyor mu?
CREATE FUNCTION fn_kyc_required(p_wallet BIGINT, p_amount NUMERIC) RETURNS BOOLEAN
LANGUAGE plpgsql STABLE SET search_path = magfi, public AS $$
DECLARE v_w RECORD; v_limit NUMERIC; v_days INT := 30; v_sum NUMERIC;
BEGIN
    SELECT w.wallet_id, w.currency_code, c.kyc_status INTO v_w
      FROM wallet w JOIN crm_account c USING (crm_account_id) WHERE w.wallet_id = p_wallet;
    IF v_w.kyc_status = 'VERIFIED' THEN RETURN FALSE; END IF;
    SELECT amount, window_days INTO v_limit, v_days FROM kyc_withdrawal_threshold WHERE currency_code = v_w.currency_code;
    IF v_limit IS NULL THEN
        BEGIN
            SELECT t.amount * r.rate INTO v_limit
              FROM kyc_withdrawal_threshold t, fn_fx_rate('USD', v_w.currency_code) r WHERE t.currency_code = 'USD';
        EXCEPTION WHEN OTHERS THEN v_limit := 0;   -- kur yoksa ihtiyatlı davran: belge iste
        END;
        v_days := 30;
    END IF;
    SELECT COALESCE(sum(amount), 0) INTO v_sum FROM withdrawal
     WHERE wallet_id = p_wallet AND status NOT IN ('CANCELLED','FAILED') AND created_at > now() - make_interval(days => v_days);
    RETURN v_sum + p_amount > COALESCE(v_limit, 0);
END $$;
GRANT EXECUTE ON FUNCTION fn_kyc_required(BIGINT, NUMERIC) TO magfi_app;

-- Belge yükleme: aynı türden bekleyen belge yenisiyle değişir; iki tür de bekliyorsa hesap incelemeye (PENDING) alınır.
-- Onaylı hesap yeni belge yüklerse yeni belgeler incelenene kadar onay askıya alınır.
CREATE FUNCTION fn_kyc_upload(p_actor BIGINT, p_type TEXT, p_name TEXT, p_mime TEXT, p_content BYTEA)
RETURNS BIGINT LANGUAGE plpgsql SET search_path = magfi, public AS $$
DECLARE v_id BIGINT; v_size INT := octet_length(p_content);
BEGIN
    IF p_type NOT IN ('IDENTITY','ADDRESS') THEN RAISE EXCEPTION 'Belge türü geçersiz' USING ERRCODE = '22023'; END IF;
    IF p_mime NOT IN ('application/pdf','image/jpeg','image/png') OR v_size IS NULL OR v_size = 0 OR v_size > 5242880 THEN
        RAISE EXCEPTION 'Belge biçimi/boyutu geçersiz: % % bayt', p_mime, v_size USING ERRCODE = 'MG038';
    END IF;
    UPDATE kyc_document SET status = 'REPLACED'
     WHERE crm_account_id = p_actor AND doc_type = p_type AND status = 'PENDING';
    INSERT INTO kyc_document (crm_account_id, doc_type, file_name, mime_type, size_bytes, sha256, content_enc)
    VALUES (p_actor, p_type, left(coalesce(nullif(trim(p_name), ''), 'belge'), 200), p_mime, v_size,
            encode(digest(p_content, 'sha256'), 'hex'), pgp_sym_encrypt_bytea(p_content, fn_data_key()))
    RETURNING kyc_document_id INTO v_id;
    IF (SELECT count(DISTINCT doc_type) FROM kyc_document WHERE crm_account_id = p_actor AND status = 'PENDING') = 2 THEN
        PERFORM fn_kyc_set_status(p_actor, 'PENDING', p_actor, 'Kimlik ve ikametgah belgesi yüklendi', 'kyc_document:' || v_id);
    END IF;
    RETURN v_id;
END $$;
GRANT EXECUTE ON FUNCTION fn_kyc_upload(BIGINT, TEXT, TEXT, TEXT, BYTEA) TO magfi_app;

-- Uyum incelemesi: yönetici ya da uyum görevlisi onaylar veya gerekçeyle reddeder
CREATE FUNCTION fn_kyc_review(p_account BIGINT, p_approve BOOLEAN, p_note TEXT, p_actor BIGINT)
RETURNS VOID LANGUAGE plpgsql SET search_path = magfi, public AS $$
DECLARE v_ids TEXT;
BEGIN
    IF NOT EXISTS (SELECT 1 FROM crm_account WHERE crm_account_id = p_actor AND role IN ('PLATFORM_ADMIN','COMPLIANCE')) THEN
        RAISE EXCEPTION 'Kimlik belgelerini yalnız yönetici veya uyum ekibi inceler' USING ERRCODE = '42501';
    END IF;
    IF p_actor = p_account THEN RAISE EXCEPTION 'Kendi belgenizi onaylayamazsınız' USING ERRCODE = '42501'; END IF;
    IF NOT p_approve AND length(trim(coalesce(p_note, ''))) < 3 THEN
        RAISE EXCEPTION 'Ret gerekçesi zorunlu' USING ERRCODE = '23514';
    END IF;
    IF (SELECT kyc_status FROM crm_account WHERE crm_account_id = p_account) IS DISTINCT FROM 'PENDING' THEN
        RAISE EXCEPTION 'İncelenecek belge yok' USING ERRCODE = 'MG039';
    END IF;
    WITH d AS (
        UPDATE kyc_document SET status = CASE WHEN p_approve THEN 'ACCEPTED' ELSE 'REJECTED' END,
               reviewed_by = p_actor, reviewed_at = now(), review_note = nullif(trim(p_note), '')
         WHERE crm_account_id = p_account AND status = 'PENDING' RETURNING kyc_document_id)
    SELECT string_agg(kyc_document_id::TEXT, ',' ORDER BY kyc_document_id) INTO v_ids FROM d;
    PERFORM fn_kyc_set_status(p_account, CASE WHEN p_approve THEN 'VERIFIED' ELSE 'REJECTED' END, p_actor,
                              coalesce(nullif(trim(p_note), ''), 'Belgeler onaylandı'), 'kyc_document:' || v_ids);
    PERFORM fn_notify(p_account, CASE WHEN p_approve THEN 'KYC_APPROVED' ELSE 'KYC_REJECTED' END,
                      jsonb_build_object('note', coalesce(nullif(trim(p_note), ''), '')), 'CRM_ACCOUNT', p_account);
END $$;
GRANT EXECUTE ON FUNCTION fn_kyc_review(BIGINT, BOOLEAN, TEXT, BIGINT) TO magfi_app;

-- Çekim talebine eşik denetimi: tutar limitinden sonra, bakiyeden önce
DROP FUNCTION fn_withdrawal_request(TEXT, TEXT, BIGINT, NUMERIC, TEXT, BIGINT);
CREATE FUNCTION fn_withdrawal_request(p_source TEXT, p_key TEXT, p_wallet BIGINT, p_amount NUMERIC, p_account_no TEXT, p_actor BIGINT)
RETURNS BIGINT LANGUAGE plpgsql AS $$
DECLARE v_idem RECORD; v_w RECORD; v_rule RECORD; v_hash TEXT; v_new BOOLEAN; v_id BIGINT; v_je BIGINT;
        v_now TIMESTAMPTZ := now(); v_ent BIGINT := fn_default_entity(); v_acc TEXT := upper(regexp_replace(p_account_no, '[\s-]', '', 'g'));
BEGIN
    SELECT * INTO v_idem FROM fn_idem_begin(p_source, p_key, encode(digest(concat_ws('|', p_wallet, p_amount, v_acc), 'sha256'), 'hex'));
    IF v_idem.key_id IS NULL THEN RETURN (v_idem.prev ->> 'withdrawal_id')::BIGINT; END IF;
    SELECT w.*, c.country_id INTO v_w FROM wallet w JOIN crm_account c USING (crm_account_id) WHERE w.wallet_id = p_wallet FOR UPDATE OF w;
    IF NOT FOUND THEN RAISE EXCEPTION 'Cüzdan bulunamadı' USING ERRCODE = 'P0002'; END IF;
    IF v_w.crm_account_id <> p_actor THEN RAISE EXCEPTION 'Cüzdan size ait değil' USING ERRCODE = 'MG018'; END IF;
    IF NOT fn_bank_account_ok(v_w.country_id, v_acc) THEN
        RAISE EXCEPTION 'Banka hesap numarası ülkenin biçimine uymuyor' USING ERRCODE = 'MG028';
    END IF;
    SELECT * INTO v_rule FROM limit_fee_rule r WHERE r.operation_type = 'WITHDRAWAL' AND r.currency_code = v_w.currency_code
       AND r.valid_period @> current_date ORDER BY r.jurisdiction_id NULLS LAST LIMIT 1;
    IF FOUND AND (p_amount < v_rule.min_amount OR (v_rule.max_amount IS NOT NULL AND p_amount > v_rule.max_amount)) THEN
        RAISE EXCEPTION 'Tutar limit dışı (% – % %)', v_rule.min_amount, v_rule.max_amount, v_w.currency_code USING ERRCODE = 'MG006';
    END IF;
    IF fn_kyc_required(p_wallet, p_amount) THEN   -- FR-35
        RAISE EXCEPTION 'KYC gerekli: hesap %', p_actor USING ERRCODE = 'MG037';
    END IF;
    IF v_w.available_balance < p_amount THEN
        RAISE EXCEPTION 'Yetersiz bakiye' USING ERRCODE = 'MG001';
    END IF;
    v_hash := encode(digest(v_acc, 'sha256'), 'hex');
    v_new := NOT EXISTS (SELECT 1 FROM withdrawal WHERE wallet_id = p_wallet AND bank_account_hash = v_hash AND status = 'COMPLETED');
    INSERT INTO withdrawal (wallet_id, amount, currency_code, target_currency, bank_account_enc, bank_account_hash,
                            is_new_bank_account, idempotency_key_id)
    VALUES (p_wallet, p_amount, v_w.currency_code, v_w.currency_code, pgp_sym_encrypt(v_acc, fn_data_key()), v_hash, v_new, v_idem.key_id)
    RETURNING withdrawal_id INTO v_id;
    INSERT INTO state_history (entity_type, entity_id, from_state, to_state, actor_id, reason) VALUES ('WITHDRAWAL', v_id, NULL, 'REQUESTED', p_actor, 'Talep');
    -- bloke: kullanılabilir (B) / blokeli (A)
    INSERT INTO journal_entry (legal_entity_id, entry_date, entry_type, description, created_by)
    VALUES (v_ent, fn_entity_today(v_ent), 'WITHDRAWAL', format('Çekim #%s bloke', v_id), p_actor) RETURNING journal_entry_id INTO v_je;
    PERFORM fn_line(v_je, v_w.available_account_id, v_w.currency_code, p_amount, 0, v_now);
    PERFORM fn_line(v_je, v_w.held_account_id, v_w.currency_code, 0, p_amount, v_now);
    UPDATE wallet SET available_balance = available_balance - p_amount, held_balance = held_balance + p_amount WHERE wallet_id = p_wallet;
    UPDATE idempotency_key SET status = 'COMPLETED', response = jsonb_build_object('withdrawal_id', v_id) WHERE idempotency_key_id = v_idem.key_id;
    RETURN v_id;
END $$;
GRANT EXECUTE ON FUNCTION fn_withdrawal_request(TEXT, TEXT, BIGINT, NUMERIC, TEXT, BIGINT) TO magfi_app;
