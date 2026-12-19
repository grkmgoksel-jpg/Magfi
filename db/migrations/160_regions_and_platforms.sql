-- =====================================================================
-- 160 · Ülkeye ve platforma bağlı sabitler tabloya taşındı (S8: yeni ülke/platform yalnız veriyle eklenir)
--   · data_region          : kişisel verinin saklandığı bölge (DR-22); eskiden 5 tabloda sabit CHECK listesiydi
--   · bank_account_format  : çekim hesabının biçimi (IBAN, CLABE, …); eskiden fonksiyonda yalnız IBAN vardı
--   · platform             : topluluğun bulunduğu uygulama; eskiden yalnız Telegram vardı
-- =====================================================================
SET search_path = magfi, public;

INSERT INTO error_code (sqlstate, name, category, http_status, is_retryable, message_tr, message_en) VALUES
 ('MG028','BANK_ACCOUNT_INVALID','VALIDATION',422,FALSE,'Banka hesap numarası geçersiz; ülkenizin hesap biçimini kontrol edin.','Bank account number does not match the format used in your country.'),
 ('MG029','POST_URL_INVALID','VALIDATION',422,FALSE,'Gönderi bağlantısı bu topluluğun platformuna uymuyor.','The post link does not match the community''s platform.')
ON CONFLICT (sqlstate) DO NOTHING;

-- ---------- Veri bölgesi ----------
CREATE TABLE data_region (
    region_code TEXT PRIMARY KEY CHECK (region_code ~ '^[A-Z]{2,8}$'),
    name        TEXT NOT NULL
);
INSERT INTO data_region VALUES ('TR','Türkiye'), ('BR','Brezilya'), ('EU','Avrupa Birliği'), ('KZ','Kazakistan'), ('SA','Suudi Arabistan');

-- Sabit listeli CHECK'lerin yerini yabancı anahtar alır (tabloları adıyla değil sütunuyla bulur, biri atlanmasın).
DO $$ DECLARE r RECORD; BEGIN
    FOR r IN SELECT c.conrelid::regclass AS tbl, c.conname FROM pg_constraint c
              WHERE c.contype = 'c' AND c.connamespace = 'magfi'::regnamespace
                AND pg_get_constraintdef(c.oid) LIKE '%residency_region%' LOOP
        EXECUTE format('ALTER TABLE %s DROP CONSTRAINT %I', r.tbl, r.conname);
        EXECUTE format('ALTER TABLE %s ADD FOREIGN KEY (residency_region) REFERENCES data_region(region_code)', r.tbl);
    END LOOP;
END $$;

-- ---------- Banka hesabı biçimi ----------
CREATE TABLE bank_account_format (
    format_code     TEXT PRIMARY KEY,
    pattern         TEXT NOT NULL,                  -- boşluk ve tire atılmış, büyük harfli numaraya uygulanır
    check_method    TEXT NOT NULL DEFAULT 'NONE' CHECK (check_method IN ('NONE','CLABE_MOD10')),
    example         TEXT NOT NULL,
    description     TEXT NOT NULL
);
INSERT INTO bank_account_format VALUES
 ('IBAN',  '^[A-Z]{2}[0-9]{2}[A-Z0-9]{10,30}$', 'NONE', 'TR00 0000 0000 0000 0000 0000 00', 'Uluslararası banka hesap numarası'),
 ('CLABE', '^[0-9]{18}$', 'CLABE_MOD10', '000 000 00000000000 0', 'Meksika banka hesap numarası, 18 hane');

ALTER TABLE jurisdiction
    ADD COLUMN residency_region    TEXT REFERENCES data_region(region_code),
    ADD COLUMN bank_account_format TEXT NOT NULL DEFAULT 'IBAN' REFERENCES bank_account_format(format_code);
UPDATE jurisdiction SET residency_region = CASE iso_country_code WHEN 'RO' THEN 'EU' ELSE iso_country_code END
 WHERE level = 'COUNTRY';
ALTER TABLE jurisdiction ADD CONSTRAINT jurisdiction_country_has_region CHECK (level <> 'COUNTRY' OR residency_region IS NOT NULL);

CREATE FUNCTION fn_bank_account_ok(p_country BIGINT, p_number TEXT) RETURNS BOOLEAN
LANGUAGE plpgsql STABLE SET search_path = magfi, public AS $$
DECLARE f RECORD; v_sum INTEGER := 0;
BEGIN
    SELECT b.* INTO f FROM jurisdiction j JOIN bank_account_format b ON b.format_code = j.bank_account_format
     WHERE j.jurisdiction_id = p_country;
    IF NOT FOUND OR p_number IS NULL OR p_number !~ f.pattern THEN RETURN FALSE; END IF;
    IF f.check_method = 'CLABE_MOD10' THEN   -- ilk 17 hane × 3,7,1,…; çarpımların son haneleri toplanır
        FOR i IN 1..17 LOOP
            v_sum := v_sum + (substr(p_number, i, 1)::int * (ARRAY[3,7,1])[(i - 1) % 3 + 1]) % 10;
        END LOOP;
        RETURN (10 - v_sum % 10) % 10 = substr(p_number, 18, 1)::int;
    END IF;
    RETURN TRUE;
END $$;

