-- =====================================================================
-- 110 · Uygulama sürümü (v4.0) için şema eklemeleri ve iş fonksiyonları
--   · Şifreli kullanıcı girişi (PASSWORD kimliği), görünen ad
--   · Telegram hesabı bağlama, SMS kanalının kaldırılması
--   · Cüzdan açma, bakiye yükleme, kampanya, yayın ödemesi (komisyon + KDV + kur),
--     çekim (bloke + 2FA + tamamlama), bildirim üretimi, kur bulma
-- Tüm para hareketleri çift taraflı kayıtla ve tek transaction içinde yapılır.
-- =====================================================================
SET search_path = magfi, public;


-- ---------- Şema eklemeleri ----------
ALTER TABLE crm_account ADD COLUMN display_name TEXT NOT NULL DEFAULT '';

ALTER TABLE auth_identity DROP CONSTRAINT auth_identity_provider_check;
ALTER TABLE auth_identity ADD CONSTRAINT auth_identity_provider_check CHECK (provider IN ('PASSWORD','TELEGRAM'));
ALTER TABLE auth_identity ADD COLUMN secret_hash TEXT;
ALTER TABLE auth_identity ADD CONSTRAINT auth_identity_password_hash CHECK (provider <> 'PASSWORD' OR secret_hash IS NOT NULL);

ALTER TABLE contact_point DROP CONSTRAINT contact_point_channel_check;
ALTER TABLE contact_point ADD CONSTRAINT contact_point_channel_check CHECK (channel IN ('EMAIL','TELEGRAM'));
ALTER TABLE notification DROP CONSTRAINT notification_channel_check;
ALTER TABLE notification ADD CONSTRAINT notification_channel_check CHECK (channel IN ('EMAIL','TELEGRAM'));
ALTER TABLE consent_record DROP CONSTRAINT consent_record_consent_type_check;
ALTER TABLE consent_record ADD CONSTRAINT consent_record_consent_type_check
    CHECK (consent_type IN ('PRIVACY_NOTICE','MARKETING','CROSS_BORDER_TRANSFER','EMAIL','TELEGRAM'));

ALTER TABLE one_time_code DROP CONSTRAINT one_time_code_purpose_check;
ALTER TABLE one_time_code ADD CONSTRAINT one_time_code_purpose_check
    CHECK (purpose IN ('WITHDRAWAL_2FA','CONTACT_VERIFY','LOGIN','TELEGRAM_LINK'));

ALTER TABLE notification DROP CONSTRAINT notification_template_code_check;
ALTER TABLE notification ADD CONSTRAINT notification_template_code_check CHECK (template_code IN (
    'OTP_WITHDRAWAL','OTP_CONTACT_VERIFY','WITHDRAWAL_STATUS','CHARGEBACK_NOTICE','WHT_CERT_OVERDUE',
    'RESIDENCY_EXPIRING','REGISTRATION_DEADLINE','PERIOD_CLOSE_REMINDER','EXPORT_READY',
    'TOPUP_CONFIRMED','CAMPAIGN_FUNDED','PAYOUT_RECEIVED','TELEGRAM_LINKED','WELCOME'));

INSERT INTO fx_provider (provider_code, name, provider_type) VALUES ('INTERNAL', 'Çapraz kur (TCMB üzerinden)', 'INTERNAL')
ON CONFLICT (provider_code) DO NOTHING;

INSERT INTO error_code (sqlstate, name, category, http_status, is_retryable, message_tr, message_en) VALUES
 ('MG013','INVALID_CREDENTIALS','SECURITY',401,FALSE,'Kullanıcı adı veya şifre hatalı.','Invalid username or password.'),
 ('MG014','ESCROW_INSUFFICIENT','BUSINESS',422,FALSE,'Kampanya bütçesinde bu ödeme için yeterli tutar yok.','Campaign escrow is insufficient.'),
 ('MG015','OTP_REQUIRED','SECURITY',403,FALSE,'Yeni banka hesabına çekim için doğrulama kodu girilmelidir.','Verification code required for a new bank account.'),
 ('MG016','TOO_MANY_ATTEMPTS','SECURITY',429,FALSE,'Çok fazla hatalı giriş denemesi. 15 dakika sonra tekrar deneyin.','Too many failed attempts.'),
 ('MG017','USERNAME_TAKEN','VALIDATION',409,FALSE,'Bu kullanıcı adı zaten kullanılıyor.','Username already taken.'),
 ('MG018','NOT_OWNER','SECURITY',403,FALSE,'Bu kayıt üzerinde işlem yetkiniz yok.','You do not own this record.'),
 ('MG019','CAMPAIGN_NOT_ACTIVE','BUSINESS',409,FALSE,'Kampanya aktif değil.','Campaign is not active.')
ON CONFLICT (sqlstate) DO NOTHING;

-- ---------- Yardımcılar ----------
CREATE FUNCTION fn_data_key() RETURNS TEXT LANGUAGE plpgsql STABLE AS $$
DECLARE k TEXT := current_setting('magfi.data_key', true);
BEGIN
    IF k IS NULL OR k = '' THEN
        RAISE EXCEPTION 'Veri şifreleme anahtarı tanımlı değil (magfi.data_key)' USING ERRCODE = 'MG012';
    END IF;
    RETURN k;
END $$;

-- Şifreli alanı güvenle çöz: anahtar yanlışsa hata yerine açıklama döner
CREATE FUNCTION fn_try_decrypt(p_data BYTEA, p_key TEXT) RETURNS TEXT LANGUAGE plpgsql STABLE AS $$
BEGIN
    IF p_data IS NULL THEN RETURN NULL; END IF;
    RETURN pgp_sym_decrypt(p_data, p_key);
EXCEPTION WHEN OTHERS THEN
    RETURN '(farklı anahtarla şifrelenmiş)';
END $$;

-- Sistemin varsayılan tüzel kişiliği (prototipte tek: Türkiye)
CREATE FUNCTION fn_default_entity() RETURNS BIGINT LANGUAGE sql STABLE AS $$
    SELECT legal_entity_id FROM legal_entity WHERE is_active ORDER BY legal_entity_id LIMIT 1;
$$;

