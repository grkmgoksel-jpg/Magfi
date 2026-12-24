-- FR-63, NFR-09 Telegram ile giriş anahtarları (migration 530). 00_fixture.sql sonrası; her şey geri alınır.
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
  INSERT INTO auth_identity (crm_account_id, provider, provider_user_id) VALUES (v_a, 'TELEGRAM', 'A' || k), (v_b, 'TELEGRAM', 'B' || k);

  -- (a) onay → giriş, tek kullanımlık
  v_tok := fn_telegram_login_start();
  ASSERT NOT EXISTS (SELECT 1 FROM telegram_login_token WHERE token_hash = v_tok), 'anahtar açık hâliyle saklanmaz';
  ASSERT (SELECT status FROM fn_telegram_login_claim(v_tok)) = 'PENDING', 'onaydan önce bekler';
  ASSERT fn_telegram_login_approve(v_tok, 'A' || k) = 'APPROVED', 'bağlı hesap onaylar';
  ASSERT fn_telegram_login_approve(v_tok, 'A' || k) = 'APPROVED', 'Başlat''a iki kez basmak zarar vermez';
  ASSERT fn_telegram_login_approve(v_tok, 'B' || k) = 'EXPIRED', 'onaylanmış anahtar başka hesaba geçmez';
  SELECT * INTO r FROM fn_telegram_login_claim(v_tok);
  ASSERT r.status = 'APPROVED' AND r.account_id = v_a AND r.identity_id IS NOT NULL, 'onaylayan hesapla giriş';
  ASSERT (SELECT status FROM fn_telegram_login_claim(v_tok)) = 'EXPIRED', 'ikinci kez kullanılamaz';
  RAISE NOTICE 'PASS 530-a onaylanan anahtar yalnız onaylayan hesabı ve yalnız bir kez içeri alır; özeti saklanır';

  -- (b) bağlı olmayan hesap ve uydurma anahtar
  v_tok := fn_telegram_login_start();
  ASSERT fn_telegram_login_approve(v_tok, 'yok' || k) = 'NOT_LINKED', 'bağlı olmayan hesap onaylayamaz';
  ASSERT (SELECT status FROM fn_telegram_login_claim(v_tok)) = 'PENDING', 'anahtar beklemede kalır';
  ASSERT fn_telegram_login_approve('uydurma', 'A' || k) = 'EXPIRED', 'uydurma anahtar';
  ASSERT (SELECT status FROM fn_telegram_login_claim('uydurma')) = 'EXPIRED', 'uydurma anahtar giriş yaptırmaz';
  RAISE NOTICE 'PASS 530-b bağlı olmayan Telegram hesabı ve uydurma anahtar giriş yaptırmaz';

  -- (c) süre: dolunca ne onaylanır ne kullanılır; sonraki girişte silinir
  UPDATE telegram_login_token SET created_at = now() - interval '10 minutes', expires_at = now() - interval '1 second';
  ASSERT fn_telegram_login_approve(v_tok, 'A' || k) = 'EXPIRED', 'süresi dolan onaylanamaz';
  UPDATE telegram_login_token SET approved_at = now(), auth_identity_id = (SELECT auth_identity_id FROM auth_identity WHERE provider_user_id = 'A' || k);
  ASSERT (SELECT status FROM fn_telegram_login_claim(v_tok)) = 'EXPIRED', 'onaylı olsa da süresi dolan kullanılamaz';
  v_tok := fn_telegram_login_start();
  ASSERT (SELECT count(*) FROM telegram_login_token WHERE expires_at <= now()) = 0, 'süresi dolanlar temizlenir';
  RAISE NOTICE 'PASS 530-c 5 dakikası dolan anahtar kullanılamaz ve sonraki girişte silinir';

  -- (d) onaydan sonra bağlantı kapatılırsa giriş yapılmaz
  ASSERT fn_telegram_login_approve(v_tok, 'B' || k) = 'APPROVED', 'onay';
  UPDATE auth_identity SET is_active = FALSE WHERE provider_user_id = 'B' || k;
  SELECT * INTO r FROM fn_telegram_login_claim(v_tok);
  ASSERT r.status = 'EXPIRED' AND r.account_id IS NULL, 'kapalı kimlikle giriş yok';
  RAISE NOTICE 'PASS 530-d onaydan sonra kapatılan Telegram bağlantısı giriş yaptırmaz';
END $$;
ROLLBACK;
