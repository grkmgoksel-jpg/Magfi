-- FR-60, FR-42: şüpheli işlem bildirimi (STR) ve DAC7 kayıtları kendi dosya biçimiyle kuyruğa girer (services/edoc eklentileri).
-- NFR-13, NFR-08: kritik işlemlerin süresi ölçülür, p95 eşiği aşılırsa alarm açılır; mutabakat ölçütü outbox ve ekstre farklarını da sayar.
SET search_path = magfi, public;

INSERT INTO external_service (service_code, description) VALUES
 ('STR',  'Şüpheli işlem bildirimi (FR-60)'), ('DAC7', 'DAC7 satıcı bildirimi (FR-42)') ON CONFLICT (service_code) DO NOTHING;
ALTER TABLE edocument_format DROP CONSTRAINT edocument_format_kind_check;
ALTER TABLE edocument_format ADD CONSTRAINT edocument_format_kind_check CHECK (kind IN ('INVOICE','WITHHOLDING','LEDGER','STR','DAC7'));
INSERT INTO edocument_format (format_code, country_code, kind, service_code, description) VALUES
 ('STR-XML',  'TR', 'STR',  'STR',  'Şüpheli işlem bildirimi (STR)'),
 ('DAC7-XML', 'RO', 'DAC7', 'DAC7', 'DAC7 satıcı bildirimi (DPI)');

-- Biçim kuyruğa yazılırken belirlenir; eski kayıtlar da eklentiyle işlenir
CREATE FUNCTION fn_outbox_format() RETURNS trigger LANGUAGE plpgsql SET search_path = magfi, public AS $$
BEGIN
    NEW.document_format := CASE NEW.reference_type WHEN 'AML_CASE' THEN 'STR-XML' WHEN 'DAC7_SELLER_YEAR' THEN 'DAC7-XML' END;
    RETURN NEW;
END $$;
CREATE TRIGGER external_compliance_queue_format BEFORE INSERT ON external_compliance_queue FOR EACH ROW
    WHEN (NEW.document_format IS NULL AND NEW.reference_type IN ('AML_CASE','DAC7_SELLER_YEAR')) EXECUTE FUNCTION fn_outbox_format();
UPDATE external_compliance_queue SET document_format = CASE reference_type WHEN 'AML_CASE' THEN 'STR-XML' ELSE 'DAC7-XML' END
 WHERE document_format IS NULL AND reference_type IN ('AML_CASE','DAC7_SELLER_YEAR') AND payload_enc IS NOT NULL;

DO $$
DECLARE d TEXT; f TEXT; o TEXT;
BEGIN
    FOREACH f IN ARRAY ARRAY['fn_declaration_data','fn_declaration_enqueue'] LOOP   -- STR ve DAC7 dönem beyanı değildir
        d := pg_get_functiondef((SELECT oid FROM pg_proc WHERE proname = f AND pronamespace = 'magfi'::regnamespace));
        IF position('kind <> ''INVOICE''' IN d) = 0 THEN RAISE EXCEPTION '%: biçim koşulu bulunamadı', f; END IF;
        EXECUTE replace(d, 'kind <> ''INVOICE''', 'kind IN (''WITHHOLDING'',''LEDGER'')');
    END LOOP;
    -- STR sonucunu uyum ekibi ya da yönetici girer; finans görmez (bildirim gizlidir)
    d := pg_get_functiondef((SELECT oid FROM pg_proc WHERE proname = 'fn_edocument_manual_result' AND pronamespace = 'magfi'::regnamespace));
    o := 'IF NOT EXISTS (SELECT 1 FROM crm_account WHERE crm_account_id = p_actor AND role = ''FINANCE'') THEN';
    IF position(o IN d) = 0 THEN RAISE EXCEPTION 'fn_edocument_manual_result: yetki satırı bulunamadı'; END IF;
    EXECUTE replace(d, o, 'IF NOT EXISTS (SELECT 1 FROM crm_account WHERE crm_account_id = p_actor AND role = ANY (CASE WHEN EXISTS (
                        SELECT 1 FROM external_compliance_queue WHERE queue_id = p_queue AND target_system = ''STR'') THEN ARRAY[''COMPLIANCE'',''PLATFORM_ADMIN''] ELSE ARRAY[''FINANCE''] END)) THEN');
END $$;

