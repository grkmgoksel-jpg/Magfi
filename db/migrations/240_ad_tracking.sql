-- =====================================================================
-- 240 · Reklam tıklama takibi ve gönderinin bot tarafından doğrulanması
--   Her teklifin kendine özgü bir takip kodu vardır; topluluk sahibi reklamı Magfi'nin verdiği
--   /r/<kod> bağlantısıyla paylaşır. Bağlantıya tıklayan reklamverenin sitesine yönlenir, tıklama sayılır.
--   Kişisel veri tutulmaz: ziyaretçi yalnız günlük değişen tuzlu bir özetle (visitor_hash) ayırt edilir.
--   Telegram botu yönetici olduğu sohbette takip bağlantılı gönderiyi görünce teklifi kendiliğinden
--   "yayınlandı" yapar ve gönderiyi doğrulanmış işaretler (post_verified_at).
-- =====================================================================
SET search_path = magfi, public;

ALTER TABLE ad_offer
    ADD COLUMN tracking_token TEXT NOT NULL DEFAULT encode(gen_random_bytes(9), 'hex')
        CHECK (tracking_token ~ '^[0-9a-f]{18}$'),
    ADD COLUMN post_verified_at TIMESTAMPTZ;
CREATE UNIQUE INDEX ad_offer_tracking_uq ON ad_offer (tracking_token);

CREATE TABLE ad_click (
    click_id     BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    offer_id     BIGINT      NOT NULL REFERENCES ad_offer (offer_id),
    clicked_at   TIMESTAMPTZ NOT NULL DEFAULT now(),
    visitor_hash TEXT        NOT NULL CHECK (visitor_hash ~ '^[0-9a-f]{64}$')   -- sha256(gün, IP, tarayıcı, gizli anahtar)
);
CREATE INDEX ad_click_offer_idx ON ad_click (offer_id, clicked_at);
COMMENT ON TABLE ad_click IS 'Takip bağlantısı tıklamaları; IP veya tarayıcı bilgisi saklanmaz, yalnız günlük tuzlu özet';
GRANT SELECT, INSERT ON ad_click TO magfi_app;
GRANT SELECT ON ad_click TO magfi_auditor, magfi_reporting;

-- Tıklama: hedef adresi döndürür (yoksa NULL → 404). Yalnız yayınlanmış/ödenmiş teklifin tıklaması sayılır.
CREATE FUNCTION fn_ad_click(p_token TEXT, p_visitor_hash TEXT, p_count BOOLEAN DEFAULT TRUE)
RETURNS TEXT LANGUAGE plpgsql SET search_path = magfi, public AS $$
DECLARE v RECORD;
BEGIN
    SELECT o.offer_id, o.status, c.ad_url INTO v
      FROM ad_offer o JOIN campaign c USING (campaign_id) WHERE o.tracking_token = p_token;
    IF NOT FOUND OR v.ad_url IS NULL THEN
        RETURN NULL;
    END IF;
    IF p_count AND v.status IN ('PUBLISHED', 'PAID') THEN
        INSERT INTO ad_click (offer_id, visitor_hash) VALUES (v.offer_id, p_visitor_hash);
    END IF;
    RETURN v.ad_url;
END $$;

-- Bot bir gönderide takip bağlantısı gördü: gönderi teklifin topluluğundaysa (Telegram sohbet kimliği eşleşir)
-- kabul edilmiş teklif yayınlandı olur; zaten yayınlanmışsa yalnız doğrulandı işaretlenir.
-- Başka sohbette paylaşılan bağlantı teklifi değiştirmez (NULL döner).
CREATE FUNCTION fn_offer_seen_post(p_token TEXT, p_chat_id TEXT, p_chat_username TEXT, p_message_id BIGINT)
RETURNS BIGINT LANGUAGE plpgsql SET search_path = magfi, public AS $$
DECLARE v RECORD; v_url TEXT;
BEGIN
    SELECT o.offer_id, o.status, o.post_verified_at, cm.owner_id INTO v
      FROM ad_offer o JOIN community cm USING (community_id)
     WHERE o.tracking_token = p_token AND cm.platform_code = 'TELEGRAM' AND cm.external_id = p_chat_id
       FOR UPDATE OF o;
    IF NOT FOUND THEN
        RETURN NULL;
    END IF;
    v_url := CASE WHEN COALESCE(p_chat_username, '') <> '' THEN 'https://t.me/' || p_chat_username || '/' || p_message_id
                  ELSE 'https://t.me/c/' || regexp_replace(p_chat_id, '^-100', '') || '/' || p_message_id END;
    IF v.status = 'ACCEPTED' THEN
        PERFORM fn_offer_publish(v.offer_id, v_url, v.owner_id);
    ELSIF v.status NOT IN ('PUBLISHED', 'PAID') OR v.post_verified_at IS NOT NULL THEN
        RETURN v.offer_id;   -- bekleyen/iptal teklif ya da zaten doğrulanmış: değişiklik yok
    END IF;
    UPDATE ad_offer SET post_verified_at = now() WHERE offer_id = v.offer_id;
    RETURN v.offer_id;
END $$;
