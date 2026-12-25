-- FR-15, FR-16, FR-17: kur kaynağının atama tablosundan seçilmesi ve çapraz kurun bacakları (migration 610).
-- 00_fixture.sql sonrası çalışır; her şey geri alınır.
SET search_path = magfi, public;
SET magfi.audit_key = 'dev-only-audit-key';
SET magfi.data_key = 'dev-only-data-key';
\set ON_ERROR_STOP 1

BEGIN;
DO $$ DECLARE br BIGINT; tr BIGINT; v_fin BIGINT; p_tcmb BIGINT; p_bcb BIGINT; p_ecb BIGINT; p_fr BIGINT; q RECORD; q2 RECORD; r fx_rate; v_day DATE; BEGIN
  SELECT jurisdiction_id INTO br FROM jurisdiction WHERE iso_country_code = 'BR' AND level = 'COUNTRY';
  SELECT jurisdiction_id INTO tr FROM jurisdiction WHERE iso_country_code = 'TR' AND level = 'COUNTRY';
  SELECT fx_provider_id INTO p_tcmb FROM fx_provider WHERE provider_code = 'TCMB';
  SELECT fx_provider_id INTO p_bcb FROM fx_provider WHERE provider_code = 'BCB_PTAX';
  SELECT fx_provider_id INTO p_ecb FROM fx_provider WHERE provider_code = 'ECB';
  SELECT fx_provider_id INTO p_fr FROM fx_provider WHERE provider_code = 'FRANKFURTER';
  SELECT min(crm_account_id) INTO v_fin FROM crm_account WHERE role = 'FINANCE';
  v_day := fn_entity_today(fn_default_entity());
  UPDATE fx_rate SET review_status = 'REJECTED' WHERE base_currency IN ('USD','BRL') OR quote_currency IN ('USD','BRL');
  INSERT INTO fx_rate (base_currency, quote_currency, rate, rate_type, fx_provider_id, valid_from) VALUES
    ('USD','TRY',40,'BUY',p_tcmb,now() - INTERVAL '1 hour'), ('USD','TRY',40,'SELL',p_tcmb,now() - INTERVAL '1 hour'),
    ('BRL','TRY',8,'BUY',p_ecb,now() - INTERVAL '1 hour'), ('BRL','TRY',8,'SELL',p_ecb,now() - INTERVAL '1 hour');
  -- FR-15: çapraz kurun ara para birimi ve iki bacağı
  SELECT * INTO q FROM fn_fx_rate('USD','BRL', br);
  SELECT * INTO r FROM fx_rate WHERE fx_rate_id = q.rate_id;
  ASSERT q.rate = 5 AND r.pivot_currency = 'TRY' AND (SELECT (base_currency, fx_provider_id) = ('USD'::CHAR(3), p_tcmb) FROM fx_rate WHERE fx_rate_id = r.base_leg_rate_id)
     AND (SELECT (base_currency, fx_provider_id) = ('BRL'::CHAR(3), p_ecb) FROM fx_rate WHERE fx_rate_id = r.quote_leg_rate_id), r::TEXT;
  SELECT * INTO q2 FROM fn_fx_rate('USD','BRL', br);
  ASSERT q2.rate_id = q.rate_id, 'aynı işlemde aynı kayıt';
  RAISE NOTICE 'PASS 610-a FR-15 çapraz kur ara para birimini ve kullanılan iki kur kaydını saklar';

  -- FR-16: ülkenin birinci kaynağı (BCB) kur yayımlarsa Brezilya'da o, Türkiye'de atanmadığı için eskisi
  INSERT INTO fx_rate (base_currency, quote_currency, rate, rate_type, fx_provider_id, valid_from) VALUES ('USD','BRL',5.5,'BUY',p_bcb,now() - INTERVAL '30 minutes');
  ASSERT (SELECT rate FROM fn_fx_rate('USD','BRL', br)) = 5.5 AND (SELECT rate FROM fn_fx_rate('USD','BRL', tr)) = 5, 'ülkeye göre kaynak';
  -- amaç: beyan kaynağı işlem kaynağından ayrı seçilebilir
  INSERT INTO fx_rate (base_currency, quote_currency, rate, rate_type, fx_provider_id, valid_from) VALUES ('USD','BRL',5.2,'BUY',p_ecb,now() - INTERVAL '20 minutes');
  PERFORM fn_fx_source_set(br, 'TAX_REPORTING', 2, NULL, NULL, v_day, v_fin);
  PERFORM fn_fx_source_set(br, 'TAX_REPORTING', 1, p_ecb, 72, v_day, v_fin);
  ASSERT (SELECT rate FROM fn_fx_rate('USD','BRL', br, 'TAX_REPORTING')) = 5.2 AND (SELECT rate FROM fn_fx_rate('USD','BRL', br)) = 5.5, 'amaca göre kaynak';
  -- yaş sınırı atamadadır; süresi dolan kaynaktan sıradakine geçilir
  PERFORM fn_fx_source_set(br, 'TRANSACTION', 1, p_bcb, 1, v_day, v_fin);
  UPDATE fx_rate SET valid_from = now() - INTERVAL '2 hours' WHERE fx_provider_id = p_bcb AND base_currency = 'USD';
  ASSERT (SELECT rate FROM fn_fx_rate('USD','BRL', br)) = 5.2, 'yaş sınırı';
  RAISE NOTICE 'PASS 610-b FR-16 kur kaynağı ülke, amaç, öncelik ve yaş sınırına göre atama tablosundan seçilir';

  -- atanmamış sağlayıcı kullanılmaz; hiç atama yoksa yalnız 24 saatlik piyasa kuru
  UPDATE fx_source_assignment SET valid_period = daterange(lower(valid_period), v_day) WHERE valid_period @> v_day AND lower(valid_period) < v_day;
  DELETE FROM fx_source_assignment WHERE valid_period @> v_day;
  BEGIN PERFORM fn_fx_rate('USD','BRL', br); RAISE EXCEPTION 'atanmamış kaynak kullanıldı'; EXCEPTION WHEN SQLSTATE 'MG007' THEN NULL; END;
  INSERT INTO fx_rate (base_currency, quote_currency, rate, rate_type, fx_provider_id, valid_from, is_fallback) VALUES
    ('USD','TRY',42,'REFERENCE',p_fr,now() - INTERVAL '1 hour',TRUE), ('BRL','TRY',7,'REFERENCE',p_fr,now() - INTERVAL '1 hour',TRUE);
  SELECT * INTO q FROM fn_fx_rate('USD','BRL', br);
  ASSERT q.rate = 6 AND (SELECT is_fallback AND pivot_currency = 'TRY' FROM fx_rate WHERE fx_rate_id = q.rate_id), 'işaretli yedek';
  ASSERT (SELECT rate FROM fn_fx_closing_rate('USD','TRY', now(), tr)) IS NULL, 'dönem sonu kuru da atamadan';
  PERFORM fn_fx_source_set(tr, 'PERIOD_END', 1, p_tcmb, 72, v_day, v_fin);
  ASSERT (SELECT rate FROM fn_fx_closing_rate('USD','TRY', now(), tr)) = 40, 'atanınca bulunur';
  RAISE NOTICE 'PASS 610-c atanmamış kaynağın kuru kullanılmaz; son çare işaretli piyasa kuru, dönem sonu kuru PERIOD_END atamasından';

  BEGIN PERFORM fn_fx_source_set(br, 'TRANSACTION', 1, p_bcb, 72, v_day - 1, v_fin); RAISE EXCEPTION 'geçmişe atama'; EXCEPTION WHEN SQLSTATE 'MG077' THEN NULL; END;
  BEGIN PERFORM fn_fx_source_set(br, 'TRANSACTION', 1, p_bcb, 72, v_day, 3); RAISE EXCEPTION 'yetkisiz atama'; EXCEPTION WHEN insufficient_privilege THEN NULL; END;
  RAISE NOTICE 'PASS 610-d atama yalnız finans tarafından, bugünden itibaren değişir';
END $$;
ROLLBACK;
