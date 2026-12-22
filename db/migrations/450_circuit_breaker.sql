-- =====================================================================
-- 450 · Dış servis kesintilerine dayanıklılık (NFR-10, S3, S13)
--   · Devre kesici (circuit breaker) her dış servis için veridir (external_service):
--       CLOSED     çağrılar geçer; ardışık hata sayısı eşiğe ulaşınca OPEN
--       OPEN       servis çağrılmaz (uzun zaman aşımı beklenmez); bekleme süresi dolunca tek deneme için HALF_OPEN
--       HALF_OPEN  deneme başarılıysa CLOSED, başarısızsa yeniden OPEN
--     Geçişler değiştirilemez breaker_event satırı olarak kaydedilir.
--   · Bekleyen dış bildirimler (external_compliance_queue) ve kullanıcı bildirimleri (notification) üstel geri çekilmeyle
--     yeniden denenir: gecikme = taban × 2^(deneme − 1), en çok tavan; deneme sınırında MANUAL_REVIEW.
--     Devre açıkken kayıt denenmez, deneme hakkı harcanmaz.
--   · Canlı harcama dış servisi beklemez: e-belge outbox'a yazılır (FR-41), VIES yanıt vermezse standart KDV (FR-29).
-- =====================================================================
SET search_path = magfi, public;

CREATE TABLE external_service (
    service_code       TEXT        PRIMARY KEY CHECK (service_code ~ '^[A-Z][A-Z0-9_]{1,30}$'),
    description        TEXT        NOT NULL,
    state              TEXT        NOT NULL DEFAULT 'CLOSED' CHECK (state IN ('CLOSED','OPEN','HALF_OPEN')),
    failure_count      INT         NOT NULL DEFAULT 0 CHECK (failure_count >= 0),
    failure_threshold  INT         NOT NULL DEFAULT 3 CHECK (failure_threshold BETWEEN 1 AND 100),
    open_seconds       INT         NOT NULL DEFAULT 300 CHECK (open_seconds BETWEEN 5 AND 86400),
    retry_base_seconds INT         NOT NULL DEFAULT 60 CHECK (retry_base_seconds BETWEEN 1 AND 3600),
    retry_max_seconds  INT         NOT NULL DEFAULT 21600 CHECK (retry_max_seconds BETWEEN 60 AND 604800),
    opened_at          TIMESTAMPTZ,
    last_success_at    TIMESTAMPTZ,
    last_failure_at    TIMESTAMPTZ,
    last_error         TEXT,
    CONSTRAINT external_service_opened CHECK ((state = 'CLOSED') = (opened_at IS NULL)),
    CONSTRAINT external_service_retry CHECK (retry_max_seconds >= retry_base_seconds)
);
CREATE TRIGGER external_service_audit AFTER UPDATE OF failure_threshold, open_seconds, retry_base_seconds, retry_max_seconds
    ON external_service FOR EACH ROW EXECUTE FUNCTION fn_audit_row('service_code');

INSERT INTO external_service (service_code, description) VALUES
 ('VIES',         'AB KDV numarası doğrulaması (FR-29)'),
 ('GIB_EFATURA',  'GİB e-Fatura gönderimi (FR-41)'),
 ('NFSE',         'Brezilya NFS-e gönderimi (FR-41)'),
 ('FX_TCMB',      'TCMB kur bülteni (FR-15)'),
 ('FX_ECB',       'ECB kurları (FR-17)'),
 ('FX_MARKET',    'Piyasa kuru yedeği (FR-17)'),
 ('SANCTIONS',    'Yaptırım listesi taraması (FR-36)'),
 ('TELEGRAM',     'Telegram bildirimi (FR-64)'),
 ('EMAIL',        'E-posta bildirimi (FR-64)');

CREATE TABLE breaker_event (
    breaker_event_id BIGINT      GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    service_code     TEXT        NOT NULL REFERENCES external_service(service_code),
    from_state       TEXT        NOT NULL,
    to_state         TEXT        NOT NULL,
    failure_count    INT         NOT NULL,
    error            TEXT,
    occurred_at      TIMESTAMPTZ NOT NULL DEFAULT now()
);
CREATE INDEX breaker_event_service ON breaker_event (service_code, occurred_at DESC);
CREATE TRIGGER breaker_event_append_only BEFORE UPDATE OR DELETE ON breaker_event
    FOR EACH ROW EXECUTE FUNCTION fn_append_only();

