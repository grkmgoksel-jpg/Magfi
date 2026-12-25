-- FR-53: sapma nedeniyle incelemeye alınan kur finans tarafından kabul ya da reddedilir. Yayın ödemesinde gösterilen
-- dönüşüm teklifi (kur, makas, tutar) tanımlı süre kilitlidir; süresi dolan teklifle ödeme yapılamaz (MG075).
SET search_path = magfi, public;

ALTER TABLE fx_rate ADD COLUMN reviewed_by BIGINT REFERENCES crm_account (crm_account_id), ADD COLUMN reviewed_at TIMESTAMPTZ, ADD COLUMN review_note TEXT;
CREATE INDEX fx_rate_review_ix ON fx_rate (valid_from DESC) WHERE review_status = 'MANUAL_REVIEW';
CREATE TRIGGER fx_rate_review_audit AFTER UPDATE OF review_status ON fx_rate FOR EACH ROW EXECUTE FUNCTION fn_audit_row('fx_rate_id');

-- Alış ve satış aynı bültenin satırlarıdır: karar ikisine birden işler. Karar verilen satır sayısını döner.
CREATE FUNCTION fn_fx_rate_review(p_rate BIGINT, p_accept BOOLEAN, p_note TEXT, p_actor BIGINT) RETURNS INT
LANGUAGE plpgsql SECURITY DEFINER SET search_path = magfi, public AS $$
DECLARE r fx_rate; v_n INT;
BEGIN
    IF NOT fn_is_finance(p_actor) THEN RAISE EXCEPTION 'Kuru yalnız finans inceler' USING ERRCODE = '42501'; END IF;
    IF length(btrim(COALESCE(p_note, ''))) < 3 THEN RAISE EXCEPTION 'Kur incelemesinin gerekçesi yok' USING ERRCODE = 'MG084'; END IF;
    SELECT * INTO r FROM fx_rate WHERE fx_rate_id = p_rate FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'Kur bulunamadı' USING ERRCODE = 'P0002'; END IF;
    IF r.review_status <> 'MANUAL_REVIEW' THEN RAISE EXCEPTION 'Kur incelemede değil (%)', r.review_status USING ERRCODE = 'MG003'; END IF;
    PERFORM set_config('magfi.reason', btrim(p_note), TRUE);
    UPDATE fx_rate SET review_status = CASE WHEN p_accept THEN 'ACCEPTED' ELSE 'REJECTED' END,
           reviewed_by = p_actor, reviewed_at = now(), review_note = btrim(p_note)
     WHERE fx_provider_id = r.fx_provider_id AND base_currency = r.base_currency AND quote_currency = r.quote_currency
       AND valid_from = r.valid_from AND review_status = 'MANUAL_REVIEW';
    GET DIAGNOSTICS v_n = ROW_COUNT;
    RETURN v_n;
END $$;

-- İnceleme bekleyen kurlar ve sapma oranı
CREATE VIEW v_fx_review AS
SELECT r.fx_rate_id, p.provider_code, r.base_currency, r.quote_currency, r.rate_type, r.rate, r.valid_from,
       l.rate AS last_rate, l.valid_from AS last_valid_from, round((r.rate / l.rate - 1) * 100, 2) AS deviation_pct
  FROM fx_rate r JOIN fx_provider p USING (fx_provider_id)
  LEFT JOIN LATERAL (SELECT x.rate, x.valid_from FROM fx_rate x WHERE x.base_currency = r.base_currency AND x.quote_currency = r.quote_currency
                        AND x.rate_type = r.rate_type AND x.review_status = 'ACCEPTED' AND x.valid_from <= r.valid_from AND x.fx_rate_id <> r.fx_rate_id
                      ORDER BY x.valid_from DESC LIMIT 1) l ON TRUE
 WHERE r.review_status = 'MANUAL_REVIEW' AND r.rate_type IN ('BUY','REFERENCE','CLOSING');

