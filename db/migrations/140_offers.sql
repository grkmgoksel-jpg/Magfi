-- =====================================================================
-- 140 · Topluluk vitrini, reklam içeriği ve teklif akışı
--   Reklamveren vitrinden topluluk seçip teklif gönderir → topluluk sahibi kabul/ret →
--   reklamı Telegram'da yayınlayıp gönderi bağlantısını girer → reklamveren onaylar ve öder.
--   Ödeme mevcut fn_campaign_payout ile yapılır: komisyon, KDV, kur, fatura ve defter aynı kurallarla.
-- =====================================================================
SET search_path = magfi, public;

-- ---------- Vitrin bilgileri ----------
ALTER TABLE community
    ADD COLUMN category       TEXT,
    ADD COLUMN member_count   INTEGER       CHECK (member_count IS NULL OR member_count >= 0),
    ADD COLUMN price_per_post NUMERIC(19,4) CHECK (price_per_post IS NULL OR price_per_post > 0),  -- topluluğun para biriminde
    ADD COLUMN description    TEXT          CHECK (description IS NULL OR length(description) <= 500),
    ADD COLUMN is_listed      BOOLEAN       NOT NULL DEFAULT FALSE,
    ADD CONSTRAINT community_listed_needs_price CHECK (NOT is_listed OR price_per_post IS NOT NULL);

-- ---------- Reklam içeriği ----------
ALTER TABLE campaign
    ADD COLUMN ad_text TEXT CHECK (ad_text IS NULL OR length(ad_text) BETWEEN 10 AND 1000),
    ADD COLUMN ad_url  TEXT CHECK (ad_url IS NULL OR ad_url ~ '^https?://[^\s]+$');

-- ---------- Teklif ----------
CREATE TABLE ad_offer (
    offer_id              BIGINT        GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    campaign_id           BIGINT        NOT NULL REFERENCES campaign(campaign_id),
    community_id          BIGINT        NOT NULL REFERENCES community(community_id),
    amount                NUMERIC(19,4) NOT NULL CHECK (amount > 0),   -- kampanyanın para biriminde, brüt
    note                  TEXT          CHECK (note IS NULL OR length(note) <= 300),
    status                TEXT          NOT NULL DEFAULT 'PENDING'
                          CHECK (status IN ('PENDING','ACCEPTED','REJECTED','CANCELLED','PUBLISHED','PAID')),
    post_url              TEXT          CHECK (post_url IS NULL OR post_url ~ '^https://t\.me/[^\s]+$'),
    payout_transaction_id BIGINT,
    created_at            TIMESTAMPTZ   NOT NULL DEFAULT now(),
    decided_at            TIMESTAMPTZ,
    published_at          TIMESTAMPTZ,
    paid_at               TIMESTAMPTZ,
    CONSTRAINT offer_published_has_url CHECK (status NOT IN ('PUBLISHED','PAID') OR post_url IS NOT NULL),
    CONSTRAINT offer_paid_has_txn      CHECK (status <> 'PAID' OR payout_transaction_id IS NOT NULL)
);
-- Aynı kampanya aynı topluluğa aynı anda tek açık teklif verebilir.
CREATE UNIQUE INDEX ad_offer_one_open ON ad_offer (campaign_id, community_id)
    WHERE status IN ('PENDING','ACCEPTED','PUBLISHED');
CREATE INDEX ad_offer_community_ix ON ad_offer (community_id, status);
CREATE INDEX ad_offer_campaign_ix  ON ad_offer (campaign_id, status);

-- Teklif bildirimleri: bildirim türü listesine eklenmezse fn_notify kısıt hatasıyla teklifin kendisini de düşürür.
ALTER TABLE notification DROP CONSTRAINT notification_template_code_check;
ALTER TABLE notification ADD CONSTRAINT notification_template_code_check CHECK (template_code IN (
    'OTP_WITHDRAWAL','OTP_CONTACT_VERIFY','WITHDRAWAL_STATUS','CHARGEBACK_NOTICE','WHT_CERT_OVERDUE',
    'RESIDENCY_EXPIRING','REGISTRATION_DEADLINE','PERIOD_CLOSE_REMINDER','EXPORT_READY',
    'TOPUP_CONFIRMED','CAMPAIGN_FUNDED','PAYOUT_RECEIVED','TELEGRAM_LINKED','WELCOME',
    'OFFER_RECEIVED','OFFER_ACCEPTED','OFFER_REJECTED','OFFER_CANCELLED','OFFER_PUBLISHED'));

GRANT SELECT, INSERT, UPDATE ON ad_offer TO magfi_app;
GRANT SELECT ON ad_offer TO magfi_auditor, magfi_reporting;

