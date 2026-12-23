-- =====================================================================
-- 520 · Anlaşma (DTT) oranı ekranla yönetilir (FR-30, FR-51 düzeltmesi)
--   420 `dtt_rate` tablosunu kurdu ve TR → RO/KZ/SA için ÖRNEK %10 tohumladı, ama oranı girecek bir yol yoktu:
--   yeni bir anlaşma ya da oran değişikliği ancak elle SQL ile giriliyordu. Kural kodda değil veritabanında,
--   geçerlilik tarihiyle tutulur (raporun 4.1 ilkesi); o yüzden ekleme de kural fonksiyonlarıyla aynı kalıpta olmalı.
--   Oran vergi anlaşmasından gelir; geçmiş tarihli de olabilir (anlaşma geriye dönük yürürlüğe girebilir),
--   bu yüzden makas kuralının "geçmişe kapalı" koşulu burada yoktur. Çakışmayı tablonun EXCLUDE kısıtı reddeder.
-- =====================================================================
SET search_path = magfi, public;

-- MG050–MG064 dolu (MG053 DAC7 kapsamında, 430); yeni kodlar MG065 ve MG066.
-- NFR-14: kullanıcı RAISE metnini değil bu tablodaki mesajı görür, o yüzden her doğrulamanın kendi kodu var.
INSERT INTO error_code (sqlstate, name, category, http_status, is_retryable, message_tr, message_en) VALUES
 ('MG065','DTT_RATE_INVALID','VALIDATION',422,FALSE,
  'Anlaşma oranı geçersiz: iki ayrı ülke seçilmeli, oran %0 ile %100 arasında olmalı ve başlangıç tarihi dolu olmalıdır.',
  'Invalid treaty rate: pick two different countries, a rate between 0% and 100%, and a start date.'),
 ('MG066','DTT_RATE_PERIOD_INVALID','VALIDATION',422,FALSE,
  'Anlaşma oranının geçerlilik sonu başlangıcından sonra olmalıdır.',
  'The treaty rate must end after it starts.');

-- Yeni oran / sürüm. Aynı ülke çifti için süresiz açık oran varsa başlangıç gününde kapatılır.
CREATE FUNCTION fn_dtt_rate_set(p_source BIGINT, p_residence BIGINT, p_rate NUMERIC, p_from DATE, p_actor BIGINT)
RETURNS BIGINT LANGUAGE plpgsql SET search_path = magfi, public AS $$
DECLARE v_id BIGINT;
BEGIN
    IF NOT fn_is_finance(p_actor) THEN
        RAISE EXCEPTION 'Anlaşma oranını yalnız finans veya yönetici tanımlar' USING ERRCODE = '42501';
    END IF;
    IF p_source IS NULL OR p_residence IS NULL OR p_source = p_residence
       OR p_rate IS NULL OR p_rate < 0 OR p_rate > 1 OR p_from IS NULL THEN
        RAISE EXCEPTION 'Anlaşma oranı geçersiz' USING ERRCODE = 'MG065';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM jurisdiction WHERE jurisdiction_id = p_source AND level = 'COUNTRY')
       OR NOT EXISTS (SELECT 1 FROM jurisdiction WHERE jurisdiction_id = p_residence AND level = 'COUNTRY') THEN
        RAISE EXCEPTION 'Anlaşma oranı ülke düzeyinde tanımlanır' USING ERRCODE = 'MG065';
    END IF;
    UPDATE dtt_rate SET valid_period = daterange(lower(valid_period), p_from)
     WHERE source_country_id = p_source AND residence_country_id = p_residence
       AND upper_inf(valid_period) AND lower(valid_period) < p_from;
    INSERT INTO dtt_rate (source_country_id, residence_country_id, rate, valid_period)
    VALUES (p_source, p_residence, p_rate, daterange(p_from, NULL))
    RETURNING dtt_rate_id INTO v_id;
    RETURN v_id;
END $$;

-- Oranın geçerlilik sonunu yazar (anlaşma feshi ya da yeni protokol). Değişiklik denetim izine gider (420 tetikleyicisi).
CREATE FUNCTION fn_dtt_rate_end(p_id BIGINT, p_until DATE, p_actor BIGINT)
RETURNS VOID LANGUAGE plpgsql SET search_path = magfi, public AS $$
DECLARE r RECORD;
BEGIN
    IF NOT fn_is_finance(p_actor) THEN
        RAISE EXCEPTION 'Anlaşma oranını yalnız finans veya yönetici tanımlar' USING ERRCODE = '42501';
    END IF;
    SELECT * INTO r FROM dtt_rate WHERE dtt_rate_id = p_id FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'Anlaşma oranı bulunamadı' USING ERRCODE = 'P0002'; END IF;
    IF p_until IS NULL OR p_until <= lower(r.valid_period) THEN
        RAISE EXCEPTION 'Geçerlilik sonu başlangıçtan sonra olmalı' USING ERRCODE = 'MG066';
    END IF;
    UPDATE dtt_rate SET valid_period = daterange(lower(valid_period), p_until) WHERE dtt_rate_id = p_id;
END $$;

GRANT EXECUTE ON FUNCTION fn_dtt_rate_set(BIGINT, BIGINT, NUMERIC, DATE, BIGINT),
                          fn_dtt_rate_end(BIGINT, DATE, BIGINT) TO magfi_app;
GRANT SELECT ON dtt_rate TO magfi_app, magfi_auditor, magfi_reporting;
-- Kural tablolarının kalıbı (095, 410, 415): satır eklenir, var olan satırda yalnız geçerlilik sonu yazılabilir.
GRANT INSERT, UPDATE (valid_period) ON dtt_rate TO magfi_app;

-- Ekranın okuduğu liste: oran, ülke adları ve o oranı kullanan geçerli belge sayısı
CREATE VIEW v_dtt_rates AS
SELECT d.dtt_rate_id, d.rate, d.valid_period,
       s.iso_country_code AS source_iso, s.name AS source_name,
       r.iso_country_code AS residence_iso, r.name AS residence_name,
       (SELECT count(*) FROM residency_certificate c
         WHERE c.country_id = d.residence_country_id AND c.valid_period && d.valid_period) AS certificate_count
  FROM dtt_rate d
  JOIN jurisdiction s ON s.jurisdiction_id = d.source_country_id
  JOIN jurisdiction r ON r.jurisdiction_id = d.residence_country_id;
GRANT SELECT ON v_dtt_rates TO magfi_app, magfi_auditor, magfi_reporting;