CREATE FUNCTION fn_entity_today(p_entity BIGINT) RETURNS DATE LANGUAGE sql STABLE AS $$
    SELECT (now() AT TIME ZONE j.time_zone)::date
      FROM legal_entity le JOIN jurisdiction j ON j.jurisdiction_id = le.registration_country_id
     WHERE le.legal_entity_id = p_entity;
$$;

-- Sistem hesabı (komisyon geliri, vergi, PSP, kur takas …) para birimi başına bir tane
CREATE FUNCTION fn_sys_account(p_type TEXT, p_currency CHAR(3)) RETURNS BIGINT LANGUAGE plpgsql AS $$
DECLARE v_id BIGINT; v_code TEXT := 'SYS-' || p_type || '-' || p_currency;
BEGIN
    SELECT account_id INTO v_id FROM account WHERE account_code = v_code;
    IF v_id IS NULL THEN
        INSERT INTO account (account_code, account_type, normal_side, owner_legal_entity_id, currency_code)
        VALUES (v_code, p_type,
                CASE WHEN p_type IN ('CASH','PSP_CLEARING','TAX_RECEIVABLE','FEE_EXPENSE','PROMOTION_EXPENSE','WRITE_OFF')
                     THEN 'DEBIT' ELSE 'CREDIT' END,
                fn_default_entity(), p_currency)
        ON CONFLICT (account_code) DO NOTHING
        RETURNING account_id INTO v_id;
        IF v_id IS NULL THEN SELECT account_id INTO v_id FROM account WHERE account_code = v_code; END IF;
    END IF;
    RETURN v_id;
END $$;

-- Yevmiye satırı ekleme (satır no otomatik)
CREATE FUNCTION fn_line(p_je BIGINT, p_account BIGINT, p_cur CHAR(3), p_debit NUMERIC, p_credit NUMERIC,
                        p_posted_at TIMESTAMPTZ, p_rate BIGINT DEFAULT NULL, p_tax_rule BIGINT DEFAULT NULL)
RETURNS VOID LANGUAGE plpgsql AS $$
DECLARE v_no SMALLINT;
BEGIN
    IF COALESCE(p_debit, 0) = 0 AND COALESCE(p_credit, 0) = 0 THEN RETURN; END IF;
    SELECT COALESCE(max(line_no), 0) + 1 INTO v_no FROM ledger_line WHERE journal_entry_id = p_je;
    INSERT INTO ledger_line (posted_at, journal_entry_id, line_no, account_id, currency_code, debit, credit, fx_rate_id, tax_rule_id)
    VALUES (p_posted_at, p_je, v_no, p_account, p_cur, COALESCE(p_debit, 0), COALESCE(p_credit, 0), p_rate, p_tax_rule);
END $$;

-- Idempotency: yeni anahtar → id; tekrar istek → NULL ve önceki yanıt
CREATE FUNCTION fn_idem_begin(p_source TEXT, p_key TEXT, p_hash TEXT, OUT key_id BIGINT, OUT prev JSONB)
LANGUAGE plpgsql AS $$
DECLARE v_hash TEXT;
BEGIN
    INSERT INTO idempotency_key (source_system, idem_key, request_hash) VALUES (p_source, p_key, p_hash)
    ON CONFLICT (source_system, idem_key) DO NOTHING RETURNING idempotency_key_id INTO key_id;
    IF key_id IS NULL THEN
        SELECT request_hash, response INTO v_hash, prev FROM idempotency_key WHERE source_system = p_source AND idem_key = p_key;
        IF v_hash IS DISTINCT FROM p_hash THEN
            RAISE EXCEPTION 'Aynı idempotency key farklı içerikle gönderildi' USING ERRCODE = 'MG010';
        END IF;
    END IF;
END $$;

-- Bildirim kuyruğuna ekleme (Telegram bağlıysa Telegram, değilse e-posta)
CREATE FUNCTION fn_notify(p_account BIGINT, p_template TEXT, p_params JSONB, p_rel_type TEXT, p_rel_id BIGINT)
RETURNS BIGINT LANGUAGE plpgsql AS $$
DECLARE v_cp RECORD; v_id BIGINT;
BEGIN
    SELECT contact_point_id, channel INTO v_cp FROM contact_point
     WHERE crm_account_id = p_account AND is_verified
     ORDER BY (channel = 'TELEGRAM') DESC, is_primary DESC LIMIT 1;
    IF NOT FOUND THEN RETURN NULL; END IF;
    INSERT INTO notification (crm_account_id, contact_point_id, channel, template_code, template_params, related_type, related_id)
    VALUES (p_account, v_cp.contact_point_id, v_cp.channel, p_template, COALESCE(p_params, '{}'::jsonb), p_rel_type, p_rel_id)
    RETURNING notification_id INTO v_id;
    RETURN v_id;
END $$;

-- ---------- Kimlik ----------
CREATE FUNCTION fn_open_wallet(p_account BIGINT, p_currency CHAR(3)) RETURNS BIGINT LANGUAGE plpgsql AS $$
DECLARE v_w BIGINT; v_ent BIGINT := fn_default_entity(); v_a BIGINT; v_h BIGINT; v_r BIGINT; v_region TEXT;
BEGIN
    SELECT wallet_id INTO v_w FROM wallet WHERE crm_account_id = p_account AND currency_code = p_currency;
    IF v_w IS NOT NULL THEN RETURN v_w; END IF;
    SELECT residency_region INTO v_region FROM crm_account WHERE crm_account_id = p_account;
    INSERT INTO account (account_code, account_type, normal_side, owner_legal_entity_id, owner_crm_account_id, currency_code)
    VALUES (format('W%s-%s-AVL', p_account, p_currency), 'WALLET_AVAILABLE', 'CREDIT', v_ent, p_account, p_currency) RETURNING account_id INTO v_a;
    INSERT INTO account (account_code, account_type, normal_side, owner_legal_entity_id, owner_crm_account_id, currency_code)
    VALUES (format('W%s-%s-HLD', p_account, p_currency), 'WALLET_HELD', 'CREDIT', v_ent, p_account, p_currency) RETURNING account_id INTO v_h;
    INSERT INTO account (account_code, account_type, normal_side, owner_legal_entity_id, owner_crm_account_id, currency_code)
    VALUES (format('W%s-%s-RCV', p_account, p_currency), 'WALLET_RECEIVABLE', 'DEBIT', v_ent, p_account, p_currency) RETURNING account_id INTO v_r;
    INSERT INTO wallet (crm_account_id, currency_code, available_account_id, held_account_id, receivable_account_id, residency_region)
    VALUES (p_account, p_currency, v_a, v_h, v_r, v_region) RETURNING wallet_id INTO v_w;
    RETURN v_w;
