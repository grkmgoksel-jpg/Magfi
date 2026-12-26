-- pgTAP: v3.0 §4.2'de veritabanı katmanıyla denendiği yazılan senaryolar (S7, S9, S10, S21, S30, S31, S32).
-- tests/test_pgtap.py çalıştırır: boş şemanın kopyası + tests/db/00_fixture.sql. Her şey tek transaction'dadır ve geri alınır.
BEGIN;
SELECT plan(39);

-- ---------- Şema (v3.0 Tablo 3.1 ve 4.2) ----------
SELECT has_table('magfi', t, 'v3.0 tablosu: ' || t)
  FROM unnest(ARRAY['auth_identity','auth_session','contact_point','notification','one_time_code','data_exchange_job',
                    'data_exchange_error','error_code','error_log']) AS t;
SELECT has_function('magfi', f, 'v3.0 fonksiyonu: ' || f)
  FROM unnest(ARRAY['fn_wallet_spend','fn_transition_state','fn_next_document_number','fn_close_period','fn_reopen_period']) AS f;

-- ---------- S7: defter dengesi ve mutabakat ----------
SELECT lives_ok($$ INSERT INTO journal_entry (legal_entity_id, entry_date, entry_type) VALUES (1, '2026-12-04', 'FEE') $$, 'S7: kayıt başlığı açılır');
SELECT throws_ok($$ WITH e AS (SELECT max(journal_entry_id) AS id FROM journal_entry)
                    INSERT INTO ledger_line (posted_at, journal_entry_id, line_no, account_id, currency_code, debit, credit)
                    SELECT '2026-12-04 12:00+03', id, n, a, 'USD', d, c FROM e, (VALUES (1, 1, 100.00, 0), (2, 2, 0, 99.99)) AS v(n, a, d, c);
                    SET CONSTRAINTS ALL IMMEDIATE $$, 'MG004', NULL, 'S7(a): 100,00 borç ve 99,99 alacak reddedilir (MG004)');
SELECT is((SELECT count(*) FROM ledger_line WHERE debit = 100 AND posted_at = '2026-12-04 12:00+03'), 0::bigint, 'S7(a): hiçbir satır kalmaz');
SELECT is_empty('SELECT * FROM v_recon_wallet_ledger', 'S7(c): cüzdan = defter');
SELECT is_empty('SELECT * FROM v_recon_journal_balance', 'S7(c): dengesiz kayıt yok');

-- ---------- S9: tekrarlanan istek ve yetersiz bakiye (eşzamanlı kısmı: tests/test_pgbench.py, test_nfr_03.py) ----------
SELECT is(fn_wallet_spend('TAP', 's9-1', 1, 1, 30, 3), fn_wallet_spend('TAP', 's9-1', 1, 1, 30, 3), 'S9: aynı anahtar ilk sonucu döndürür');
SELECT is((SELECT available_balance FROM wallet WHERE wallet_id = 1), 70::numeric, 'S9: tekrarlanan istek bakiyeyi bir kez düşürür');
SELECT lives_ok($$ SELECT fn_wallet_spend('TAP', 's9-2', 1, 1, 30, 3), fn_wallet_spend('TAP', 's9-3', 1, 1, 30, 3) $$, 'S9: ikinci ve üçüncü 30 USD geçer');
SELECT throws_ok($$ SELECT fn_wallet_spend('TAP', 's9-4', 1, 1, 30, 3) $$, 'MG001', NULL, 'S9: dördüncü 30 USD yetersiz bakiye (MG001)');
SELECT is((SELECT available_balance FROM wallet WHERE wallet_id = 1), 10::numeric, 'S9: son bakiye 10,00 USD');

-- ---------- S10: geçmiş kayıtların korunması ----------
SELECT throws_ok($$ UPDATE ledger_line SET debit = 1 WHERE ledger_line_id = 1 $$, 'MG005', NULL, 'S10: defter satırı değiştirilemez (MG005)');
SELECT throws_ok($$ DELETE FROM journal_entry WHERE journal_entry_id = 1 $$, 'MG005', NULL, 'S10: defter kaydı silinemez (MG005)');
SELECT throws_ok($$ INSERT INTO tax_rule (rule_code, version, jurisdiction_id, tax_type, tax_class, rate, liable_party, valid_period)
                    SELECT 'TR-DST', 99, jurisdiction_id, 'DST', 'PERIODIC', 0.05, 'MAGFI', daterange('2025-06-01', '2026-06-01')
                      FROM jurisdiction WHERE iso_country_code = 'TR' $$, '23P01', NULL, 'S10: çakışan R3 kuralı reddedilir');

-- ---------- S21: dönem kapanışı ----------
SELECT throws_ok($$ INSERT INTO journal_entry (legal_entity_id, entry_date, entry_type) VALUES (1, '2026-09-15', 'FEE') $$, 'MG002', NULL, 'S21(a): kapalı döneme kayıt (MG002)');
SELECT throws_ok($$ SELECT fn_reopen_period(1, 2, '  ') $$, '22023', NULL, 'S21(c): gerekçesiz yeniden açılmaz');
SELECT throws_ok($$ SELECT fn_reopen_period(1, 3, 'deneme') $$, '42501', NULL, 'S21(c): yetkisiz kullanıcı açamaz');
SELECT lives_ok($$ SELECT fn_reopen_period(1, 2, 'Eylül stopaj düzeltmesi') $$, 'S21(c): yetkili gerekçeyle açar');

-- ---------- S30: tek kullanımlık kod ----------
CREATE TEMP TABLE otp ON COMMIT DROP AS SELECT fn_issue_otp(4, 'WITHDRAWAL_2FA', 'WITHDRAWAL', 990001, 1) AS code;
SELECT matches((SELECT code FROM otp), '^[0-9]{6}$', 'S30: kod 6 hanelidir');
SELECT ok(NOT fn_verify_otp(4, 'WITHDRAWAL_2FA', 'WITHDRAWAL', 990001, 'yanlis'), 'S30: yanlış kod geçmez');
SELECT ok(fn_verify_otp(4, 'WITHDRAWAL_2FA', 'WITHDRAWAL', 990001, (SELECT code FROM otp)), 'S30: doğru kod geçer');
SELECT throws_ok($$ SELECT fn_verify_otp(4, 'WITHDRAWAL_2FA', 'WITHDRAWAL', 990001, (SELECT code FROM otp)) $$, 'MG009', NULL, 'S30: kod ikinci kez kullanılamaz (MG009)');

-- ---------- S31: TCMB XML'i ----------
SELECT lives_ok($$ INSERT INTO data_exchange_job (direction, job_type, file_format, file_name, file_hash) VALUES ('IMPORT', 'FX_RATES_TCMB', 'XML', 'tap.xml', repeat('a', 64)) $$, 'S31: ilk yükleme işi açılır');
SELECT throws_ok($$ INSERT INTO data_exchange_job (direction, job_type, file_format, file_name, file_hash) VALUES ('IMPORT', 'FX_RATES_TCMB', 'XML', 'tap.xml', repeat('a', 64)) $$, '23505', NULL, 'S31: aynı dosya ikinci kez alınamaz');

-- ---------- S32: hata yönetimi ----------
SELECT results_eq($$ SELECT ok, sqlstate::text FROM api_wallet_spend('TAP', 's32', 1, 1, 1000, 3) $$, $$ VALUES (FALSE, 'MG001') $$, 'S32: fazla harcama MG001 döndürür');
SELECT is((SELECT count(*) FROM idempotency_key WHERE idem_key = 's32'), 0::bigint, 'S32: yarım kayıt kalmaz');

SELECT * FROM finish();
ROLLBACK;
