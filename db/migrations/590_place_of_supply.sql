-- FR-59, S27: kampanyanın hedef ülkeleri ve gösterimlerin ülke dağılımı. Hizmetin yeri vergi kuralının
-- place_of_supply_basis alanından okunur; Türkiye DHV'si gösterim ülkesine göredir.
SET search_path = magfi, public;

CREATE TABLE campaign_target_country (
    campaign_target_country_id BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    campaign_id     BIGINT NOT NULL REFERENCES campaign(campaign_id),
    jurisdiction_id BIGINT NOT NULL REFERENCES jurisdiction(jurisdiction_id),
    UNIQUE (campaign_id, jurisdiction_id)
);

-- jurisdiction_id boş: listede olmayan ülkelerdeki gösterimler. Yazılmazsa payda eksik kalır ve paylar büyür.
CREATE TABLE campaign_impression (
    campaign_impression_id BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    campaign_id     BIGINT NOT NULL REFERENCES campaign(campaign_id),
    community_id    BIGINT NOT NULL REFERENCES community(community_id),
    jurisdiction_id BIGINT REFERENCES jurisdiction(jurisdiction_id),
    impressions     BIGINT NOT NULL CHECK (impressions > 0),
    recorded_by     BIGINT NOT NULL REFERENCES crm_account(crm_account_id),
    recorded_at     TIMESTAMPTZ NOT NULL DEFAULT now(),
    UNIQUE NULLS NOT DISTINCT (campaign_id, community_id, jurisdiction_id)
);
CREATE TRIGGER campaign_target_country_audit AFTER INSERT OR UPDATE OR DELETE ON campaign_target_country
    FOR EACH ROW EXECUTE FUNCTION fn_audit_row('campaign_target_country_id');
CREATE TRIGGER campaign_impression_audit AFTER INSERT OR UPDATE OR DELETE ON campaign_impression
    FOR EACH ROW EXECUTE FUNCTION fn_audit_row('campaign_impression_id');

CREATE FUNCTION fn_campaign_targets_set(p_campaign BIGINT, p_countries BIGINT[], p_actor BIGINT) RETURNS INT
LANGUAGE plpgsql SECURITY DEFINER SET search_path = magfi, public AS $$
DECLARE n INT;
BEGIN
    PERFORM 1 FROM campaign WHERE campaign_id = p_campaign AND advertiser_id = p_actor FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'Kampanya size ait değil' USING ERRCODE = 'MG018'; END IF;
    IF COALESCE(cardinality(p_countries), 0) = 0 OR EXISTS (SELECT 1 FROM unnest(p_countries) x(id)
        WHERE NOT EXISTS (SELECT 1 FROM jurisdiction j WHERE j.jurisdiction_id = x.id AND j.level = 'COUNTRY')) THEN
        RAISE EXCEPTION 'Hedef ülke seçilmedi ya da tanımsız' USING ERRCODE = '22023';
    END IF;
    DELETE FROM campaign_target_country WHERE campaign_id = p_campaign AND jurisdiction_id <> ALL (p_countries);
    INSERT INTO campaign_target_country (campaign_id, jurisdiction_id) SELECT DISTINCT p_campaign, x.id FROM unnest(p_countries) x(id)
    ON CONFLICT DO NOTHING;
    SELECT count(*) INTO n FROM campaign_target_country WHERE campaign_id = p_campaign;
    RETURN n;
END $$;