END $$;

CREATE FUNCTION fn_register_user(p_role TEXT, p_username TEXT, p_password TEXT, p_display_name TEXT,
                                 p_country_iso CHAR(2), p_b2b TEXT, p_email TEXT)
RETURNS BIGINT LANGUAGE plpgsql AS $$
DECLARE v_country RECORD; v_id BIGINT; v_user TEXT := lower(trim(p_username));
BEGIN
    IF v_user !~ '^[a-z0-9_.]{3,32}$' THEN
        RAISE EXCEPTION 'Kullanıcı adı 3–32 karakter olmalı (harf, rakam, _ .)' USING ERRCODE = '22023';
    END IF;
    IF length(COALESCE(p_password, '')) < 8 THEN
        RAISE EXCEPTION 'Şifre en az 8 karakter olmalı' USING ERRCODE = '22023';
    END IF;
    IF EXISTS (SELECT 1 FROM auth_identity WHERE provider = 'PASSWORD' AND provider_user_id = v_user) THEN
        RAISE EXCEPTION 'Kullanıcı adı alınmış: %', v_user USING ERRCODE = 'MG017';
    END IF;
    SELECT * INTO v_country FROM jurisdiction WHERE iso_country_code = p_country_iso AND level = 'COUNTRY';
    IF NOT FOUND THEN RAISE EXCEPTION 'Ülke bulunamadı: %', p_country_iso USING ERRCODE = 'P0002'; END IF;

    INSERT INTO crm_account (role, party_type, b2b_status, country_id, tax_residence_country_id, residency_region, display_name)
    VALUES (p_role, CASE WHEN p_b2b = 'B2B' THEN 'COMPANY' ELSE 'INDIVIDUAL' END, p_b2b,
            v_country.jurisdiction_id, v_country.jurisdiction_id,
            CASE p_country_iso WHEN 'RO' THEN 'EU' ELSE p_country_iso END, p_display_name)
    RETURNING crm_account_id INTO v_id;

    INSERT INTO auth_identity (crm_account_id, provider, provider_user_id, provider_username, secret_hash)
    VALUES (v_id, 'PASSWORD', v_user, v_user, crypt(p_password, gen_salt('bf', 10)));

    IF p_email IS NOT NULL AND p_email <> '' THEN
        INSERT INTO contact_point (crm_account_id, channel, address_enc, address_hash, is_verified, verified_at, is_primary)
        VALUES (v_id, 'EMAIL', pgp_sym_encrypt(lower(trim(p_email)), fn_data_key()),
                encode(digest(lower(trim(p_email)), 'sha256'), 'hex'), TRUE, now(), TRUE);
    END IF;
    INSERT INTO consent_record (crm_account_id, consent_type, text_version, channel) VALUES (v_id, 'PRIVACY_NOTICE', 'v1.0', 'WEB');

    IF p_role IN ('ADVERTISER','COMMUNITY_OWNER') THEN
        PERFORM fn_open_wallet(v_id, v_country.reporting_currency);
        IF p_role = 'ADVERTISER' AND v_country.reporting_currency <> 'USD' THEN PERFORM fn_open_wallet(v_id, 'USD'); END IF;
    END IF;
    RETURN v_id;
END $$;

-- Giriş: 15 dakikada 5 hatalı denemeden sonra kilit (MG016), hatalıysa MG013
CREATE FUNCTION fn_login(p_username TEXT, p_password TEXT) RETURNS TABLE (crm_account_id BIGINT, auth_identity_id BIGINT)
LANGUAGE plpgsql AS $$
DECLARE v RECORD; v_user TEXT := lower(trim(p_username));
BEGIN
    IF (SELECT count(*) FROM error_log e WHERE e.routine = 'login' AND e.request_ref = v_user
           AND e.sqlstate = 'MG013' AND e.occurred_at > now() - INTERVAL '15 minutes') >= 5 THEN
        RAISE EXCEPTION 'Hesap geçici olarak kilitli: %', v_user USING ERRCODE = 'MG016';
    END IF;
    SELECT ai.crm_account_id AS acc, ai.auth_identity_id AS ident, ai.secret_hash INTO v
      FROM auth_identity ai WHERE ai.provider = 'PASSWORD' AND ai.provider_user_id = v_user AND ai.is_active;
    IF NOT FOUND OR crypt(p_password, v.secret_hash) <> v.secret_hash THEN
        RAISE EXCEPTION 'Hatalı giriş: %', v_user USING ERRCODE = 'MG013';
    END IF;
    UPDATE auth_identity SET last_login_at = now() WHERE auth_identity.auth_identity_id = v.ident;
    RETURN QUERY SELECT v.acc, v.ident;
END $$;

-- Telegram hesabını bağlama (bot /start koduyla) ve Telegram ile giriş
CREATE FUNCTION fn_telegram_link_start(p_account BIGINT) RETURNS TEXT LANGUAGE plpgsql AS $$
DECLARE v_code TEXT := encode(gen_random_bytes(6), 'hex');
BEGIN
    UPDATE one_time_code SET consumed_at = now()
     WHERE crm_account_id = p_account AND purpose = 'TELEGRAM_LINK' AND consumed_at IS NULL;
    INSERT INTO one_time_code (crm_account_id, purpose, code_hash, expires_at)
    VALUES (p_account, 'TELEGRAM_LINK', crypt(v_code, gen_salt('bf', 8)), now() + INTERVAL '15 minutes');
    RETURN p_account || '-' || v_code;
END $$;

