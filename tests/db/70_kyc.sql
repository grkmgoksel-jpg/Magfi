-- FR-35 çekimde KYC eşiği (migration 280). 00_fixture.sql sonrası çalışır; her şey geri alınır.
-- Topluluk sahibi 4'ün USD cüzdanı (2): eşik son 30 günde 1.000 USD (S6).
SET search_path = magfi, public;
SET magfi.audit_key = 'dev-only-audit-key';
SET magfi.data_key = 'dev-only-data-key';
\set ON_ERROR_STOP 1

BEGIN;
DO $$ DECLARE v_doc BIGINT; v_iban TEXT := 'TR330006100519786457841326'; v_room NUMERIC; v_wd BIGINT; BEGIN
  -- Önceki testlerden kalan çekimler varsa eşikten düşülür
  SELECT 1000 - COALESCE(sum(amount), 0) INTO v_room FROM withdrawal
   WHERE wallet_id = 2 AND status NOT IN ('CANCELLED','FAILED') AND created_at > now() - interval '30 days';
  ASSERT NOT fn_kyc_required(2, v_room), 'eşiğe kadar belge istenmemeli';
  ASSERT fn_kyc_required(2, v_room + 0.01), 'eşik aşılınca belge istenmeli';
  -- Son 30 gündeki çekimler sayılır; iptal edilenler ve 30 günden eskiler sayılmaz
  INSERT INTO withdrawal (wallet_id, amount, currency_code, target_currency, bank_account_enc, bank_account_hash, is_new_bank_account, status, idempotency_key_id, created_at)
  SELECT 2, x.amount, 'USD', 'USD', '\x00', repeat('b', 64), FALSE, x.status,
         (SELECT i.key_id FROM fn_idem_begin('T', 'kyc-' || x.n, 'x') i), now() - x.age
    FROM (VALUES (1, 500, 'COMPLETED', interval '3 days'), (2, 5000, 'CANCELLED', interval '2 days'),
                 (3, 9000, 'COMPLETED', interval '40 days')) AS x(n, amount, status, age);
  ASSERT NOT fn_kyc_required(2, v_room - 500) AND fn_kyc_required(2, v_room - 500 + 0.01), '30 günlük toplam: 500 + talep';
  RAISE NOTICE 'PASS 280-a eşik son 30 günün çekimleriyle hesaplanır (iptal ve eski çekim sayılmaz)';

  UPDATE wallet SET available_balance = v_room WHERE wallet_id = 2;
  v_wd := fn_withdrawal_request('T', 'w1', 2, v_room - 499, v_iban, 4);
  ASSERT (SELECT status FROM withdrawal WHERE withdrawal_id = v_wd) = 'PENDING_APPROVAL' AND fn_withdrawal_block(v_wd) = 'KYC', 'KYC beklemeli';
  ASSERT (SELECT available_balance FROM wallet WHERE wallet_id = 2) = 499, 'tutar bloke edilmeli';
  UPDATE withdrawal SET two_factor_verified_at = now() WHERE withdrawal_id = v_wd;
  BEGIN
    PERFORM fn_withdrawal_process(v_wd, 4);
    RAISE EXCEPTION 'beklenen MG037 gelmedi';
  EXCEPTION WHEN SQLSTATE 'MG037' THEN RAISE NOTICE 'PASS 280-b eşik üstü çekim bloke edilip Onay Bekliyor''da kalır, belge onaylanmadan işlenmez (MG037)';
  END;

  BEGIN
    PERFORM fn_kyc_upload(4, 'IDENTITY', 'x.exe', 'application/octet-stream', '\x4d5a'::bytea);
    RAISE EXCEPTION 'beklenen MG038 gelmedi';
  EXCEPTION WHEN SQLSTATE 'MG038' THEN NULL;
  END;
  v_doc := fn_kyc_upload(4, 'IDENTITY', 'kimlik.pdf', 'application/pdf', '%PDF-1.4 a'::bytea);
  PERFORM fn_kyc_upload(4, 'IDENTITY', 'kimlik2.pdf', 'application/pdf', '%PDF-1.4 b'::bytea);
  ASSERT (SELECT status FROM kyc_document WHERE kyc_document_id = v_doc) = 'REPLACED', 'eski bekleyen belge yenisiyle değişmeli';
  ASSERT (SELECT kyc_status FROM crm_account WHERE crm_account_id = 4) = 'NONE', 'tek tür belgeyle inceleme başlamamalı';
  PERFORM fn_kyc_upload(4, 'ADDRESS', 'adres.png', 'image/png', '\x89504e470d0a1a0a00'::bytea);
  ASSERT (SELECT kyc_status FROM crm_account WHERE crm_account_id = 4) = 'PENDING', 'iki belgeyle PENDING olmalı';
  ASSERT (SELECT pgp_sym_decrypt_bytea(content_enc, fn_data_key()) FROM kyc_document WHERE crm_account_id = 4 AND doc_type = 'ADDRESS')
         = '\x89504e470d0a1a0a00'::bytea, 'belge şifreli saklanıp aynen çözülmeli';
  RAISE NOTICE 'PASS 280-c belge türü/boyutu denetlenir (MG038), şifreli saklanır, iki tür yüklenince PENDING';

  BEGIN
    PERFORM fn_kyc_review(4, TRUE, '', 2);
    RAISE EXCEPTION 'beklenen 42501 gelmedi';
  EXCEPTION WHEN insufficient_privilege THEN NULL;
  END;
  BEGIN
    PERFORM fn_kyc_review(4, FALSE, '', 1);
    RAISE EXCEPTION 'beklenen 23514 gelmedi';
  EXCEPTION WHEN check_violation THEN NULL;
  END;
  RAISE NOTICE 'PASS 280-d finans inceleyemez (42501), gerekçesiz ret olmaz (23514)';

  PERFORM fn_kyc_review(4, TRUE, '', 1);
  ASSERT (SELECT kyc_status FROM crm_account WHERE crm_account_id = 4) = 'VERIFIED', 'VERIFIED olmalı';
  ASSERT (SELECT count(*) FROM kyc_status_history WHERE crm_account_id = 4) = 2, 'tarihçe: NONE→PENDING→VERIFIED';
  ASSERT (SELECT count(*) FROM kyc_document WHERE crm_account_id = 4 AND status = 'ACCEPTED') = 2, 'iki belge ACCEPTED';
  ASSERT EXISTS (SELECT 1 FROM notification WHERE crm_account_id = 4 AND template_code = 'KYC_APPROVED'), 'onay bildirimi';
  ASSERT NOT fn_kyc_required(2, 100000), 'onaylı hesaba eşik uygulanmamalı';
  ASSERT EXISTS (SELECT 1 FROM notification WHERE crm_account_id = 4 AND template_code = 'WITHDRAWAL_RELEASED'), 'bekleyen çekim için bildirim';
  PERFORM fn_withdrawal_process(v_wd, 4);
  ASSERT (SELECT status FROM withdrawal WHERE withdrawal_id = v_wd) = 'PROCESSING', 'onaydan sonra çekim sürer';
  BEGIN
    PERFORM fn_withdrawal_request('T', 'w2', 2, 1600, v_iban, 4);
    RAISE EXCEPTION 'beklenen MG001 gelmedi';
  EXCEPTION WHEN SQLSTATE 'MG001' THEN NULL;
  END;
  BEGIN
    PERFORM fn_kyc_review(4, TRUE, '', 1);
    RAISE EXCEPTION 'beklenen MG039 gelmedi';
  EXCEPTION WHEN SQLSTATE 'MG039' THEN NULL;
  END;
  RAISE NOTICE 'PASS 280-e onay: VERIFIED, tarihçe ve bildirim yazıldı, eşik kalktı (sıradaki hata MG001), ikinci karar → MG039';
END $$;
ROLLBACK;