-- p_rows: [{"country": 1, "count": 600}, {"country": null, "count": 40}]. Önceki dağılımın yerine geçer; topluluğun sahibi ya da finans yazar.
CREATE FUNCTION fn_impressions_set(p_campaign BIGINT, p_community BIGINT, p_rows JSONB, p_actor BIGINT) RETURNS BIGINT
LANGUAGE plpgsql SECURITY DEFINER SET search_path = magfi, public AS $$
DECLARE v_total BIGINT;
BEGIN
    IF NOT fn_is_finance(p_actor) AND NOT EXISTS (SELECT 1 FROM community WHERE community_id = p_community AND owner_id = p_actor) THEN
        RAISE EXCEPTION 'Topluluk size ait değil' USING ERRCODE = 'MG018';
    END IF;
    PERFORM 1 FROM campaign WHERE campaign_id = p_campaign FOR UPDATE;
    IF NOT EXISTS (SELECT 1 FROM ad_offer WHERE campaign_id = p_campaign AND community_id = p_community AND status IN ('PUBLISHED','PAID'))
       AND NOT EXISTS (SELECT 1 FROM financial_transaction WHERE campaign_id = p_campaign AND community_id = p_community AND transaction_type = 'PAYOUT') THEN
        RAISE EXCEPTION 'Bu kampanyanın toplulukta yayını yok' USING ERRCODE = 'P0002';
    END IF;
    -- Kapalı dönemin DHV matrahı değişmez
    IF EXISTS (SELECT 1 FROM financial_transaction f JOIN accounting_period p ON p.legal_entity_id = f.billing_entity_id AND p.period @> f.tax_point_date
                WHERE f.campaign_id = p_campaign AND f.community_id = p_community AND f.transaction_type = 'PAYOUT' AND p.status = 'CLOSED') THEN
        RAISE EXCEPTION 'Ödemenin dönemi kapalı' USING ERRCODE = 'MG002';
    END IF;
    IF EXISTS (SELECT 1 FROM jsonb_to_recordset(p_rows) r(country BIGINT, count BIGINT) WHERE r.count IS NULL OR r.count <= 0
                  OR r.country IS NOT NULL AND NOT EXISTS (SELECT 1 FROM jurisdiction j WHERE j.jurisdiction_id = r.country AND j.level = 'COUNTRY')) THEN
        RAISE EXCEPTION 'Gösterim dağılımı geçersiz' USING ERRCODE = '22023';
    END IF;
    DELETE FROM campaign_impression WHERE campaign_id = p_campaign AND community_id = p_community;
    INSERT INTO campaign_impression (campaign_id, community_id, jurisdiction_id, impressions, recorded_by)
    SELECT p_campaign, p_community, r.country, sum(r.count), p_actor FROM jsonb_to_recordset(p_rows) r(country BIGINT, count BIGINT) GROUP BY r.country;
    SELECT sum(impressions) INTO v_total FROM campaign_impression WHERE campaign_id = p_campaign AND community_id = p_community;
    IF v_total IS NULL THEN RAISE EXCEPTION 'Gösterim dağılımı boş' USING ERRCODE = '22023'; END IF;
    RETURN v_total;
END $$;

-- Hizmetin o yargı alanında sunulan payı (0–1). Dağılım girilmemişse gösterim ülkesi yerine topluluğun ülkesi kullanılır.
CREATE FUNCTION fn_supply_share(p_basis TEXT, p_jurisdiction BIGINT, p_campaign BIGINT, p_community BIGINT,
                                p_owner_country BIGINT, p_advertiser_country BIGINT, p_entity BIGINT) RETURNS NUMERIC
LANGUAGE sql STABLE SET search_path = magfi, public AS $$
    SELECT CASE p_basis
        WHEN 'IMPRESSION_COUNTRY' THEN COALESCE(
            (SELECT COALESCE(sum(impressions) FILTER (WHERE jurisdiction_id = p_jurisdiction), 0) / sum(impressions)
               FROM campaign_impression WHERE campaign_id = p_campaign AND community_id = p_community HAVING count(*) > 0),
            (p_owner_country = p_jurisdiction)::INT, 0)
        WHEN 'ADVERTISER_COUNTRY' THEN COALESCE((COALESCE(p_advertiser_country,
            (SELECT a.country_id FROM campaign c JOIN crm_account a ON a.crm_account_id = c.advertiser_id WHERE c.campaign_id = p_campaign)) = p_jurisdiction)::INT, 0)
        WHEN 'ENTITY_COUNTRY' THEN COALESCE((SELECT (registration_country_id = p_jurisdiction)::INT FROM legal_entity WHERE legal_entity_id = p_entity), 0)
        ELSE COALESCE((p_owner_country = p_jurisdiction)::INT, 0) END
$$;

-- Türkiye'de sunulan hizmet: DHV'nin yeri gösterim ülkesidir (S27)
UPDATE tax_rule t SET place_of_supply_basis = 'IMPRESSION_COUNTRY'
  FROM jurisdiction j WHERE j.jurisdiction_id = t.jurisdiction_id AND j.iso_country_code = 'TR' AND t.tax_class = 'PERIODIC' AND t.tax_type = 'DST';