CREATE FUNCTION fn_telegram_link_finish(p_token TEXT, p_tg_user_id TEXT, p_tg_username TEXT, p_chat_id TEXT)
RETURNS BIGINT LANGUAGE plpgsql AS $$
DECLARE v_acc BIGINT; v_code TEXT; v RECORD;
BEGIN
    v_acc := split_part(p_token, '-', 1)::BIGINT; v_code := split_part(p_token, '-', 2);
    SELECT * INTO v FROM one_time_code WHERE crm_account_id = v_acc AND purpose = 'TELEGRAM_LINK'
       AND consumed_at IS NULL AND expires_at > now() FOR UPDATE;
    IF NOT FOUND OR crypt(v_code, v.code_hash) <> v.code_hash THEN
        RAISE EXCEPTION 'Bağlantı kodu geçersiz veya süresi dolmuş' USING ERRCODE = 'MG009';
    END IF;
    UPDATE one_time_code SET consumed_at = now() WHERE one_time_code_id = v.one_time_code_id;
    INSERT INTO auth_identity (crm_account_id, provider, provider_user_id, provider_username)
    VALUES (v_acc, 'TELEGRAM', p_tg_user_id, p_tg_username)
    ON CONFLICT (crm_account_id, provider) DO UPDATE SET provider_user_id = EXCLUDED.provider_user_id,
        provider_username = EXCLUDED.provider_username, linked_at = now(), is_active = TRUE;
    DELETE FROM contact_point WHERE crm_account_id = v_acc AND channel = 'TELEGRAM';
    INSERT INTO contact_point (crm_account_id, channel, address_enc, address_hash, is_verified, verified_at, is_primary)
    VALUES (v_acc, 'TELEGRAM', pgp_sym_encrypt(p_chat_id, fn_data_key()), encode(digest(p_chat_id, 'sha256'), 'hex'), TRUE, now(), TRUE);
    PERFORM fn_notify(v_acc, 'TELEGRAM_LINKED', '{}'::jsonb, 'ACCOUNT', v_acc);
    RETURN v_acc;
END $$;

CREATE FUNCTION fn_contact_address(p_contact BIGINT) RETURNS TEXT LANGUAGE sql STABLE AS $$
    SELECT pgp_sym_decrypt(address_enc, fn_data_key()) FROM contact_point WHERE contact_point_id = p_contact;
$$;

-- ---------- Kur ----------
-- Kaynak → hedef kur. Doğrudan, ters veya TRY üzerinden çapraz; yaşı aşılmışsa MG007.
CREATE FUNCTION fn_fx_rate(p_base CHAR(3), p_quote CHAR(3), OUT rate_id BIGINT, OUT rate NUMERIC)
LANGUAGE plpgsql AS $$
DECLARE v_age INTERVAL; r1 RECORD; r2 RECORD; v_internal BIGINT;
BEGIN
    SELECT COALESCE(min(a.max_rate_age), INTERVAL '72 hours') INTO v_age
      FROM fx_source_assignment a JOIN jurisdiction j USING (jurisdiction_id)
     WHERE j.iso_country_code = 'TR' AND a.purpose = 'TRANSACTION' AND a.valid_period @> current_date;
    -- TRY bacakları: X/TRY
    SELECT f.fx_rate_id, f.rate INTO r1 FROM fx_rate f
     WHERE f.base_currency = p_base AND f.quote_currency = p_quote AND f.rate_type = 'BUY'
       AND f.review_status = 'ACCEPTED' AND f.valid_from > now() - v_age ORDER BY f.valid_from DESC LIMIT 1;
    IF FOUND THEN rate_id := r1.fx_rate_id; rate := r1.rate; RETURN; END IF;
    SELECT f.fx_rate_id, f.rate INTO r1 FROM fx_rate f
     WHERE f.base_currency = p_quote AND f.quote_currency = p_base AND f.rate_type = 'SELL'
       AND f.review_status = 'ACCEPTED' AND f.valid_from > now() - v_age ORDER BY f.valid_from DESC LIMIT 1;
    IF FOUND THEN rate_id := r1.fx_rate_id; rate := round(1 / r1.rate, 10); RETURN; END IF;
    -- çapraz: base/TRY ÷ quote/TRY
    SELECT f.fx_rate_id, f.rate INTO r1 FROM fx_rate f
     WHERE f.base_currency = p_base AND f.quote_currency = 'TRY' AND f.rate_type = 'BUY'
       AND f.review_status = 'ACCEPTED' AND f.valid_from > now() - v_age ORDER BY f.valid_from DESC LIMIT 1;
    SELECT f.fx_rate_id, f.rate INTO r2 FROM fx_rate f
     WHERE f.base_currency = p_quote AND f.quote_currency = 'TRY' AND f.rate_type = 'SELL'
       AND f.review_status = 'ACCEPTED' AND f.valid_from > now() - v_age ORDER BY f.valid_from DESC LIMIT 1;
    IF r1.fx_rate_id IS NULL OR r2.fx_rate_id IS NULL THEN
        RAISE EXCEPTION 'Güncel kur yok: % → %', p_base, p_quote USING ERRCODE = 'MG007',
            HINT = 'Finans panelinden TCMB kurlarını güncelleyin.';
    END IF;
    rate := round(r1.rate / r2.rate, 10);
    SELECT fx_provider_id INTO v_internal FROM fx_provider WHERE provider_code = 'INTERNAL';
    INSERT INTO fx_rate (base_currency, quote_currency, rate, rate_type, fx_provider_id, valid_from)
    VALUES (p_base, p_quote, rate, 'REFERENCE', v_internal, now())
    ON CONFLICT (fx_provider_id, base_currency, quote_currency, rate_type, valid_from) DO NOTHING
    RETURNING fx_rate_id INTO rate_id;
END $$;