CREATE TABLE payout_fx_quote (
    payout_fx_quote_id BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    campaign_id     BIGINT NOT NULL REFERENCES campaign (campaign_id),
    community_id    BIGINT NOT NULL REFERENCES community (community_id),
    amount          NUMERIC(19,4) NOT NULL CHECK (amount > 0),
    currency_code   CHAR(3) NOT NULL REFERENCES currency (currency_code),
    target_currency CHAR(3) NOT NULL REFERENCES currency (currency_code),
    fx_rate_id      BIGINT NOT NULL REFERENCES fx_rate (fx_rate_id),
    rate            NUMERIC(20,10) NOT NULL,
    spread_rule_id  BIGINT REFERENCES fx_spread_rule (spread_rule_id),
    spread_rate     NUMERIC(9,6) NOT NULL,
    share_local     NUMERIC(19,4) NOT NULL,
    created_by      BIGINT NOT NULL REFERENCES crm_account (crm_account_id),
    created_at      TIMESTAMPTZ NOT NULL DEFAULT clock_timestamp(),
    expires_at      TIMESTAMPTZ NOT NULL,
    transaction_id  BIGINT UNIQUE,   -- teklifle yapılan ödeme (financial_transaction bölümlü tablo: FK verilemez)
    CHECK (expires_at > created_at)
);
COMMENT ON TABLE payout_fx_quote IS 'FR-53: yayın ödemesinde reklamverene gösterilen kilitli dönüşüm teklifi';
CREATE INDEX payout_fx_quote_campaign_ix ON payout_fx_quote (campaign_id, expires_at);

