-- =====================================================================
-- 418 · Gözlemlenebilirlik ve eşik alarmları (NFR-13, S28(e))
--   · Ölçütler ve eşikleri veridir (alarm_threshold): değer eşiği AŞINCA alarm açılır, altına inince kapanır.
--       OUTBOX_PENDING  dış sisteme gönderilmeyi bekleyen kayıt (pencereden eski PENDING) sayısı
--       NOTIFY_LAG      en eski bekleyen bildirimin yaşı (dakika): OTP gibi kritik iletilerin gecikmesi
--       ERROR_RATE      penceredeki sistem hatası sayısı (kullanıcı girişinden doğan doğrulama/iş kuralı hataları hariç)
--       FX_RATE_AGE     son başarılı kur çekiminden bu yana geçen süre (dakika): kur sağlayıcı kesintisi
--       RECON_ROWS      mutabakat sorgularının (DR-09) döndürdüğü satır sayısı: sapma
--   · Her ölçüt için en fazla bir açık alarm; aynı sorun sürerken yenisi açılmaz, son değer güncellenir.
--   · Günlükler (error_log) denetim izinden (audit_log) ayrı tablodur; yazılırken IBAN, kart, e-posta, telefon
--     ve kimlik numarası benzeri değerler maskelenir.
-- =====================================================================
SET search_path = magfi, public;

CREATE TABLE alarm_threshold (
    metric_code     TEXT          PRIMARY KEY CHECK (metric_code IN ('OUTBOX_PENDING','NOTIFY_LAG','ERROR_RATE','FX_RATE_AGE','RECON_ROWS')),
    threshold       NUMERIC(19,4) NOT NULL CHECK (threshold >= 0),
    window_minutes  INT           NOT NULL DEFAULT 0 CHECK (window_minutes BETWEEN 0 AND 10080),
    is_active       BOOLEAN       NOT NULL DEFAULT TRUE,
    description     TEXT          NOT NULL
);
CREATE TRIGGER alarm_threshold_audit AFTER INSERT OR UPDATE OR DELETE ON alarm_threshold
    FOR EACH ROW EXECUTE FUNCTION fn_audit_row('metric_code');

INSERT INTO alarm_threshold (metric_code, threshold, window_minutes, description) VALUES
 ('OUTBOX_PENDING',   50,   30, 'Dış sisteme 30 dakikadan uzun süredir gönderilemeyen kayıt sayısı 50''yi aşarsa'),
 ('NOTIFY_LAG',       15,    0, 'En eski bekleyen bildirim 15 dakikadan eskiyse'),
 ('ERROR_RATE',       20,   60, 'Son 60 dakikada 20''den fazla sistem hatası olursa'),
 ('FX_RATE_AGE',    4320,    0, 'Son başarılı kur çekimi 72 saatten eskiyse (kur kullanım süresiyle aynı)'),
 ('RECON_ROWS',        0,    0, 'Mutabakat sorgularından biri satır döndürürse');

CREATE TABLE alarm (
    alarm_id        BIGINT        GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    metric_code     TEXT          NOT NULL REFERENCES alarm_threshold(metric_code),
    raised_at       TIMESTAMPTZ   NOT NULL DEFAULT now(),
    raised_value    NUMERIC(19,4) NOT NULL,
    threshold       NUMERIC(19,4) NOT NULL,            -- açıldığı andaki eşik
    last_value      NUMERIC(19,4) NOT NULL,
    last_checked_at TIMESTAMPTZ   NOT NULL DEFAULT now(),
    resolved_at     TIMESTAMPTZ,
    CONSTRAINT alarm_resolved CHECK (resolved_at IS NULL OR resolved_at >= raised_at)
);
CREATE UNIQUE INDEX alarm_one_open ON alarm (metric_code) WHERE resolved_at IS NULL;

-- Ölçüt değeri
CREATE FUNCTION fn_metric_value(p_metric TEXT, p_window INT DEFAULT 0) RETURNS NUMERIC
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
    ELSE
        RAISE EXCEPTION 'Bilinmeyen ölçüt: %', p_metric USING ERRCODE = '22023';
    END CASE;
    RETURN v;
END $$;

