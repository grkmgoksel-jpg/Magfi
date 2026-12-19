-- =====================================================================
-- 190 · Ülkenin varsayılan arayüz dili (S8: yeni ülke kod değişmeden, yalnız veriyle eklenir)
--   Kullanıcı dil seçmediyse ilk girişte arayüz ülkesinin diliyle açılır; seçtiği dil her zaman önceliklidir.
--   Çevirisi henüz olmayan bir dil yazılırsa uygulama Türkçe açılır, hata vermez.
-- =====================================================================
SET search_path = magfi, public;

ALTER TABLE jurisdiction ADD COLUMN default_language TEXT NOT NULL DEFAULT 'en'
    CHECK (default_language ~ '^[a-z]{2}$');   -- ISO 639-1

UPDATE jurisdiction j SET default_language = v.lang
  FROM (VALUES ('TR','tr'), ('BR','pt'), ('RO','ro'), ('KZ','kk'), ('SA','ar'), ('MX','es')) AS v(iso, lang)
 WHERE j.iso_country_code = v.iso;