INSERT INTO error_code (sqlstate, name, category, http_status, is_retryable, message_tr, message_en) VALUES
 ('MG020','OFFER_STATE','BUSINESS',409,FALSE,'Teklif bu aşamada bu işlemi kabul etmiyor (sayfayı yenileyin).','Offer is not in a state that allows this action.'),
 ('MG021','COMMUNITY_NOT_LISTED','BUSINESS',409,FALSE,'Bu topluluk şu an teklif almıyor.','Community is not accepting offers.'),
 ('MG022','AD_CONTENT_MISSING','VALIDATION',422,FALSE,'Teklif göndermeden önce kampanyaya reklam metnini ekleyin.','Add the ad text to the campaign first.'),
 ('MG023','OFFER_EXISTS','BUSINESS',409,FALSE,'Bu topluluğa bu kampanya için zaten açık bir teklifiniz var.','An open offer already exists for this community.')
ON CONFLICT (sqlstate) DO NOTHING;

-- Açık tekliflerin (kabul edilmiş ya da yayınlanmış, henüz ödenmemiş) toplamı: emanette ayrılmış sayılır.
CREATE FUNCTION fn_campaign_committed(p_campaign BIGINT) RETURNS NUMERIC
LANGUAGE sql STABLE SET search_path = magfi, public AS $$
    SELECT COALESCE(sum(amount), 0) FROM ad_offer
     WHERE campaign_id = p_campaign AND status IN ('PENDING','ACCEPTED','PUBLISHED');
$$;

-- ---------- Teklif gönder (reklamveren) ----------
CREATE FUNCTION fn_offer_create(p_campaign BIGINT, p_community BIGINT, p_amount NUMERIC, p_note TEXT, p_actor BIGINT)
RETURNS BIGINT LANGUAGE plpgsql SET search_path = magfi, public AS $$
DECLARE v_c RECORD; v_cm RECORD; v_escrow NUMERIC; v_id BIGINT;
BEGIN
    SELECT * INTO v_c FROM campaign WHERE campaign_id = p_campaign FOR UPDATE;
    IF NOT FOUND OR v_c.advertiser_id <> p_actor THEN RAISE EXCEPTION 'Kampanya size ait değil' USING ERRCODE = 'MG018'; END IF;
    IF v_c.status <> 'ACTIVE' THEN RAISE EXCEPTION 'Kampanya aktif değil' USING ERRCODE = 'MG019'; END IF;
    IF v_c.ad_text IS NULL THEN RAISE EXCEPTION 'Reklam metni yok' USING ERRCODE = 'MG022'; END IF;
    SELECT * INTO v_cm FROM community WHERE community_id = p_community;
    IF NOT FOUND OR NOT v_cm.is_active OR NOT v_cm.is_listed THEN
        RAISE EXCEPTION 'Topluluk teklif almıyor' USING ERRCODE = 'MG021';
    END IF;
    IF EXISTS (SELECT 1 FROM ad_offer WHERE campaign_id = p_campaign AND community_id = p_community
                AND status IN ('PENDING','ACCEPTED','PUBLISHED')) THEN
        RAISE EXCEPTION 'Açık teklif var' USING ERRCODE = 'MG023';
    END IF;
    SELECT balance INTO v_escrow FROM escrow_account WHERE campaign_id = p_campaign;
    IF v_escrow < fn_campaign_committed(p_campaign) + p_amount THEN
        RAISE EXCEPTION 'Emanet açık teklifleri karşılamıyor' USING ERRCODE = 'MG014';
    END IF;
    INSERT INTO ad_offer (campaign_id, community_id, amount, note)
    VALUES (p_campaign, p_community, p_amount, NULLIF(trim(p_note), '')) RETURNING offer_id INTO v_id;
    PERFORM fn_notify(v_cm.owner_id, 'OFFER_RECEIVED',
        jsonb_build_object('community', v_cm.title, 'campaign', v_c.title, 'amount', p_amount, 'currency', v_c.currency_code),
        'AD_OFFER', v_id);
    RETURN v_id;
END $$;

-- ---------- Kabul / ret (topluluk sahibi) ----------
CREATE FUNCTION fn_offer_decide(p_offer BIGINT, p_accept BOOLEAN, p_actor BIGINT)
RETURNS VOID LANGUAGE plpgsql SET search_path = magfi, public AS $$
DECLARE v RECORD;
BEGIN
    SELECT o.*, cm.owner_id, cm.title AS community, c.advertiser_id, c.title AS campaign
      INTO v FROM ad_offer o JOIN community cm USING (community_id) JOIN campaign c USING (campaign_id)
     WHERE o.offer_id = p_offer FOR UPDATE OF o;
    IF NOT FOUND OR v.owner_id <> p_actor THEN RAISE EXCEPTION 'Teklif size ait değil' USING ERRCODE = 'MG018'; END IF;
    IF v.status <> 'PENDING' THEN RAISE EXCEPTION 'Teklif beklemede değil' USING ERRCODE = 'MG020'; END IF;
    UPDATE ad_offer SET status = CASE WHEN p_accept THEN 'ACCEPTED' ELSE 'REJECTED' END, decided_at = now()
     WHERE offer_id = p_offer;
    PERFORM fn_notify(v.advertiser_id, CASE WHEN p_accept THEN 'OFFER_ACCEPTED' ELSE 'OFFER_REJECTED' END,
        jsonb_build_object('community', v.community, 'campaign', v.campaign), 'AD_OFFER', p_offer);