-- ---------- Platform ----------
CREATE TABLE platform (
    platform_code           TEXT PRIMARY KEY CHECK (platform_code ~ '^[A-Z]+$'),
    name                    TEXT NOT NULL,
    ownership_check         TEXT NOT NULL CHECK (ownership_check IN ('BOT','CODE')),  -- BOT: otomatik, CODE: kod + elle onay
    external_id_pattern     TEXT NOT NULL,
    community_url_pattern   TEXT,               -- doluysa topluluk bağlantıyla eklenir; 1. grup = external_id
    community_url_example   TEXT,
    post_url_pattern        TEXT NOT NULL,      -- {id} yerine topluluğun external_id'si konur
    post_url_example        TEXT NOT NULL,
    is_active               BOOLEAN NOT NULL DEFAULT TRUE
);
INSERT INTO platform (platform_code, name, ownership_check, external_id_pattern, post_url_pattern, post_url_example) VALUES
 ('TELEGRAM', 'Telegram', 'BOT', '^-?[0-9]+$', '^https://t\.me/[^\s]+$', 'https://t.me/kanal/123');

ALTER TABLE community DROP CONSTRAINT community_telegram_chat_id_key;
ALTER TABLE community RENAME COLUMN telegram_chat_id TO external_id;
ALTER TABLE community ALTER COLUMN external_id TYPE TEXT USING external_id::text;
ALTER TABLE community ADD COLUMN platform_code TEXT NOT NULL DEFAULT 'TELEGRAM' REFERENCES platform(platform_code),
                      ADD CONSTRAINT community_external_uq UNIQUE (platform_code, external_id);

ALTER TABLE ad_offer DROP CONSTRAINT ad_offer_post_url_check,
                     ADD CONSTRAINT ad_offer_post_url_check CHECK (post_url IS NULL OR post_url ~ '^https://[^\s]+$');

CREATE FUNCTION fn_post_url_ok(p_community BIGINT, p_url TEXT) RETURNS BOOLEAN
LANGUAGE sql STABLE SET search_path = magfi, public AS $$
    SELECT COALESCE((SELECT p_url ~ replace(p.post_url_pattern, '{id}', c.external_id)
                       FROM community c JOIN platform p USING (platform_code) WHERE c.community_id = p_community), FALSE);
$$;

GRANT SELECT ON data_region, bank_account_format, platform TO magfi_app, magfi_auditor, magfi_reporting;
GRANT EXECUTE ON FUNCTION fn_bank_account_ok(BIGINT, TEXT), fn_post_url_ok(BIGINT, TEXT) TO magfi_app;

-- ---------- Bu tabloları kullanan fonksiyonlar ----------
-- Gövdeler 110 ve 140 ile aynıdır; yalnız bölge, hesap biçimi ve gönderi bağlantısı tablodan okunur.
CREATE OR REPLACE FUNCTION fn_register_user(p_role TEXT, p_username TEXT, p_password TEXT, p_display_name TEXT,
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
    SELECT * INTO v_country FROM jurisdiction WHERE iso_country_code = p_country_iso AND level = 'COUNTRY' AND is_active;
    IF NOT FOUND THEN RAISE EXCEPTION 'Ülke bulunamadı: %', p_country_iso USING ERRCODE = 'P0002'; END IF;

    INSERT INTO crm_account (role, party_type, b2b_status, country_id, tax_residence_country_id, residency_region, display_name)
    VALUES (p_role, CASE WHEN p_b2b = 'B2B' THEN 'COMPANY' ELSE 'INDIVIDUAL' END, p_b2b,
            v_country.jurisdiction_id, v_country.jurisdiction_id,
            v_country.residency_region, p_display_name)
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

-- Parametre adı değiştiği için CREATE OR REPLACE yetmez.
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

CREATE OR REPLACE FUNCTION fn_offer_publish(p_offer BIGINT, p_post_url TEXT, p_actor BIGINT)
RETURNS VOID LANGUAGE plpgsql SET search_path = magfi, public AS $$
DECLARE v RECORD;
BEGIN
    SELECT o.*, cm.owner_id, cm.title AS community, c.advertiser_id, c.title AS campaign
      INTO v FROM ad_offer o JOIN community cm USING (community_id) JOIN campaign c USING (campaign_id)
     WHERE o.offer_id = p_offer FOR UPDATE OF o;
    IF NOT FOUND OR v.owner_id <> p_actor THEN RAISE EXCEPTION 'Teklif size ait değil' USING ERRCODE = 'MG018'; END IF;
    IF v.status <> 'ACCEPTED' THEN RAISE EXCEPTION 'Teklif kabul edilmiş değil' USING ERRCODE = 'MG020'; END IF;
    IF NOT fn_post_url_ok(v.community_id, trim(p_post_url)) THEN
        RAISE EXCEPTION 'Gönderi bağlantısı bu topluluğa ait değil' USING ERRCODE = 'MG029';
    END IF;
    UPDATE ad_offer SET status = 'PUBLISHED', post_url = trim(p_post_url), published_at = now() WHERE offer_id = p_offer;
    PERFORM fn_notify(v.advertiser_id, 'OFFER_PUBLISHED',
        jsonb_build_object('community', v.community, 'campaign', v.campaign, 'url', trim(p_post_url)), 'AD_OFFER', p_offer);
END $$;
