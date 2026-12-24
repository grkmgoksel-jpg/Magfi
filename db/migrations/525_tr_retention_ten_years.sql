-- =====================================================================
-- 525 · Türkiye finansal kayıt ve fatura saklama süresi 10 yıl (FR-44, DR-19)
--   Gereksinim raporu v2.1: VUK m. 253 beş yıl, TTK m. 82 on yıl ister; ikisi birlikte geçerli olduğu için uzun olan
--   (10 yıl) uygulanır. 200 ve 390 yalnız VUK süresini almıştı.
--   Yeni sürüm açılmaz, satır düzeltilir: süre kaydın kendi tarihindeki kuraldan okunur (fn_retention_until), yeni
--   sürüm açılsaydı eski kayıtlar 5 yılda kalırdı. Elle değiştirilmiş satırlara dokunulmaz.
-- =====================================================================
SET search_path = magfi, public;

UPDATE retention_policy p
   SET retention_years = 10, legal_basis = 'TTK (6102) m. 82; VUK (213) m. 253 (5 yıl), uzun olan uygulanır'
  FROM jurisdiction j
 WHERE j.jurisdiction_id = p.jurisdiction_id AND j.iso_country_code = 'TR' AND j.level = 'COUNTRY'
   AND p.record_type IN ('FINANCIAL', 'INVOICE')
   AND p.retention_years = 5 AND p.legal_basis = 'VUK (213) m. 253';
