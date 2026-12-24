-- FR-21: reklamverenin ülkesi ve statüsü işlem kaydında. FR-24: vergi tarihi, vergiyi uygulayan ülkenin yerel gününe göre.
-- FR-31, S27: belediye ya da eyalet düzeyindeki vergi kuralı, tüzel kişilik orada kayıtlıysa uygulanır.
SET search_path = magfi, public;

-- ---------------------------------------------------------------------
-- 1. Vergi bağlantı noktaları (FR-21): tarafların o anki ülkesi ve statüsü, hangi akış yazarsa yazsın kayda geçer.
--    Eski kayıtlar doldurulmaz: hesabın bugünkü ülkesi işlem günündekinden farklı olabilir.
-- ---------------------------------------------------------------------
CREATE FUNCTION fn_transaction_parties() RETURNS TRIGGER LANGUAGE plpgsql SET search_path = magfi, public AS $$
BEGIN
    IF NEW.advertiser_id IS NOT NULL AND (NEW.advertiser_country_id IS NULL OR NEW.advertiser_status IS NULL) THEN
        SELECT COALESCE(NEW.advertiser_country_id, country_id), COALESCE(NEW.advertiser_status, b2b_status)
          INTO NEW.advertiser_country_id, NEW.advertiser_status FROM crm_account WHERE crm_account_id = NEW.advertiser_id;
    END IF;
    IF NEW.community_owner_id IS NOT NULL AND (NEW.owner_country_id IS NULL OR NEW.owner_status IS NULL) THEN
        SELECT COALESCE(NEW.owner_country_id, country_id), COALESCE(NEW.owner_status, b2b_status)
          INTO NEW.owner_country_id, NEW.owner_status FROM crm_account WHERE crm_account_id = NEW.community_owner_id;
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER financial_transaction_parties BEFORE INSERT ON financial_transaction
    FOR EACH ROW EXECUTE FUNCTION fn_transaction_parties();

-- ---------------------------------------------------------------------
-- 2. Yargı alanının yerel günü (FR-24)
-- ---------------------------------------------------------------------
CREATE FUNCTION fn_jurisdiction_today(p_jurisdiction BIGINT) RETURNS DATE LANGUAGE sql STABLE SET search_path = magfi, public AS $$
    SELECT (now() AT TIME ZONE time_zone)::DATE FROM jurisdiction WHERE jurisdiction_id = p_jurisdiction
$$;

-- ---------------------------------------------------------------------
-- 3. Alt yargı alanı (FR-31): kural ülkenin ya da tüzel kişiliğin yükümlülük kaydının bulunduğu alt alanındır.
--    Aynı vergi türünde en alt düzeydeki kural geçerlidir (Brezilya → eyalet → belediye).
-- ---------------------------------------------------------------------
CREATE OR REPLACE FUNCTION fn_applicable_taxes(p_owner BIGINT, p_country BIGINT, p_on DATE) RETURNS SETOF tax_rule
LANGUAGE sql STABLE SET search_path = magfi, public AS $$
    WITH RECURSIVE area AS (
        SELECT p_country AS jurisdiction_id, 0 AS depth
        UNION ALL
        SELECT j.jurisdiction_id, area.depth + 1 FROM area JOIN jurisdiction j ON j.parent_jurisdiction_id = area.jurisdiction_id
    )
    SELECT DISTINCT ON (t.tax_type) t.*
      FROM area JOIN tax_rule t USING (jurisdiction_id) JOIN crm_account o ON o.crm_account_id = p_owner
     WHERE t.valid_period @> p_on AND t.tax_class = 'LINE'
       AND t.place_of_supply_basis = 'COMMUNITY_COUNTRY' AND t.service_type = 'ADVERTISING' AND t.entity_tax_regime = 'ANY'
       AND t.customer_status IN (o.b2b_status, 'ANY')
       AND (area.depth = 0 OR EXISTS (
             SELECT 1 FROM entity_jurisdiction_obligation e
              WHERE e.legal_entity_id = fn_default_entity() AND e.jurisdiction_id = area.jurisdiction_id AND e.valid_period @> p_on))
       AND (t.reason_code <> 'REVERSE_CHARGE' OR fn_has_valid_tax_id(p_owner))
       AND (t.tax_type <> 'WHT' OR EXISTS (
             SELECT 1 FROM entity_jurisdiction_obligation e
              WHERE e.legal_entity_id = fn_default_entity() AND e.jurisdiction_id = p_country
                AND e.is_withholding_agent AND e.valid_period @> p_on))
       AND (NOT t.requires_registration OR EXISTS (
             SELECT 1 FROM entity_jurisdiction_obligation e
              WHERE e.legal_entity_id = fn_default_entity() AND e.jurisdiction_id = p_country
                AND e.registration_status = 'REGISTERED' AND e.registered_on <= p_on AND e.valid_period @> p_on))
     ORDER BY t.tax_type, (t.reason_code = 'REVERSE_CHARGE') DESC, area.depth DESC, (t.customer_status = o.b2b_status) DESC;
$$;

-- ---------------------------------------------------------------------
-- 4. Ödeme hesabı ve kaydı: vergi kuralı ve vergi tarihi ülkenin gününden, vergi satırı kuralın yargı alanıyla.
--    Belge, defter ve komisyon kuralı tüzel kişiliğin gününde kalır.
-- ---------------------------------------------------------------------
DO $do$ DECLARE p RECORD; v_def TEXT; BEGIN
    FOR p IN SELECT * FROM (VALUES
        ('fn_payout_quote', 'fn_applicable_taxes(v_owner.crm_account_id, v_cm.country_id, v_today)',
                            'fn_applicable_taxes(v_owner.crm_account_id, v_cm.country_id, fn_jurisdiction_today(v_cm.country_id))'),
        ('fn_payout_quote', 'fn_dtt_apply(r, v_owner.crm_account_id, v_today)',
                            'fn_dtt_apply(r, v_owner.crm_account_id, fn_jurisdiction_today(v_cm.country_id))'),
        ('fn_campaign_payout', 'v_cm.country_id, v_owner.b2b_status, v_cm.country_id, v_today,',
                               'v_cm.country_id, v_owner.b2b_status, v_cm.country_id, fn_jurisdiction_today(v_cm.country_id),'),
        ('fn_campaign_payout', 'v_bill.legal_entity_id, v_cm.country_id, x.tax_rule_id, x.tax_type, ''LINE'', v_today,',
                               'v_bill.legal_entity_id, (SELECT t.jurisdiction_id FROM tax_rule t WHERE t.tax_rule_id = x.tax_rule_id), x.tax_rule_id, x.tax_type, ''LINE'', fn_jurisdiction_today(v_cm.country_id),')
      ) AS x(fn, a, b) LOOP
        SELECT pg_get_functiondef(f.oid) INTO STRICT v_def FROM pg_proc f WHERE f.proname = p.fn AND f.pronamespace = 'magfi'::regnamespace;
        IF length(v_def) - length(replace(v_def, p.a, '')) <> length(p.a) THEN
            RAISE EXCEPTION '580: % içinde beklenen parça bulunamadı: %', p.fn, p.a;
        END IF;
        EXECUTE replace(v_def, p.a, p.b);
    END LOOP;
END $do$;

GRANT EXECUTE ON FUNCTION fn_jurisdiction_today(BIGINT) TO magfi_app;