-- Teklif geçerliyse hesap, teklifin kuru ve makasıyla yapılır; önizleme ve ödeme aynı fonksiyonu kullanır
DO $$
DECLARE d TEXT; o TEXT;
BEGIN
    d := pg_get_functiondef((SELECT oid FROM pg_proc WHERE proname = 'fn_payout_quote' AND pronamespace = 'magfi'::regnamespace));
    o := '        SELECT r.rate_id, r.rate INTO fx_rate_id, fx_rate FROM fn_fx_rate(v_c.currency_code, v_cm.currency_code, v_cm.country_id) r;';
    IF position(o IN d) = 0 THEN RAISE EXCEPTION 'fn_payout_quote: kur satırı bulunamadı'; END IF;
    d := replace(d, o, '        SELECT l.fx_rate_id, l.rate, l.spread_rule_id, l.spread_rate INTO fx_rate_id, fx_rate, spread_rule_id, spread_rate FROM payout_fx_quote l   -- FR-53
         WHERE l.payout_fx_quote_id = NULLIF(current_setting(''magfi.payout_quote'', TRUE), '''')::BIGINT
           AND (l.campaign_id, l.community_id, l.amount) = (p_campaign, p_community, p_gross);
        IF NOT FOUND THEN
' || o);
    o := 'FROM fn_fx_spread(v_cm.country_id, v_owner.segment, v_today) s;';
    IF position(o IN d) = 0 THEN RAISE EXCEPTION 'fn_payout_quote: makas satırı bulunamadı'; END IF;
    EXECUTE replace(d, o, o || '
        END IF;');
END $$;

CREATE FUNCTION fn_payout_fx_quote_create(p_campaign BIGINT, p_community BIGINT, p_gross NUMERIC, p_actor BIGINT) RETURNS payout_fx_quote
LANGUAGE plpgsql SECURITY DEFINER SET search_path = magfi, public AS $$
DECLARE x RECORD; q payout_fx_quote;
BEGIN
    IF NOT EXISTS (SELECT 1 FROM campaign WHERE campaign_id = p_campaign AND advertiser_id = p_actor) THEN
        RAISE EXCEPTION 'Kampanya size ait değil' USING ERRCODE = 'MG018';
    END IF;
    PERFORM set_config('magfi.payout_quote', '', TRUE);
    SELECT * INTO x FROM fn_payout_quote(p_campaign, p_community, p_gross);
    IF x.fx_rate_id IS NULL THEN RETURN NULL; END IF;   -- dönüşüm yok, kilitlenecek kur da yok
    DELETE FROM payout_fx_quote WHERE campaign_id = p_campaign AND transaction_id IS NULL AND expires_at < now() - INTERVAL '1 hour';
    INSERT INTO payout_fx_quote (campaign_id, community_id, amount, currency_code, target_currency, fx_rate_id, rate, spread_rule_id, spread_rate,
                                 share_local, created_by, created_at, expires_at)
    SELECT p_campaign, p_community, p_gross, x.cur, x.local_cur, x.fx_rate_id, x.fx_rate, x.spread_rule_id, x.spread_rate, x.share_local, p_actor,
           t.at, t.at + make_interval(secs => (SELECT valid_seconds FROM fx_quote_policy)) FROM (SELECT clock_timestamp() AS at) t
    RETURNING * INTO q;
    RETURN q;
END $$;

-- Kullanıcının onayladığı ödeme. Para birimleri farklıysa geçerli teklif zorunludur; aynı isteğin tekrarı ilk ödemeyi döner.
CREATE FUNCTION fn_campaign_payout_quoted(p_source TEXT, p_key TEXT, p_campaign BIGINT, p_community BIGINT, p_gross NUMERIC, p_quote BIGINT, p_actor BIGINT)
RETURNS BIGINT LANGUAGE plpgsql SECURITY DEFINER SET search_path = magfi, public AS $$
DECLARE q payout_fx_quote; v_txn BIGINT; v_used BIGINT;
BEGIN
    SELECT * INTO q FROM payout_fx_quote WHERE payout_fx_quote_id = p_quote FOR UPDATE;
    v_used := q.transaction_id;
    IF v_used IS NULL AND EXISTS (SELECT 1 FROM campaign c, community m WHERE c.campaign_id = p_campaign AND m.community_id = p_community
                                     AND c.currency_code <> m.currency_code)
       AND (q.payout_fx_quote_id IS NULL OR q.expires_at <= clock_timestamp()
            OR (q.campaign_id, q.community_id, q.amount, q.created_by) IS DISTINCT FROM (p_campaign, p_community, p_gross, p_actor)) THEN
        RAISE EXCEPTION 'Kur teklifi geçersiz (#%, bitiş %)', p_quote, q.expires_at USING ERRCODE = 'MG075';
    END IF;
    PERFORM set_config('magfi.payout_quote', COALESCE(q.payout_fx_quote_id::TEXT, ''), TRUE);
    v_txn := fn_campaign_payout(p_source, p_key, p_campaign, p_community, p_gross, p_actor);
    PERFORM set_config('magfi.payout_quote', '', TRUE);
    IF v_used IS NOT NULL AND v_used <> v_txn THEN RAISE EXCEPTION 'Kur teklifi kullanılmış (#%)', p_quote USING ERRCODE = 'MG075'; END IF;
    UPDATE payout_fx_quote SET transaction_id = v_txn WHERE payout_fx_quote_id = p_quote AND transaction_id IS NULL;
    RETURN v_txn;
END $$;

REVOKE ALL ON payout_fx_quote, v_fx_review FROM PUBLIC, magfi_app;
GRANT SELECT ON payout_fx_quote, v_fx_review TO magfi_app, magfi_auditor, magfi_reporting;
REVOKE ALL ON FUNCTION fn_fx_rate_review(BIGINT, BOOLEAN, TEXT, BIGINT), fn_payout_fx_quote_create(BIGINT, BIGINT, NUMERIC, BIGINT),
    fn_campaign_payout_quoted(TEXT, TEXT, BIGINT, BIGINT, NUMERIC, BIGINT, BIGINT) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION fn_fx_rate_review(BIGINT, BOOLEAN, TEXT, BIGINT), fn_payout_fx_quote_create(BIGINT, BIGINT, NUMERIC, BIGINT),
    fn_campaign_payout_quoted(TEXT, TEXT, BIGINT, BIGINT, NUMERIC, BIGINT, BIGINT) TO magfi_app;
