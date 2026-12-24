-- =====================================================================
-- 535 · Telegram ile girişte onay adımı (FR-63)
--   Botta Başlat'a basmak girişi onaylamaya yetiyordu: saldırgan kendi giriş bağlantısını başkasına gönderip onun
--   hesabına girebilirdi. Artık Başlat yalnız soruyu açar (fn_telegram_login_ask); girişi Onayla düğmesi onaylar,
--   Reddet anahtarı geçersiz kılar.
--   · Anahtar, soruyu ilk açan bağlı hesaba bağlanır; kararı yalnız o hesap verir.
--   · İsteğin IP'si ve tarayıcısı onay sorusunda gösterilir. Kişisel veridir: karar verilince boşaltılır, süresi dolan
--     anahtarla birlikte silinir.
-- =====================================================================
SET search_path = magfi, public;

ALTER TABLE telegram_login_token
    ADD COLUMN client_ip         INET,
    ADD COLUMN client_label      TEXT CHECK (length(client_label) <= 60),   -- "Chrome · Windows"; ham tarayıcı bilgisi değil
    ADD COLUMN asked_identity_id BIGINT REFERENCES auth_identity(auth_identity_id),   -- onay sorusu sorulan kimlik
    ADD COLUMN rejected_at       TIMESTAMPTZ,
    ADD CONSTRAINT telegram_login_token_decision CHECK (approved_at IS NULL OR rejected_at IS NULL);

-- Tarayıcı giriş sayfasını açar: yeni anahtar üretilir, süresi dolanlar silinir.
DROP FUNCTION fn_telegram_login_start();
CREATE FUNCTION fn_telegram_login_start(p_ip INET DEFAULT NULL, p_client TEXT DEFAULT NULL) RETURNS TEXT
LANGUAGE plpgsql SET search_path = magfi, public AS $$
DECLARE v_token TEXT := encode(gen_random_bytes(16), 'hex');
BEGIN
    DELETE FROM telegram_login_token WHERE expires_at <= now();
    INSERT INTO telegram_login_token (token_hash, expires_at, client_ip, client_label)
    VALUES (encode(digest(v_token, 'sha256'), 'hex'), now() + INTERVAL '5 minutes', p_ip, left(p_client, 60));
    RETURN v_token;
END $$;

-- Kullanıcı botta Başlat'a basar: ASK (soru gösterilir) | EXPIRED | NOT_LINKED. Girişi onaylamaz.
CREATE FUNCTION fn_telegram_login_ask(p_token TEXT, p_tg_user_id TEXT,
                                      OUT status TEXT, OUT requested_at TIMESTAMPTZ, OUT client_ip TEXT, OUT client_label TEXT)
LANGUAGE plpgsql SET search_path = magfi, public AS $$
DECLARE t telegram_login_token; v_identity BIGINT;
BEGIN
    SELECT * INTO t FROM telegram_login_token x
     WHERE x.token_hash = encode(digest(p_token, 'sha256'), 'hex') AND x.expires_at > now() FOR UPDATE;
    IF NOT FOUND OR t.approved_at IS NOT NULL OR t.rejected_at IS NOT NULL THEN status := 'EXPIRED'; RETURN; END IF;
    SELECT a.auth_identity_id INTO v_identity FROM auth_identity a
     WHERE a.provider = 'TELEGRAM' AND a.provider_user_id = p_tg_user_id AND a.is_active;
    IF NOT FOUND THEN status := 'NOT_LINKED'; RETURN; END IF;
    IF t.asked_identity_id IS NOT NULL AND t.asked_identity_id <> v_identity THEN status := 'EXPIRED'; RETURN; END IF;
    UPDATE telegram_login_token x SET asked_identity_id = v_identity WHERE x.token_hash = t.token_hash;
    status := 'ASK'; requested_at := t.created_at; client_ip := host(t.client_ip); client_label := t.client_label;
END $$;

