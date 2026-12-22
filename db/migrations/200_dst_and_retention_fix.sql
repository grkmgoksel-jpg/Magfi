-- =====================================================================
-- 200 · Dijital hizmet vergisi oranları ve saklama süreleri gereksinim raporuyla eşitlendi (S1, FR-25, FR-44)
--   Yalnız daha önce demo verisiyle kurulmuş veritabanlarını düzeltir; yeni kurulumda doğru değerler demo.sql'den gelir.
--   · TR-DHV: %7,5 → 1 Ocak 2026 %5 → 1 Ocak 2027 %2,5 (10767 sayılı Cumhurbaşkanı Kararı), eşik 20 milyon TL.
--     Eski sürüm silinmez, süresi kapatılır: geçmiş işlem kendi tarihindeki orana bağlı kalır.
--   · Saklama: TR finansal kayıt ve fatura 5 yıl, SA fatura 10 yıl. Elle değiştirilmiş satırlara dokunulmaz.
-- =====================================================================
SET search_path = magfi, public;

DO $$ DECLARE r tax_rule; BEGIN
    SELECT * INTO r FROM tax_rule WHERE rule_code = 'TR-DHV' AND version = 1 AND rate = 0.075
       AND upper_inf(valid_period) AND lower(valid_period) < '2026-01-01'
       AND NOT EXISTS (SELECT 1 FROM tax_rule WHERE rule_code = 'TR-DHV' AND version > 1);
    IF NOT FOUND THEN RETURN; END IF;
    UPDATE tax_rule SET valid_period = daterange(lower(valid_period), '2026-01-01'), threshold_amount = 20000000
     WHERE tax_rule_id = r.tax_rule_id;
    INSERT INTO tax_rule (rule_code, version, jurisdiction_id, tax_type, tax_class, customer_status, rate, base_method,
                          liable_party, threshold_amount, valid_period)
    SELECT r.rule_code, v.version, r.jurisdiction_id, r.tax_type, r.tax_class, r.customer_status, v.rate, r.base_method,
           r.liable_party, 20000000, v.period
      FROM (VALUES (2, 0.05,  daterange('2026-01-01', '2027-01-01')),
                   (3, 0.025, daterange('2027-01-01', NULL))) AS v(version, rate, period);
END $$;

UPDATE retention_policy p SET retention_years = v.new_years, legal_basis = v.basis
  FROM (VALUES ('TR', 'FINANCIAL', 10, 5,  'VUK (213) m. 253'),
               ('TR', 'INVOICE',   10, 5,  'VUK (213) m. 253'),
               ('SA', 'INVOICE',    6, 10, 'Ticari Defterler Kanunu')) AS v(iso, record_type, old_years, new_years, basis),
       jurisdiction j
 WHERE j.iso_country_code = v.iso AND j.level = 'COUNTRY' AND p.jurisdiction_id = j.jurisdiction_id
   AND p.record_type = v.record_type AND p.retention_years = v.old_years;