-- ---------- Bakiye yükleme ----------
CREATE FUNCTION fn_topup_create(p_source TEXT, p_key TEXT, p_wallet BIGINT, p_amount NUMERIC, p_method TEXT, p_actor BIGINT)
RETURNS BIGINT LANGUAGE plpgsql AS $$
DECLARE v_idem RECORD; v_w RECORD; v_rule RECORD; v_fee NUMERIC := 0; v_id BIGINT;
BEGIN
    SELECT * INTO v_idem FROM fn_idem_begin(p_source, p_key, encode(digest(concat_ws('|', p_wallet, p_amount, p_method), 'sha256'), 'hex'));
    IF v_idem.key_id IS NULL THEN RETURN (v_idem.prev ->> 'topup_id')::BIGINT; END IF;
    SELECT w.*, c.segment, c.country_id INTO v_w FROM wallet w JOIN crm_account c USING (crm_account_id) WHERE w.wallet_id = p_wallet;
    IF NOT FOUND THEN RAISE EXCEPTION 'Cüzdan bulunamadı' USING ERRCODE = 'P0002'; END IF;
    IF v_w.crm_account_id <> p_actor THEN RAISE EXCEPTION 'Cüzdan size ait değil' USING ERRCODE = 'MG018'; END IF;
    IF p_amount IS NULL OR p_amount <= 0 THEN RAISE EXCEPTION 'Tutar pozitif olmalı' USING ERRCODE = '22023'; END IF;
    SELECT * INTO v_rule FROM limit_fee_rule r
     WHERE r.operation_type = 'TOPUP' AND r.currency_code = v_w.currency_code AND r.valid_period @> current_date
       AND (r.jurisdiction_id IS NULL OR r.jurisdiction_id = v_w.country_id)
     ORDER BY r.jurisdiction_id NULLS LAST LIMIT 1;
    IF FOUND THEN
        IF p_amount < v_rule.min_amount OR (v_rule.max_amount IS NOT NULL AND p_amount > v_rule.max_amount) THEN
            RAISE EXCEPTION 'Tutar limit dışı (% – % %)', v_rule.min_amount, v_rule.max_amount, v_w.currency_code
                USING ERRCODE = 'MG006';
        END IF;
        v_fee := greatest(round(p_amount * v_rule.fee_rate, 2), v_rule.fee_min);
    END IF;
    INSERT INTO topup (wallet_id, amount, currency_code, fee_amount, limit_fee_rule_id, payment_method, idempotency_key_id)
    VALUES (p_wallet, p_amount, v_w.currency_code, v_fee, v_rule.limit_fee_rule_id, p_method, v_idem.key_id)
    RETURNING topup_id INTO v_id;
    INSERT INTO state_history (entity_type, entity_id, from_state, to_state, actor_id, reason)
    VALUES ('TOPUP', v_id, NULL, 'PENDING', p_actor, 'Ödeme başlatıldı');
    UPDATE idempotency_key SET status = 'COMPLETED', response = jsonb_build_object('topup_id', v_id) WHERE idempotency_key_id = v_idem.key_id;
    RETURN v_id;
END $$;

-- PSP onayı: PSP takas (B) / cüzdan (A) + hizmet bedeli geliri (A)
CREATE FUNCTION fn_topup_confirm(p_topup BIGINT, p_psp_ref TEXT, p_actor BIGINT) RETURNS BIGINT LANGUAGE plpgsql AS $$
DECLARE v_t RECORD; v_w RECORD; v_now TIMESTAMPTZ := now(); v_txn BIGINT; v_je BIGINT; v_ent BIGINT := fn_default_entity();
BEGIN
    PERFORM fn_transition_state('TOPUP', p_topup, 'CONFIRMED', p_actor, 'PSP onayı');
    SELECT * INTO v_t FROM topup WHERE topup_id = p_topup;
    UPDATE topup SET psp_reference = p_psp_ref WHERE topup_id = p_topup;
    SELECT * INTO v_w FROM wallet WHERE wallet_id = v_t.wallet_id FOR UPDATE;
    INSERT INTO financial_transaction (occurred_at, transaction_type, idempotency_key_id, advertiser_id, topup_id,
                                       amount, currency_code, billing_entity_id, limit_fee_rule_id)
    VALUES (v_now, 'TOPUP', v_t.idempotency_key_id, v_w.crm_account_id, p_topup, v_t.amount, v_t.currency_code, v_ent, v_t.limit_fee_rule_id)
    RETURNING transaction_id INTO v_txn;
    INSERT INTO journal_entry (legal_entity_id, entry_date, entry_type, description, source_transaction_id, source_transaction_at, created_by)
    VALUES (v_ent, fn_entity_today(v_ent), 'TOPUP', format('Bakiye yükleme #%s (%s)', p_topup, p_psp_ref), v_txn, v_now, p_actor)
    RETURNING journal_entry_id INTO v_je;
    PERFORM fn_line(v_je, fn_sys_account('PSP_CLEARING', v_t.currency_code), v_t.currency_code, v_t.amount, 0, v_now);
    PERFORM fn_line(v_je, v_w.available_account_id, v_t.currency_code, 0, v_t.amount - v_t.fee_amount, v_now);
    PERFORM fn_line(v_je, fn_sys_account('FEE_INCOME', v_t.currency_code), v_t.currency_code, 0, v_t.fee_amount, v_now);
    UPDATE wallet SET available_balance = available_balance + v_t.amount - v_t.fee_amount WHERE wallet_id = v_w.wallet_id;
    PERFORM fn_notify(v_w.crm_account_id, 'TOPUP_CONFIRMED',
        jsonb_build_object('amount', v_t.amount - v_t.fee_amount, 'currency', v_t.currency_code, 'fee', v_t.fee_amount), 'TOPUP', p_topup);
    RETURN v_txn;
END $$;

-- ---------- Kampanya ----------
CREATE FUNCTION fn_campaign_create(p_advertiser BIGINT, p_title TEXT, p_currency CHAR(3), p_budget NUMERIC,
                                   p_starts TIMESTAMPTZ, p_ends TIMESTAMPTZ) RETURNS BIGINT LANGUAGE plpgsql AS $$
DECLARE v_c BIGINT; v_acc BIGINT;
BEGIN
    IF NOT EXISTS (SELECT 1 FROM crm_account WHERE crm_account_id = p_advertiser AND role = 'ADVERTISER') THEN
        RAISE EXCEPTION 'Yalnız reklamveren kampanya açabilir' USING ERRCODE = '42501';
    END IF;
    INSERT INTO campaign (advertiser_id, title, budget_amount, currency_code, status, starts_at, ends_at)
    VALUES (p_advertiser, p_title, p_budget, p_currency, 'DRAFT', p_starts, p_ends) RETURNING campaign_id INTO v_c;
    INSERT INTO account (account_code, account_type, normal_side, owner_legal_entity_id, currency_code)
    VALUES (format('ESC-C%s-%s', v_c, p_currency), 'ESCROW', 'CREDIT', fn_default_entity(), p_currency) RETURNING account_id INTO v_acc;
    INSERT INTO escrow_account (campaign_id, account_id, currency_code) VALUES (v_c, v_acc, p_currency);
    RETURN v_c;
END $$;

