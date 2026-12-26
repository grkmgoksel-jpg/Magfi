-- FR-63, NFR-09 Telegram ile giriş anahtarları (migration 530) ve onay adımı (535). 00_fixture.sql sonrası; her şey geri alınır.
-- Süreçler arası uçtan uca hâli: tests/test_telegram_workers.py.
SET search_path = magfi, public;
SET magfi.audit_key = 'dev-only-audit-key';
SET magfi.data_key = 'dev-only-data-key';
\set ON_ERROR_STOP 1

BEGIN;
SET LOCAL ROLE magfi_app;   -- uygulamanın yetkileriyle çalışır
DO $$ DECLARE k TEXT := encode(gen_random_bytes(5), 'hex'); v_a BIGINT; v_b BIGINT; v_tok TEXT; r RECORD; BEGIN
  v_a := fn_register_user('ADVERTISER', 'tga_' || k, 'demo1234', 'Telegram A', 'TR', 'B2B', NULL);
  v_b := fn_register_user('ADVERTISER', 'tgb_' || k, 'demo1234', 'Telegram B', 'TR', 'B2B', NULL);
  RESET ROLE;   -- hazırlık: uygulama rolü tabloya yazamaz (720)
  INSERT INTO auth_identity (crm_account_id, provider, provider_user_id) VALUES (v_a, 'TELEGRAM', 'A' || k), (v_b, 'TELEGRAM', 'B' || k);
  SET LOCAL ROLE magfi_app;

  -- (a) onay → giriş, tek kullanımlık
  v_tok := fn_telegram_login_start();
  ASSERT NOT EXISTS (SELECT 1 FROM telegram_login_token WHERE token_hash = v_tok), 'anahtar açık hâliyle saklanmaz';
  ASSERT (SELECT status FROM fn_telegram_login_claim(v_tok)) = 'PENDING', 'onaydan önce bekler';
  ASSERT fn_telegram_login_approve(v_tok, 'A' || k) = 'EXPIRED', 'soru sorulmadan onaylanamaz';
  ASSERT (SELECT status FROM fn_telegram_login_ask(v_tok, 'A' || k)) = 'ASK', 'Başlat soruyu açar';
  ASSERT (SELECT status FROM fn_telegram_login_claim(v_tok)) = 'PENDING', 'yalnız Başlat''a basmak giriş yaptırmaz';
  ASSERT fn_telegram_login_approve(v_tok, 'A' || k) = 'APPROVED', 'bağlı hesap onaylar';
  ASSERT fn_telegram_login_approve(v_tok, 'A' || k) = 'APPROVED', 'Onayla''ya iki kez basmak zarar vermez';
  ASSERT fn_telegram_login_approve(v_tok, 'B' || k) = 'EXPIRED', 'onaylanmış anahtar başka hesaba geçmez';
  SELECT * INTO r FROM fn_telegram_login_claim(v_tok);
  ASSERT r.status = 'APPROVED' AND r.account_id = v_a AND r.identity_id IS NOT NULL, 'onaylayan hesapla giriş';
  ASSERT (SELECT status FROM fn_telegram_login_claim(v_tok)) = 'EXPIRED', 'ikinci kez kullanılamaz';
  RAISE NOTICE 'PASS 530-a onaylanan anahtar yalnız onaylayan hesabı ve yalnız bir kez içeri alır; özeti saklanır';

  -- (b) bağlı olmayan hesap ve uydurma anahtar
  v_tok := fn_telegram_login_start();
  ASSERT (SELECT status FROM fn_telegram_login_ask(v_tok, 'yok' || k)) = 'NOT_LINKED', 'bağlı olmayan hesaba sorulmaz';
  ASSERT fn_telegram_login_approve(v_tok, 'yok' || k) = 'NOT_LINKED', 'bağlı olmayan hesap onaylayamaz';
  ASSERT fn_telegram_login_reject(v_tok, 'yok' || k) = 'NOT_LINKED', 'bağlı olmayan hesap reddedemez';
  ASSERT (SELECT status FROM fn_telegram_login_claim(v_tok)) = 'PENDING', 'anahtar beklemede kalır';
  ASSERT fn_telegram_login_approve('uydurma', 'A' || k) = 'EXPIRED', 'uydurma anahtar';
  ASSERT (SELECT status FROM fn_telegram_login_claim('uydurma')) = 'EXPIRED', 'uydurma anahtar giriş yaptırmaz';
  RAISE NOTICE 'PASS 530-b bağlı olmayan Telegram hesabı ve uydurma anahtar giriş yaptırmaz';

  -- (c) süre: dolunca ne onaylanır ne kullanılır; sonraki girişte silinir
  ASSERT (SELECT status FROM fn_telegram_login_ask(v_tok, 'A' || k)) = 'ASK', 'soru';
  RESET ROLE;   -- hazırlık: uygulama rolü tabloya yazamaz (720)
  UPDATE telegram_login_token SET created_at = now() - interval '10 minutes', expires_at = now() - interval '1 second';
  SET LOCAL ROLE magfi_app;
  ASSERT (SELECT status FROM fn_telegram_login_ask(v_tok, 'A' || k)) = 'EXPIRED', 'süresi dolan sorulmaz';
  ASSERT fn_telegram_login_reject(v_tok, 'A' || k) = 'EXPIRED', 'süresi dolan reddedilemez';
  ASSERT fn_telegram_login_approve(v_tok, 'A' || k) = 'EXPIRED', 'süresi dolan onaylanamaz';
  RESET ROLE;   -- hazırlık: uygulama rolü tabloya yazamaz (720)
  UPDATE telegram_login_token SET approved_at = now(), auth_identity_id = (SELECT auth_identity_id FROM auth_identity WHERE provider_user_id = 'A' || k);
  SET LOCAL ROLE magfi_app;
  ASSERT (SELECT status FROM fn_telegram_login_claim(v_tok)) = 'EXPIRED', 'onaylı olsa da süresi dolan kullanılamaz';
  v_tok := fn_telegram_login_start();
  ASSERT (SELECT count(*) FROM telegram_login_token WHERE expires_at <= now()) = 0, 'süresi dolanlar temizlenir';
  RAISE NOTICE 'PASS 530-c 5 dakikası dolan anahtar kullanılamaz ve sonraki girişte silinir';

  -- (d) onaydan sonra bağlantı kapatılırsa giriş yapılmaz
  PERFORM fn_telegram_login_ask(v_tok, 'B' || k);
  ASSERT fn_telegram_login_approve(v_tok, 'B' || k) = 'APPROVED', 'onay';
  RESET ROLE;   -- hazırlık: uygulama rolü tabloya yazamaz (720)
  UPDATE auth_identity SET is_active = FALSE WHERE provider_user_id = 'B' || k;
  SET LOCAL ROLE magfi_app;
  SELECT * INTO r FROM fn_telegram_login_claim(v_tok);
  ASSERT r.status = 'EXPIRED' AND r.account_id IS NULL, 'kapalı kimlikle giriş yok';
  RAISE NOTICE 'PASS 530-d onaydan sonra kapatılan Telegram bağlantısı giriş yaptırmaz';

  -- (e) Reddet anahtarı geçersiz kılar; karar değiştirilemez
  RESET ROLE;   -- hazırlık: uygulama rolü tabloya yazamaz (720)
  UPDATE auth_identity SET is_active = TRUE WHERE provider_user_id = 'B' || k;
  SET LOCAL ROLE magfi_app;
  v_tok := fn_telegram_login_start('203.0.113.7', 'Chrome · Windows');
  SELECT * INTO r FROM fn_telegram_login_ask(v_tok, 'A' || k);
  ASSERT r.status = 'ASK' AND r.client_ip = '203.0.113.7' AND r.client_label = 'Chrome · Windows' AND r.requested_at IS NOT NULL,
         'soruda isteğin zamanı, IP''si ve cihazı görünür';
  ASSERT fn_telegram_login_reject(v_tok, 'A' || k) = 'REJECTED', 'ret';
  ASSERT (SELECT status FROM fn_telegram_login_claim(v_tok)) = 'REJECTED', 'tarayıcı reddi görür';
  ASSERT fn_telegram_login_approve(v_tok, 'A' || k) = 'EXPIRED', 'reddedilen anahtar sonradan onaylanamaz';
  ASSERT (SELECT status FROM fn_telegram_login_ask(v_tok, 'A' || k)) = 'EXPIRED', 'reddedilen anahtar yeniden sorulmaz';
  ASSERT (SELECT status FROM fn_telegram_login_claim(v_tok)) = 'REJECTED', 'ret kalıcıdır';
  ASSERT NOT EXISTS (SELECT 1 FROM telegram_login_token WHERE client_ip IS NOT NULL OR client_label IS NOT NULL),
         'karar verilince IP ve cihaz bilgisi silinir';
  RAISE NOTICE 'PASS 535-a reddedilen anahtar giriş yaptırmaz ve onaylanamaz; IP ve cihaz bilgisi kararla silinir';

  -- (f) soru bir hesaba sorulduysa başka hesap ne onaylar ne reddeder; onaydan sonra ret girişi geri almaz
  v_tok := fn_telegram_login_start('203.0.113.7', 'Safari · iPhone');
  PERFORM fn_telegram_login_ask(v_tok, 'A' || k);
  ASSERT (SELECT status FROM fn_telegram_login_ask(v_tok, 'B' || k)) = 'EXPIRED', 'başka hesaba sorulmaz';
  ASSERT fn_telegram_login_approve(v_tok, 'B' || k) = 'EXPIRED', 'başka hesap onaylayamaz';
  ASSERT fn_telegram_login_reject(v_tok, 'B' || k) = 'EXPIRED', 'başka hesap reddedemez';
  ASSERT (SELECT status FROM fn_telegram_login_claim(v_tok)) = 'PENDING', 'anahtar beklemede kalır';
  ASSERT fn_telegram_login_approve(v_tok, 'A' || k) = 'APPROVED', 'sorulan hesap onaylar';
  ASSERT fn_telegram_login_reject(v_tok, 'A' || k) = 'EXPIRED', 'verilmiş karar değişmez';
  ASSERT NOT EXISTS (SELECT 1 FROM telegram_login_token WHERE client_ip IS NOT NULL), 'onayda da IP silinir';
  SELECT * INTO r FROM fn_telegram_login_claim(v_tok);
  ASSERT r.status = 'APPROVED' AND r.account_id = v_a, 'onaylayan hesapla giriş';
  RAISE NOTICE 'PASS 535-b kararı yalnız sorunun sorulduğu hesap verir ve karar değişmez';

  -- (g) süresi dolan anahtar, kişisel veriyle birlikte tarayıcının sonraki durum sorgusunda silinir
  v_tok := fn_telegram_login_start('203.0.113.7', 'Firefox · Linux');
  RESET ROLE;   -- hazırlık: uygulama rolü tabloya yazamaz (720)
  UPDATE telegram_login_token SET created_at = now() - interval '10 minutes', expires_at = now() - interval '1 second'
   WHERE token_hash = encode(digest(v_tok, 'sha256'), 'hex');
  SET LOCAL ROLE magfi_app;
  ASSERT (SELECT status FROM fn_telegram_login_claim(v_tok)) = 'EXPIRED', 'süresi doldu';
  ASSERT NOT EXISTS (SELECT 1 FROM telegram_login_token WHERE token_hash = encode(digest(v_tok, 'sha256'), 'hex')), 'satır silinir';
  RAISE NOTICE 'PASS 535-c süresi dolan anahtar IP ve cihaz bilgisiyle birlikte silinir';
END $$;
ROLLBACK;