-- Bütün etkin eşikleri ölçer; yeni açılan alarm sayısını döndürür. Açık alarmın ölçütü eşiğin altına inince kapanır.
CREATE FUNCTION fn_alarm_check() RETURNS INT LANGUAGE plpgsql SET search_path = magfi, public AS $$
DECLARE t RECORD; v NUMERIC; a RECORD; v_new INT := 0;
BEGIN
    FOR t IN SELECT * FROM alarm_threshold WHERE is_active ORDER BY metric_code LOOP
        v := fn_metric_value(t.metric_code, t.window_minutes);
        SELECT * INTO a FROM alarm WHERE metric_code = t.metric_code AND resolved_at IS NULL FOR UPDATE;
        IF v > t.threshold THEN
            IF a.alarm_id IS NULL THEN
                INSERT INTO alarm (metric_code, raised_value, threshold, last_value) VALUES (t.metric_code, v, t.threshold, v);
                -- Hata günlüğünde "Alarm" olarak da görünür (ayrı tablo, denetim izine karışmaz)
                INSERT INTO error_log (sqlstate, routine, message, handling)
                VALUES ('01000', 'fn_alarm_check', format('%s eşiği aşıldı: %s > %s', t.metric_code, v, t.threshold), 'ALERT');
                v_new := v_new + 1;
            ELSE
                UPDATE alarm SET last_value = v, last_checked_at = now() WHERE alarm_id = a.alarm_id;
            END IF;
        ELSIF a.alarm_id IS NOT NULL THEN
            UPDATE alarm SET last_value = v, last_checked_at = now(), resolved_at = now() WHERE alarm_id = a.alarm_id;
        END IF;
    END LOOP;
    -- devre dışı bırakılan ölçütün açık alarmı kapanır
    UPDATE alarm SET resolved_at = now() WHERE resolved_at IS NULL
       AND metric_code IN (SELECT metric_code FROM alarm_threshold WHERE NOT is_active);
    RETURN v_new;
END $$;

-- Yönetim → Hata günlüğü: ölçüt, güncel değer, eşik ve açık alarm
CREATE VIEW v_alarm_status AS
SELECT t.metric_code, t.threshold, t.window_minutes, t.is_active, t.description,
       a.alarm_id, a.raised_at, a.raised_value, a.last_value, a.last_checked_at
  FROM alarm_threshold t
  LEFT JOIN alarm a ON a.metric_code = t.metric_code AND a.resolved_at IS NULL;

-- Günlük maskesi: hata iletisi ve ayrıntısına (ör. "Failing row contains (...)") düşen hassas değerler
CREATE FUNCTION fn_mask_sensitive(p TEXT) RETURNS TEXT LANGUAGE sql IMMUTABLE AS $$
    SELECT regexp_replace(regexp_replace(regexp_replace(regexp_replace(p,
           '\m([A-Z]{2}[0-9]{2})[A-Z0-9]{8,26}([A-Z0-9]{4})\M', '\1****\2', 'g'),        -- IBAN
           '\m[0-9]{7,15}([0-9]{4})\M', '****\1', 'g'),                                   -- 11+ hane: kart, hesap, kimlik
           '\m([A-Za-z0-9])[A-Za-z0-9._%+-]*@([A-Za-z0-9.-]+\.[A-Za-z]{2,})', '\1***@\2', 'g'),   -- e-posta
           '\+[0-9][0-9 ]{8,16}([0-9]{2})\M', '+****\1', 'g')                              -- uluslararası telefon
$$;

CREATE FUNCTION fn_error_log_mask() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    NEW.message := fn_mask_sensitive(NEW.message);
    NEW.detail := fn_mask_sensitive(NEW.detail);
    NEW.context := fn_mask_sensitive(NEW.context);
    RETURN NEW;
END $$;
CREATE TRIGGER error_log_mask BEFORE INSERT ON error_log FOR EACH ROW EXECUTE FUNCTION fn_error_log_mask();

GRANT SELECT ON alarm_threshold, alarm, v_alarm_status TO magfi_app, magfi_auditor, magfi_reporting;
GRANT UPDATE (threshold, window_minutes, is_active) ON alarm_threshold TO magfi_app;
GRANT INSERT, UPDATE (last_value, last_checked_at, resolved_at) ON alarm TO magfi_app;
GRANT EXECUTE ON FUNCTION fn_metric_value(TEXT, INT), fn_alarm_check(), fn_mask_sensitive(TEXT) TO magfi_app;
