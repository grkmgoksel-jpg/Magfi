-- =====================================================================
-- 170 · Meksika (S8: yeni ülke kod değişmeden, yalnız INSERT ile eklenir)
-- Bu dosyada tablo, fonksiyon veya kısıt değişikliği YOKTUR.
-- Oranlar, süreler ve limitler ÖRNEKTİR; canlıya almadan önce resmî kaynaktan doğrulanmalıdır.
-- =====================================================================
SET search_path = magfi, public;

INSERT INTO currency (currency_code, numeric_code, name, minor_unit) VALUES ('MXN','484','Mexican Peso',2)
ON CONFLICT (currency_code) DO NOTHING;
INSERT INTO data_region VALUES ('MX','Meksika');
INSERT INTO jurisdiction (level, iso_country_code, name, reporting_currency, time_zone, residency_region, bank_account_format)
VALUES ('COUNTRY','MX','Meksika','MXN','America/Mexico_City','MX','CLABE');

-- Kur: TCMB MXN yayımlamaz; uygulama ECB yedeğini kendiliğinden kullanır (fx_auto.py). Banxico tanımlı, henüz bağlı değil.
INSERT INTO fx_provider (provider_code, name, provider_type) VALUES ('BANXICO','Banco de México','CENTRAL_BANK');
INSERT INTO fx_source_assignment (jurisdiction_id, purpose, fx_provider_id, priority, valid_period)
SELECT j.jurisdiction_id, p.purpose, f.fx_provider_id, CASE f.provider_code WHEN 'BANXICO' THEN 1 ELSE 2 END, daterange('2026-12-01', NULL)
  FROM jurisdiction j
  CROSS JOIN (VALUES ('TRANSACTION'),('PERIOD_END'),('TAX_REPORTING')) AS p(purpose)
  JOIN fx_provider f ON f.provider_code IN ('BANXICO','ECB')
 WHERE j.iso_country_code = 'MX' AND j.level = 'COUNTRY';

-- IVA genel oranı. Komisyonu kesen tüzel kişi Türkiye'de olduğu için ödemede hâlâ TR KDV'si uygulanır;
-- bu satır ülkeye göre vergi hesabı geldiğinde kullanılacaktır.
INSERT INTO tax_rule (rule_code, version, jurisdiction_id, tax_type, tax_class, customer_status, rate, base_method, liable_party, valid_period)
SELECT 'MX-IVA', 1, jurisdiction_id, 'VAT', 'LINE', 'ANY', 0.16, 'NET', 'MAGFI', daterange('2026-12-01', NULL)
  FROM jurisdiction WHERE iso_country_code = 'MX' AND level = 'COUNTRY';

INSERT INTO limit_fee_rule (currency_code, operation_type, min_amount, max_amount, fee_rate, fee_min, valid_period) VALUES
 ('MXN','TOPUP',      200, 1000000, 0.02, 10, daterange('2026-12-01', NULL)),
 ('MXN','WITHDRAWAL', 200,  400000, 0,     0, daterange('2026-12-01', NULL));

INSERT INTO retention_policy (jurisdiction_id, record_type, retention_years, start_rule, legal_basis, valid_period)
SELECT j.jurisdiction_id, v.record_type, v.years, v.start_rule, v.basis, daterange('2026-12-01', NULL)
  FROM (VALUES ('FINANCIAL', 5, 'PERIOD_END', 'CFF art. 30'), ('INVOICE', 5, 'PERIOD_END', 'CFF art. 30'),
               ('AUDIT', 5, 'PERIOD_END', 'CFF art. 30'), ('KYC', 10, 'EVENT_DATE', 'LFPIORPI art. 18'),
               ('AML', 10, 'EVENT_DATE', 'LFPIORPI art. 18')) AS v(record_type, years, start_rule, basis)
  CROSS JOIN jurisdiction j WHERE j.iso_country_code = 'MX' AND j.level = 'COUNTRY';
