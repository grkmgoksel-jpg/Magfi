-- Test senaryoları (v2.1 S7, S9, S10, S12, S14, S21 ve yeni S29–S32'nin VTYS kısmı)
SET search_path = magfi, public;
SET magfi.audit_key = 'dev-only-audit-key';
\set ON_ERROR_STOP 1

-- S7(b) dengeli kayıt kabul edilir, (c) mutabakat sorguları 0 satır
DO $$ BEGIN
  ASSERT (SELECT count(*) FROM v_recon_wallet_ledger) = 0, 'wallet recon';
  ASSERT (SELECT count(*) FROM v_recon_journal_balance) = 0, 'journal recon';
  RAISE NOTICE 'PASS S7(b,c) dengeli kayıt + mutabakat 0 satır';
END $$;

-- S10: tax_rule çakışan geçerlilik aralığı → 23P01; yeni sürüm kabul; denetim izi
DO $$ BEGIN
  BEGIN
    INSERT INTO tax_rule (rule_code, version, jurisdiction_id, tax_type, tax_class, rate, liable_party, valid_period)
    SELECT 'TR-DST', 99, jurisdiction_id, 'DST', 'PERIODIC', 0.05, 'MAGFI', daterange('2025-06-01','2026-06-01')
      FROM jurisdiction WHERE iso_country_code='TR';
    RAISE EXCEPTION 'beklenen 23P01 gelmedi';
  EXCEPTION WHEN exclusion_violation THEN RAISE NOTICE 'PASS S10 çakışan kural (R3) reddedildi: 23P01';
  END;
  INSERT INTO tax_rule (rule_code, version, jurisdiction_id, tax_type, tax_class, rate, liable_party, valid_period)
  SELECT 'TR-DST', 2, jurisdiction_id, 'DST', 'PERIODIC', 0.05, 'MAGFI', daterange('2026-01-01','2027-01-01')
    FROM jurisdiction WHERE iso_country_code='TR';
  ASSERT (SELECT count(*) FROM audit_log WHERE table_name='tax_rule') = 2, 'audit_log tax_rule';
  RAISE NOTICE 'PASS S10 R2 kabul edildi, kural eklemeleri denetim izinde (şifreli)';
END $$;

-- S10: ledger satırı değiştirilemez (süper kullanıcıda bile tetikleyici: MG005)
DO $$ BEGIN
  BEGIN
    UPDATE ledger_line SET debit = 1 WHERE ledger_line_id = 1;
    RAISE EXCEPTION 'beklenen MG005 gelmedi';
  EXCEPTION WHEN SQLSTATE 'MG005' THEN RAISE NOTICE 'PASS S10 UPDATE ledger_line → MG005';
  END;
  BEGIN
    DELETE FROM journal_entry WHERE journal_entry_id = 1;
    RAISE EXCEPTION 'beklenen MG005 gelmedi';
  EXCEPTION WHEN SQLSTATE 'MG005' THEN RAISE NOTICE 'PASS S10 DELETE journal_entry → MG005';
  END;
END $$;

-- S10/S28: uygulama rolünde UPDATE yetkisi yok → 42501
SET ROLE magfi_app;
DO $$ BEGIN
  BEGIN
    UPDATE magfi.ledger_line SET debit = 1 WHERE ledger_line_id = 1;
    RAISE EXCEPTION 'beklenen 42501 gelmedi';
  EXCEPTION WHEN insufficient_privilege THEN RAISE NOTICE 'PASS S28 magfi_app UPDATE ledger_line → 42501';
  END;
END $$;
RESET ROLE;

-- S21: kapalı döneme kayıt → MG002; gerekçesiz yeniden açma → 22023; gerekçeyle açılır
DO $$ BEGIN
  BEGIN
    INSERT INTO journal_entry (legal_entity_id, entry_date, entry_type) VALUES (1, '2026-09-15', 'FEE');
    RAISE EXCEPTION 'beklenen MG002 gelmedi';
  EXCEPTION WHEN SQLSTATE 'MG002' THEN RAISE NOTICE 'PASS S21(a) kapalı döneme kayıt → MG002';
  END;
  BEGIN
    PERFORM fn_reopen_period(1, 2, '  ');
    RAISE EXCEPTION 'beklenen 22023 gelmedi';
  EXCEPTION WHEN SQLSTATE '22023' THEN RAISE NOTICE 'PASS S21(c) gerekçesiz yeniden açma reddedildi';
  END;
  BEGIN
    PERFORM fn_reopen_period(1, 3, 'deneme');
    RAISE EXCEPTION 'beklenen 42501 gelmedi';
  EXCEPTION WHEN insufficient_privilege THEN RAISE NOTICE 'PASS S21(c) reklamveren dönemi açamaz → 42501';
  END;
  PERFORM fn_reopen_period(1, 2, 'Eylül stopaj düzeltmesi, bilet FIN-42');
  ASSERT (SELECT status FROM accounting_period WHERE accounting_period_id = 1) = 'OPEN';
  ASSERT EXISTS (SELECT 1 FROM audit_log WHERE table_name='accounting_period' AND action='UPDATE'
                   AND changed_by = 2 AND reason LIKE 'Eylül%');
  PERFORM fn_close_period(1, 2);
  RAISE NOTICE 'PASS S21(c) yetkili + gerekçeli yeniden açma, denetim izinde';
END $$;

-- FR-12: maker-checker (aynı kişi onaylayamaz, gerekçesiz olmaz) → 23514
DO $$ BEGIN
  BEGIN
    INSERT INTO journal_entry (legal_entity_id, entry_date, entry_type, description, ticket_ref, created_by, approved_by)
    VALUES (1, '2026-12-04', 'ADJUSTMENT', 'Promosyon', 'OPS-1', 1, 1);
    RAISE EXCEPTION 'beklenen 23514 gelmedi';
  EXCEPTION WHEN check_violation THEN RAISE NOTICE 'PASS S15 oluşturan = onaylayan → 23514';
  END;
  BEGIN
    INSERT INTO journal_entry (legal_entity_id, entry_date, entry_type, created_by, approved_by)
    VALUES (1, '2026-12-04', 'ADJUSTMENT', 1, 2);
    RAISE EXCEPTION 'beklenen 23514 gelmedi';
  EXCEPTION WHEN check_violation THEN RAISE NOTICE 'PASS S15 gerekçesiz düzeltme → 23514';
  END;
END $$;

-- S14(a): Başarısız → İade Edildi geçişi → MG003
DO $$ DECLARE k BIGINT; t BIGINT; BEGIN
  INSERT INTO idempotency_key (source_system, idem_key) VALUES ('PSP','topup-fail') RETURNING idempotency_key_id INTO k;
  INSERT INTO topup (wallet_id, amount, currency_code, payment_method, idempotency_key_id)
  VALUES (1, 50, 'USD', 'CARD', k) RETURNING topup_id INTO t;
  PERFORM fn_transition_state('TOPUP', t, 'FAILED', 2, 'PSP red');
  BEGIN
    PERFORM fn_transition_state('TOPUP', t, 'REFUNDED_FULL', 2, NULL);
    RAISE EXCEPTION 'beklenen MG003 gelmedi';
  EXCEPTION WHEN SQLSTATE 'MG003' THEN RAISE NOTICE 'PASS S14(a) FAILED → REFUNDED_FULL → MG003';
  END;
  ASSERT (SELECT count(*) FROM state_history WHERE entity_type='TOPUP' AND entity_id=t) = 1;
END $$;

-- FR-43: rollback olan numara boşluk bırakmaz
BEGIN; SELECT fn_next_document_number(1) AS no_in_rolled_back_txn; ROLLBACK;
DO $$ BEGIN
  ASSERT fn_next_document_number(1) = 1, 'numara boşluksuz olmalı';
  RAISE NOTICE 'PASS FR-43 rollback sonrası numara yine 1';
END $$;

-- S12: finansal sütunlarda FLOAT/REAL yok (0 satır)
DO $$ BEGIN
  ASSERT (SELECT count(*) FROM information_schema.columns
           WHERE table_schema='magfi' AND data_type IN ('real','double precision')) = 0;
  RAISE NOTICE 'PASS S12 FLOAT/REAL sütunu yok';
END $$;

-- YENİ S30 (FR-65, FR-37): 2FA kodu
DO $$ DECLARE k BIGINT; w BIGINT; code TEXT; BEGIN
  INSERT INTO account (account_code, account_type, normal_side, owner_legal_entity_id, owner_crm_account_id, currency_code)
  VALUES ('320.4.USD.AVL','WALLET_AVAILABLE','CREDIT',1,4,'USD'),('320.4.USD.HLD','WALLET_HELD','CREDIT',1,4,'USD'),
         ('136.4.USD.RCV','WALLET_RECEIVABLE','DEBIT',1,4,'USD');
  INSERT INTO wallet (crm_account_id, currency_code, available_account_id, held_account_id, receivable_account_id, residency_region)
  SELECT 4, 'USD', min(account_id) FILTER (WHERE account_code='320.4.USD.AVL'),
         min(account_id) FILTER (WHERE account_code='320.4.USD.HLD'), min(account_id) FILTER (WHERE account_code='136.4.USD.RCV'), 'TR'
    FROM account;
  INSERT INTO idempotency_key (source_system, idem_key) VALUES ('APP','wd-1') RETURNING idempotency_key_id INTO k;
  INSERT INTO withdrawal (wallet_id, amount, currency_code, target_currency, bank_account_enc, bank_account_hash,
                          is_new_bank_account, idempotency_key_id)
  SELECT wallet_id, 25, 'USD', 'USD', pgp_sym_encrypt('TR00 0000','dev'), repeat('a',64), TRUE, k
    FROM wallet WHERE crm_account_id = 4 RETURNING withdrawal_id INTO w;
  BEGIN
    PERFORM fn_transition_state('WITHDRAWAL', w, 'PROCESSING', 4, NULL);
    RAISE EXCEPTION 'beklenen 23514 gelmedi';
  EXCEPTION WHEN check_violation THEN RAISE NOTICE 'PASS S30(a) 2FA olmadan yeni hesaba çekim işlenemez → 23514';
  END;
  code := fn_issue_otp(4, 'WITHDRAWAL_2FA', 'WITHDRAWAL', w, 1);
  ASSERT NOT fn_verify_otp(4, 'WITHDRAWAL_2FA', 'WITHDRAWAL', w, '000000x'), 'yanlış kod';
  ASSERT (SELECT attempts FROM one_time_code WHERE related_id = w AND consumed_at IS NULL) = 1;
  ASSERT (SELECT code_hash <> code FROM one_time_code WHERE related_id = w AND consumed_at IS NULL);
  ASSERT fn_verify_otp(4, 'WITHDRAWAL_2FA', 'WITHDRAWAL', w, code), 'doğru kod';
  PERFORM fn_transition_state('WITHDRAWAL', w, 'PROCESSING', 4, NULL);
  BEGIN
    PERFORM fn_verify_otp(4, 'WITHDRAWAL_2FA', 'WITHDRAWAL', w, code);
    RAISE EXCEPTION 'beklenen MG009 gelmedi';
  EXCEPTION WHEN SQLSTATE 'MG009' THEN RAISE NOTICE 'PASS S30(b,c) yanlış kod sayıldı, doğru kodla çekim işlendi, kod ikinci kez kullanılamaz → MG009';
  END;
  ASSERT (SELECT count(*) FROM notification WHERE template_code='OTP_WITHDRAWAL' AND template_params = '{}'::jsonb) = 1;
END $$;

-- YENİ S31 (FR-66): TCMB XML içe aktarım, hatalı satır raporu, aynı dosyanın tekrarı
DO $$ DECLARE j BIGINT; j2 BIGINT; x XML := $X$<?xml version="1.0" encoding="UTF-8"?>
<Tarih_Date Tarih="04.12.2026" Date="12/04/2026" Bulten_No="2026/230">
  <Currency CrossOrder="0" Kod="USD" CurrencyCode="USD"><Unit>1</Unit><ForexBuying>42.1000</ForexBuying><ForexSelling>42.2000</ForexSelling></Currency>
  <Currency CrossOrder="9" Kod="EUR" CurrencyCode="EUR"><Unit>1</Unit><ForexBuying>48.9000</ForexBuying><ForexSelling>49.0000</ForexSelling></Currency>
  <Currency CrossOrder="12" Kod="JPY" CurrencyCode="JPY"><Unit>100</Unit><ForexBuying>27.5000</ForexBuying><ForexSelling>27.7000</ForexSelling></Currency>
  <Currency CrossOrder="13" Kod="XDR" CurrencyCode="XDR"><Unit>1</Unit><ForexBuying></ForexBuying><ForexSelling></ForexSelling></Currency>
  <Currency CrossOrder="14" Kod="OMR" CurrencyCode="OMR"><Unit>1</Unit><ForexBuying>109.5000</ForexBuying><ForexSelling>110.0000</ForexSelling></Currency>
  <Currency CrossOrder="15" Kod="GBP" CurrencyCode="GBP"><Unit>1</Unit><ForexBuying>53,10</ForexBuying><ForexSelling>53.3000</ForexSelling></Currency>
</Tarih_Date>$X$;
BEGIN
  INSERT INTO data_exchange_job (direction, job_type, file_format, file_name, file_hash)
  VALUES ('IMPORT','FX_RATES_TCMB','XML','today.xml', encode(digest(x::text,'sha256'),'hex')) RETURNING data_exchange_job_id INTO j;
  ASSERT fn_import_tcmb_xml(j, x) = 3, 'USD, EUR, JPY yüklenmeli';
  ASSERT (SELECT status FROM data_exchange_job WHERE data_exchange_job_id = j) = 'COMPLETED_WITH_ERRORS';
  ASSERT (SELECT array_agg(sqlstate ORDER BY row_no) FROM data_exchange_error WHERE data_exchange_job_id = j) = ARRAY['MGI02','MGI01']::bpchar[];
  ASSERT (SELECT rate FROM fx_rate WHERE base_currency='JPY' AND rate_type='BUY') = 0.275, 'birim bölmesi';
  RAISE NOTICE 'PASS S31(a) 3 kur yüklendi; OMR → MGI02, "53,10" → MGI01; JPY 100 birim → 0,275';
  BEGIN
    INSERT INTO data_exchange_job (direction, job_type, file_format, file_name, file_hash)
    VALUES ('IMPORT','FX_RATES_TCMB','XML','today.xml', encode(digest(x::text,'sha256'),'hex'));
    RAISE EXCEPTION 'beklenen 23505 gelmedi';
  EXCEPTION WHEN unique_violation THEN RAISE NOTICE 'PASS S31(b) aynı dosya ikinci kez alınamaz → 23505';
  END;
  -- %8'lik sıçrama → MANUAL_REVIEW (FR-53)
  INSERT INTO data_exchange_job (direction, job_type, file_format, file_name, file_hash)
  VALUES ('IMPORT','FX_RATES_TCMB','XML','today2.xml', repeat('b',64)) RETURNING data_exchange_job_id INTO j2;
  PERFORM fn_import_tcmb_xml(j2, ('<Tarih_Date Tarih="05.12.2026"><Currency CurrencyCode="USD"><Unit>1</Unit><ForexBuying>45.4680</ForexBuying><ForexSelling>45.5000</ForexSelling></Currency></Tarih_Date>')::xml);
  ASSERT (SELECT review_status FROM fx_rate WHERE base_currency='USD' AND rate_type='BUY' ORDER BY valid_from DESC LIMIT 1) = 'MANUAL_REVIEW';
  RAISE NOTICE 'PASS S31(c) %%8 sapan kur MANUAL_REVIEW (FR-53)';
END $$;

-- YENİ S32 (NFR-14): sarmalayıcı iş hatasını yakalar, günlüğe yazar, kullanıcı mesajı döner
DO $$ DECLARE r RECORD; BEGIN
  SELECT * INTO r FROM api_wallet_spend('APP', 'spend-too-much', 1, 1, 1000, 3);
  ASSERT NOT r.ok AND r.sqlstate = 'MG001', 'MG001 beklenir';
  ASSERT r.user_message LIKE 'Kullanılabilir bakiyeniz%';
  ASSERT EXISTS (SELECT 1 FROM error_log WHERE error_log_id = r.error_ref AND sqlstate='MG001' AND request_ref='APP:spend-too-much');
  ASSERT NOT EXISTS (SELECT 1 FROM idempotency_key WHERE idem_key = 'spend-too-much'), 'iç blok geri alınmalı';
  RAISE NOTICE 'PASS S32(a) MG001 → kullanıcı mesajı + error_log, yarım iş geri alındı';
  SELECT * INTO r FROM api_wallet_spend('APP', 'neg', 1, 1, -5, 3);
  ASSERT r.sqlstate = '22023';
  SELECT * INTO r FROM api_wallet_spend('APP', 'no-wallet', 999, 1, 5, 3);
  ASSERT r.sqlstate = 'P0002';
  RAISE NOTICE 'PASS S32(b) geçersiz parametre 22023, olmayan cüzdan P0002';
END $$;

-- ---------------------------------------------------------------------
-- YENİ (150): FR-11 Ters Kayıt Stored Procedure (CALL sp_reverse_journal_entry)
--   · Önce 40 USD harcama (cüzdan -> emanet) yapılır
--   · Yetkisiz aktör (ADVERTISER=3) -> 42501 ile reddedilir
--   · Yetkili aktör (FINANCE=2) ile ters kayıt başarılı + mutabakat 0 satır
--   · Aynı kaydı ikinci kez tersleme ve ters kaydı tersleme -> MG003
-- ---------------------------------------------------------------------
DO $$
DECLARE
  v_spend_txn BIGINT;
  v_spend_je  BIGINT;
  v_rev_je    BIGINT;
  v_rev_je2   BIGINT;
BEGIN
  -- 1. 40 USD kampanya emanet harcaması (wallet 1: 100 -> 60, escrow 1: 0 -> 40)
  v_spend_txn := fn_wallet_spend('TEST', 'rev-test-spend-1', 1, 1, 40, 3);
  SELECT journal_entry_id INTO v_spend_je
    FROM journal_entry
   WHERE source_transaction_id = v_spend_txn
   ORDER BY journal_entry_id DESC LIMIT 1;
  ASSERT v_spend_je IS NOT NULL, 'harcama yevmiyesi oluşmalı';
  ASSERT (SELECT available_balance FROM wallet WHERE wallet_id = 1) = 60, 'harcama sonrası cüzdan 60 olmalı';
  ASSERT (SELECT balance FROM escrow_account WHERE campaign_id = 1) = 40, 'harcama sonrası emanet 40 olmalı';

  -- 2. Yetkisiz aktör (ADVERTISER = 3) -> 42501
  BEGIN
    CALL sp_reverse_journal_entry(v_spend_je, 3, 'Yetkisiz ters kayıt denemesi', v_rev_je);
    RAISE EXCEPTION 'beklenen 42501 gelmedi';
  EXCEPTION WHEN insufficient_privilege THEN
    RAISE NOTICE 'PASS 150-REV(a) yetkisiz aktör sp_reverse_journal_entry → 42501';
  END;

  -- 3. Yetkili aktör (FINANCE = 2) -> başarılı ters kayıt
  CALL sp_reverse_journal_entry(v_spend_je, 2, 'Hatalı kampanya bütçe aktarımı ters kaydı', v_rev_je);
  ASSERT v_rev_je IS NOT NULL, 'ters kayıt journal_entry_id dönmeli';
  ASSERT (SELECT entry_type FROM journal_entry WHERE journal_entry_id = v_rev_je) = 'REVERSAL', 'entry_type REVERSAL olmalı';
  ASSERT (SELECT reverses_entry_id FROM journal_entry WHERE journal_entry_id = v_rev_je) = v_spend_je, 'reverses_entry_id eşleşmeli';
  ASSERT (SELECT status FROM financial_transaction WHERE transaction_id = v_spend_txn) = 'REVERSED', 'işlem REVERSED olmalı';
  ASSERT (SELECT available_balance FROM wallet WHERE wallet_id = 1) = 100, 'ters kayıt sonrası cüzdan 100 olmalı';
  ASSERT (SELECT balance FROM escrow_account WHERE campaign_id = 1) = 0, 'ters kayıt sonrası emanet 0 olmalı';
  ASSERT (SELECT count(*) FROM v_recon_wallet_ledger) = 0, 'v_recon_wallet_ledger 0 satır olmalı';
  ASSERT (SELECT count(*) FROM v_recon_escrow) = 0, 'v_recon_escrow 0 satır olmalı';
  ASSERT (SELECT count(*) FROM v_recon_journal_balance) = 0, 'v_recon_journal_balance 0 satır olmalı';
  RAISE NOTICE 'PASS 150-REV(b) CALL sp_reverse_journal_entry başarılı (je=%) ve tüm mutabakatlar 0 satır', v_rev_je;

  -- 4. Aynı kaydı ikinci kez tersleme denemesi -> MG003
  BEGIN
    CALL sp_reverse_journal_entry(v_spend_je, 2, 'İkinci kez tersleme denemesi', v_rev_je2);
    RAISE EXCEPTION 'beklenen MG003 gelmedi (çifte tersleme)';
  EXCEPTION WHEN SQLSTATE 'MG003' THEN
    RAISE NOTICE 'PASS 150-REV(c) aynı kaydı ikinci kez tersleme → MG003';
  END;

  -- 5. Ters kaydın kendisini tersleme denemesi -> MG003
  BEGIN
    CALL sp_reverse_journal_entry(v_rev_je, 2, 'Ters kaydı tersleme denemesi', v_rev_je2);
    RAISE EXCEPTION 'beklenen MG003 gelmedi (ters kaydı tersleme)';
  EXCEPTION WHEN SQLSTATE 'MG003' THEN
    RAISE NOTICE 'PASS 150-REV(d) REVERSAL kaydını tekrar tersleme → MG003';
  END;
END $$;

-- ---------------------------------------------------------------------
-- YENİ (150): FR-12 / FR-55 Maker-Checker Manuel Düzeltme (CALL sp_create_manual_adjustment)
--   · Aynı kişi (created_by = approved_by) -> 22023 ile reddedilir
--   · İki farklı yetkili (PLATFORM_ADMIN=1, FINANCE=2) -> başarılı + cüzdan/defter dengeli
-- ---------------------------------------------------------------------
DO $$
DECLARE
  v_adj_je BIGINT;
BEGIN
  -- 1. Aynı kişi oluşturan ve onaylayan -> reddedilir
  BEGIN
    CALL sp_create_manual_adjustment(
      1, 6, 2, 'USD', 25.00, 'ADJUSTMENT',
      'Kendi kendine onay denemesi', 'OPS-201', 1, 1, v_adj_je
    );
    RAISE EXCEPTION 'beklenen 22023 gelmedi (maker = checker)';
  EXCEPTION WHEN SQLSTATE '22023' THEN
    RAISE NOTICE 'PASS 150-ADJ(a) maker = checker reddedildi → 22023';
  END;

  -- 2. Yetkisiz aktör (ADVERTISER = 3) -> 42501
  BEGIN
    CALL sp_create_manual_adjustment(
      1, 6, 2, 'USD', 25.00, 'ADJUSTMENT',
      'Yetkisiz düzeltme denemesi', 'OPS-202', 3, 2, v_adj_je
    );
    RAISE EXCEPTION 'beklenen 42501 gelmedi';
  EXCEPTION WHEN insufficient_privilege THEN
    RAISE NOTICE 'PASS 150-ADJ(b) yetkisiz kullanıcı düzeltme yapamaz → 42501';
  END;

  -- 3. İki farklı yetkili (1=PLATFORM_ADMIN, 2=FINANCE): promosyon gideri (6) B / cüzdan (2) A
  CALL sp_create_manual_adjustment(
    1, 6, 2, 'USD', 25.00, 'ADJUSTMENT',
    'Test promosyon düzeltmesi', 'OPS-203', 1, 2, v_adj_je
  );
  ASSERT v_adj_je IS NOT NULL, 'düzeltme yevmiyesi oluşmalı';
  ASSERT (SELECT entry_type FROM journal_entry WHERE journal_entry_id = v_adj_je) = 'ADJUSTMENT';
  ASSERT (SELECT created_by FROM journal_entry WHERE journal_entry_id = v_adj_je) = 1;
  ASSERT (SELECT approved_by FROM journal_entry WHERE journal_entry_id = v_adj_je) = 2;
  ASSERT (SELECT available_balance FROM wallet WHERE wallet_id = 1) = 125.00, 'düzeltme sonrası cüzdan 125 olmalı';
  ASSERT (SELECT count(*) FROM v_recon_wallet_ledger) = 0, 'v_recon_wallet_ledger 0 satır olmalı';
  ASSERT (SELECT count(*) FROM v_recon_journal_balance) = 0, 'v_recon_journal_balance 0 satır olmalı';
  RAISE NOTICE 'PASS 150-ADJ(c) CALL sp_create_manual_adjustment başarılı (je=%) ve mutabakat 0 satır', v_adj_je;
END $$;

-- ---------------------------------------------------------------------
-- YENİ (150): Gerçek PostgreSQL PROCEDURE (prokind = 'p') katalog doğrulaması
-- ---------------------------------------------------------------------
DO $$
DECLARE
  v_proc_cnt INTEGER;
BEGIN
  SELECT count(*) INTO v_proc_cnt
    FROM pg_proc p
    JOIN pg_namespace n ON n.oid = p.pronamespace
   WHERE n.nspname = 'magfi'
     AND p.prokind = 'p';
  ASSERT v_proc_cnt >= 2, format('En az 2 PROCEDURE beklenir, bulunan: %s', v_proc_cnt);
  RAISE NOTICE 'PASS 150-PROC magfi şemasında % adet gerçek PROCEDURE (prokind=p) doğrulandı', v_proc_cnt;
END $$;
