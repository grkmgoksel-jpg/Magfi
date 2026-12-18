-- =====================================================================
-- 099 · Referans verisi (para birimi, ülke, kur sağlayıcısı, durum geçişleri, hata kodları)
-- İşlem verisi içermez. Oran/kural değerleri test verisidir (V3).
-- =====================================================================
SET search_path = magfi, public;
-- denetim anahtarı scripts/setup_db.py tarafından oturuma yazılır

INSERT INTO currency (currency_code, numeric_code, name, minor_unit) VALUES
 ('USD','840','US Dollar',2), ('EUR','978','Euro',2), ('TRY','949','Türk Lirası',2),
 ('BRL','986','Real',2), ('RON','946','Leu',2), ('KZT','398','Tenge',2), ('SAR','682','Saudi Riyal',2),
 ('GBP','826','Pound Sterling',2), ('CHF','756','Swiss Franc',2), ('JPY','392','Yen',0);

INSERT INTO jurisdiction (level, iso_country_code, name, reporting_currency, time_zone) VALUES
 ('COUNTRY','TR','Türkiye','TRY','Europe/Istanbul'),
 ('COUNTRY','BR','Brezilya','BRL','America/Sao_Paulo'),
 ('COUNTRY','RO','Romanya','RON','Europe/Bucharest'),
 ('COUNTRY','KZ','Kazakistan','KZT','Asia/Almaty'),
 ('COUNTRY','SA','Suudi Arabistan','SAR','Asia/Riyadh');

INSERT INTO fx_provider (provider_code, name, provider_type, endpoint_url) VALUES
 ('TCMB','Türkiye Cumhuriyet Merkez Bankası','CENTRAL_BANK','https://www.tcmb.gov.tr/kurlar/today.xml'),
 ('BCB_PTAX','Banco Central do Brasil PTAX','CENTRAL_BANK',NULL),
 ('BNR','Banca Națională a României','CENTRAL_BANK',NULL),
 ('NBK','National Bank of Kazakhstan','CENTRAL_BANK',NULL),
 ('SAMA','Saudi Central Bank','CENTRAL_BANK',NULL),
 ('ECB','European Central Bank (yedek)','CENTRAL_BANK',NULL);

INSERT INTO fx_source_assignment (jurisdiction_id, purpose, fx_provider_id, priority, valid_period)
SELECT j.jurisdiction_id, p.purpose, f.fx_provider_id, f.prio, daterange('2025-01-01', NULL)
  FROM jurisdiction j
  CROSS JOIN (VALUES ('TRANSACTION'),('PERIOD_END'),('TAX_REPORTING')) AS p(purpose)
  JOIN LATERAL (
      SELECT fx_provider_id, 1 AS prio FROM fx_provider
       WHERE provider_code = CASE j.iso_country_code WHEN 'TR' THEN 'TCMB' WHEN 'BR' THEN 'BCB_PTAX'
                                  WHEN 'RO' THEN 'BNR' WHEN 'KZ' THEN 'NBK' ELSE 'SAMA' END
      UNION ALL
      SELECT fx_provider_id, 2 FROM fx_provider WHERE provider_code = 'ECB') f ON TRUE;

-- FR-08 yükleme durum makinesi
INSERT INTO state_transition_rule (entity_type, from_state, to_state) VALUES
 ('TOPUP','PENDING','CONFIRMED'), ('TOPUP','PENDING','FAILED'),
 ('TOPUP','CONFIRMED','REFUNDED_PARTIAL'), ('TOPUP','CONFIRMED','REFUNDED_FULL'),
 ('TOPUP','REFUNDED_PARTIAL','REFUNDED_FULL'),
 ('TOPUP','CONFIRMED','CHARGEBACK'), ('TOPUP','REFUNDED_PARTIAL','CHARGEBACK'),
 ('TOPUP','CHARGEBACK','CHARGEBACK_DISPUTE'), ('TOPUP','CHARGEBACK_DISPUTE','CHARGEBACK_WON'),
-- FR-09 çekim durum makinesi
 ('WITHDRAWAL','REQUESTED','PENDING_APPROVAL'), ('WITHDRAWAL','REQUESTED','PROCESSING'),
 ('WITHDRAWAL','REQUESTED','CANCELLED'), ('WITHDRAWAL','PENDING_APPROVAL','PROCESSING'),
 ('WITHDRAWAL','PENDING_APPROVAL','CANCELLED'), ('WITHDRAWAL','PROCESSING','COMPLETED'),
 ('WITHDRAWAL','PROCESSING','FAILED');