ALTER TABLE notification ADD COLUMN next_attempt_at TIMESTAMPTZ NOT NULL DEFAULT now();

-- Çağrıdan önce: servis çağrılabilir mi? OPEN'da bekleme süresi dolduysa tek deneme için HALF_OPEN'a geçer.
CREATE FUNCTION fn_breaker_allow(p_service TEXT) RETURNS BOOLEAN LANGUAGE plpgsql SET search_path = magfi, public AS $$
DECLARE s RECORD;
BEGIN
    SELECT * INTO s FROM external_service WHERE service_code = p_service FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'Tanımsız dış servis: %', p_service USING ERRCODE = '22023'; END IF;
    IF s.state = 'CLOSED' THEN RETURN TRUE; END IF;
    IF s.state = 'OPEN' AND now() >= s.opened_at + make_interval(secs => s.open_seconds) THEN
        UPDATE external_service SET state = 'HALF_OPEN', opened_at = now() WHERE service_code = p_service;
        INSERT INTO breaker_event (service_code, from_state, to_state, failure_count) VALUES (p_service, 'OPEN', 'HALF_OPEN', s.failure_count);
        RETURN TRUE;
    END IF;
    -- HALF_OPEN'da deneme sürerken başka çağrı geçmez; deneme yanıtsız kalırsa bekleme süresi sonunda yeni deneme
    IF s.state = 'HALF_OPEN' AND now() >= s.opened_at + make_interval(secs => s.open_seconds) THEN
        UPDATE external_service SET opened_at = now() WHERE service_code = p_service;
        RETURN TRUE;
    END IF;
    RETURN FALSE;
END $$;

-- Çağrıdan sonra: sonucu yazar, gerekirse devreyi açar/kapatır. Yeni durumu döndürür.
CREATE FUNCTION fn_breaker_record(p_service TEXT, p_ok BOOLEAN, p_error TEXT DEFAULT NULL) RETURNS TEXT
LANGUAGE plpgsql SET search_path = magfi, public AS $$
DECLARE s RECORD; v_to TEXT;
BEGIN
    SELECT * INTO s FROM external_service WHERE service_code = p_service FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'Tanımsız dış servis: %', p_service USING ERRCODE = '22023'; END IF;
    IF p_ok THEN
        UPDATE external_service SET state = 'CLOSED', failure_count = 0, opened_at = NULL, last_success_at = now()
         WHERE service_code = p_service;
        v_to := 'CLOSED';
    ELSE
        v_to := CASE WHEN s.state = 'HALF_OPEN' OR s.failure_count + 1 >= s.failure_threshold THEN 'OPEN' ELSE s.state END;
        UPDATE external_service SET failure_count = failure_count + 1, last_failure_at = now(), last_error = left(p_error, 500),
               state = v_to, opened_at = CASE WHEN v_to = 'OPEN' AND s.state <> 'OPEN' THEN now()
                                              WHEN v_to = 'OPEN' THEN COALESCE(s.opened_at, now()) ELSE s.opened_at END
         WHERE service_code = p_service;
    END IF;
    IF v_to <> s.state THEN
        INSERT INTO breaker_event (service_code, from_state, to_state, failure_count, error)
        VALUES (p_service, s.state, v_to, CASE WHEN p_ok THEN 0 ELSE s.failure_count + 1 END, left(p_error, 500));
    END IF;
    RETURN v_to;
END $$;

-- Yönetici devreyi elle kapatabilir (servis düzeldi, beklemeden denensin)
CREATE FUNCTION fn_breaker_reset(p_service TEXT, p_actor BIGINT) RETURNS VOID LANGUAGE plpgsql SET search_path = magfi, public AS $$
DECLARE s RECORD;
BEGIN
    IF NOT EXISTS (SELECT 1 FROM crm_account WHERE crm_account_id = p_actor AND role = 'PLATFORM_ADMIN') THEN
        RAISE EXCEPTION 'Devreyi yalnız yönetici kapatır' USING ERRCODE = '42501';
    END IF;
    SELECT * INTO s FROM external_service WHERE service_code = p_service FOR UPDATE;
    IF NOT FOUND OR s.state = 'CLOSED' THEN RETURN; END IF;
    UPDATE external_service SET state = 'CLOSED', failure_count = 0, opened_at = NULL WHERE service_code = p_service;
    INSERT INTO breaker_event (service_code, from_state, to_state, failure_count, error)
    VALUES (p_service, s.state, 'CLOSED', 0, format('Yönetici #%s elle kapattı', p_actor));
