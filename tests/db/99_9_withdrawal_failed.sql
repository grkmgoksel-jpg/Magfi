-- S20(c), FR-09: banka tarafından başarısız dönen çekim (migration 560). 00_fixture.sql sonrası çalışır; her şey geri alınır.
SET search_path = magfi, public;
SET magfi.audit_key = 'dev-only-audit-key';
SET magfi.data_key = 'dev-only-data-key';
\set ON_ERROR_STOP 1

BEGIN;
DO $$ DECLARE v_o BIGINT; v_w RECORD; v_id BIGINT; v_je BIGINT; v_hold BIGINT; v_iban TEXT := 'TR330006100519786457841326'; BEGIN
  SELECT w.wallet_id, w.crm_account_id, w.available_account_id, w.held_account_id INTO v_w
    FROM wallet w JOIN crm_account c USING (crm_account_id) JOIN jurisdiction j ON j.jurisdiction_id = c.country_id
   WHERE c.role = 'COMMUNITY_OWNER' AND j.iso_country_code = 'TR' AND w.currency_code = 'TRY' ORDER BY 1 LIMIT 1;
  IF NOT FOUND THEN RAISE EXCEPTION 'TRY cüzdanı olan topluluk sahibi yok'; END IF;
  v_o := v_w.crm_account_id;
  INSERT INTO contact_point (crm_account_id, channel, address_enc, address_hash, is_verified, verified_at)
  VALUES (v_o, 'EMAIL', pgp_sym_encrypt('wf@test', fn_data_key()), repeat('d', 64), TRUE, now());
  UPDATE crm_account SET kyc_status = 'VERIFIED' WHERE crm_account_id = v_o;
  UPDATE wallet SET available_balance = 500, held_balance = 0 WHERE wallet_id = v_w.wallet_id;

  v_id := fn_withdrawal_request('TEST', 'wf1-' || v_w.wallet_id, v_w.wallet_id, 500, v_iban, v_o);
  BEGIN PERFORM fn_withdrawal_fail(v_id, 'erken', NULL); RAISE EXCEPTION 'işlenmeyen çekim başarısız olamaz';
  EXCEPTION WHEN SQLSTATE 'MG003' THEN NULL; END;
  BEGIN PERFORM fn_withdrawal_process(v_id, v_o); RAISE EXCEPTION 'kodsuz işlendi';
  EXCEPTION WHEN SQLSTATE 'MG015' THEN NULL; END;
  UPDATE withdrawal SET two_factor_verified_at = now() WHERE withdrawal_id = v_id;
  PERFORM fn_withdrawal_process(v_id, v_o);
  ASSERT (SELECT status FROM withdrawal WHERE withdrawal_id = v_id) = 'PROCESSING', 'işleniyor';
  BEGIN PERFORM fn_withdrawal_cancel(v_id, v_o); RAISE EXCEPTION 'işlenen çekim iptal edildi';
  EXCEPTION WHEN SQLSTATE 'MG003' THEN NULL; END;
  BEGIN PERFORM fn_withdrawal_fail(v_id, 'kendi kendine', v_o); RAISE EXCEPTION 'sahip banka sonucu yazdı';
  EXCEPTION WHEN insufficient_privilege THEN NULL; END;
  RAISE NOTICE 'PASS 560-a işleniyor adımı ayrı; kodsuz işlenemez, işlenirken iptal edilemez, sonucu sahip yazamaz';

  SELECT hold_entry_id INTO v_hold FROM withdrawal WHERE withdrawal_id = v_id;
  v_je := fn_withdrawal_fail(v_id, 'Banka reddetti: alıcı hesabı kapalı', NULL);
  SET CONSTRAINTS ALL IMMEDIATE; SET CONSTRAINTS ALL DEFERRED;
  ASSERT (SELECT status FROM withdrawal WHERE withdrawal_id = v_id) = 'FAILED', 'başarısız';
  ASSERT (SELECT available_balance = 500 AND held_balance = 0 FROM wallet WHERE wallet_id = v_w.wallet_id), '500 kullanılabilir bakiyeye döner';
  ASSERT (SELECT entry_type = 'REVERSAL' AND reverses_entry_id = v_hold FROM journal_entry WHERE journal_entry_id = v_je), 'bloke kaydının ters kaydı';
  ASSERT NOT EXISTS ((SELECT account_id, currency_code, credit, debit FROM ledger_line WHERE journal_entry_id = v_hold)
              EXCEPT (SELECT account_id, currency_code, debit, credit FROM ledger_line WHERE journal_entry_id = v_je)), 'borç ve alacak yer değiştirir';
  ASSERT EXISTS (SELECT 1 FROM state_history WHERE entity_type = 'WITHDRAWAL' AND entity_id = v_id AND from_state = 'PROCESSING'
                    AND to_state = 'FAILED' AND reason LIKE 'Banka reddetti%'), 'geçiş tarihçede';
  ASSERT EXISTS (SELECT 1 FROM notification WHERE crm_account_id = v_o AND template_code = 'WITHDRAWAL_FAILED'), 'sahibine bildirim';
  ASSERT NOT EXISTS (SELECT 1 FROM financial_transaction WHERE withdrawal_id = v_id), 'ödeme işlemi ve ücret yok';
  BEGIN PERFORM fn_withdrawal_complete(v_id, v_o); RAISE EXCEPTION 'başarısız çekim tamamlandı';
  EXCEPTION WHEN SQLSTATE 'MG003' THEN NULL; END;
  RAISE NOTICE 'PASS 560-b başarısız çekim ters kayıtla kullanılabilir bakiyeye döner, geçiş tarihçede, sahibine bildirilir (S20 c)';

  v_id := fn_withdrawal_request('TEST', 'wf2-' || v_w.wallet_id, v_w.wallet_id, 300, v_iban, v_o);
  PERFORM fn_withdrawal_cancel(v_id, v_o);
  ASSERT (SELECT available_balance = 500 AND held_balance = 0 FROM wallet WHERE wallet_id = v_w.wallet_id), 'iptalde tutar döner';
  ASSERT EXISTS (SELECT 1 FROM journal_entry e JOIN withdrawal w ON e.reverses_entry_id = w.hold_entry_id WHERE w.withdrawal_id = v_id), 'iptal de ters kayıtla';
  RAISE NOTICE 'PASS 560-c iptal edilen çekim de ters kayıtla döner (FR-09)';
END $$;
SET CONSTRAINTS ALL IMMEDIATE;
ROLLBACK;