-- Bütçeyi cüzdandan emanete aktarır (fn_wallet_spend) ve kampanyayı aktifleştirir
CREATE FUNCTION fn_campaign_fund(p_source TEXT, p_key TEXT, p_campaign BIGINT, p_amount NUMERIC, p_actor BIGINT)
RETURNS BIGINT LANGUAGE plpgsql AS $$
DECLARE v_c RECORD; v_wallet BIGINT; v_txn BIGINT;
BEGIN
    SELECT * INTO v_c FROM campaign WHERE campaign_id = p_campaign FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'Kampanya bulunamadı' USING ERRCODE = 'P0002'; END IF;
    IF v_c.advertiser_id <> p_actor THEN RAISE EXCEPTION 'Kampanya size ait değil' USING ERRCODE = 'MG018'; END IF;
    IF v_c.status IN ('COMPLETED','CANCELLED') THEN RAISE EXCEPTION 'Kampanya kapalı' USING ERRCODE = 'MG019'; END IF;
    SELECT wallet_id INTO v_wallet FROM wallet WHERE crm_account_id = p_actor AND currency_code = v_c.currency_code;
    IF v_wallet IS NULL THEN
        RAISE EXCEPTION '% cüzdanınız yok', v_c.currency_code USING ERRCODE = 'MG001';
    END IF;
    v_txn := fn_wallet_spend(p_source, p_key, v_wallet, p_campaign, p_amount, p_actor);
    UPDATE campaign SET status = 'ACTIVE' WHERE campaign_id = p_campaign AND status IN ('DRAFT','PAUSED');
    PERFORM fn_notify(p_actor, 'CAMPAIGN_FUNDED', jsonb_build_object('title', v_c.title, 'amount', p_amount, 'currency', v_c.currency_code), 'CAMPAIGN', p_campaign);
    RETURN v_txn;
END $$;

-- Yayın ödemesi: emanet → komisyon (KDV dahil) + topluluk sahibi cüzdanı (gerekirse kur dönüşümüyle),
-- vergi satırı, komisyon faturası (boşluksuz numara) ve e-Fatura outbox kaydı.
CREATE FUNCTION fn_campaign_payout(p_source TEXT, p_key TEXT, p_campaign BIGINT, p_community BIGINT,
                                   p_gross NUMERIC, p_actor BIGINT) RETURNS BIGINT LANGUAGE plpgsql AS $$
DECLARE
    v_idem RECORD; v_c RECORD; v_e RECORD; v_cm RECORD; v_owner RECORD; v_ow RECORD; v_cr RECORD; v_tr RECORD; v_fx_id BIGINT; v_fx_rate NUMERIC;
    v_ent BIGINT := fn_default_entity(); v_now TIMESTAMPTZ := now(); v_today DATE;
    v_comm NUMERIC := 0; v_vat NUMERIC := 0; v_net_comm NUMERIC; v_share NUMERIC; v_share_local NUMERIC;
    v_txn BIGINT; v_je BIGINT; v_series RECORD; v_no BIGINT; v_inv BIGINT; v_tr_juris BIGINT;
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

    -- komisyon kuralı (FR-06) ve KDV kuralı (FR-22, KDV dahil)
    SELECT * INTO v_cr FROM commission_rule r
     WHERE r.applies_to = 'COMMUNITY_OWNER' AND r.segment = v_owner.segment AND r.valid_period @> v_today
       AND r.volume_range @> p_gross AND (r.jurisdiction_id IS NULL OR r.jurisdiction_id = v_cm.country_id)
     ORDER BY r.jurisdiction_id NULLS LAST LIMIT 1;
    IF FOUND THEN v_comm := round(p_gross * v_cr.rate, 4); END IF;
    SELECT registration_country_id INTO v_tr_juris FROM legal_entity WHERE legal_entity_id = v_ent;
    SELECT * INTO v_tr FROM tax_rule t
     WHERE t.jurisdiction_id = v_tr_juris AND t.tax_type = 'VAT' AND t.tax_class = 'LINE' AND t.valid_period @> v_today
       AND t.customer_status IN (v_owner.b2b_status, 'ANY')
     ORDER BY (t.customer_status = v_owner.b2b_status) DESC LIMIT 1;
    IF FOUND AND v_comm > 0 THEN v_vat := round(v_comm * v_tr.rate / (1 + v_tr.rate), 4); END IF;
    v_net_comm := v_comm - v_vat;
    v_share := p_gross - v_comm;

    -- topluluk sahibinin topluluk para birimindeki cüzdanı ve kur
    SELECT * INTO v_ow FROM wallet WHERE wallet_id = fn_open_wallet(v_owner.crm_account_id, v_cm.currency_code) FOR UPDATE;
    IF v_cm.currency_code <> v_c.currency_code THEN
        SELECT r.rate_id, r.rate INTO v_fx_id, v_fx_rate FROM fn_fx_rate(v_c.currency_code, v_cm.currency_code) r;
        v_share_local := round(v_share * v_fx_rate, 2);
    ELSE
        v_share_local := v_share;
    END IF;

    INSERT INTO financial_transaction (occurred_at, transaction_type, idempotency_key_id, advertiser_id, community_owner_id,
        community_id, campaign_id, owner_country_id, owner_status, place_of_supply_id, tax_point_date, billing_entity_id,
        payout_entity_id, amount, currency_code, amount_local, local_currency_code, fx_rate_id, commission_rule_id, commission_rate)
    VALUES (v_now, 'PAYOUT', v_idem.key_id, v_c.advertiser_id, v_owner.crm_account_id, p_community, p_campaign,
        v_cm.country_id, v_owner.b2b_status, v_cm.country_id, v_today, v_ent, v_ent, p_gross, v_c.currency_code,
        CASE WHEN v_fx_id IS NOT NULL THEN v_share_local END, CASE WHEN v_fx_id IS NOT NULL THEN v_cm.currency_code END,
        v_fx_id, v_cr.commission_rule_id, v_cr.rate)
    RETURNING transaction_id INTO v_txn;

    INSERT INTO journal_entry (legal_entity_id, entry_date, entry_type, description, source_transaction_id, source_transaction_at, created_by)
    VALUES (v_ent, v_today, 'PAYOUT', format('Yayın ödemesi: kampanya %s → topluluk %s', p_campaign, p_community), v_txn, v_now, p_actor)
    RETURNING journal_entry_id INTO v_je;
    PERFORM fn_line(v_je, v_e.account_id, v_c.currency_code, p_gross, 0, v_now);
    PERFORM fn_line(v_je, fn_sys_account('COMMISSION_INCOME', v_c.currency_code), v_c.currency_code, 0, v_net_comm, v_now);
    PERFORM fn_line(v_je, fn_sys_account('TAX_PAYABLE', v_c.currency_code), v_c.currency_code, 0, v_vat, v_now, NULL, v_tr.tax_rule_id);
    IF v_fx_id IS NULL THEN
        PERFORM fn_line(v_je, v_ow.available_account_id, v_c.currency_code, 0, v_share, v_now);
    ELSE
        PERFORM fn_line(v_je, fn_sys_account('FX_CLEARING', v_c.currency_code), v_c.currency_code, 0, v_share, v_now, v_fx_id);
        PERFORM fn_line(v_je, fn_sys_account('FX_CLEARING', v_cm.currency_code), v_cm.currency_code, v_share_local, 0, v_now, v_fx_id);
        PERFORM fn_line(v_je, v_ow.available_account_id, v_cm.currency_code, 0, v_share_local, v_now, v_fx_id);
    END IF;

    IF v_vat > 0 THEN
        INSERT INTO tax_line (transaction_occurred_at, transaction_id, legal_entity_id, jurisdiction_id, tax_rule_id, tax_type,
            tax_class, tax_point_date, taxable_base, rate, tax_amount, currency_code, liable_party, reason_code)
        VALUES (v_now, v_txn, v_ent, v_tr_juris, v_tr.tax_rule_id, 'VAT', 'LINE', v_today, v_net_comm, v_tr.rate, v_vat,
                v_c.currency_code, 'MAGFI', 'STANDARD');
    END IF;

    UPDATE escrow_account SET balance = balance - p_gross WHERE escrow_account_id = v_e.escrow_account_id;
    UPDATE wallet SET available_balance = available_balance + v_share_local WHERE wallet_id = v_ow.wallet_id;

    -- komisyon faturası (FR-43 boşluksuz numara) + e-Fatura outbox (FR-41, FR-67)
    IF v_comm > 0 THEN
        SELECT * INTO v_series FROM invoice_series WHERE legal_entity_id = v_ent AND document_kind = 'INVOICE' ORDER BY invoice_series_id LIMIT 1;
        v_no := fn_next_document_number(v_series.invoice_series_id);
        INSERT INTO invoice (invoice_series_id, invoice_no, invoice_number, legal_entity_id, jurisdiction_id, counterparty_id,
            document_type, direction, issue_date, currency_code, net_amount, tax_amount, gross_amount, residency_region)
        VALUES (v_series.invoice_series_id, v_no, v_series.prefix || to_char(v_today, 'YYYY') || lpad(v_no::text, 9, '0'),
            v_ent, v_tr_juris, v_owner.crm_account_id, 'INVOICE', 'ISSUED_BY_MAGFI', v_today, v_c.currency_code,
            v_net_comm, v_vat, v_comm, v_owner.residency_region)
        RETURNING invoice_id INTO v_inv;
        INSERT INTO invoice_line (invoice_id, line_no, transaction_id, transaction_occurred_at, description, net_amount, tax_amount)
        VALUES (v_inv, 1, v_txn, v_now, format('Reklam aracılık komisyonu – %s', v_c.title), v_net_comm, v_vat);
        INSERT INTO external_compliance_queue (target_system, reference_type, reference_id, payload_hash, residency_region)
        VALUES ('GIB_EFATURA', 'INVOICE', v_inv, encode(digest('INVOICE:' || v_inv, 'sha256'), 'hex'), 'TR');
    END IF;

    PERFORM fn_notify(v_owner.crm_account_id, 'PAYOUT_RECEIVED',
        jsonb_build_object('amount', v_share_local, 'currency', v_cm.currency_code, 'community', v_cm.title), 'TRANSACTION', v_txn);
    UPDATE idempotency_key SET status = 'COMPLETED', response = jsonb_build_object('transaction_id', v_txn, 'invoice_id', v_inv)
     WHERE idempotency_key_id = v_idem.key_id;
    RETURN v_txn;
