-- DR-13 kambiyo farkı raporu (migration 360). 00_fixture.sql sonrası çalışır; her şey geri alınır.
-- SEK → NOK başka testte kullanılmaz; kurlar: 1 SEK = 4 TRY, 1 NOK = 2 TRY.
SET search_path = magfi, public;
SET magfi.audit_key = 'dev-only-audit-key';
\set ON_ERROR_STOP 1

BEGIN;
DO $$ DECLARE v_je BIGINT; v_now TIMESTAMPTZ := now(); f BIGINT; r RECORD; v_lines BIGINT; v_rev BIGINT; BEGIN
  INSERT INTO currency (currency_code, numeric_code, name, minor_unit) VALUES ('SEK','752','İsveç kronu',2), ('NOK','578','Norveç kronu',2)
  ON CONFLICT DO NOTHING;
  SELECT fx_provider_id INTO f FROM fx_provider WHERE provider_code = 'TCMB';
  INSERT INTO fx_rate (base_currency, quote_currency, rate, rate_type, fx_provider_id, valid_from)
  VALUES ('SEK','TRY',4,'BUY',f,now() - INTERVAL '2 hours');
  -- 100 SEK → 190 NOK
  INSERT INTO journal_entry (legal_entity_id, entry_date, entry_type, description) VALUES (1, current_date, 'PAYOUT', 'test dönüşüm')
  RETURNING journal_entry_id INTO v_je;
  PERFORM fn_line(v_je, fn_sys_account('PSP_CLEARING', 'SEK'), 'SEK', 100, 0, v_now);
  PERFORM fn_line(v_je, fn_sys_account('FX_CLEARING', 'SEK'), 'SEK', 0, 100, v_now);
  PERFORM fn_line(v_je, fn_sys_account('FX_CLEARING', 'NOK'), 'NOK', 190, 0, v_now);
  PERFORM fn_line(v_je, fn_sys_account('PSP_CLEARING', 'NOK'), 'NOK', 0, 190, v_now);

  SELECT * INTO r FROM v_fx_difference WHERE source_currency = 'SEK' AND target_currency = 'NOK';
  ASSERT FOUND AND r.fx_difference IS NULL, 'bir bacağın kuru yoksa fark boş kalmalı';

  INSERT INTO fx_rate (base_currency, quote_currency, rate, rate_type, fx_provider_id, valid_from)
  VALUES ('NOK','TRY',2,'BUY',f,now() + INTERVAL '4 hours');   -- TCMB bülteni gibi ileri saat damgalı
  SELECT * INTO r FROM v_fx_difference WHERE source_currency = 'SEK' AND target_currency = 'NOK';
  ASSERT r.conversions = 1 AND r.source_amount = 100 AND r.target_amount = 190 AND r.functional_currency = 'TRY', 'dönüşüm satırı';
  ASSERT r.fx_difference = 20, format('kâr: 100 × 4 − 190 × 2 = 20, gelen %s', r.fx_difference);

  SELECT count(*) INTO v_lines FROM ledger_line;
  INSERT INTO fx_rate (base_currency, quote_currency, rate, rate_type, fx_provider_id, valid_from)
  VALUES ('SEK','TRY',3.5,'BUY',f,now() - INTERVAL '1 hour');
  ASSERT (SELECT fx_difference FROM v_fx_difference WHERE source_currency = 'SEK') = -30, 'zarar: 100 × 3,5 − 190 × 2 = −30';
  ASSERT (SELECT count(*) FROM ledger_line) = v_lines, 'rapor deftere kayıt eklemez';
  RAISE NOTICE 'PASS 360-a kambiyo farkı güncel kurla kâr ve zarar olarak hesaplanır; kur yoksa boş kalır';

  -- bir yerel para bacağı: 10 SEK → 30 TRY, güncel değer 35 TRY
  INSERT INTO journal_entry (legal_entity_id, entry_date, entry_type, description) VALUES (1, current_date, 'PAYOUT', 'test dönüşüm TRY')
  RETURNING journal_entry_id INTO v_je;
  PERFORM fn_line(v_je, fn_sys_account('PSP_CLEARING', 'SEK'), 'SEK', 10, 0, v_now);
  PERFORM fn_line(v_je, fn_sys_account('FX_CLEARING', 'SEK'), 'SEK', 0, 10, v_now);
  PERFORM fn_line(v_je, fn_sys_account('FX_CLEARING', 'TRY'), 'TRY', 30, 0, v_now);
  PERFORM fn_line(v_je, fn_sys_account('PSP_CLEARING', 'TRY'), 'TRY', 0, 30, v_now);
  ASSERT (SELECT fx_difference FROM v_fx_difference WHERE source_currency = 'SEK' AND target_currency = 'TRY') = 5, '10 × 3,5 − 30 = 5';

  CALL sp_reverse_journal_entry(v_je, 2, 'test', v_rev);
  ASSERT NOT EXISTS (SELECT 1 FROM v_fx_difference WHERE 'SEK' IN (source_currency, target_currency)
                       AND 'TRY' IN (source_currency, target_currency)), 'ters çevrilen dönüşüm raporda kalmaz';
  RAISE NOTICE 'PASS 360-b yerel para bacağı 1 kurla değerlenir; ters çevrilen dönüşüm rapordan düşer';
END $$;

SET ROLE magfi_app;
DO $$ BEGIN PERFORM * FROM v_fx_difference; RAISE NOTICE 'PASS 360-c uygulama rolü raporu okuyabilir'; END $$;
RESET ROLE;
ROLLBACK;