END $$;

-- Üstel geri çekilme: taban × 2^(deneme − 1), en çok tavan; tanımsız servis için 60 sn taban, 6 saat tavan
CREATE FUNCTION fn_retry_delay(p_service TEXT, p_attempt INT) RETURNS INTERVAL LANGUAGE sql STABLE SET search_path = magfi, public AS $$
    SELECT make_interval(secs => LEAST(COALESCE(s.retry_max_seconds, 21600)::NUMERIC,
                                       COALESCE(s.retry_base_seconds, 60) * power(2::NUMERIC, GREATEST(p_attempt, 1) - 1)))
      FROM (SELECT 1) one LEFT JOIN external_service s ON s.service_code = p_service;
$$;

-- Outbox: gönderim sonucu. Başarısızlıkta deneme sayısı artar, sonraki deneme üstel gecikmeyle; sınırda MANUAL_REVIEW.
CREATE FUNCTION fn_outbox_result(p_queue BIGINT, p_ok BOOLEAN, p_external_ref TEXT DEFAULT NULL, p_error TEXT DEFAULT NULL,
                                 p_final BOOLEAN DEFAULT FALSE) RETURNS TEXT
LANGUAGE plpgsql SET search_path = magfi, public AS $$
DECLARE q RECORD; v_status TEXT;
BEGIN
    SELECT * INTO q FROM external_compliance_queue WHERE queue_id = p_queue FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'Outbox kaydı bulunamadı' USING ERRCODE = 'P0002'; END IF;
    IF q.status <> 'PENDING' THEN RETURN q.status; END IF;
    IF p_ok THEN
        v_status := 'ACCEPTED';
        UPDATE external_compliance_queue SET status = v_status, attempts = attempts + 1, external_ref = p_external_ref,
               updated_at = now() WHERE queue_id = p_queue;
    ELSE
        -- p_final: belge kendisi hatalı (ör. şema), yeniden denemek düzeltmez
        v_status := CASE WHEN p_final OR q.attempts + 1 >= q.max_attempts THEN 'MANUAL_REVIEW' ELSE 'PENDING' END;
        UPDATE external_compliance_queue SET attempts = attempts + 1, status = v_status, updated_at = now(),
               next_attempt_at = now() + fn_retry_delay(q.target_system, q.attempts + 1)
         WHERE queue_id = p_queue;
    END IF;
    RETURN v_status;
END $$;

-- Kullanıcı bildirimi: gönderim sonucu (aynı geri çekilme kuralı, kanal = servis)
CREATE FUNCTION fn_notification_result(p_notification BIGINT, p_ok BOOLEAN, p_provider TEXT DEFAULT NULL) RETURNS TEXT
LANGUAGE plpgsql SET search_path = magfi, public AS $$
DECLARE n RECORD; v_status TEXT;
BEGIN
    SELECT * INTO n FROM notification WHERE notification_id = p_notification FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'Bildirim bulunamadı' USING ERRCODE = 'P0002'; END IF;
    IF n.status <> 'QUEUED' THEN RETURN n.status; END IF;
    IF p_ok THEN
        v_status := 'SENT';
        UPDATE notification SET status = v_status, sent_at = now(), provider = p_provider, attempts = attempts + 1
         WHERE notification_id = p_notification;
    ELSE
        v_status := CASE WHEN n.attempts + 1 >= 5 THEN 'MANUAL_REVIEW' ELSE 'QUEUED' END;
        UPDATE notification SET attempts = attempts + 1, status = v_status,
               next_attempt_at = now() + fn_retry_delay(n.channel, n.attempts + 1)
         WHERE notification_id = p_notification;
    END IF;
    RETURN v_status;
