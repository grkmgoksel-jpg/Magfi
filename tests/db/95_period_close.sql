-- FR-64 dönem kapanışı bildirimi (migration 310). 00_fixture.sql sonrası çalışır; her şey geri alınır.
-- Fikstürde Ekim dönemi bitmiş ama açık; finans (2) ve yöneticiye (1) e-posta adresi eklenir.
SET search_path = magfi, public;
SET magfi.audit_key = 'dev-only-audit-key';
SET magfi.data_key = 'dev-only-data-key';
\set ON_ERROR_STOP 1

BEGIN;
DO $$ DECLARE v_n INT; v_oct BIGINT; v_params JSONB; BEGIN
  INSERT INTO contact_point (crm_account_id, channel, address_enc, address_hash, is_verified, verified_at)
  SELECT a, 'EMAIL', pgp_sym_encrypt('u' || a || '@test', fn_data_key()), repeat(a::TEXT, 64), TRUE, now() FROM unnest(ARRAY[1, 2]) a;
  SELECT accounting_period_id INTO v_oct FROM accounting_period
   WHERE status = 'OPEN' AND upper(period) <= current_date ORDER BY lower(period) LIMIT 1;
  ASSERT v_oct IS NOT NULL, 'fikstürde bitmiş açık dönem olmalı';
  ASSERT fn_period_close_deadline(daterange('2026-10-01', '2026-11-01')) = '2026-11-05', 'son gün izleyen ayın 5i';

  v_n := fn_period_close_reminders();
  ASSERT v_n >= 1, 'bitmiş açık dönem için finansa hatırlatma gitmeli';
  SELECT template_params INTO v_params FROM notification
   WHERE crm_account_id = 2 AND template_code = 'PERIOD_CLOSE_REMINDER' AND related_id = v_oct;
  ASSERT v_params ? 'deadline' AND v_params ? 'recon' AND v_params ? 'wht', 'hatırlatma içeriği eksik';
  ASSERT NOT EXISTS (SELECT 1 FROM notification WHERE crm_account_id IN (1, 4, 5) AND template_code = 'PERIOD_CLOSE_REMINDER'),
         'hatırlatma yalnız finansa gitmeli';
  ASSERT fn_period_close_reminders() = 0, 'aynı dönem ikinci kez hatırlatılmamalı';
  RAISE NOTICE 'PASS 310-a bitmiş açık dönem için finansa bir kez kapanış hatırlatması (son gün, mutabakat, stopaj durumu)';

  PERFORM fn_close_period(v_oct, 2);
  v_n := fn_period_closed_notice(v_oct, 2);
  ASSERT v_n = 2 AND (SELECT count(*) FROM notification WHERE template_code = 'PERIOD_CLOSED' AND related_id = v_oct
                       AND crm_account_id IN (1, 2)) = 2, 'kapanış finans ve yöneticiye bildirilmeli';
  BEGIN
    PERFORM fn_period_closed_notice((SELECT accounting_period_id FROM accounting_period WHERE status = 'OPEN' LIMIT 1), 2);
    RAISE EXCEPTION 'beklenen P0002 gelmedi';
  EXCEPTION WHEN no_data_found THEN NULL;
  END;
  RAISE NOTICE 'PASS 310-b dönem kapatılınca finans ve yönetime bildirim; açık dönem için kapanış bildirimi olmaz';
END $$;
ROLLBACK;
