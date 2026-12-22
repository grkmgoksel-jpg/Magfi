-- S19 (Performans ve Raporlama Yükü) rapor bacağı; süre ölçümü tests/test_volume.py ve test_perf.py'de.
-- DR-18 raporlar materialized view'dan (migration 340). 00_fixture.sql sonrası çalışır; her şey geri alınır.
-- GBP komisyon geliri başka testte kullanılmaz.
SET search_path = magfi, public;
\set ON_ERROR_STOP 1

BEGIN;
DO $$ DECLARE v_je BIGINT; v_now TIMESTAMPTZ := now(); v_at TIMESTAMPTZ; BEGIN
  ASSERT (SELECT count(*) FROM pg_matviews WHERE schemaname = 'magfi'
           AND matviewname IN ('mv_tax_totals_monthly','mv_commission_by_segment','mv_fx_conversion_volume')) = 3, 'üç rapor görünümü';
  ASSERT fn_refresh_report_views() = 3, 'üç görünüm yenilenmeli';
  ASSERT NOT EXISTS (SELECT 1 FROM mv_commission_by_segment WHERE currency_code = 'GBP'), 'başlangıçta GBP komisyonu yok';
  INSERT INTO journal_entry (legal_entity_id, entry_date, entry_type, description) VALUES (1, current_date, 'PAYOUT', 'test komisyon')
  RETURNING journal_entry_id INTO v_je;
  PERFORM fn_line(v_je, fn_sys_account('COMMISSION_INCOME', 'GBP'), 'GBP', 0, 12.5, v_now);
  PERFORM fn_line(v_je, fn_sys_account('PSP_CLEARING', 'GBP'), 'GBP', 12.5, 0, v_now);
  ASSERT EXISTS (SELECT 1 FROM v_commission_by_segment WHERE currency_code = 'GBP'), 'canlı görünüm hemen görür';
  ASSERT NOT EXISTS (SELECT 1 FROM mv_commission_by_segment WHERE currency_code = 'GBP'), 'özet yenilenene kadar değişmez';
  SELECT refreshed_at INTO v_at FROM report_refresh WHERE view_name = 'mv_commission_by_segment';
  PERFORM fn_refresh_report_views(2);
  ASSERT (SELECT commission_income FROM mv_commission_by_segment WHERE currency_code = 'GBP' AND segment = '-') = 12.5, 'yenileme sonrası özet';
  ASSERT (SELECT refreshed_by = 2 FROM report_refresh WHERE view_name = 'mv_commission_by_segment'), 'yenileyen kaydedilir';
  RAISE NOTICE 'PASS 340-a rapor özetleri yenilenene kadar sabit, yenilenince canlı görünümle aynı; yenileme kaydı tutulur';
END $$;

-- Uygulama rolü görünümü doğrudan yenileyemez, yalnız fonksiyonla yenileyebilir
SET ROLE magfi_app;
DO $$ BEGIN
  BEGIN EXECUTE 'REFRESH MATERIALIZED VIEW mv_commission_by_segment'; RAISE EXCEPTION 'uygulama rolü doğrudan yeniledi';
  EXCEPTION WHEN insufficient_privilege THEN NULL; END;
  ASSERT fn_refresh_report_views(2) = 3, 'fonksiyonla yenileyebilmeli';
  RAISE NOTICE 'PASS 340-b uygulama rolü özet görünümü yalnız fn_refresh_report_views ile yenileyebilir';
END $$;
RESET ROLE;
ROLLBACK;
