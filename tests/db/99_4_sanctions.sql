-- FR-36 yaptırım taraması, S17 (migration 400). 00_fixture.sql sonrası çalışır; her şey geri alınır.
-- Dış servisin sonucu test verisidir: fn_sanctions_record'a servis ne dediyse o verilir.
SET search_path = magfi, public;
SET magfi.audit_key = 'dev-only-audit-key';
SET magfi.data_key = 'dev-only-data-key';
\set ON_ERROR_STOP 1

BEGIN;
DO $$ DECLARE v_l1 RECORD; v_l2 RECORD; v_owner BIGINT; v_other BIGINT; v_id BIGINT; v_ow RECORD; v_je BIGINT;
              v_w1 BIGINT; v_w2 BIGINT; v_w3 BIGINT; v_case BIGINT; v_iban TEXT := 'TR330006100519786457841326';
              v_m JSONB := '[{"ref": "TEST-SDN-0001", "name": "Test Yaptirim Kisisi", "score": 1.0, "program": "TEST"}]'; v_n INT; BEGIN
  IF fn_default_entity() IS NULL THEN
    INSERT INTO legal_entity (legal_name, tax_number, registration_country_id, functional_currency) VALUES ('Test A.Ş.', '1', 1, 'TRY');
  END IF;
  INSERT INTO crm_account (role, party_type, b2b_status, country_id, residency_region, display_name, full_name_enc, kyc_status)
  VALUES ('COMMUNITY_OWNER', 'INDIVIDUAL', 'B2C', 1, 'TR', 'Yaptırım sahibi', pgp_sym_encrypt('Test Yaptırım Kişisi', fn_data_key()), 'VERIFIED')
  RETURNING crm_account_id INTO v_owner;
  INSERT INTO crm_account (role, party_type, b2b_status, country_id, residency_region, display_name, kyc_status)
  VALUES ('COMMUNITY_OWNER', 'INDIVIDUAL', 'B2C', 1, 'TR', 'Temiz sahip', 'VERIFIED') RETURNING crm_account_id INTO v_other;
  v_id := fn_open_wallet(v_owner, 'USD'); SELECT * INTO v_ow FROM wallet WHERE wallet_id = v_id;
  INSERT INTO journal_entry (legal_entity_id, entry_date, entry_type, description) VALUES (fn_default_entity(), current_date, 'TOPUP', 'test hazırlık')
  RETURNING journal_entry_id INTO v_je;
  PERFORM fn_line(v_je, v_ow.available_account_id, 'USD', 0, 300, now());
  PERFORM fn_line(v_je, fn_sys_account('PSP_CLEARING', 'USD'), 'USD', 300, 0, now());
  UPDATE wallet SET available_balance = 300 WHERE wallet_id = v_ow.wallet_id;

  -- (a) taranacak kimlik şifreli addan çözülür; sürüm bir kez kaydedilir
  ASSERT (SELECT full_name FROM fn_sanctions_subject(v_owner)) = 'Test Yaptırım Kişisi', 'şifreli ad taranır';
  ASSERT (SELECT full_name FROM fn_sanctions_subject(v_other)) = 'Temiz sahip', 'ad yoksa görünen ad';
  SELECT * INTO v_l1 FROM fn_sanctions_list_seen('TEST', 'T-2026-11', now() - interval '30 days', 2);
  ASSERT v_l1.is_new AND NOT (SELECT is_new FROM fn_sanctions_list_seen('TEST', 'T-2026-11', NULL, 2)), 'sürüm bir kez yeni sayılır';
  -- kayıtta tarama: ilk liste sürümünde eşleşme yok
  ASSERT fn_sanctions_record(v_owner, 'REGISTRATION', v_l1.list_version_id, 'CLEAR', '[]', NULL, v_owner) = 'CLEAR', 'temiz';
  PERFORM fn_sanctions_record(v_other, 'REGISTRATION', v_l1.list_version_id, 'CLEAR', '[]', NULL, v_other);
  BEGIN PERFORM fn_sanctions_record(v_owner, 'REGISTRATION', v_l1.list_version_id, 'MATCH', '[]', NULL, v_owner);
        RAISE EXCEPTION 'eşleşmesiz MATCH yazıldı';
  EXCEPTION WHEN check_violation THEN NULL; END;
  BEGIN UPDATE sanctions_screening SET result = 'CLEAR' WHERE crm_account_id = v_owner; RAISE EXCEPTION 'tarama kaydı değişti';
  EXCEPTION WHEN SQLSTATE 'MG005' THEN NULL; END;
  RAISE NOTICE 'PASS 400-a kayıtta tarama sonucu değiştirilemez kayda geçer; taranan kimlik şifreli addan çözülür';

  -- (b) çekimde servis yanıt vermez: çekim Onay Bekliyor, işlenemez; servis dönünce temiz çıkarsa devam eder
  v_w1 := fn_withdrawal_request('T', 'sanc-1', v_ow.wallet_id, 50, v_iban, v_owner);
  UPDATE withdrawal SET two_factor_verified_at = now() WHERE withdrawal_id = v_w1;
  PERFORM fn_sanctions_record(v_owner, 'WITHDRAWAL', NULL, 'UNAVAILABLE', '[]', v_w1, v_owner);
  ASSERT (SELECT status FROM withdrawal WHERE withdrawal_id = v_w1) = 'PENDING_APPROVAL', 'servis yoksa çekim bekler';
  BEGIN PERFORM fn_withdrawal_complete(v_w1, v_owner); RAISE EXCEPTION 'taranmamış çekim işlendi';
  EXCEPTION WHEN SQLSTATE 'MG046' THEN NULL; END;
  ASSERT EXISTS (SELECT 1 FROM fn_sanctions_rescreen_targets(v_l1.list_version_id) t WHERE t.withdrawal_id = v_w1), 'yeniden taranacaklarda';
  PERFORM fn_sanctions_record(v_owner, 'WITHDRAWAL', v_l1.list_version_id, 'CLEAR', '[]', v_w1, NULL);
  PERFORM fn_withdrawal_complete(v_w1, v_owner);
  ASSERT (SELECT status FROM withdrawal WHERE withdrawal_id = v_w1) = 'COMPLETED', 'temiz çıkınca işlenir';
  RAISE NOTICE 'PASS 400-b servis yanıt vermezse çekim Onay Bekliyor''da kalır ve işlenemez (MG046); yeniden tarama temizse devam eder';

  -- (c) S17: liste güncellenir, mevcut kullanıcı eşleşir → bekleyen çekimler Onay Bekliyor, vaka açılır, STR verisi kaydedilir
  v_w2 := fn_withdrawal_request('T', 'sanc-2', v_ow.wallet_id, 40, v_iban, v_owner);
  v_w3 := fn_withdrawal_request('T', 'sanc-3', v_ow.wallet_id, 30, v_iban, v_owner);
  UPDATE withdrawal SET two_factor_verified_at = now() WHERE withdrawal_id IN (v_w2, v_w3);
  SELECT * INTO v_l2 FROM fn_sanctions_list_seen('TEST', 'T-2026-12', now(), 3);
  ASSERT v_l2.is_new, 'yeni liste sürümü';
  SELECT count(*) INTO v_n FROM fn_sanctions_rescreen_targets(v_l2.list_version_id) t
   WHERE t.crm_account_id IN (v_owner, v_other) AND t.withdrawal_id IS NULL;
  ASSERT v_n = 2, 'yeni sürümde iki hesap da yeniden taranacak';
  ASSERT fn_sanctions_record(v_owner, 'LIST_UPDATE', v_l2.list_version_id, 'MATCH', v_m, NULL, NULL) = 'MATCH', 'eşleşme';
  PERFORM fn_sanctions_record(v_other, 'LIST_UPDATE', v_l2.list_version_id, 'CLEAR', '[]', NULL, NULL);
  PERFORM fn_sanctions_rescreen_done(v_l2.list_version_id, 2);
  ASSERT NOT EXISTS (SELECT 1 FROM fn_sanctions_rescreen_targets(v_l2.list_version_id) t WHERE t.crm_account_id IN (v_owner, v_other)),
         'taranan hesap aynı sürümde tekrar taranmaz';
  ASSERT (SELECT count(*) FROM withdrawal WHERE withdrawal_id IN (v_w2, v_w3) AND status = 'PENDING_APPROVAL') = 2,
         'eşleşen kullanıcının bekleyen çekimleri Onay Bekliyor';
  SELECT aml_case_id INTO v_case FROM aml_case WHERE crm_account_id = v_owner AND rule_code = 'SANCTIONS_MATCH' AND status = 'OPEN';
  ASSERT v_case IS NOT NULL, 'uyum vakası açıldı';
  ASSERT (SELECT details -> 'matches' -> 0 ->> 'ref' = 'TEST-SDN-0001' AND details ->> 'list' = 'TEST T-2026-12'
                 AND details -> 'held_withdrawals' @> to_jsonb(ARRAY[v_w2, v_w3]) FROM aml_case WHERE aml_case_id = v_case),
         'STR için eşleşme, liste sürümü ve bekletilen çekimler vakada';
  ASSERT (SELECT aml_case_id FROM sanctions_screening WHERE crm_account_id = v_owner ORDER BY screening_id DESC LIMIT 1) = v_case,
         'tarama vakaya bağlı';
  ASSERT EXISTS (SELECT 1 FROM state_history WHERE entity_type = 'WITHDRAWAL' AND entity_id = v_w2 AND to_state = 'PENDING_APPROVAL'
                   AND reason LIKE 'Yaptırım listesi eşleşmesi%'), 'geçiş tarihçede gerekçeli';
  BEGIN PERFORM fn_withdrawal_complete(v_w2, v_owner); RAISE EXCEPTION 'eşleşen hesabın çekimi işlendi';
  EXCEPTION WHEN SQLSTATE 'MG046' THEN NULL; END;
  -- ikinci eşleşme aynı vakaya yazılır, yeni vaka açılmaz
  PERFORM fn_sanctions_record(v_owner, 'MANUAL', v_l2.list_version_id, 'MATCH', v_m, NULL, 1);
  ASSERT (SELECT count(*) FROM aml_case WHERE crm_account_id = v_owner AND rule_code = 'SANCTIONS_MATCH') = 1, 'tek vaka';
  RAISE NOTICE 'PASS 400-c liste güncellenince mevcut kullanıcılar yeniden taranır; eşleşmede bekleyen çekimler Onay Bekliyor''a alınır, vaka STR verisiyle açılır';

  -- (d) yeni çekim eşleşen hesapta da bekler; vaka "sorun yok" kapanınca serbest kalır ve sahibine bildirilir
  v_id := fn_withdrawal_request('T', 'sanc-4', v_ow.wallet_id, 10, v_iban, v_owner);
  PERFORM fn_sanctions_record(v_owner, 'WITHDRAWAL', v_l2.list_version_id, 'MATCH', v_m, v_id, v_owner);
  ASSERT (SELECT status FROM withdrawal WHERE withdrawal_id = v_id) = 'PENDING_APPROVAL', 'çekim anında eşleşme bekletir';
  PERFORM fn_aml_case_review(v_case, 'CLOSE', 'Doğum tarihi ve ülke farklı, isim benzerliği', 1);
  ASSERT fn_sanctions_blocked(v_w2) IS NULL, 'vaka kapanınca engel kalkar';
  PERFORM fn_withdrawal_complete(v_w2, v_owner);
  ASSERT (SELECT status FROM withdrawal WHERE withdrawal_id = v_w2) = 'COMPLETED', 'serbest kalan çekim işlenir';
  RAISE NOTICE 'PASS 400-d çekim anındaki eşleşme de bekletir; vaka gerekçeyle kapanınca çekimler işlenebilir';

  -- (e) bildirilen (STR) vakada çekim kalıcı olarak bekler
  PERFORM fn_sanctions_record(v_owner, 'MANUAL', v_l2.list_version_id, 'MATCH', v_m, NULL, 1);
  SELECT aml_case_id INTO v_case FROM aml_case WHERE crm_account_id = v_owner AND rule_code = 'SANCTIONS_MATCH' AND status = 'OPEN';
  PERFORM fn_aml_case_review(v_case, 'REPORT', 'Listedeki kişiyle doğrulandı', 1);
  ASSERT (SELECT str_queue_id IS NOT NULL FROM aml_case WHERE aml_case_id = v_case), 'STR kuyruğunda';
  BEGIN PERFORM fn_withdrawal_complete(v_w3, v_owner); RAISE EXCEPTION 'bildirilen hesabın çekimi işlendi';
  EXCEPTION WHEN SQLSTATE 'MG046' THEN NULL; END;
  RAISE NOTICE 'PASS 400-e bildirilen (STR) yaptırım vakasında çekim işlenemez';
END $$;
ROLLBACK;
