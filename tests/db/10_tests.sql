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
  ASSERT (SELECT count(*) FROM audit_log a JOIN tax_rule t ON t.tax_rule_id::text = a.record_id
           WHERE a.table_name = 'tax_rule' AND t.rule_code = 'TR-DST') = 2, 'audit_log tax_rule';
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
  <Currency CrossOrder="14" Kod="OMR" CurrencyCode="OMR"><Unit>1</Unit><ForexBuying>11.5000</ForexBuying><ForexSelling>11.6000</ForexSelling></Currency>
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

-- 150-PROC: iki gerçek PROCEDURE var (CALL ile çağrılır)
DO $$ BEGIN
  ASSERT (SELECT array_agg(proname::text ORDER BY proname) FROM pg_proc
           WHERE pronamespace = 'magfi'::regnamespace AND prokind = 'p')
         = ARRAY['sp_create_manual_adjustment','sp_reverse_journal_entry'], 'prosedür listesi';
  RAISE NOTICE 'PASS 150-PROC prokind=p olan 2 yordam';
END $$;

-- 150-ADJ (FR-12, FR-55): maker-checker düzeltme; uygulama rolüyle (magfi_app) çalışır
SET ROLE magfi_app;
DO $$ DECLARE e BIGINT; e2 BIGINT; BEGIN
  BEGIN
    CALL magfi.sp_create_manual_adjustment('adj-0', 6, 2, 10, 'Promosyon', 'OPS-1', 2, 2, e);
    RAISE EXCEPTION 'beklenen MG027 gelmedi';
  EXCEPTION WHEN SQLSTATE 'MG027' THEN NULL; END;
  BEGIN
    CALL magfi.sp_create_manual_adjustment('adj-0', 6, 2, 10, 'Promosyon', 'OPS-1', 2, 3, e);
    RAISE EXCEPTION 'beklenen MG027 gelmedi';
  EXCEPTION WHEN SQLSTATE 'MG027' THEN NULL; END;
  BEGIN
    CALL magfi.sp_create_manual_adjustment('adj-0', 6, 2, 10, 'Promosyon', ' ', 2, 1, e);
    RAISE EXCEPTION 'beklenen 22023 gelmedi';
  EXCEPTION WHEN SQLSTATE '22023' THEN NULL; END;
  BEGIN
    CALL magfi.sp_create_manual_adjustment('adj-0', 6, 2, 10.005, 'Promosyon', 'OPS-1', 2, 1, e);
    RAISE EXCEPTION 'beklenen 22023 gelmedi';
  EXCEPTION WHEN SQLSTATE '22023' THEN NULL; END;
  BEGIN
    CALL magfi.sp_create_manual_adjustment('adj-0', 2, 6, 100000, 'Fazla', 'OPS-1', 2, 1, e);
    RAISE EXCEPTION 'beklenen MG026 gelmedi';
  EXCEPTION WHEN SQLSTATE 'MG026' THEN NULL; END;
  CALL magfi.sp_create_manual_adjustment('adj-1', 6, 2, 10, 'Promosyon', 'OPS-1', 2, 1, e);
  CALL magfi.sp_create_manual_adjustment('adj-1', 6, 2, 10, 'Promosyon', 'OPS-1', 2, 1, e2);
  ASSERT e IS NOT NULL AND e = e2, 'aynı anahtar ikinci kayıt oluşturmaz';
  ASSERT (SELECT available_balance FROM magfi.wallet WHERE wallet_id = 1) = 110, 'cüzdan 110 olmalı';
  ASSERT (SELECT count(*) FROM magfi.v_recon_wallet_ledger) = 0, 'mutabakat';
  RAISE NOTICE 'PASS 150-ADJ çift onay, bilet, hane sayısı, eksi bakiye ve tekrar istek denetlendi';
END $$;

-- 150-REV (NFR-04, DR-07): ters kayıt; özgün kayıt değişmez, bakiye ve mutabakat düzelir
DO $$ DECLARE r BIGINT; r2 BIGINT; BEGIN
  BEGIN
    CALL magfi.sp_reverse_journal_entry(1, 3, 'deneme', r);
    RAISE EXCEPTION 'beklenen 42501 gelmedi';
  EXCEPTION WHEN insufficient_privilege THEN NULL; END;
  BEGIN
    CALL magfi.sp_reverse_journal_entry(1, 2, '  ', r);
    RAISE EXCEPTION 'beklenen 22023 gelmedi';
  EXCEPTION WHEN SQLSTATE '22023' THEN NULL; END;
  CALL magfi.sp_reverse_journal_entry(1, 2, 'Mükerrer yükleme', r);
  ASSERT (SELECT entry_type = 'REVERSAL' AND reverses_entry_id = 1 FROM magfi.journal_entry WHERE journal_entry_id = r);
  ASSERT (SELECT sum(debit - credit) FROM magfi.ledger_line WHERE journal_entry_id IN (1, r) AND account_id = 1) = 0, 'kasa sıfırlanmalı';
  ASSERT (SELECT available_balance FROM magfi.wallet WHERE wallet_id = 1) = 10, 'cüzdan 10 olmalı';
  ASSERT (SELECT status FROM magfi.financial_transaction WHERE transaction_id = 1) = 'REVERSED';
  BEGIN
    CALL magfi.sp_reverse_journal_entry(1, 2, 'ikinci kez', r2);
    RAISE EXCEPTION 'beklenen MG024 gelmedi';
  EXCEPTION WHEN SQLSTATE 'MG024' THEN NULL; END;
  BEGIN
    CALL magfi.sp_reverse_journal_entry(r, 2, 'tersin tersi', r2);
    RAISE EXCEPTION 'beklenen MG025 gelmedi';
  EXCEPTION WHEN SQLSTATE 'MG025' THEN NULL; END;
  ASSERT (SELECT count(*) FROM magfi.v_recon_wallet_ledger) = 0 AND (SELECT count(*) FROM magfi.v_recon_journal_balance) = 0, 'mutabakat';
  RAISE NOTICE 'PASS 150-REV ters kayıt, yetki, gerekçe, ikinci kez ters çevirme; mutabakat 0 satır';
END $$;
RESET ROLE;

-- 150-ROUND (NFR-02): yuvarlama currency.minor_unit ile, yarım yukarı
DO $$ DECLARE c BIGINT; cm BIGINT; q RECORD; BEGIN
  ASSERT fn_round_money(100.5, 'JPY') = 101 AND fn_round_money(1.005, 'USD') = 1.01 AND fn_round_money(1.2345, 'KWD') = 1.235;
  INSERT INTO commission_rule (segment, applies_to, rate, valid_period)
  SELECT segment, 'COMMUNITY_OWNER', 0.15, daterange('2025-01-01', NULL) FROM crm_account WHERE crm_account_id = 4;
  INSERT INTO campaign (advertiser_id, title, budget_amount, currency_code) VALUES (3, 'JPY testi', 1000, 'JPY') RETURNING campaign_id INTO c;
  INSERT INTO community (owner_id, external_id, title, country_id, currency_code)
  SELECT 4, '-1', 'JPY topluluğu', country_id, 'JPY' FROM crm_account WHERE crm_account_id = 4 RETURNING community_id INTO cm;
  SELECT * INTO q FROM fn_payout_quote(c, cm, 103);          -- 103 × 0,15 = 15,45 → 15 JPY
  ASSERT q.commission = 15 AND q.share = 88 AND q.share_local = 88, 'JPY kuruşsuz olmalı';
  RAISE NOTICE 'PASS 150-ROUND JPY 0, USD 2, KWD 3 hane';
END $$;