-- Onayla düğmesi. APPROVED | EXPIRED | NOT_LINKED. Yalnız sorunun sorulduğu hesap onaylar; karar değiştirilemez.
CREATE OR REPLACE FUNCTION fn_telegram_login_approve(p_token TEXT, p_tg_user_id TEXT) RETURNS TEXT
LANGUAGE plpgsql SET search_path = magfi, public AS $$
DECLARE t telegram_login_token; v_identity BIGINT;
BEGIN
    SELECT * INTO t FROM telegram_login_token
     WHERE token_hash = encode(digest(p_token, 'sha256'), 'hex') AND expires_at > now() FOR UPDATE;
    IF NOT FOUND OR t.rejected_at IS NOT NULL THEN RETURN 'EXPIRED'; END IF;
    SELECT auth_identity_id INTO v_identity FROM auth_identity
     WHERE provider = 'TELEGRAM' AND provider_user_id = p_tg_user_id AND is_active;
    IF NOT FOUND THEN RETURN 'NOT_LINKED'; END IF;
    IF t.asked_identity_id IS DISTINCT FROM v_identity THEN RETURN 'EXPIRED'; END IF;
    IF t.approved_at IS NULL THEN
        UPDATE telegram_login_token SET auth_identity_id = v_identity, approved_at = now(), client_ip = NULL, client_label = NULL
         WHERE token_hash = t.token_hash;
    END IF;
    RETURN 'APPROVED';
END $$;

-- Reddet düğmesi. REJECTED | EXPIRED (süresi dolmuş, onaylanmış ya da başka hesaba sorulmuş) | NOT_LINKED.
CREATE FUNCTION fn_telegram_login_reject(p_token TEXT, p_tg_user_id TEXT) RETURNS TEXT
LANGUAGE plpgsql SET search_path = magfi, public AS $$
DECLARE t telegram_login_token; v_identity BIGINT;
BEGIN
    SELECT * INTO t FROM telegram_login_token
     WHERE token_hash = encode(digest(p_token, 'sha256'), 'hex') AND expires_at > now() FOR UPDATE;
    IF NOT FOUND OR t.approved_at IS NOT NULL THEN RETURN 'EXPIRED'; END IF;
    SELECT auth_identity_id INTO v_identity FROM auth_identity
     WHERE provider = 'TELEGRAM' AND provider_user_id = p_tg_user_id AND is_active;
    IF NOT FOUND THEN RETURN 'NOT_LINKED'; END IF;
    IF t.asked_identity_id IS DISTINCT FROM v_identity THEN RETURN 'EXPIRED'; END IF;
    UPDATE telegram_login_token SET rejected_at = COALESCE(rejected_at, now()), client_ip = NULL, client_label = NULL
     WHERE token_hash = t.token_hash;
    RETURN 'REJECTED';
END $$;

-- Tarayıcı durumu sorar: PENDING | APPROVED | REJECTED | EXPIRED. APPROVED anahtarı tüketir (satır silinir), bu yüzden
-- yalnız bir kez döner. Süresi dolan anahtar da burada silinir.
CREATE OR REPLACE FUNCTION fn_telegram_login_claim(p_token TEXT, OUT status TEXT, OUT account_id BIGINT, OUT identity_id BIGINT)
LANGUAGE plpgsql SET search_path = magfi, public AS $$
DECLARE v_hash TEXT := encode(digest(p_token, 'sha256'), 'hex'); v_rejected TIMESTAMPTZ;
BEGIN
    DELETE FROM telegram_login_token t WHERE t.token_hash = v_hash AND t.expires_at <= now();
    DELETE FROM telegram_login_token t WHERE t.token_hash = v_hash AND t.approved_at IS NOT NULL
    RETURNING t.auth_identity_id INTO identity_id;
    IF FOUND THEN
        -- Onaydan sonra bağlantı kapatılmış olabilir (ör. anonimleştirme)
        SELECT a.crm_account_id INTO account_id FROM auth_identity a WHERE a.auth_identity_id = identity_id AND a.is_active;
        status := CASE WHEN FOUND THEN 'APPROVED' ELSE 'EXPIRED' END;
        RETURN;
    END IF;
    SELECT t.rejected_at INTO v_rejected FROM telegram_login_token t WHERE t.token_hash = v_hash;
    status := CASE WHEN NOT FOUND THEN 'EXPIRED' WHEN v_rejected IS NOT NULL THEN 'REJECTED' ELSE 'PENDING' END;
END $$;

GRANT EXECUTE ON FUNCTION fn_telegram_login_start(INET, TEXT), fn_telegram_login_ask(TEXT, TEXT),
                          fn_telegram_login_reject(TEXT, TEXT) TO magfi_app;
