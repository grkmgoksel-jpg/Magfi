-- =====================================================================
-- 705 · Ülke verilerinin resmî kaynaklarla karşılaştırılması (FR-22, FR-61)
--   · Kazakistan'da veri sahibinin başvurusuna yanıt süresi 30 gün → 3 gün. Süre 3 iş günüdür (94-V sayılı Kanuna bağlı Kişisel
--     Verilerin Toplanması ve İşlenmesi Kuralları m. 16, V2000021498). Sistem takvim günü sayar; 3 gün, 3 iş gününü hiç aşmaz.
--     Açık başvuruların son tarihi değişmez.
--   · Romanya'da reklamveren faturasının %21 KDV kuralı 01.08.2025'te başlar (Legea 141/2025); 01.01.2025 yazıyordu. O tarihten önce
--     oran %19'du. Alış tarafındaki RO-TVA zaten doğru tarihtedir. Kural yalnız demo verisinde vardır.
--   Elle değiştirilmiş satırlara dokunulmaz. Eski tarihli bir vergi satırında kullanılmışsa kural olduğu gibi kalır.
-- =====================================================================
SET search_path = magfi, public;

UPDATE jurisdiction SET dsr_due_days = 3
 WHERE iso_country_code = 'KZ' AND level = 'COUNTRY' AND dsr_legal_basis = 'KZ_94V' AND dsr_due_days = 30;

UPDATE tax_rule t SET valid_period = daterange('2025-08-01', upper(t.valid_period))
 WHERE t.rule_code = 'RO-SATIS-TVA' AND t.rate = 0.21 AND lower(t.valid_period) = DATE '2025-01-01'
   AND (upper_inf(t.valid_period) OR upper(t.valid_period) > DATE '2025-08-01')
   AND NOT EXISTS (SELECT 1 FROM tax_line l WHERE l.tax_rule_id = t.tax_rule_id AND l.tax_point_date < DATE '2025-08-01');
