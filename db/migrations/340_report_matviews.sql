-- DR-06: raporlar materialized view'dan okunur, canlı tablolar raporlama yüzünden kilitlenmez.
-- Vergi, komisyon ve kur raporları özet görünümden gelir; görünümler CONCURRENTLY yenilenir (okuyanı beklemez).
-- Yenileme saatte bir bildirim işçisinden, raporu hazırlatırken ve Raporlar sayfasındaki düğmeyle yapılır.
SET search_path = magfi, public;

CREATE MATERIALIZED VIEW mv_commission_by_segment AS
SELECT period_month, legal_entity_id, COALESCE(segment, '-') AS segment, currency_code, SUM(commission_income) AS commission_income
  FROM v_commission_by_segment GROUP BY 1, 2, 3, 4
WITH DATA;
CREATE UNIQUE INDEX mv_commission_by_segment_uq ON mv_commission_by_segment (period_month, legal_entity_id, segment, currency_code);

CREATE MATERIALIZED VIEW mv_fx_conversion_volume AS
SELECT * FROM v_fx_conversion_volume
WITH DATA;
CREATE UNIQUE INDEX mv_fx_conversion_volume_uq ON mv_fx_conversion_volume
    (period_month, provider_code, is_fallback, base_currency, quote_currency);

-- Son yenilemenin kaydı: raporda "veriler şu ana göre" bilgisi
CREATE TABLE report_refresh (
    view_name     TEXT        PRIMARY KEY,
    refreshed_at  TIMESTAMPTZ NOT NULL,
    duration_ms   INT         NOT NULL,
    refreshed_by  BIGINT      REFERENCES crm_account(crm_account_id)
);
INSERT INTO report_refresh (view_name, refreshed_at, duration_ms)
VALUES ('mv_tax_totals_monthly', now(), 0), ('mv_commission_by_segment', now(), 0), ('mv_fx_conversion_volume', now(), 0);

-- Görünümün sahibi uygulama rolü değildir; yenileme yalnız bu fonksiyonla, sabit görünüm listesiyle yapılır.
-- Aynı anda iki yenileme gelirse ikincisi beklemez, atlanır (danışma kilidi).
CREATE FUNCTION fn_refresh_report_views(p_actor BIGINT DEFAULT NULL) RETURNS INT
LANGUAGE plpgsql SECURITY DEFINER SET search_path = magfi, public AS $$
DECLARE v TEXT; v_start TIMESTAMPTZ; n INT := 0;
BEGIN
    IF NOT pg_try_advisory_xact_lock(hashtext('magfi.report_refresh')) THEN RETURN 0; END IF;
    FOREACH v IN ARRAY ARRAY['mv_tax_totals_monthly', 'mv_commission_by_segment', 'mv_fx_conversion_volume'] LOOP
        v_start := clock_timestamp();
        EXECUTE format('REFRESH MATERIALIZED VIEW CONCURRENTLY %I', v);
        UPDATE report_refresh SET refreshed_at = now(), refreshed_by = p_actor,
               duration_ms = (extract(epoch FROM clock_timestamp() - v_start) * 1000)::INT
         WHERE view_name = v;
        n := n + 1;
    END LOOP;
    RETURN n;
END $$;
REVOKE ALL ON FUNCTION fn_refresh_report_views(BIGINT) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION fn_refresh_report_views(BIGINT) TO magfi_app;

GRANT SELECT ON mv_commission_by_segment, mv_fx_conversion_volume, report_refresh TO magfi_app, magfi_auditor, magfi_reporting;
GRANT SELECT ON mv_tax_totals_monthly TO magfi_app;
