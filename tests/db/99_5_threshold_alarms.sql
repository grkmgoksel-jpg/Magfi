-- NFR-13, S28(e) eşik alarmları ve günlük maskesi (migration 418). 00_fixture.sql sonrası çalışır; her şey geri alınır.
SET search_path = magfi, public;
SET magfi.audit_key = 'dev-only-audit-key';
SET magfi.data_key = 'dev-only-data-key';
\set ON_ERROR_STOP 1

BEGIN;
DO $$ DECLARE v_open BIGINT; v_n INT; v_id BIGINT; e RECORD; BEGIN
  -- başlangıçta S28(e) dışındaki ölçütler alarm üretmesin diye eşikler testin kendi içinde yüksek tutulur
  UPDATE alarm_threshold SET is_active = (metric_code IN ('OUTBOX_PENDING','ERROR_RATE','RECON_ROWS'));
  UPDATE external_compliance_queue SET status = 'SENT' WHERE status = 'PENDING';
  ASSERT fn_metric_value('RECON_ROWS') = 0, 'mutabakat sapması yok';
  ASSERT fn_alarm_check() = 0 AND NOT EXISTS (SELECT 1 FROM alarm WHERE resolved_at IS NULL), 'başlangıçta alarm yok';

  -- (a) S28(e): 30 dakikadan eski 51 bekleyen outbox kaydı → eşik 50 aşılır, alarm üretilir
  INSERT INTO external_compliance_queue (target_system, reference_type, reference_id, payload_hash, residency_region, created_at)
  SELECT 'GIB_EFATURA', 'INVOICE', g, repeat('a', 64), 'TR', now() - INTERVAL '1 hour' FROM generate_series(1, 50) g;
  INSERT INTO external_compliance_queue (target_system, reference_type, reference_id, payload_hash, residency_region)
  VALUES ('GIB_EFATURA', 'INVOICE', 999, repeat('b', 64), 'TR');     -- yeni kayıt pencereye girmez
  ASSERT fn_metric_value('OUTBOX_PENDING', 30) = 50 AND fn_alarm_check() = 0, 'eşikte (50) alarm yok';
  INSERT INTO external_compliance_queue (target_system, reference_type, reference_id, payload_hash, residency_region, created_at)
  VALUES ('GIB_EFATURA', 'INVOICE', 51, repeat('a', 64), 'TR', now() - INTERVAL '1 hour');
  ASSERT fn_alarm_check() = 1, 'eşik aşılınca alarm';
  SELECT alarm_id INTO v_open FROM alarm WHERE metric_code = 'OUTBOX_PENDING' AND resolved_at IS NULL;
  ASSERT (SELECT raised_value = 51 AND threshold = 50 FROM alarm WHERE alarm_id = v_open), 'alarm değeri ve eşiği';
  ASSERT EXISTS (SELECT 1 FROM error_log WHERE handling = 'ALERT' AND message LIKE 'OUTBOX_PENDING eşiği aşıldı%'),
         'hata günlüğünde Alarm olarak görünür';
  ASSERT (SELECT alarm_id IS NOT NULL FROM v_alarm_status WHERE metric_code = 'OUTBOX_PENDING'), 'durum görünümünde açık';
  RAISE NOTICE 'PASS 418-a S28(e): outbox birikimi eşiği (50) aşınca alarm üretilir ve hata günlüğünde Alarm olarak görünür';

  -- (b) sorun sürerken yeni alarm açılmaz; birikim erirse alarm kapanır
  INSERT INTO external_compliance_queue (target_system, reference_type, reference_id, payload_hash, residency_region, created_at)
  VALUES ('GIB_EFATURA', 'INVOICE', 52, repeat('a', 64), 'TR', now() - INTERVAL '1 hour');
  ASSERT fn_alarm_check() = 0, 'sorun sürerken yeni alarm yok';
  ASSERT (SELECT count(*) FROM alarm WHERE metric_code = 'OUTBOX_PENDING') = 1, 'tek alarm';
  ASSERT (SELECT last_value FROM alarm WHERE alarm_id = v_open) = 52, 'son değer güncellenir';
  BEGIN INSERT INTO alarm (metric_code, raised_value, threshold, last_value) VALUES ('OUTBOX_PENDING', 1, 1, 1);
        RAISE EXCEPTION 'ikinci açık alarm eklendi';
  EXCEPTION WHEN unique_violation THEN NULL; END;
  UPDATE external_compliance_queue SET status = 'SENT' WHERE status = 'PENDING';
  ASSERT fn_alarm_check() = 0, 'kapanışta yeni alarm yok';
  ASSERT (SELECT resolved_at IS NOT NULL FROM alarm WHERE alarm_id = v_open), 'birikim eriyince kapanır';
  RAISE NOTICE 'PASS 418-b sorun sürerken ikinci alarm açılmaz; değer eşiğin altına inince alarm kapanır';

  -- (c) hata oranı: kullanıcı girişinden doğan hatalar sayılmaz, sistem hataları sayılır
  INSERT INTO error_log (sqlstate, routine, message) SELECT 'MG001', 'test', 'Yetersiz bakiye' FROM generate_series(1, 25);
  ASSERT fn_alarm_check() = 0, 'iş kuralı hataları hata oranına girmez';
  INSERT INTO error_log (sqlstate, routine, message) SELECT 'XX000', 'test', 'beklenmeyen hata' FROM generate_series(1, 21);
  ASSERT fn_metric_value('ERROR_RATE', 60) = 21, 'yalnız sistem hataları sayılır';
  ASSERT fn_alarm_check() = 1, 'sistem hatası eşiği aşınca alarm';
  ASSERT EXISTS (SELECT 1 FROM alarm WHERE metric_code = 'ERROR_RATE' AND resolved_at IS NULL), 'hata oranı alarmı açık';
  RAISE NOTICE 'PASS 418-c son 60 dakikada 20''den fazla sistem hatası alarm üretir; doğrulama/iş kuralı hataları sayılmaz';

  -- (d) kur sağlayıcı kesintisi ve bildirim gecikmesi ölçülür
  ASSERT fn_metric_value('FX_RATE_AGE') = (SELECT floor(extract(epoch FROM now() - max(fetched_at)) / 60) FROM fx_rate
                                             WHERE review_status = 'ACCEPTED' AND NOT is_fallback), 'son kur çekiminin yaşı';
  UPDATE alarm_threshold SET is_active = TRUE WHERE metric_code = 'FX_RATE_AGE';
  BEGIN UPDATE alarm_threshold SET threshold = -1 WHERE metric_code = 'NOTIFY_LAG'; RAISE EXCEPTION 'eksi eşik';
  EXCEPTION WHEN check_violation THEN NULL; END;
  UPDATE alarm_threshold SET threshold = 0 WHERE metric_code = 'FX_RATE_AGE';
  v_n := fn_alarm_check();
  ASSERT (fn_metric_value('FX_RATE_AGE') > 0) = EXISTS (SELECT 1 FROM alarm WHERE metric_code = 'FX_RATE_AGE' AND resolved_at IS NULL),
         'kur yaşı eşiği aşınca alarm';
  ASSERT fn_metric_value('NOTIFY_LAG') >= 0, 'bildirim gecikmesi ölçülür';
  UPDATE alarm_threshold SET is_active = FALSE WHERE metric_code = 'FX_RATE_AGE';
  PERFORM fn_alarm_check();
  ASSERT NOT EXISTS (SELECT 1 FROM alarm WHERE metric_code = 'FX_RATE_AGE' AND resolved_at IS NULL), 'devre dışı ölçütün alarmı kapanır';
  RAISE NOTICE 'PASS 418-d kur yaşı, bildirim gecikmesi ve mutabakat sapması ölçülür; devre dışı ölçütün alarmı kapanır';

  -- (e) günlük maskelenir ve denetim izinden ayrıdır
  INSERT INTO error_log (sqlstate, routine, message, detail)
  VALUES ('23514', 'test', 'Çekim reddedildi: TR330006100519786457841326 ayse.yilmaz@example.com',
          'Failing row contains (4111111111111111, +90 532 123 45 67, 12345678901)')
  RETURNING * INTO e;
  ASSERT e.message = 'Çekim reddedildi: TR33****1326 a***@example.com', format('ileti maskeli: %s', e.message);
  ASSERT e.detail NOT LIKE '%4111111111111111%' AND e.detail LIKE '%****1111%' AND e.detail NOT LIKE '%532 123 45%'
     AND e.detail NOT LIKE '%12345678901%', format('ayrıntı maskeli: %s', e.detail);
  ASSERT NOT EXISTS (SELECT 1 FROM audit_log WHERE table_name = 'error_log'), 'günlük denetim izine yazılmaz';
  RAISE NOTICE 'PASS 418-e hata günlüğünde IBAN, kart, e-posta, telefon ve kimlik numarası maskelenir; günlük denetim izinden ayrıdır';
END $$;
ROLLBACK;
