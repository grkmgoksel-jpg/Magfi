-- =====================================================================
-- 180 · WhatsApp kanalları ve kodla sahiplik doğrulaması
--   WhatsApp'ta yöneticiliği bot ile sorgulamanın resmî yolu yoktur. Topluluk sahibi tek kullanımlık kodu kanal
--   açıklamasına yazar, finans/yönetici kanala bakıp onaylar. Onaylanana kadar topluluk pasiftir: vitrine çıkamaz,
--   teklif ve ödeme alamaz (mevcut fonksiyonların hepsi is_active'e bakar).
--   Yalnız KANALLAR eklenir: grup mesajlarının herkese açık bağlantısı olmadığı için yayın denetlenemez.
-- =====================================================================
SET search_path = magfi, public;

INSERT INTO error_code (sqlstate, name, category, http_status, is_retryable, message_tr, message_en) VALUES
 ('MG030','COMMUNITY_TAKEN','BUSINESS',409,FALSE,'Bu topluluk zaten kayıtlı veya doğrulama bekliyor.','This community is already registered or awaiting verification.'),
 ('MG031','COMMUNITY_NOT_PENDING','BUSINESS',409,FALSE,'Bu topluluk doğrulama beklemiyor (sayfayı yenileyin).','This community is not awaiting verification.'),
 ('MG032','COMMUNITY_LINK_INVALID','VALIDATION',422,FALSE,'Topluluk bağlantısı veya numarası bu platformun biçimine uymuyor.','The community link or ID does not match the platform format.')
ON CONFLICT (sqlstate) DO NOTHING;

INSERT INTO platform (platform_code, name, ownership_check, external_id_pattern, community_url_pattern, community_url_example,
                      post_url_pattern, post_url_example) VALUES
 ('WHATSAPP', 'WhatsApp', 'CODE', '^[A-Za-z0-9_-]{10,64}$',
  '^https://(?:www\.)?whatsapp\.com/channel/([A-Za-z0-9_-]+)/?(?:\?.*)?$', 'https://whatsapp.com/channel/0029Va…',
  '^https://(www\.)?whatsapp\.com/channel/{id}/[0-9]+/?$', 'https://whatsapp.com/channel/{id}/123');

ALTER TABLE community
    ADD COLUMN verification_status TEXT NOT NULL DEFAULT 'VERIFIED' CHECK (verification_status IN ('PENDING','VERIFIED','REJECTED')),
    ADD COLUMN verification_code   TEXT,
    ADD COLUMN requested_at        TIMESTAMPTZ NOT NULL DEFAULT now(),
    ADD COLUMN reviewed_by         BIGINT REFERENCES crm_account(crm_account_id),
    ADD COLUMN reviewed_at         TIMESTAMPTZ,
    ADD COLUMN review_note         TEXT,
    ADD CONSTRAINT community_active_needs_verified CHECK (verification_status = 'VERIFIED' OR (NOT is_active AND NOT is_listed)),
    ADD CONSTRAINT community_pending_has_code      CHECK (verification_status <> 'PENDING' OR verification_code IS NOT NULL);

-- Doğrulanmamış başvuru, kanalın gerçek sahibini engellememeli: teklik yalnız doğrulanmışlarda ve kişinin kendi başvurularında.
ALTER TABLE community DROP CONSTRAINT community_external_uq;
CREATE UNIQUE INDEX community_verified_uq ON community (platform_code, external_id) WHERE verification_status = 'VERIFIED';
CREATE UNIQUE INDEX community_pending_uq  ON community (owner_id, platform_code, external_id) WHERE verification_status = 'PENDING';

ALTER TABLE notification DROP CONSTRAINT notification_template_code_check;
ALTER TABLE notification ADD CONSTRAINT notification_template_code_check CHECK (template_code IN (
    'OTP_WITHDRAWAL','OTP_CONTACT_VERIFY','WITHDRAWAL_STATUS','CHARGEBACK_NOTICE','WHT_CERT_OVERDUE',
    'RESIDENCY_EXPIRING','REGISTRATION_DEADLINE','PERIOD_CLOSE_REMINDER','EXPORT_READY',
    'TOPUP_CONFIRMED','CAMPAIGN_FUNDED','PAYOUT_RECEIVED','TELEGRAM_LINKED','WELCOME',
    'OFFER_RECEIVED','OFFER_ACCEPTED','OFFER_REJECTED','OFFER_CANCELLED','OFFER_PUBLISHED',
    'COMMUNITY_APPROVED','COMMUNITY_REJECTED'));

-- p_ref: platform bağlantıyla ekleniyorsa kanal bağlantısı, değilse numara (Telegram chat id).
-- BOT platformlarında sahipliği uygulama, çağırmadan önce bot ile doğrular.
CREATE FUNCTION fn_community_add(p_platform TEXT, p_ref TEXT, p_title TEXT, p_actor BIGINT) RETURNS BIGINT
LANGUAGE plpgsql SET search_path = magfi, public AS $$
DECLARE p RECORD; a RECORD; v_ext TEXT; v_id BIGINT;
BEGIN
    SELECT * INTO p FROM platform WHERE platform_code = p_platform AND is_active;
    IF NOT FOUND THEN RAISE EXCEPTION 'Platform bulunamadı' USING ERRCODE = 'P0002'; END IF;
    SELECT c.*, j.reporting_currency AS country_currency INTO a FROM crm_account c JOIN jurisdiction j ON j.jurisdiction_id = c.country_id
     WHERE c.crm_account_id = p_actor AND c.role = 'COMMUNITY_OWNER';
    IF NOT FOUND THEN RAISE EXCEPTION 'Yalnız topluluk sahibi ekleyebilir' USING ERRCODE = '42501'; END IF;
    IF NULLIF(trim(p_title), '') IS NULL THEN RAISE EXCEPTION 'Topluluk adı zorunludur' USING ERRCODE = '22023'; END IF;
    v_ext := CASE WHEN p.community_url_pattern IS NULL THEN trim(p_ref) ELSE substring(trim(p_ref) FROM p.community_url_pattern) END;
    IF v_ext IS NULL OR v_ext !~ p.external_id_pattern THEN
        RAISE EXCEPTION 'Topluluk bağlantısı geçersiz' USING ERRCODE = 'MG032';
    END IF;
    IF EXISTS (SELECT 1 FROM community WHERE platform_code = p_platform AND external_id = v_ext
                AND (verification_status = 'VERIFIED' OR (verification_status = 'PENDING' AND owner_id = p_actor))) THEN
        RAISE EXCEPTION 'Topluluk zaten kayıtlı' USING ERRCODE = 'MG030';
    END IF;
    INSERT INTO community (owner_id, platform_code, external_id, title, country_id, currency_code, is_active,
                           verification_status, verification_code)
    VALUES (p_actor, p_platform, v_ext, trim(p_title), a.country_id, a.country_currency, p.ownership_check = 'BOT',
            CASE p.ownership_check WHEN 'BOT' THEN 'VERIFIED' ELSE 'PENDING' END,
            CASE p.ownership_check WHEN 'CODE' THEN 'MAGFI-' || upper(encode(gen_random_bytes(4), 'hex')) END)
    RETURNING community_id INTO v_id;
    RETURN v_id;
END $$;

CREATE FUNCTION fn_community_review(p_community BIGINT, p_approve BOOLEAN, p_note TEXT, p_actor BIGINT) RETURNS VOID
LANGUAGE plpgsql SET search_path = magfi, public AS $$
DECLARE v RECORD;
BEGIN
    IF NOT fn_is_finance(p_actor) THEN RAISE EXCEPTION 'Topluluk onaylama yetkisi yok' USING ERRCODE = '42501'; END IF;
    SELECT * INTO v FROM community WHERE community_id = p_community FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'Topluluk bulunamadı' USING ERRCODE = 'P0002'; END IF;
    IF v.verification_status <> 'PENDING' THEN RAISE EXCEPTION 'Doğrulama beklemiyor' USING ERRCODE = 'MG031'; END IF;
    IF NOT p_approve AND NULLIF(trim(p_note), '') IS NULL THEN
        RAISE EXCEPTION 'Ret gerekçesi zorunludur' USING ERRCODE = '22023';
    END IF;
    IF p_approve AND EXISTS (SELECT 1 FROM community WHERE platform_code = v.platform_code AND external_id = v.external_id
                              AND verification_status = 'VERIFIED') THEN
        RAISE EXCEPTION 'Başka hesapta doğrulanmış' USING ERRCODE = 'MG030';
    END IF;
    UPDATE community SET verification_status = CASE WHEN p_approve THEN 'VERIFIED' ELSE 'REJECTED' END, is_active = p_approve,
           reviewed_by = p_actor, reviewed_at = now(), review_note = NULLIF(trim(p_note), '')
     WHERE community_id = p_community;
    PERFORM fn_notify(v.owner_id, CASE WHEN p_approve THEN 'COMMUNITY_APPROVED' ELSE 'COMMUNITY_REJECTED' END,
        jsonb_build_object('community', v.title, 'reason', trim(p_note)), 'COMMUNITY', p_community);
END $$;

GRANT EXECUTE ON FUNCTION fn_community_add(TEXT, TEXT, TEXT, BIGINT), fn_community_review(BIGINT, BOOLEAN, TEXT, BIGINT) TO magfi_app;
