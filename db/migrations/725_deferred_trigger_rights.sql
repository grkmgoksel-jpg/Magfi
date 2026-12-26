-- =====================================================================
-- 725 · İşlem sonunda çalışan (DEFERRED) tetikleyiciler sahibinin yetkisiyle çalışır
--   · NFR-07: PostgreSQL 18'den önce ertelenen tetikleyici, kaydı yazan SECURITY DEFINER fonksiyonun değil, COMMIT'i veren
--     rolün (magfi_app) yetkisiyle çalışır. 720'den sonra fatura ve iade faturasını e-belge sırasına koyan tetikleyici bu
--     yüzden PostgreSQL 14-17'de 42501 veriyor, işlem geri alınıyordu.
-- Yeni ertelenen tetikleyici fonksiyonu da böyle tanımlanmalıdır (tests/gereksinim/test_nfr_07.py denetler).
-- =====================================================================
SET search_path = magfi, public;

DO $do$
DECLARE f RECORD;
BEGIN
    FOR f IN SELECT DISTINCT p.oid::regprocedure AS sig FROM pg_trigger t JOIN pg_proc p ON p.oid = t.tgfoid
              WHERE t.tgdeferrable AND NOT t.tgisinternal AND p.pronamespace = 'magfi'::regnamespace LOOP
        EXECUTE format('ALTER FUNCTION %s SECURITY DEFINER SET search_path = magfi, public, pg_temp', f.sig);
    END LOOP;
END $do$;