END $$;

-- ---------- Çekim ----------
CREATE FUNCTION fn_withdrawal_request(p_source TEXT, p_key TEXT, p_wallet BIGINT, p_amount NUMERIC, p_iban TEXT, p_actor BIGINT)
RETURNS BIGINT LANGUAGE plpgsql AS $$
DECLARE v_idem RECORD; v_w RECORD; v_rule RECORD; v_hash TEXT; v_new BOOLEAN; v_id BIGINT; v_je BIGINT;
        v_now TIMESTAMPTZ := now(); v_ent BIGINT := fn_default_entity(); v_iban TEXT := upper(replace(p_iban, ' ', ''));
BEGIN
    SELECT * INTO v_idem FROM fn_idem_begin(p_source, p_key, encode(digest(concat_ws('|', p_wallet, p_amount, v_iban), 'sha256'), 'hex'));
    IF v_idem.key_id IS NULL THEN RETURN (v_idem.prev ->> 'withdrawal_id')::BIGINT; END IF;
    IF v_iban !~ '^[A-Z]{2}[0-9]{2}[A-Z0-9]{10,30}$' THEN RAISE EXCEPTION 'IBAN geçersiz' USING ERRCODE = '22023'; END IF;
    SELECT w.*, c.country_id INTO v_w FROM wallet w JOIN crm_account c USING (crm_account_id) WHERE w.wallet_id = p_wallet FOR UPDATE OF w;
    IF NOT FOUND THEN RAISE EXCEPTION 'Cüzdan bulunamadı' USING ERRCODE = 'P0002'; END IF;
    IF v_w.crm_account_id <> p_actor THEN RAISE EXCEPTION 'Cüzdan size ait değil' USING ERRCODE = 'MG018'; END IF;
    SELECT * INTO v_rule FROM limit_fee_rule r WHERE r.operation_type = 'WITHDRAWAL' AND r.currency_code = v_w.currency_code
       AND r.valid_period @> current_date ORDER BY r.jurisdiction_id NULLS LAST LIMIT 1;
    IF FOUND AND (p_amount < v_rule.min_amount OR (v_rule.max_amount IS NOT NULL AND p_amount > v_rule.max_amount)) THEN
        RAISE EXCEPTION 'Tutar limit dışı (% – % %)', v_rule.min_amount, v_rule.max_amount, v_w.currency_code USING ERRCODE = 'MG006';
    END IF;
    IF v_w.available_balance < p_amount THEN
        RAISE EXCEPTION 'Yetersiz bakiye' USING ERRCODE = 'MG001';
    END IF;
    v_hash := encode(digest(v_iban, 'sha256'), 'hex');
    v_new := NOT EXISTS (SELECT 1 FROM withdrawal WHERE wallet_id = p_wallet AND bank_account_hash = v_hash AND status = 'COMPLETED');
    INSERT INTO withdrawal (wallet_id, amount, currency_code, target_currency, bank_account_enc, bank_account_hash,
                            is_new_bank_account, idempotency_key_id)
    VALUES (p_wallet, p_amount, v_w.currency_code, v_w.currency_code, pgp_sym_encrypt(v_iban, fn_data_key()), v_hash, v_new, v_idem.key_id)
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