-- 565'teki görünüm; işlemin ülkeye düşen payı eklendi
CREATE OR REPLACE VIEW v_periodic_tax AS
WITH rev AS (
         SELECT t.rule_code,
            t.version,
            t.tax_type,
            t.rate,
            t.threshold_amount,
            j.iso_country_code,
            j.reporting_currency,
            (date_trunc('month'::text, (f.tax_point_date)::timestamp with time zone))::date AS period_month,
            ((l.net_amount - COALESCE(( SELECT sum(cn.net_amount) FROM credit_note cn WHERE cn.original_invoice_id = l.invoice_id AND cn.status = 'ISSUED'), 0)) *
                CASE
                    WHEN (f.currency_code = j.reporting_currency) THEN (1)::numeric
                    ELSE fx.rate
                END * sh.share) AS revenue
           FROM (((((tax_rule t
             JOIN jurisdiction j USING (jurisdiction_id))
             JOIN financial_transaction f ON (((f.transaction_type = 'PAYOUT'::text) AND (f.status = 'POSTED'::text) AND (t.valid_period @> f.tax_point_date))))
             JOIN invoice_line l ON (((l.transaction_id = f.transaction_id) AND (l.transaction_occurred_at = f.occurred_at))))
             JOIN invoice i ON (((i.invoice_id = l.invoice_id) AND (i.direction = 'ISSUED_BY_MAGFI'::text))))
             LEFT JOIN LATERAL ( SELECT r.rate
                   FROM fx_rate r
                  WHERE ((r.base_currency = f.currency_code) AND (r.quote_currency = j.reporting_currency) AND (r.rate_type = 'BUY'::text) AND (r.review_status = 'ACCEPTED'::text) AND (r.valid_from <= f.occurred_at))
                  ORDER BY r.valid_from DESC
                 LIMIT 1) fx ON (true))
             CROSS JOIN LATERAL ( SELECT fn_supply_share(t.place_of_supply_basis, t.jurisdiction_id, f.campaign_id, f.community_id,
                        f.owner_country_id, f.advertiser_country_id, f.billing_entity_id) AS share) sh
          WHERE ((t.tax_class = 'PERIODIC'::text) AND (sh.share > 0))
        ), m AS (
         SELECT rev.rule_code,
            rev.version,
            rev.tax_type,
            rev.rate,
            rev.threshold_amount,
            rev.iso_country_code,
            rev.reporting_currency,
            rev.period_month,
            round(sum(rev.revenue), 2) AS revenue,
            count(*) FILTER (WHERE (rev.revenue IS NULL)) AS missing_rates
           FROM rev
          GROUP BY rev.rule_code, rev.version, rev.tax_type, rev.rate, rev.threshold_amount, rev.iso_country_code, rev.reporting_currency, rev.period_month
        ), y AS (
         SELECT m.rule_code,
            m.version,
            m.tax_type,
            m.rate,
            m.threshold_amount,
            m.iso_country_code,
            m.reporting_currency,
            m.period_month,
            m.revenue,
            m.missing_rates,
            sum(m.revenue) OVER (PARTITION BY m.iso_country_code, m.tax_type, (date_part('year'::text, m.period_month)) ORDER BY m.period_month) AS year_to_date,
            COALESCE(( SELECT sum(p.revenue) AS sum
                   FROM m p
                  WHERE ((p.iso_country_code = m.iso_country_code) AND (p.tax_type = m.tax_type) AND (date_part('year'::text, p.period_month) = (date_part('year'::text, m.period_month) - (1)::double precision)))), (0)::numeric) AS previous_year
           FROM m
        )
 SELECT period_month,
    iso_country_code,
    tax_type,
    rule_code,
    version,
    rate,
    reporting_currency AS currency_code,
    revenue,
    year_to_date,
    threshold_amount,
    (GREATEST(year_to_date, previous_year) > COALESCE(threshold_amount, (0)::numeric)) AS is_due,
        CASE
            WHEN (GREATEST(year_to_date, previous_year) > COALESCE(threshold_amount, (0)::numeric)) THEN round((revenue * rate), 2)
            ELSE (0)::numeric
        END AS tax_amount,
    missing_rates
   FROM y;

REVOKE ALL ON FUNCTION fn_campaign_targets_set(BIGINT, BIGINT[], BIGINT), fn_impressions_set(BIGINT, BIGINT, JSONB, BIGINT) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION fn_campaign_targets_set(BIGINT, BIGINT[], BIGINT), fn_impressions_set(BIGINT, BIGINT, JSONB, BIGINT) TO magfi_app;
GRANT EXECUTE ON FUNCTION fn_supply_share(TEXT, BIGINT, BIGINT, BIGINT, BIGINT, BIGINT, BIGINT) TO magfi_app, magfi_auditor, magfi_reporting;
REVOKE ALL ON campaign_target_country, campaign_impression FROM PUBLIC, magfi_app;
GRANT SELECT ON campaign_target_country, campaign_impression TO magfi_app, magfi_auditor, magfi_reporting;