-- NFR-14: hata kodu sözlüğü
INSERT INTO error_code (sqlstate, name, category, http_status, is_retryable, message_tr, message_en) VALUES
 ('23505','UNIQUE_VIOLATION','INTEGRITY',409,FALSE,'Bu kayıt zaten mevcut (tekrarlanan istek).','This record already exists (duplicate request).'),
 ('23514','CHECK_VIOLATION','VALIDATION',422,FALSE,'Girilen değer kurallara uymuyor.','The value violates a business rule.'),
 ('23503','FOREIGN_KEY_VIOLATION','INTEGRITY',422,FALSE,'İlişkili kayıt bulunamadı.','A referenced record does not exist.'),
 ('23P01','EXCLUSION_VIOLATION','INTEGRITY',409,FALSE,'Aynı kapsam için geçerlilik tarihleri çakışıyor.','Validity periods overlap for the same scope.'),
 ('40001','SERIALIZATION_FAILURE','CONCURRENCY',503,TRUE,'İşlem yoğunluk nedeniyle tamamlanamadı, tekrar deneniyor.','Concurrent update, retrying.'),
 ('40P01','DEADLOCK_DETECTED','CONCURRENCY',503,TRUE,'İşlem yoğunluk nedeniyle tamamlanamadı, tekrar deneniyor.','Deadlock detected, retrying.'),
 ('55P03','LOCK_NOT_AVAILABLE','CONCURRENCY',503,TRUE,'Kayıt şu anda başka bir işlemde, lütfen tekrar deneyin.','Record is locked, please retry.'),
 ('42501','INSUFFICIENT_PRIVILEGE','SECURITY',403,FALSE,'Bu işlem için yetkiniz yok.','You are not authorised for this operation.'),
 ('22023','INVALID_PARAMETER','VALIDATION',422,FALSE,'Geçersiz parametre.','Invalid parameter value.'),
 ('P0002','NOT_FOUND','VALIDATION',404,FALSE,'Kayıt bulunamadı.','Record not found.'),
 ('MG001','INSUFFICIENT_BALANCE','BUSINESS',422,FALSE,'Kullanılabilir bakiyeniz bu işlem için yetersiz.','Insufficient available balance.'),
 ('MG002','PERIOD_CLOSED','BUSINESS',409,FALSE,'Bu tarih kapalı bir döneme ait; kayıt eklenemez.','The accounting period is closed.'),
 ('MG003','INVALID_STATE_TRANSITION','BUSINESS',409,FALSE,'İşlem mevcut durumda bu adıma geçemez.','Invalid state transition.'),
 ('MG004','UNBALANCED_JOURNAL','INTEGRITY',500,FALSE,'Muhasebe kaydı dengesiz olduğu için işlem geri alındı.','Unbalanced journal entry; rolled back.'),
 ('MG005','APPEND_ONLY_VIOLATION','SECURITY',403,FALSE,'Finansal kayıtlar değiştirilemez veya silinemez; düzeltme ters kayıtla yapılır.','Financial records are append-only.'),
 ('MG006','LIMIT_EXCEEDED','BUSINESS',422,FALSE,'Tutar izin verilen asgari/azami limitlerin dışında.','Amount is outside the allowed limits.'),
 ('MG007','FX_RATE_STALE','EXTERNAL',503,TRUE,'Güncel kur alınamadı; dönüşüm şu anda yapılamıyor.','No sufficiently recent FX rate.'),
 ('MG008','OTP_INVALID','SECURITY',401,FALSE,'Doğrulama kodu hatalı.','Invalid verification code.'),
 ('MG009','OTP_EXPIRED_OR_LOCKED','SECURITY',401,FALSE,'Doğrulama kodunun süresi doldu veya deneme hakkı bitti; yeni kod isteyin.','Code expired or attempts exhausted.'),
 ('MG010','IDEMPOTENCY_CONFLICT','INTEGRITY',409,FALSE,'Aynı istek anahtarı farklı içerikle kullanıldı.','Idempotency key reused with different payload.'),
 ('MG011','NO_VERIFIED_CONTACT','VALIDATION',422,FALSE,'Doğrulanmış bir e-posta veya telefon numaranız yok.','No verified contact point.'),
 ('MG012','AUDIT_KEY_MISSING','SECURITY',500,FALSE,'Denetim izi yazılamadı; işlem durduruldu.','Audit key missing; operation aborted.'),
 ('MGI01','IMPORT_INVALID_VALUE','VALIDATION',422,FALSE,'Satırdaki değer okunamadı.','Row value could not be parsed.'),
 ('MGI02','IMPORT_UNKNOWN_CURRENCY','VALIDATION',422,FALSE,'Para birimi sistemde tanımlı veya aktif değil.','Currency is not defined or inactive.'),
 ('MGI03','IMPORT_DUPLICATE_ROW','INTEGRITY',409,FALSE,'Bu satır daha önce içe aktarılmış.','Row already imported.');