-- ---------- NFR-13: süre ölçümü ----------
CREATE TABLE operation_sample (
    operation_sample_id BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    operation   TEXT        NOT NULL CHECK (operation IN ('TOPUP','SPEND','WITHDRAWAL')),
    duration_ms INT         NOT NULL CHECK (duration_ms >= 0),
    succeeded   BOOLEAN     NOT NULL,
    occurred_at TIMESTAMPTZ NOT NULL DEFAULT now()
);
COMMENT ON TABLE operation_sample IS 'NFR-13: kritik işlemlerin uygulamada ölçülen süresi; kişisel veri içermez, 30 gün tutulur';
CREATE INDEX operation_sample_time_ix ON operation_sample (occurred_at, operation);

CREATE FUNCTION fn_operation_record(p_operations TEXT[], p_durations INT[], p_succeeded BOOLEAN[]) RETURNS VOID
LANGUAGE sql SECURITY DEFINER SET search_path = magfi, public AS $$
    INSERT INTO operation_sample (operation, duration_ms, succeeded) SELECT * FROM unnest(p_operations, p_durations, p_succeeded);
$$;
CREATE FUNCTION fn_operation_prune() RETURNS INT LANGUAGE plpgsql SECURITY DEFINER SET search_path = magfi, public AS $$
DECLARE n INT;
BEGIN
    DELETE FROM operation_sample WHERE occurred_at < now() - INTERVAL '30 days';
    GET DIAGNOSTICS n = ROW_COUNT;
    RETURN n;
END $$;
CREATE VIEW v_operation_latency AS
SELECT operation, count(*) AS samples, round(percentile_cont(0.5) WITHIN GROUP (ORDER BY duration_ms)::NUMERIC) AS p50_ms,
       round(percentile_cont(0.95) WITHIN GROUP (ORDER BY duration_ms)::NUMERIC) AS p95_ms, max(duration_ms) AS max_ms, count(*) FILTER (WHERE NOT succeeded) AS failed
  FROM operation_sample WHERE occurred_at > now() - INTERVAL '24 hours' GROUP BY operation;

ALTER TABLE alarm_threshold DROP CONSTRAINT IF EXISTS alarm_threshold_metric_code_check;
ALTER TABLE alarm_threshold ADD CONSTRAINT alarm_threshold_metric_code_check
    CHECK (metric_code IN ('OUTBOX_PENDING','NOTIFY_LAG','ERROR_RATE','FX_RATE_AGE','RECON_ROWS','BREAKER_OPEN','LATENCY_P95'));
SELECT set_config('magfi.reason', 'NFR-08: kritik işlemler p95 en çok 3 saniye', FALSE);
INSERT INTO alarm_threshold (metric_code, threshold, window_minutes, description) VALUES
 ('LATENCY_P95', 3000, 60, 'Yükleme, harcama ya da çekimin p95 süresi son 60 dakikada 3 saniyeyi aşarsa');
SELECT set_config('magfi.reason', '', FALSE);

DO $$
DECLARE d TEXT; o TEXT;
BEGIN
    d := pg_get_functiondef((SELECT oid FROM pg_proc WHERE proname = 'fn_metric_value' AND pronamespace = 'magfi'::regnamespace));
    o := '+ (SELECT count(*) FROM v_recon_escrow) INTO v;';
    IF position(o IN d) = 0 THEN RAISE EXCEPTION 'fn_metric_value: RECON_ROWS bulunamadı'; END IF;
    EXECUTE replace(d, o, '+ (SELECT count(*) FROM v_recon_escrow) + (SELECT count(*) FROM v_recon_outbox) + (SELECT count(*) FROM v_recon_psp) INTO v;
    WHEN ''LATENCY_P95'' THEN   -- en yavaş kritik işlemin p95 süresi (ms)
        SELECT COALESCE(max(x.p95), 0) INTO v FROM (SELECT percentile_cont(0.95) WITHIN GROUP (ORDER BY duration_ms)::NUMERIC AS p95 FROM operation_sample
                                                     WHERE occurred_at > now() - make_interval(mins => GREATEST(p_window, 1)) GROUP BY operation) x;');
END $$;

REVOKE ALL ON operation_sample FROM PUBLIC, magfi_app;
GRANT SELECT ON operation_sample, v_operation_latency TO magfi_app, magfi_reporting, magfi_auditor;
REVOKE ALL ON FUNCTION fn_operation_record(TEXT[], INT[], BOOLEAN[]), fn_operation_prune() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION fn_operation_record(TEXT[], INT[], BOOLEAN[]), fn_operation_prune() TO magfi_app;