END $$;

CREATE VIEW v_breaker_status AS
SELECT s.*, (SELECT count(*) FROM external_compliance_queue q WHERE q.target_system = s.service_code AND q.status = 'PENDING') AS pending,
       (SELECT max(e.occurred_at) FROM breaker_event e WHERE e.service_code = s.service_code) AS last_change
  FROM external_service s;

-- NFR-13 ile bağ: açık devre de bir alarm ölçütüdür
ALTER TABLE alarm_threshold DROP CONSTRAINT alarm_threshold_metric_code_check;
ALTER TABLE alarm_threshold ADD CONSTRAINT alarm_threshold_metric_code_check
    CHECK (metric_code IN ('OUTBOX_PENDING','NOTIFY_LAG','ERROR_RATE','FX_RATE_AGE','RECON_ROWS','BREAKER_OPEN'));
INSERT INTO alarm_threshold (metric_code, threshold, window_minutes, description)
VALUES ('BREAKER_OPEN', 0, 0, 'Bir dış servisin devre kesicisi açılırsa');

-- 418'deki tanım; yalnız BREAKER_OPEN ölçütü eklendi
CREATE OR REPLACE FUNCTION fn_metric_value(p_metric TEXT, p_window INT DEFAULT 0) RETURNS NUMERIC
LANGUAGE plpgsql STABLE SET search_path = magfi, public AS $$
DECLARE v NUMERIC;
BEGIN
    CASE p_metric
    WHEN 'OUTBOX_PENDING' THEN
        SELECT count(*) INTO v FROM external_compliance_queue
         WHERE status = 'PENDING' AND created_at <= now() - make_interval(mins => p_window);
    WHEN 'NOTIFY_LAG' THEN
        SELECT COALESCE(floor(extract(epoch FROM now() - min(created_at)) / 60), 0) INTO v FROM notification WHERE status = 'QUEUED';
    WHEN 'ERROR_RATE' THEN
        SELECT count(*) INTO v FROM error_log e LEFT JOIN error_code c USING (sqlstate)
         WHERE e.occurred_at > now() - make_interval(mins => GREATEST(p_window, 1))
           AND e.handling <> 'ALERT'
           AND COALESCE(c.category, 'UNKNOWN') NOT IN ('VALIDATION','BUSINESS','SECURITY');
    WHEN 'FX_RATE_AGE' THEN
        SELECT COALESCE(floor(extract(epoch FROM now() - max(fetched_at)) / 60), 999999) INTO v FROM fx_rate
         WHERE review_status = 'ACCEPTED' AND NOT is_fallback;
    WHEN 'RECON_ROWS' THEN
        SELECT (SELECT count(*) FROM v_recon_journal_balance) + (SELECT count(*) FROM v_recon_wallet_ledger)
             + (SELECT count(*) FROM v_recon_escrow) INTO v;
    WHEN 'BREAKER_OPEN' THEN
        SELECT count(*) INTO v FROM external_service WHERE state <> 'CLOSED';
    ELSE
        RAISE EXCEPTION 'Bilinmeyen ölçüt: %', p_metric USING ERRCODE = '22023';
    END CASE;
    RETURN v;
END $$;

GRANT SELECT ON external_service, breaker_event, v_breaker_status TO magfi_app, magfi_auditor, magfi_reporting;
GRANT UPDATE (state, failure_count, opened_at, last_success_at, last_failure_at, last_error,
              failure_threshold, open_seconds, retry_base_seconds, retry_max_seconds) ON external_service TO magfi_app;
GRANT INSERT ON breaker_event TO magfi_app;
GRANT UPDATE (next_attempt_at) ON notification TO magfi_app;
GRANT EXECUTE ON FUNCTION fn_breaker_allow(TEXT), fn_breaker_record(TEXT, BOOLEAN, TEXT), fn_breaker_reset(TEXT, BIGINT),
                          fn_retry_delay(TEXT, INT), fn_outbox_result(BIGINT, BOOLEAN, TEXT, TEXT, BOOLEAN),
                          fn_notification_result(BIGINT, BOOLEAN, TEXT), fn_metric_value(TEXT, INT) TO magfi_app;