CREATE FUNCTION fn_withdrawal_complete(p_withdrawal BIGINT, p_actor BIGINT) RETURNS BIGINT LANGUAGE plpgsql AS $$
DECLARE v RECORD; v_w RECORD; v_now TIMESTAMPTZ := now(); v_ent BIGINT := fn_default_entity(); v_txn BIGINT; v_je BIGINT;
BEGIN
    SELECT * INTO v FROM withdrawal WHERE withdrawal_id = p_withdrawal FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'Çekim bulunamadı' USING ERRCODE = 'P0002'; END IF;
    SELECT * INTO v_w FROM wallet WHERE wallet_id = v.wallet_id FOR UPDATE;
    IF v_w.crm_account_id <> p_actor AND NOT EXISTS (SELECT 1 FROM crm_account WHERE crm_account_id = p_actor AND role IN ('FINANCE','PLATFORM_ADMIN')) THEN
        RAISE EXCEPTION 'Çekim size ait değil' USING ERRCODE = 'MG018';
    END IF;
    IF v.is_new_bank_account AND v.two_factor_verified_at IS NULL THEN
        RAISE EXCEPTION 'Doğrulama kodu girilmedi' USING ERRCODE = 'MG015';
    END IF;
    PERFORM fn_transition_state('WITHDRAWAL', p_withdrawal, 'PROCESSING', p_actor, 'Banka transferi başlatıldı');
    PERFORM fn_transition_state('WITHDRAWAL', p_withdrawal, 'COMPLETED', p_actor, 'Banka transferi tamamlandı (test)');
    INSERT INTO financial_transaction (occurred_at, transaction_type, idempotency_key_id, community_owner_id, withdrawal_id,
                                       amount, currency_code, payout_entity_id)
    VALUES (v_now, 'WITHDRAWAL', v.idempotency_key_id, v_w.crm_account_id, p_withdrawal, v.amount, v.currency_code, v_ent)
    RETURNING transaction_id INTO v_txn;
    INSERT INTO journal_entry (legal_entity_id, entry_date, entry_type, description, source_transaction_id, source_transaction_at, created_by)
    VALUES (v_ent, fn_entity_today(v_ent), 'WITHDRAWAL', format('Çekim #%s ödendi', p_withdrawal), v_txn, v_now, p_actor) RETURNING journal_entry_id INTO v_je;
    PERFORM fn_line(v_je, v_w.held_account_id, v.currency_code, v.amount, 0, v_now);
    PERFORM fn_line(v_je, fn_sys_account('PSP_CLEARING', v.currency_code), v.currency_code, 0, v.amount, v_now);
    UPDATE wallet SET held_balance = held_balance - v.amount WHERE wallet_id = v_w.wallet_id;
    PERFORM fn_notify(v_w.crm_account_id, 'WITHDRAWAL_STATUS', jsonb_build_object('amount', v.amount, 'currency', v.currency_code, 'status', 'COMPLETED'), 'WITHDRAWAL', p_withdrawal);
    RETURN v_txn;
END $$;

CREATE FUNCTION fn_withdrawal_cancel(p_withdrawal BIGINT, p_actor BIGINT) RETURNS VOID LANGUAGE plpgsql AS $$
DECLARE v RECORD; v_w RECORD; v_je BIGINT; v_ent BIGINT := fn_default_entity(); v_now TIMESTAMPTZ := now();
BEGIN
    SELECT * INTO v FROM withdrawal WHERE withdrawal_id = p_withdrawal FOR UPDATE;
    SELECT * INTO v_w FROM wallet WHERE wallet_id = v.wallet_id FOR UPDATE;
    IF v_w.crm_account_id <> p_actor THEN RAISE EXCEPTION 'Çekim size ait değil' USING ERRCODE = 'MG018'; END IF;
    PERFORM fn_transition_state('WITHDRAWAL', p_withdrawal, 'CANCELLED', p_actor, 'Kullanıcı iptali');
    INSERT INTO journal_entry (legal_entity_id, entry_date, entry_type, description, created_by)
    VALUES (v_ent, fn_entity_today(v_ent), 'WITHDRAWAL', format('Çekim #%s iptal, bloke çözüldü', p_withdrawal), p_actor) RETURNING journal_entry_id INTO v_je;
    PERFORM fn_line(v_je, v_w.held_account_id, v.currency_code, v.amount, 0, v_now);
    PERFORM fn_line(v_je, v_w.available_account_id, v.currency_code, 0, v.amount, v_now);
    UPDATE wallet SET held_balance = held_balance - v.amount, available_balance = available_balance + v.amount WHERE wallet_id = v_w.wallet_id;
END $$;

-- Tüm fonksiyonlar sabit search_path ile
DO $$
DECLARE f RECORD;
BEGIN
  FOR f IN SELECT p.oid::regprocedure AS sig FROM pg_proc p WHERE p.pronamespace = 'magfi'::regnamespace AND p.prokind = 'f' LOOP
    EXECUTE format('ALTER FUNCTION %s SET search_path = magfi, public', f.sig);
  END LOOP;
END $$;
GRANT EXECUTE ON ALL FUNCTIONS IN SCHEMA magfi TO magfi_app;
GRANT SELECT, INSERT ON ALL TABLES IN SCHEMA magfi TO magfi_app;
GRANT DELETE ON contact_point TO magfi_app;   -- Telegram bağlantısını yenilemek için
GRANT SELECT ON ALL TABLES IN SCHEMA magfi TO magfi_auditor, magfi_reporting;
