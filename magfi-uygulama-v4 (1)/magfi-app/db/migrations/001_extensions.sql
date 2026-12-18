-- =====================================================================
-- Magfi veritabanı · 001 · Şema ve eklentiler
-- Hedef: PostgreSQL 16+  (bkz. Rapor v3.0 §1.10, V4)
-- Durum: TASLAK. Tasarım aşamasındadır; uygulama katmanı henüz yazılmadı.
-- =====================================================================
CREATE SCHEMA IF NOT EXISTS magfi;
SET search_path = magfi, public;

-- DR-05, DR-06, DR-26: skaler sütun + range birlikte EXCLUDE kısıtı için
CREATE EXTENSION IF NOT EXISTS btree_gist WITH SCHEMA public;
-- NFR-07, DR-15, FR-46: alan şifreleme, crypto-shredding, OTP özetleri
CREATE EXTENSION IF NOT EXISTS pgcrypto WITH SCHEMA public;
