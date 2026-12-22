-- NFR-10, S3, S13 dış servis kesintisi: devre kesici ve üstel geri çekilme (migration 450). 00_fixture.sql sonrası; her şey geri alınır.
-- S13 ön koşulu: deneme sınırı 5, geri çekilme üstel (taban 60 sn): 60, 120, 240, 480 sn; 5. başarısızlıkta MANUAL_REVIEW.
SET search_path = magfi, public;
SET magfi.audit_key = 'dev-only-audit-key';
SET magfi.data_key = 'dev-only-data-key';
\set ON_ERROR_STOP 1

BEGIN;
DO $$ DECLARE q1 BIGINT; q2 BIGINT; v_n BIGINT; v_cp RECORD; v_admin BIGINT; v_other BIGINT; i INT; s RECORD; BEGIN
  -- (a) ardışık 3 hata devreyi açar; açıkken çağrı geçmez; bekleme sonunda tek deneme (HALF_OPEN)
  ASSERT fn_breaker_allow('VIES'), 'kapalı devre geçer';
  PERFORM fn_breaker_record('VIES', FALSE, 'zaman aşımı');
  PERFORM fn_breaker_record('VIES', TRUE);
  ASSERT (SELECT failure_count FROM external_service WHERE service_code = 'VIES') = 0, 'başarı hata sayacını sıfırlar';
  PERFORM fn_breaker_record('VIES', FALSE, 'zaman aşımı');
  PERFORM fn_breaker_record('VIES', FALSE, 'zaman aşımı');
  ASSERT fn_breaker_record('VIES', FALSE, 'zaman aşımı') = 'OPEN', '3. hatada açılır';
  ASSERT NOT fn_breaker_allow('VIES'), 'açık devre çağrıyı durdurur';
  UPDATE external_service SET opened_at = now() - INTERVAL '301 seconds' WHERE service_code = 'VIES';   -- 5 dk geçmiş gibi
  ASSERT fn_breaker_allow('VIES'), 'bekleme sonunda tek deneme';
  ASSERT (SELECT state FROM external_service WHERE service_code = 'VIES') = 'HALF_OPEN', 'yarı açık';
  ASSERT NOT fn_breaker_allow('VIES'), 'deneme sürerken ikinci çağrı geçmez';
  ASSERT fn_breaker_record('VIES', FALSE, 'hâlâ yanıt yok') = 'OPEN', 'deneme başarısız: yeniden açılır';
  UPDATE external_service SET opened_at = now() - INTERVAL '301 seconds' WHERE service_code = 'VIES';
  ASSERT fn_breaker_allow('VIES'), 'ikinci deneme';
  ASSERT fn_breaker_record('VIES', TRUE) = 'CLOSED', 'deneme başarılı: kapanır';
  ASSERT (SELECT array_agg(from_state || '>' || to_state ORDER BY breaker_event_id) FROM breaker_event WHERE service_code = 'VIES')
         = ARRAY['CLOSED>OPEN','OPEN>HALF_OPEN','HALF_OPEN>OPEN','OPEN>HALF_OPEN','HALF_OPEN>CLOSED'], 'geçişler kayıtlı';
  BEGIN UPDATE breaker_event SET error = 'x'; RAISE EXCEPTION 'olay kaydı değişti';
  EXCEPTION WHEN SQLSTATE 'MG005' THEN NULL; END;
  RAISE NOTICE 'PASS 450-a devre kesici: 3 ardışık hatada açılır, açıkken servis çağrılmaz, 5 dk sonra tek deneme; geçişler değiştirilemez kayıtta';

  -- (b) S13: NFS-e yanıt vermiyor; outbox kaydı üstel gecikmeyle denenir, 5. başarısızlıkta MANUAL_REVIEW
  INSERT INTO external_compliance_queue (target_system, reference_type, reference_id, payload_hash, residency_region)
  VALUES ('NFSE', 'INVOICE', 1, repeat('c', 64), 'BR') RETURNING queue_id INTO q1;
  FOR i IN 1..4 LOOP
    ASSERT fn_outbox_result(q1, FALSE, NULL, 'NFS-e yanıt vermedi') = 'PENDING', 'denemeye devam';
    ASSERT (SELECT next_attempt_at - now() FROM external_compliance_queue WHERE queue_id = q1)
           = make_interval(secs => 60 * power(2, i - 1)), format('%s. denemeden sonra %s sn', i, 60 * power(2, i - 1));
  END LOOP;
  ASSERT fn_outbox_result(q1, FALSE, NULL, 'NFS-e yanıt vermedi') = 'MANUAL_REVIEW', '5. başarısızlıkta elle inceleme';
  ASSERT (SELECT attempts FROM external_compliance_queue WHERE queue_id = q1) = 5, '5 deneme';
  ASSERT EXISTS (SELECT 1 FROM v_recon_outbox WHERE queue_id = q1), 'outbox mutabakatında listelenir';
  -- servis düzelince kabul ve dış referans
  INSERT INTO external_compliance_queue (target_system, reference_type, reference_id, payload_hash, residency_region)
  VALUES ('NFSE', 'INVOICE', 2, repeat('d', 64), 'BR') RETURNING queue_id INTO q2;
  PERFORM fn_outbox_result(q2, FALSE, NULL, 'NFS-e yanıt vermedi');
  ASSERT fn_outbox_result(q2, TRUE, 'NFSE-2026-000123') = 'ACCEPTED', 'kabul';
  ASSERT (SELECT external_ref FROM external_compliance_queue WHERE queue_id = q2) = 'NFSE-2026-000123', 'dış referans';
  ASSERT fn_outbox_result(q2, FALSE) = 'ACCEPTED', 'kabul edilmiş kayıt yeniden denenmez';
  -- tavan: 6 saat
  ASSERT fn_retry_delay('NFSE', 20) = INTERVAL '6 hours' AND fn_retry_delay('BILINMEYEN', 3) = INTERVAL '240 seconds', 'tavan ve varsayılan';
  RAISE NOTICE 'PASS 450-b S13: outbox kaydı 60, 120, 240, 480 sn arayla denenir, 5. başarısızlıkta MANUAL_REVIEW; düzelince ACCEPTED + dış referans';

  -- (c) kullanıcı bildirimi de üstel geri çekilmeyle, 5 denemede elle incelemeye
  SELECT contact_point_id, crm_account_id, channel INTO v_cp FROM contact_point WHERE is_verified LIMIT 1;
  INSERT INTO notification (crm_account_id, contact_point_id, channel, template_code)
  VALUES (v_cp.crm_account_id, v_cp.contact_point_id, v_cp.channel, 'WITHDRAWAL_STATUS') RETURNING notification_id INTO v_n;
  ASSERT fn_notification_result(v_n, FALSE) = 'QUEUED', 'ilk hata';
  ASSERT (SELECT next_attempt_at - now() FROM notification WHERE notification_id = v_n) = INTERVAL '60 seconds', 'ilk tekrar 60 sn';
  ASSERT fn_notification_result(v_n, FALSE) = 'QUEUED', 'ikinci hata';
  ASSERT (SELECT next_attempt_at - now() FROM notification WHERE notification_id = v_n) = INTERVAL '120 seconds', 'ikinci tekrar 120 sn';
  PERFORM fn_notification_result(v_n, FALSE); PERFORM fn_notification_result(v_n, FALSE);
  ASSERT fn_notification_result(v_n, FALSE) = 'MANUAL_REVIEW', '5. başarısızlıkta elle inceleme';
  RAISE NOTICE 'PASS 450-c bildirim gönderimi üstel geri çekilmeyle yeniden denenir, 5 denemede MANUAL_REVIEW';

  -- (d) yönetici devreyi elle kapatır; başkası kapatamaz; açık devre alarm ölçütüdür (NFR-13)
  PERFORM fn_breaker_record('GIB_EFATURA', FALSE, 'x'); PERFORM fn_breaker_record('GIB_EFATURA', FALSE, 'x');
  PERFORM fn_breaker_record('GIB_EFATURA', FALSE, 'x');
  ASSERT fn_metric_value('BREAKER_OPEN') = 1, 'açık devre sayısı';
  SELECT crm_account_id INTO v_admin FROM crm_account WHERE role = 'PLATFORM_ADMIN' LIMIT 1;
  SELECT crm_account_id INTO v_other FROM crm_account WHERE role = 'ADVERTISER' LIMIT 1;
  BEGIN PERFORM fn_breaker_reset('GIB_EFATURA', v_other); RAISE EXCEPTION 'yetkisiz kapatma';
  EXCEPTION WHEN insufficient_privilege THEN NULL; END;
  PERFORM fn_breaker_reset('GIB_EFATURA', v_admin);
  SELECT * INTO s FROM external_service WHERE service_code = 'GIB_EFATURA';
  ASSERT s.state = 'CLOSED' AND s.failure_count = 0 AND fn_metric_value('BREAKER_OPEN') = 0, 'elle kapatıldı';
  RAISE NOTICE 'PASS 450-d devreyi yalnız yönetici elle kapatır; açık devre NFR-13 alarm ölçütüdür';
END $$;
ROLLBACK;
