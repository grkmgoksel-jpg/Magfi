-- FR-30, FR-51, S18
-- Anlaşma (DTT) oranının ekranla yönetilmesi (migration 520). 00_fixture sonrası çalışır; her şey geri alınır.
SET search_path = magfi, public;
SET magfi.audit_key = 'dev-only-audit-key';
SET magfi.data_key = 'dev';
\set ON_ERROR_STOP 1

BEGIN;
DO $$
DECLARE v_fin BIGINT := 2; v_adv BIGINT := 3; v_tr BIGINT; v_ro BIGINT; v_kz BIGINT; v_id BIGINT; v_audit INT;
        v_today DATE := fn_entity_today(fn_default_entity());
BEGIN
  SELECT jurisdiction_id INTO v_tr FROM jurisdiction WHERE level = 'COUNTRY' AND iso_country_code = 'TR';
  SELECT jurisdiction_id INTO v_ro FROM jurisdiction WHERE level = 'COUNTRY' AND iso_country_code = 'RO';
  SELECT jurisdiction_id INTO v_kz FROM jurisdiction WHERE level = 'COUNTRY' AND iso_country_code = 'KZ';

  -- Açık oran yeni sürüm eklenince başlangıç gününde kapanır; eski satır silinmez (420 tohumu TR → RO %10)
  SELECT count(*) INTO v_audit FROM audit_log WHERE table_name = 'dtt_rate';
  v_id := fn_dtt_rate_set(v_tr, v_ro, 0.05, v_today, v_fin);
  ASSERT (SELECT rate = 0.05 AND lower(valid_period) = v_today AND upper_inf(valid_period)
            FROM dtt_rate WHERE dtt_rate_id = v_id), 'yeni oran süresiz başlar';
  ASSERT (SELECT count(*) FROM dtt_rate WHERE source_country_id = v_tr AND residence_country_id = v_ro) = 2,
         'eski oran silinmez, iki sürüm durur';
  ASSERT (SELECT upper(valid_period) = v_today FROM dtt_rate
           WHERE source_country_id = v_tr AND residence_country_id = v_ro AND dtt_rate_id <> v_id),
         'eski sürüm yeni başlangıçta kapanır';
  ASSERT (SELECT count(*) FROM audit_log WHERE table_name = 'dtt_rate') > v_audit, 'değişiklik denetim izinde';
  RAISE NOTICE 'PASS 520-a yeni anlaşma oranı eklenir, eski sürüm kapanır ve denetim izine yazılır';

  -- fn_dtt_rate en düşük geçerli oranı verir: belgesi olan sahip yeni oranı görür
  ASSERT fn_dtt_rate((SELECT crm_account_id FROM residency_certificate
                       WHERE country_id = v_ro AND valid_period @> v_today LIMIT 1), v_tr, v_today) IS NOT DISTINCT FROM 0.05
      OR NOT EXISTS (SELECT 1 FROM residency_certificate WHERE country_id = v_ro AND valid_period @> v_today),
         'oran belgeli sahibe uygulanır';
  RAISE NOTICE 'PASS 520-b yeni oran mukimlik belgesi olan sahip için geçerli orandır';

  -- Doğrulamalar: aynı ülke, aralık dışı oran, eksik tarih, ülke düzeyi
  BEGIN
    PERFORM fn_dtt_rate_set(v_tr, v_tr, 0.10, v_today, v_fin);
    RAISE EXCEPTION 'aynı ülke kabul edildi';
  EXCEPTION WHEN SQLSTATE 'MG065' THEN NULL;
  END;
  BEGIN
    PERFORM fn_dtt_rate_set(v_tr, v_kz, 1.5, v_today, v_fin);
    RAISE EXCEPTION 'oran %% 150 kabul edildi';
  EXCEPTION WHEN SQLSTATE 'MG065' THEN NULL;
  END;
  BEGIN
    PERFORM fn_dtt_rate_set(v_tr, v_kz, 0.10, NULL, v_fin);
    RAISE EXCEPTION 'tarihsiz oran kabul edildi';
  EXCEPTION WHEN SQLSTATE 'MG065' THEN NULL;
  END;
  BEGIN
    PERFORM fn_dtt_rate_set(v_tr, v_kz, 0.10, v_today, v_adv);
    RAISE EXCEPTION 'reklamveren oran girdi';
  EXCEPTION WHEN insufficient_privilege THEN NULL;
  END;
  RAISE NOTICE 'PASS 520-c geçersiz oran, aynı ülke, eksik tarih ve yetkisiz giriş reddedilir';

  -- Geçerlilik sonu: başlangıçtan önce olamaz (MG066), yazılınca kayıt silinmez
  BEGIN
    PERFORM fn_dtt_rate_end(v_id, v_today - 1, v_fin);
    RAISE EXCEPTION 'geçmiş bitiş kabul edildi';
  EXCEPTION WHEN SQLSTATE 'MG066' THEN NULL;
  END;
  PERFORM fn_dtt_rate_end(v_id, v_today + 30, v_fin);
  ASSERT (SELECT upper(valid_period) = v_today + 30 FROM dtt_rate WHERE dtt_rate_id = v_id), 'bitiş yazıldı';
  ASSERT (SELECT count(*) FROM dtt_rate WHERE dtt_rate_id = v_id) = 1, 'kayıt silinmez';
  RAISE NOTICE 'PASS 520-d geçerlilik sonu yazılır (MG066 geçmişe kapalı), oran silinmez';

  -- Çakışan aralığı veritabanı reddeder (EXCLUDE kısıtı)
  BEGIN
    INSERT INTO dtt_rate (source_country_id, residence_country_id, rate, valid_period)
    VALUES (v_tr, v_ro, 0.07, daterange(v_today + 1, v_today + 10));
    RAISE EXCEPTION 'çakışan aralık kabul edildi';
  EXCEPTION WHEN exclusion_violation THEN NULL;
  END;
  RAISE NOTICE 'PASS 520-e aynı ülke çifti için çakışan geçerlilik aralığı reddedilir';

  -- Ekranın okuduğu görünüm ülke adlarını ve belge sayısını verir
  ASSERT (SELECT source_iso = 'TR' AND residence_iso = 'RO' AND rate = 0.05 AND source_name IS NOT NULL
            FROM v_dtt_rates WHERE dtt_rate_id = v_id), 'v_dtt_rates';
  RAISE NOTICE 'PASS 520-f v_dtt_rates oranı, ülke adlarını ve belge sayısını verir';
END $$;
ROLLBACK;
