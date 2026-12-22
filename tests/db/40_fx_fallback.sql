-- S24 (Kur Teklifi ve Kur Sapma Kontrolü) yedek kaynak bacağı; sapma bacağı 10_tests.sql S31(c)'de.
-- 220: yedek kur (FR-17). Her şey geri alınır.
SET search_path = magfi, public;
\set ON_ERROR_STOP 1
BEGIN;
DO $$ DECLARE f BIGINT; t BIGINT; q RECORD; BEGIN
  SELECT fx_provider_id INTO f FROM fx_provider WHERE provider_code = 'FRANKFURTER';
  SELECT fx_provider_id INTO t FROM fx_provider WHERE provider_code = 'TCMB';
  -- Deneme kurları gelecekteki bir saate değil, bu ana göre yazılır; NOK ve SEK başka testte kullanılmaz.
  DELETE FROM fx_rate WHERE base_currency IN ('NOK','SEK') OR quote_currency IN ('NOK','SEK');
  INSERT INTO fx_rate (base_currency, quote_currency, rate, rate_type, fx_provider_id, valid_from) VALUES
    ('NOK','TRY',5,'BUY',t,now() - INTERVAL '80 hours'), ('NOK','TRY',5,'SELL',t,now() - INTERVAL '80 hours');
  BEGIN PERFORM fn_fx_rate('NOK','TRY'); RAISE EXCEPTION 'beklenen MG007 gelmedi';
  EXCEPTION WHEN SQLSTATE 'MG007' THEN NULL; END;
  INSERT INTO fx_rate (base_currency, quote_currency, rate, rate_type, fx_provider_id, valid_from, is_fallback) VALUES
    ('NOK','TRY',6,'REFERENCE',f,now() - INTERVAL '1 hour',TRUE), ('SEK','TRY',4,'REFERENCE',f,now() - INTERVAL '30 hours',TRUE);
  ASSERT (SELECT rate FROM fn_fx_rate('NOK','TRY')) = 6, 'TCMB süresi dolunca yedek';
  ASSERT (SELECT rate FROM fn_fx_rate('TRY','NOK')) = round(1/6.0, 10), 'ters yön';
  BEGIN PERFORM fn_fx_rate('NOK','SEK'); RAISE EXCEPTION 'eski yedek kullanıldı';
  EXCEPTION WHEN SQLSTATE 'MG007' THEN NULL; END;
  INSERT INTO fx_rate (base_currency, quote_currency, rate, rate_type, fx_provider_id, valid_from, is_fallback, review_status)
  VALUES ('SEK','TRY',40,'REFERENCE',f,now() - INTERVAL '1 hour',TRUE,'MANUAL_REVIEW');
  BEGIN PERFORM fn_fx_rate('NOK','SEK'); RAISE EXCEPTION 'incelemedeki kur kullanıldı';
  EXCEPTION WHEN SQLSTATE 'MG007' THEN NULL; END;
  INSERT INTO fx_rate (base_currency, quote_currency, rate, rate_type, fx_provider_id, valid_from, is_fallback)
  VALUES ('SEK','TRY',4,'REFERENCE',f,now() - INTERVAL '2 hours',TRUE);
  SELECT * INTO q FROM fn_fx_rate('NOK','SEK');
  ASSERT q.rate = 1.5 AND (SELECT is_fallback FROM fx_rate WHERE fx_rate_id = q.rate_id), 'çapraz yedek kur işaretli';
  INSERT INTO fx_rate (base_currency, quote_currency, rate, rate_type, fx_provider_id, valid_from) VALUES ('NOK','TRY',5.5,'BUY',t,now() - INTERVAL '3 hours');
  ASSERT (SELECT rate FROM fn_fx_rate('NOK','TRY')) = 5.5, 'güncel TCMB kuru yedekten önce gelir';
  RAISE NOTICE 'PASS FR-17 TCMB kurunun süresi dolunca yedek kur; eski veya incelemedeki kur kullanılmaz';
END $$;
ROLLBACK;