END $$;

-- ---------- İptal (reklamveren; yayınlanmadan önce) ----------
CREATE FUNCTION fn_offer_cancel(p_offer BIGINT, p_actor BIGINT)
RETURNS VOID LANGUAGE plpgsql SET search_path = magfi, public AS $$
DECLARE v RECORD;
BEGIN
    SELECT o.*, c.advertiser_id, cm.owner_id, cm.title AS community, c.title AS campaign
      INTO v FROM ad_offer o JOIN campaign c USING (campaign_id) JOIN community cm USING (community_id)
     WHERE o.offer_id = p_offer FOR UPDATE OF o;
    IF NOT FOUND OR v.advertiser_id <> p_actor THEN RAISE EXCEPTION 'Teklif size ait değil' USING ERRCODE = 'MG018'; END IF;
    IF v.status NOT IN ('PENDING','ACCEPTED') THEN RAISE EXCEPTION 'Teklif iptal edilemez' USING ERRCODE = 'MG020'; END IF;
    UPDATE ad_offer SET status = 'CANCELLED', decided_at = now() WHERE offer_id = p_offer;
    PERFORM fn_notify(v.owner_id, 'OFFER_CANCELLED', jsonb_build_object('community', v.community, 'campaign', v.campaign),
                      'AD_OFFER', p_offer);
END $$;

-- ---------- Yayınlandı (topluluk sahibi, Telegram gönderi bağlantısıyla) ----------
CREATE FUNCTION fn_offer_publish(p_offer BIGINT, p_post_url TEXT, p_actor BIGINT)
RETURNS VOID LANGUAGE plpgsql SET search_path = magfi, public AS $$
DECLARE v RECORD;
BEGIN
    SELECT o.*, cm.owner_id, cm.title AS community, c.advertiser_id, c.title AS campaign
      INTO v FROM ad_offer o JOIN community cm USING (community_id) JOIN campaign c USING (campaign_id)
     WHERE o.offer_id = p_offer FOR UPDATE OF o;
    IF NOT FOUND OR v.owner_id <> p_actor THEN RAISE EXCEPTION 'Teklif size ait değil' USING ERRCODE = 'MG018'; END IF;
    IF v.status <> 'ACCEPTED' THEN RAISE EXCEPTION 'Teklif kabul edilmiş değil' USING ERRCODE = 'MG020'; END IF;
    UPDATE ad_offer SET status = 'PUBLISHED', post_url = trim(p_post_url), published_at = now() WHERE offer_id = p_offer;
    PERFORM fn_notify(v.advertiser_id, 'OFFER_PUBLISHED',
        jsonb_build_object('community', v.community, 'campaign', v.campaign, 'url', trim(p_post_url)), 'AD_OFFER', p_offer);
END $$;

-- ---------- Onayla ve öde (reklamveren) ----------
CREATE FUNCTION fn_offer_pay(p_offer BIGINT, p_key TEXT, p_actor BIGINT)
RETURNS BIGINT LANGUAGE plpgsql SET search_path = magfi, public AS $$
DECLARE v RECORD; v_txn BIGINT;
BEGIN
    SELECT o.*, c.advertiser_id INTO v FROM ad_offer o JOIN campaign c USING (campaign_id)
     WHERE o.offer_id = p_offer FOR UPDATE OF o;
    IF NOT FOUND OR v.advertiser_id <> p_actor THEN RAISE EXCEPTION 'Teklif size ait değil' USING ERRCODE = 'MG018'; END IF;
    IF v.status <> 'PUBLISHED' THEN RAISE EXCEPTION 'Teklif yayınlanmış değil' USING ERRCODE = 'MG020'; END IF;
    v_txn := fn_campaign_payout('WEB', p_key, v.campaign_id, v.community_id, v.amount, p_actor);
    UPDATE ad_offer SET status = 'PAID', payout_transaction_id = v_txn, paid_at = now() WHERE offer_id = p_offer;
    RETURN v_txn;
END $$;

GRANT EXECUTE ON FUNCTION fn_campaign_committed(BIGINT), fn_offer_create(BIGINT, BIGINT, NUMERIC, TEXT, BIGINT),
    fn_offer_decide(BIGINT, BOOLEAN, BIGINT), fn_offer_cancel(BIGINT, BIGINT), fn_offer_publish(BIGINT, TEXT, BIGINT),
    fn_offer_pay(BIGINT, TEXT, BIGINT) TO magfi_app;
