-- =====================================================================
-- 530 · Telegram ile giriş anahtarları veritabanında (FR-63, NFR-09)
--   Anahtar, giriş sayfasını açan sürecin belleğindeydi; bot ise yalnız lider süreçte çalışır (app/guard.py). Birden
--   çok işçiyle sayfayı lider olmayan süreç açtığında bot anahtarı bulamıyor, giriş tamamlanmıyordu.
--   Yalnız anahtarın SHA-256 özeti tutulur (auth_session gibi). Anahtar 5 dakika geçerli ve tek kullanımlıktır.
-- =====================================================================
SET search_path = magfi, public;

CREATE TABLE telegram_login_token (
    token_hash              CHAR(64)    PRIMARY KEY,            -- SHA-256 hex
    created_at              TIMESTAMPTZ NOT NULL DEFAULT now(),
    expires_at              TIMESTAMPTZ NOT NULL,
    auth_identity_id        BIGINT      REFERENCES auth_identity(auth_identity_id),   -- botta onaylayan kimlik
    approved_at             TIMESTAMPTZ,
    CONSTRAINT telegram_login_token_expiry CHECK (expires_at > created_at),
    CONSTRAINT telegram_login_token_approval CHECK ((approved_at IS NULL) = (auth_identity_id IS NULL))
);
CREATE INDEX telegram_login_token_expiry_ix ON telegram_login_token (expires_at);

-- Tarayıcı giriş sayfasını açar: yeni anahtar üretilir, süresi dolanlar silinir.
CREATE FUNCTION fn_telegram_login_start() RETURNS TEXT LANGUAGE plpgsql SET search_path = magfi, public AS $$
DECLARE v_token TEXT := encode(gen_random_bytes(16), 'hex');
BEGIN
    DELETE FROM telegram_login_token WHERE expires_at <= now();
    INSERT INTO telegram_login_token (token_hash, expires_at)
    VALUES (encode(digest(v_token, 'sha256'), 'hex'), now() + INTERVAL '5 minutes');
    RETURN v_token;
END $$;

-- Kullanıcı botta Başlat'a basar. APPROVED | EXPIRED | NOT_LINKED. Onaylanmış anahtar başka hesaba geçirilemez.
CREATE FUNCTION fn_telegram_login_approve(p_token TEXT, p_tg_user_id TEXT) RETURNS TEXT
LANGUAGE plpgsql SET search_path = magfi, public AS $$
DECLARE t telegram_login_token; v_identity BIGINT;
BEGIN
    SELECT * INTO t FROM telegram_login_token
     WHERE token_hash = encode(digest(p_token, 'sha256'), 'hex') AND expires_at > now() FOR UPDATE;
    IF NOT FOUND THEN RETURN 'EXPIRED'; END IF;
    SELECT auth_identity_id INTO v_identity FROM auth_identity
     WHERE provider = 'TELEGRAM' AND provider_user_id = p_tg_user_id AND is_active;
    IF NOT FOUND THEN RETURN 'NOT_LINKED'; END IF;
    IF t.approved_at IS NOT NULL THEN
        RETURN CASE WHEN t.auth_identity_id = v_identity THEN 'APPROVED' ELSE 'EXPIRED' END;
    END IF;
    UPDATE telegram_login_token SET auth_identity_id = v_identity, approved_at = now() WHERE token_hash = t.token_hash;
    RETURN 'APPROVED';
END $$;

-- Tarayıcı durumu sorar. APPROVED anahtarı tüketir (satır silinir), bu yüzden yalnız bir kez döner.
CREATE FUNCTION fn_telegram_login_claim(p_token TEXT, OUT status TEXT, OUT account_id BIGINT, OUT identity_id BIGINT)
LANGUAGE plpgsql SET search_path = magfi, public AS $$
DECLARE v_hash TEXT := encode(digest(p_token, 'sha256'), 'hex');
BEGIN
    DELETE FROM telegram_login_token t WHERE t.token_hash = v_hash AND t.approved_at IS NOT NULL AND t.expires_at > now()
    RETURNING t.auth_identity_id INTO identity_id;
    IF FOUND THEN
        -- Onaydan sonra bağlantı kapatılmış olabilir (ör. anonimleştirme)
        SELECT a.crm_account_id INTO account_id FROM auth_identity a WHERE a.auth_identity_id = identity_id AND a.is_active;
        status := CASE WHEN FOUND THEN 'APPROVED' ELSE 'EXPIRED' END;
    ELSIF EXISTS (SELECT 1 FROM telegram_login_token t WHERE t.token_hash = v_hash AND t.expires_at > now()) THEN
        status := 'PENDING';
    ELSE
        status := 'EXPIRED';
    END IF;
END $$;

GRANT SELECT, INSERT, UPDATE, DELETE ON telegram_login_token TO magfi_app;
GRANT EXECUTE ON FUNCTION fn_telegram_login_start(), fn_telegram_login_approve(TEXT, TEXT),
                          fn_telegram_login_claim(TEXT) TO magfi_app;
