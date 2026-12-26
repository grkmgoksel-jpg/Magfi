-- =====================================================================
-- 700 · Rapordaki örnek değerler varsayılan olur; ödeme türüne göre stopaj oranları (FR-27, FR-35, FR-38, FR-44)
--   · KYC eşiği 1.500 → 1.000 USD (v2.1 S6). Ülkeye özel eşik (695) yine önce gelir.
--   · Aynı IP'den farklı ülke kartı kuralı: 60 dakikada 2 ülke → 10 dakikada 3'ten fazla (4) ülke (v2.1 S17).
--   · Suudi Arabistan stopajı ödeme türüne bağlıdır (GVK m. 68): reklam %5'in yanına gayrimaddi hak %15 ve yönetim ücreti %20;
--     Kazakistan'da gayrimaddi hak %15. Satış vergisi seçimi yalnız ADVERTISING kurallarına bakar: reklam ödemesinin vergisi değişmez.
--   · Suudi Arabistan'da sermaye varlığı kayıtları 11 ya da 15 yıl saklanır; ayrı kayıt türü, uzun olan süreyle.
--   · fn_tax_rule_add yeni sürümde hizmet türünü önceki sürümden alır; önceden alış ya da gayrimaddi hak kuralının
--     ikinci sürümü reklam kuralına dönüşüyordu.
--   Elle değiştirilmiş satırlara dokunulmaz.
-- =====================================================================
SET search_path = magfi, public;

UPDATE kyc_withdrawal_threshold SET amount = 1000 WHERE currency_code = 'USD' AND amount = 1500;
UPDATE fraud_rule SET window_minutes = 10, min_countries = 4
 WHERE rule_code = 'IP_MULTI_COUNTRY_CARD' AND window_minutes = 60 AND min_countries = 2;

INSERT INTO tax_rule (rule_code, version, jurisdiction_id, tax_type, tax_class, customer_status, service_type, place_of_supply_basis, rate,
                      base_method, liable_party, reason_code, valid_period)
SELECT v.code, 1, j.jurisdiction_id, 'WHT', 'LINE', 'ANY', v.service, 'COMMUNITY_COUNTRY', v.rate, 'NET', 'MAGFI', 'STANDARD', daterange(v.since::date, NULL)
  FROM (VALUES ('SA-WHT-ROYALTY', 'SA', 'ROYALTY', 0.15, '2025-01-01'), ('SA-WHT-MANAGEMENT', 'SA', 'MANAGEMENT_FEE', 0.20, '2025-01-01'),
               ('KZ-WHT-ROYALTY', 'KZ', 'ROYALTY', 0.15, '2026-01-01')) AS v(code, iso, service, rate, since)
  JOIN jurisdiction j ON j.iso_country_code = v.iso AND j.level = 'COUNTRY'
 WHERE NOT EXISTS (SELECT 1 FROM tax_rule t WHERE t.rule_code = v.code);

ALTER TABLE retention_policy DROP CONSTRAINT retention_policy_record_type_check;
ALTER TABLE retention_policy ADD CONSTRAINT retention_policy_record_type_check CHECK (record_type IN
    ('FINANCIAL','INVOICE','FINANCIAL_STATEMENT','CAPITAL_ASSET','KYC','AML','AUDIT','PERSONAL','NOTIFICATION'));
INSERT INTO retention_policy (jurisdiction_id, record_type, retention_years, start_rule, legal_basis, valid_period)
SELECT j.jurisdiction_id, 'CAPITAL_ASSET', 15, 'PERIOD_END', 'VAT Uygulama Yönetmeliği m. 66 (sermaye varlıkları: 11 ya da 15 yıl)', daterange('2025-01-01', NULL)
  FROM jurisdiction j
 WHERE j.iso_country_code = 'SA' AND j.level = 'COUNTRY'
   AND NOT EXISTS (SELECT 1 FROM retention_policy p WHERE p.jurisdiction_id = j.jurisdiction_id AND p.record_type = 'CAPITAL_ASSET');

CREATE OR REPLACE FUNCTION fn_tax_rule_add(p_code text, p_fields jsonb, p_from date, p_to date, p_actor bigint)
 RETURNS integer
 LANGUAGE plpgsql
 SET search_path TO 'magfi', 'public'
AS $function$
DECLARE v INT; o tax_rule; r tax_rule := jsonb_populate_record(NULL::tax_rule, p_fields);
BEGIN
    IF NOT fn_is_finance(p_actor) THEN RAISE EXCEPTION 'Vergi kuralını yalnız finans ekler' USING ERRCODE = '42501'; END IF;
    PERFORM pg_advisory_xact_lock(hashtext('tax_rule:' || p_code));
    SELECT COALESCE(max(version), 0) + 1 INTO v FROM tax_rule WHERE rule_code = p_code;
    SELECT * INTO o FROM tax_rule WHERE rule_code = p_code ORDER BY version DESC LIMIT 1;
    INSERT INTO tax_rule (rule_code, version, jurisdiction_id, tax_type, tax_class, customer_status, service_type, rate, liable_party, reason_code, rounding_level,
                          place_of_supply_basis, borne_by_payer, base_method, threshold_amount, global_threshold_amount, global_threshold_currency,
                          tax_point_basis, entity_tax_regime, recipient_residency, requires_registration, valid_period)
    VALUES (p_code, v, r.jurisdiction_id, r.tax_type, r.tax_class, r.customer_status, COALESCE(r.service_type, o.service_type, 'ADVERTISING'), r.rate, r.liable_party, r.reason_code, r.rounding_level,
            r.place_of_supply_basis, r.borne_by_payer, r.base_method, r.threshold_amount, r.global_threshold_amount, r.global_threshold_currency,
            r.tax_point_basis, r.entity_tax_regime, COALESCE(r.recipient_residency, o.recipient_residency, 'ANY'),
            COALESCE(r.requires_registration, o.requires_registration, FALSE), daterange(p_from, p_to));
    RETURN v;
END $function$;
