-- =====================================================================
-- 390 · Veri sahibi hakları ve ihlal kaydı (FR-61, DR-30), anonimleştirme (FR-46), saklama süresi koruması (FR-45, DR-19)
--   · Başvuru: erişim, silme, taşınabilirlik; ülkeye göre yasal dayanak ve yanıt süresi; yönetici kararı gerekçeli.
--   · Anonimleştirme: kişisel alanlar geri döndürülemez biçimde kapatılır (crypto-shredding mantığı), anonymized_at dolar.
--     Finansal tablolar kişiye yalnız crm_account_id ile bağlıdır (DR-22): defter, işlem, fatura ve denetim izi değişmez.
--   · Saklama: retention_policy'den hesaplanan süre dolmadan hesap ve KYC belgesi silinemez (MG042).
--   · İhlal: olay kaydı ve ülkeye göre bildirim süresinin (ör. 72 saat) izlenmesi.
--   · Ek (FR-34, DR-14): segment_history artık dolar; segment tek fonksiyondan değişir, tetikleyici tarihçeye yazar.
-- =====================================================================
SET search_path = magfi, public;

-- ---------------------------------------------------------------------
-- Başvuru ve ihlal kuralları veridir (FR-31, DR-06): ülkeye göre yasal dayanak, yanıt süresi, ihlal bildirim süresi
-- ---------------------------------------------------------------------
-- Süreler ÖRNEKTİR (retention_policy gibi); canlıya almadan önce hukuk danışmanına doğrulatılmalıdır.
ALTER TABLE jurisdiction ADD COLUMN dsr_legal_basis TEXT, ADD COLUMN dsr_due_days SMALLINT CHECK (dsr_due_days BETWEEN 1 AND 90),
    ADD COLUMN breach_notify_hours SMALLINT CHECK (breach_notify_hours BETWEEN 1 AND 720);
UPDATE jurisdiction j SET dsr_legal_basis = v.basis, dsr_due_days = v.days, breach_notify_hours = v.hours
  FROM (VALUES ('TR','KVKK',30,72), ('BR','LGPD',15,72), ('RO','GDPR',30,72), ('KZ','KZ_94V',30,24), ('SA','PDPL',30,72),
               ('MX','LFPDPPP',20,72))
       AS v(iso, basis, days, hours)
 WHERE j.iso_country_code = v.iso AND j.level = 'COUNTRY';

ALTER TABLE data_subject_request DROP CONSTRAINT data_subject_request_legal_basis_check;
ALTER TABLE data_subject_request ADD CONSTRAINT data_subject_request_legal_basis_check
    CHECK (legal_basis IN ('GDPR','KVKK','LGPD','PDPL','KZ_94V','LFPDPPP'));
ALTER TABLE data_subject_request
    ADD COLUMN request_note    TEXT CHECK (length(request_note) <= 500),
    ADD COLUMN reviewed_by     BIGINT REFERENCES crm_account(crm_account_id),
    ADD COLUMN reviewed_at     TIMESTAMPTZ,
    ADD COLUMN review_note     TEXT,
    ADD COLUMN export_enc      BYTEA,        -- erişim / taşınabilirlik çıktısı (JSON, şifreli)
    ADD CONSTRAINT dsr_reviewed CHECK ((status IN ('RECEIVED')) = (reviewed_at IS NULL)),
    ADD CONSTRAINT dsr_completed CHECK ((status IN ('COMPLETED','PARTIALLY_COMPLETED','REJECTED')) = (completed_at IS NOT NULL));
-- Aynı türde açık ikinci başvuru olmaz
CREATE UNIQUE INDEX dsr_one_open_ix ON data_subject_request (crm_account_id, request_type)
    WHERE status IN ('RECEIVED','IN_PROGRESS');
CREATE INDEX dsr_status_ix ON data_subject_request (status, due_at);

INSERT INTO error_code (sqlstate, name, category, http_status, is_retryable, message_tr, message_en) VALUES
 ('MG042','RETENTION_ACTIVE','BUSINESS',409,FALSE,
  'Yasal saklama süresi dolmadığı için bu kayıt silinemez.',
  'This record cannot be deleted because its legal retention period has not ended.'),
 ('MG043','ANONYMIZE_BLOCKED','BUSINESS',409,FALSE,
  'Bakiyesi, bekleyen çekimi veya açık borcu olan hesap anonimleştirilemez; önce bunlar kapatılmalı.',
  'An account with a balance, a pending withdrawal or an open debt cannot be anonymised; settle these first.'),
 ('MG044','DSR_INVALID','BUSINESS',409,FALSE,
  'Başvuru bu adıma uygun değil (türü veya durumu farklı) ya da hesap zaten anonimleştirilmiş.',
  'The request does not fit this step (different type or status), or the account is already anonymised.'),
 ('MG045','BREACH_INVALID','BUSINESS',409,FALSE,
  'İhlal kaydı bu adıma uygun değil (zaten bildirilmiş veya kapatılmış).',
  'The breach record does not fit this step (already notified or closed).')
ON CONFLICT (sqlstate) DO NOTHING;

ALTER TABLE notification DROP CONSTRAINT notification_template_code_check;
ALTER TABLE notification ADD CONSTRAINT notification_template_code_check CHECK (template_code IN (
    'OTP_WITHDRAWAL','OTP_CONTACT_VERIFY','WITHDRAWAL_STATUS','CHARGEBACK_NOTICE','WHT_CERT_OVERDUE',
    'RESIDENCY_EXPIRING','REGISTRATION_DEADLINE','PERIOD_CLOSE_REMINDER','EXPORT_READY',
    'TOPUP_CONFIRMED','CAMPAIGN_FUNDED','PAYOUT_RECEIVED','TELEGRAM_LINKED','WELCOME',
    'OFFER_RECEIVED','OFFER_ACCEPTED','OFFER_REJECTED','OFFER_CANCELLED','OFFER_PUBLISHED',
    'COMMUNITY_APPROVED','COMMUNITY_REJECTED','REFUND_COMPLETED',
    'CHARGEBACK_HOLD','CHARGEBACK_RELEASED','CHARGEBACK_COLLECTED','CHARGEBACK_WON','CHARGEBACK_LOST',
    'KYC_APPROVED','KYC_REJECTED','FRAUD_ALERT','WHT_CERT_READY','PERIOD_CLOSED',
    'DSR_COMPLETED','DSR_REJECTED','DSR_APPROVED','BREACH_OPENED'));

-- Yasal saklama süreleri (FR-44, DR-19): 5 ülke × 5 kayıt türü (önceden yalnız demo verisindeydi). Süreler ve dayanaklar ÖRNEKTİR; canlıya
-- almadan önce her ülke için hukuk danışmanına doğrulatılmalıdır.
INSERT INTO retention_policy (jurisdiction_id, record_type, retention_years, start_rule, legal_basis, valid_period)
SELECT j.jurisdiction_id, v.record_type, v.years, v.start_rule, v.basis, daterange('2025-01-01', NULL)
  FROM (VALUES
    ('TR','FINANCIAL', 5,'NEXT_CALENDAR_YEAR','VUK (213) m. 253'),
    ('TR','INVOICE',   5,'NEXT_CALENDAR_YEAR','VUK (213) m. 253'),
    ('TR','KYC',       8,'EVENT_DATE',        '5549 sayılı Kanun m. 8'),
    ('TR','AML',       8,'EVENT_DATE',        '5549 sayılı Kanun m. 8'),
    ('TR','AUDIT',    10,'NEXT_CALENDAR_YEAR','TTK (6102) m. 82'),
    ('BR','FINANCIAL', 5,'NEXT_CALENDAR_YEAR','CTN art. 173, 195'),
    ('BR','INVOICE',   5,'NEXT_CALENDAR_YEAR','CTN art. 173, 195'),
    ('BR','KYC',       5,'EVENT_DATE',        'Lei 9.613/1998 art. 10'),
    ('BR','AML',       5,'EVENT_DATE',        'Lei 9.613/1998 art. 10'),
    ('BR','AUDIT',     5,'NEXT_CALENDAR_YEAR','CTN art. 173, 195'),
    ('RO','FINANCIAL', 5,'NEXT_FY_JULY_1',    'Legea 82/1991 art. 25'),
    ('RO','INVOICE',   5,'NEXT_FY_JULY_1',    'Legea 82/1991 art. 25'),
    ('RO','KYC',       5,'EVENT_DATE',        'Legea 129/2019 art. 21'),
    ('RO','AML',       5,'EVENT_DATE',        'Legea 129/2019 art. 21'),
    ('RO','AUDIT',     5,'NEXT_FY_JULY_1',    'Legea 82/1991 art. 25'),
    ('KZ','FINANCIAL', 5,'PERIOD_END',        'Vergi Kanunu (zamanaşımı süresi)'),
    ('KZ','INVOICE',   5,'PERIOD_END',        'Vergi Kanunu (zamanaşımı süresi)'),
    ('KZ','KYC',       5,'EVENT_DATE',        '191-IV sayılı Kanun (AML/CFT)'),
    ('KZ','AML',       5,'EVENT_DATE',        '191-IV sayılı Kanun (AML/CFT)'),
    ('KZ','AUDIT',     5,'PERIOD_END',        'Vergi Kanunu (zamanaşımı süresi)'),
    ('SA','FINANCIAL',10,'PERIOD_END',        'Ticari Defterler Kanunu'),
    ('SA','INVOICE',  10,'PERIOD_END',        'Ticari Defterler Kanunu'),
    ('SA','KYC',      10,'EVENT_DATE',        'Kara Paranın Aklanmasıyla Mücadele Kanunu'),
    ('SA','AML',      10,'EVENT_DATE',        'Kara Paranın Aklanmasıyla Mücadele Kanunu'),
    ('SA','AUDIT',    10,'PERIOD_END',        'Ticari Defterler Kanunu')
  ) AS v(iso, record_type, years, start_rule, basis)
  JOIN jurisdiction j ON j.iso_country_code = v.iso AND j.level = 'COUNTRY'
ON CONFLICT DO NOTHING;

-- ---------------------------------------------------------------------
-- DR-19: saklama süresi. Başlangıç kuralı retention_policy.start_rule'dan gelir.
-- ---------------------------------------------------------------------
CREATE FUNCTION fn_retention_until(p_jurisdiction BIGINT, p_record_type TEXT, p_event DATE)
RETURNS DATE LANGUAGE plpgsql STABLE SET search_path = magfi, public AS $$
DECLARE p RECORD; v_start DATE;
BEGIN
    IF p_event IS NULL THEN RETURN NULL; END IF;
    SELECT * INTO p FROM retention_policy
     WHERE jurisdiction_id = p_jurisdiction AND record_type = p_record_type AND valid_period @> p_event;
    IF NOT FOUND THEN
        -- Kural tanımsızsa en uzun süre geçerli sayılır: kayıt yanlışlıkla silinmesin
        SELECT * INTO p FROM retention_policy WHERE record_type = p_record_type AND valid_period @> p_event
         ORDER BY retention_years DESC LIMIT 1;
        IF NOT FOUND THEN RETURN 'infinity'::DATE; END IF;
    END IF;
    v_start := CASE p.start_rule
        WHEN 'NEXT_CALENDAR_YEAR' THEN make_date(extract(year FROM p_event)::INT + 1, 1, 1)
        WHEN 'NEXT_FY_JULY_1'     THEN make_date(extract(year FROM p_event)::INT + (extract(month FROM p_event) >= 7)::INT, 7, 1)
        WHEN 'PERIOD_END'         THEN (date_trunc('month', p_event) + INTERVAL '1 month')::DATE
        ELSE p_event END;
    RETURN (v_start + make_interval(years => p.retention_years))::DATE;
END $$;

-- Hesabın finansal kayıtlarının (işlem ve fatura) saklanması gereken son gün; kaydı yoksa NULL
CREATE FUNCTION fn_account_retention_until(p_account BIGINT, p_record_type TEXT DEFAULT 'FINANCIAL')
RETURNS DATE LANGUAGE sql STABLE SET search_path = magfi, public AS $$
    SELECT fn_retention_until(c.country_id, p_record_type, CASE p_record_type
             WHEN 'INVOICE' THEN (SELECT max(issue_date) FROM invoice WHERE counterparty_id = c.crm_account_id)
             WHEN 'KYC'     THEN CASE WHEN EXISTS (SELECT 1 FROM kyc_document WHERE crm_account_id = c.crm_account_id)
                                      THEN COALESCE(c.anonymized_at, now())::DATE END   -- iş ilişkisinin bittiği gün
             ELSE (SELECT max(occurred_at)::DATE FROM financial_transaction
                    WHERE advertiser_id = c.crm_account_id OR community_owner_id = c.crm_account_id) END)
      FROM crm_account c WHERE c.crm_account_id = p_account
$$;
GRANT EXECUTE ON FUNCTION fn_retention_until(BIGINT, TEXT, DATE), fn_account_retention_until(BIGINT, TEXT) TO magfi_app, magfi_auditor;

-- Saklama süresi dolmamış kaydı olan hesap ve KYC belgesi silinemez (MG042). Finansal tablolar zaten hiç silinmez (MG005).
CREATE FUNCTION fn_retention_guard() RETURNS trigger LANGUAGE plpgsql SET search_path = magfi, public AS $$
DECLARE v_until DATE; v_type TEXT;
BEGIN
    IF TG_TABLE_NAME = 'crm_account' THEN
        SELECT max(d), (array_agg(t ORDER BY d DESC NULLS LAST))[1] INTO v_until, v_type
          FROM (VALUES ('FINANCIAL', fn_account_retention_until(OLD.crm_account_id, 'FINANCIAL')),
                       ('INVOICE',   fn_account_retention_until(OLD.crm_account_id, 'INVOICE')),
                       ('KYC',       fn_account_retention_until(OLD.crm_account_id, 'KYC'))) x(t, d);
    ELSE
        v_type := 'KYC';
        v_until := fn_retention_until((SELECT country_id FROM crm_account WHERE crm_account_id = OLD.crm_account_id), 'KYC',
                                      COALESCE((SELECT anonymized_at FROM crm_account WHERE crm_account_id = OLD.crm_account_id),
                                               now())::DATE);
    END IF;
    IF v_until IS NOT NULL AND v_until > current_date THEN
        RAISE EXCEPTION 'Saklama süresi dolmadı: % kayıtları % tarihine kadar saklanmalı', v_type, v_until
            USING ERRCODE = 'MG042';
    END IF;
    RETURN OLD;
END $$;
CREATE TRIGGER crm_account_retention_guard BEFORE DELETE ON crm_account FOR EACH ROW EXECUTE FUNCTION fn_retention_guard();
CREATE TRIGGER kyc_document_retention_guard BEFORE DELETE ON kyc_document FOR EACH ROW EXECUTE FUNCTION fn_retention_guard();

-- ---------------------------------------------------------------------
-- Başvuru: kişi kendisi açar. Erişim, silme, taşınabilirlik.
-- ---------------------------------------------------------------------
CREATE FUNCTION fn_dsr_create(p_account BIGINT, p_type TEXT, p_note TEXT DEFAULT NULL)
RETURNS BIGINT LANGUAGE plpgsql SET search_path = magfi, public AS $$
DECLARE c RECORD; v_id BIGINT;
BEGIN
    IF p_type NOT IN ('ACCESS','ERASURE','PORTABILITY') THEN
        RAISE EXCEPTION 'Başvuru türü: erişim, silme veya taşınabilirlik' USING ERRCODE = '22023';
    END IF;
    SELECT a.*, j.dsr_legal_basis, j.dsr_due_days INTO c
      FROM crm_account a JOIN jurisdiction j ON j.jurisdiction_id = a.country_id WHERE a.crm_account_id = p_account;
    IF NOT FOUND THEN RAISE EXCEPTION 'Hesap bulunamadı' USING ERRCODE = 'P0002'; END IF;
    IF c.anonymized_at IS NOT NULL THEN RAISE EXCEPTION 'Hesap anonimleştirilmiş' USING ERRCODE = 'MG044'; END IF;
    IF c.dsr_legal_basis IS NULL THEN
        RAISE EXCEPTION 'Ülkenin veri koruma kuralı tanımsız' USING ERRCODE = '22023',
              HINT = 'jurisdiction.dsr_legal_basis ve dsr_due_days doldurulmalı';
    END IF;
    INSERT INTO data_subject_request (crm_account_id, request_type, legal_basis, due_at, request_note)
    VALUES (p_account, p_type, c.dsr_legal_basis, now() + make_interval(days => c.dsr_due_days), nullif(trim(p_note), ''))
    RETURNING data_subject_request_id INTO v_id;
    RETURN v_id;
END $$;

-- Erişim / taşınabilirlik çıktısı: kişinin kendi verisi, makinece okunur JSON (şifreler, özetler, diğer kişiler hariç)
CREATE FUNCTION fn_dsr_export(p_account BIGINT) RETURNS JSONB LANGUAGE sql STABLE SET search_path = magfi, public AS $$
    SELECT jsonb_build_object(
        'generated_at', now(),
        'account', (SELECT jsonb_build_object('public_ref', public_ref, 'role', role, 'display_name', display_name,
                        'country', (SELECT iso_country_code FROM jurisdiction WHERE jurisdiction_id = country_id),
                        'party_type', party_type, 'b2b_status', b2b_status, 'segment', segment, 'kyc_status', kyc_status,
                        'preferred_language', preferred_language, 'created_at', created_at,
                        'full_name', CASE WHEN full_name_enc IS NOT NULL THEN pgp_sym_decrypt(full_name_enc, fn_data_key()) END,
                        'tax_number', CASE WHEN tax_number_enc IS NOT NULL THEN pgp_sym_decrypt(tax_number_enc, fn_data_key()) END)
                      FROM crm_account WHERE crm_account_id = p_account),
        'contacts', COALESCE((SELECT jsonb_agg(jsonb_build_object('channel', channel, 'address', fn_contact_address(contact_point_id),
                        'verified', is_verified) ORDER BY contact_point_id) FROM contact_point WHERE crm_account_id = p_account), '[]'),
        'logins', COALESCE((SELECT jsonb_agg(jsonb_build_object('provider', provider, 'username', provider_username,
                        'linked_at', linked_at, 'last_login_at', last_login_at)) FROM auth_identity WHERE crm_account_id = p_account), '[]'),
        'consents', COALESCE((SELECT jsonb_agg(jsonb_build_object('type', consent_type, 'version', text_version,
                        'accepted_at', accepted_at, 'withdrawn_at', withdrawn_at)) FROM consent_record WHERE crm_account_id = p_account), '[]'),
        'wallets', COALESCE((SELECT jsonb_agg(jsonb_build_object('currency', currency_code, 'available', available_balance,
                        'held', held_balance)) FROM wallet WHERE crm_account_id = p_account), '[]'),
        'transactions', COALESCE((SELECT jsonb_agg(jsonb_build_object('at', occurred_at, 'type', transaction_type,
                        'amount', amount, 'currency', currency_code) ORDER BY occurred_at)
                        FROM financial_transaction WHERE advertiser_id = p_account OR community_owner_id = p_account), '[]'),
        'invoices', COALESCE((SELECT jsonb_agg(jsonb_build_object('number', invoice_number, 'date', issue_date,
                        'gross', gross_amount, 'currency', currency_code) ORDER BY issue_date)
                        FROM invoice WHERE counterparty_id = p_account), '[]'),
        'kyc_documents', COALESCE((SELECT jsonb_agg(jsonb_build_object('type', doc_type, 'file_name', file_name,
                        'uploaded_at', uploaded_at, 'status', status)) FROM kyc_document WHERE crm_account_id = p_account), '[]'))
$$;

-- Yönetici / uyum kararı. Gerekçe her kararda zorunlu.
--   APPROVE + erişim/taşınabilirlik → çıktı üretilir, başvuru tamamlanır
--   APPROVE + silme                 → IN_PROGRESS; anonimleştirme ayrı ve geri alınamaz adımdır (fn_dsr_anonymize)
--   REJECT                          → REJECTED
CREATE FUNCTION fn_dsr_review(p_request BIGINT, p_decision TEXT, p_note TEXT, p_actor BIGINT)
RETURNS TEXT LANGUAGE plpgsql SET search_path = magfi, public AS $$
DECLARE r RECORD; v_status TEXT;
BEGIN
    IF NOT EXISTS (SELECT 1 FROM crm_account WHERE crm_account_id = p_actor AND role IN ('PLATFORM_ADMIN','COMPLIANCE')) THEN
        RAISE EXCEPTION 'Başvuruları yalnız yönetici veya uyum ekibi karara bağlar' USING ERRCODE = '42501';
    END IF;
    IF p_decision NOT IN ('APPROVE','REJECT') THEN RAISE EXCEPTION 'Karar: APPROVE veya REJECT' USING ERRCODE = '22023'; END IF;
    IF length(trim(coalesce(p_note, ''))) < 5 THEN
        RAISE EXCEPTION 'Karar gerekçesi zorunlu (en az 5 karakter)' USING ERRCODE = '23514';
    END IF;
    SELECT * INTO r FROM data_subject_request WHERE data_subject_request_id = p_request FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'Başvuru bulunamadı' USING ERRCODE = 'P0002'; END IF;
    IF r.status <> 'RECEIVED' THEN RAISE EXCEPTION 'Başvuru zaten karara bağlanmış' USING ERRCODE = 'MG044'; END IF;
    IF r.crm_account_id = p_actor THEN RAISE EXCEPTION 'Kendi başvurunuzu karara bağlayamazsınız' USING ERRCODE = '42501'; END IF;

    v_status := CASE WHEN p_decision = 'REJECT' THEN 'REJECTED'
                     WHEN r.request_type = 'ERASURE' THEN 'IN_PROGRESS' ELSE 'COMPLETED' END;
    UPDATE data_subject_request
       SET status = v_status, reviewed_by = p_actor, reviewed_at = now(), review_note = trim(p_note),
           completed_at = CASE WHEN v_status IN ('COMPLETED','REJECTED') THEN now() END,
           export_enc = CASE WHEN v_status = 'COMPLETED'
                             THEN pgp_sym_encrypt(fn_dsr_export(r.crm_account_id)::TEXT, fn_data_key()) END
     WHERE data_subject_request_id = p_request;
    PERFORM fn_notify(r.crm_account_id,
                      CASE v_status WHEN 'REJECTED' THEN 'DSR_REJECTED' WHEN 'COMPLETED' THEN 'DSR_COMPLETED' ELSE 'DSR_APPROVED' END,
                      jsonb_build_object('type', r.request_type, 'note', trim(p_note),
                          'kind', CASE r.request_type WHEN 'ACCESS' THEN 'erişim' WHEN 'ERASURE' THEN 'silme' ELSE 'taşınabilirlik' END),
                      'DATA_SUBJECT_REQUEST', p_request);
    RETURN v_status;
END $$;

-- ---------------------------------------------------------------------
-- FR-46 anonimleştirme. Şifreli kişisel alanların şifreli metni yok edilir, özetler rastgele değerle değiştirilir,
-- giriş kimlikleri kapatılır, oturumlar sonlandırılır. Hepsi şifreli tutulduğu ve anahtar ortak olduğu için
-- "anahtarı silerek yok etme" hesap başına yapılamaz; bunun yerine şifreli metnin kendisi silinir ve
-- data_key_ref kişinin verisinin yok edildiğini kaydeder. Saklama yükümlülüğü olan kayıtlar (finansal işlem, fatura,
-- çekim, KYC belgesi, denetim izi) silinmez; kişiye yalnız takma adlı crm_account_id ile bağlı kalırlar.
-- ---------------------------------------------------------------------
CREATE FUNCTION fn_dsr_anonymize(p_request BIGINT, p_actor BIGINT)
RETURNS TEXT LANGUAGE plpgsql SECURITY DEFINER SET search_path = magfi, public AS $$
DECLARE r RECORD; a RECORD; v_fin DATE; v_inv DATE; v_kyc DATE; v_keep TEXT[] := '{}'; v_status TEXT;
BEGIN
    IF NOT EXISTS (SELECT 1 FROM crm_account WHERE crm_account_id = p_actor AND role IN ('PLATFORM_ADMIN','COMPLIANCE')) THEN
        RAISE EXCEPTION 'Anonimleştirmeyi yalnız yönetici veya uyum ekibi yapar' USING ERRCODE = '42501';
    END IF;
    SELECT * INTO r FROM data_subject_request WHERE data_subject_request_id = p_request FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'Başvuru bulunamadı' USING ERRCODE = 'P0002'; END IF;
    IF r.request_type <> 'ERASURE' OR r.status <> 'IN_PROGRESS' THEN
        RAISE EXCEPTION 'Yalnız onaylanmış silme başvurusu anonimleştirilir' USING ERRCODE = 'MG044';
    END IF;
    SELECT * INTO a FROM crm_account WHERE crm_account_id = r.crm_account_id FOR UPDATE;
    IF a.anonymized_at IS NOT NULL THEN RAISE EXCEPTION 'Hesap zaten anonimleştirilmiş' USING ERRCODE = 'MG044'; END IF;
    IF a.role NOT IN ('ADVERTISER','COMMUNITY_OWNER') THEN
        RAISE EXCEPTION 'Personel hesapları bu yolla anonimleştirilmez' USING ERRCODE = '42501';
    END IF;
    -- Parası veya borcu olan hesap kapatılamaz: kişi parasına bir daha ulaşamaz, borç sahipsiz kalır
    IF EXISTS (SELECT 1 FROM wallet WHERE crm_account_id = a.crm_account_id
                AND (available_balance <> 0 OR held_balance <> 0 OR receivable_balance <> 0))
       OR EXISTS (SELECT 1 FROM withdrawal x JOIN wallet w USING (wallet_id)
                   WHERE w.crm_account_id = a.crm_account_id AND x.status IN ('REQUESTED','PENDING_APPROVAL','PROCESSING')) THEN
        RAISE EXCEPTION 'Bakiye, bekleyen çekim veya açık borç var' USING ERRCODE = 'MG043';
    END IF;

    v_fin := fn_account_retention_until(a.crm_account_id, 'FINANCIAL');
    v_inv := fn_account_retention_until(a.crm_account_id, 'INVOICE');

    UPDATE crm_account
       SET display_name = 'Anonim hesap #' || crm_account_id, full_name_enc = NULL, tax_number_enc = NULL,
           tax_number_hash = NULL, risk_score = NULL, data_key_ref = 'SHREDDED:' || to_char(now(), 'YYYY-MM-DD'),
           anonymized_at = now()
     WHERE crm_account_id = a.crm_account_id;
    -- İletişim adresleri: şifreli metin boşaltılır, eşleştirme özeti rastgele değer olur (geri bulunamaz)
    UPDATE contact_point SET address_enc = '\x'::BYTEA, address_hash = encode(gen_random_bytes(32), 'hex'),
           is_verified = FALSE, verified_at = NULL, is_primary = FALSE
     WHERE crm_account_id = a.crm_account_id;
    -- Giriş: kullanıcı adı, Telegram kimliği ve şifre özeti kapatılır; açık oturumlar sonlanır
    UPDATE auth_identity SET provider_user_id = 'anon-' || gen_random_uuid(), provider_username = NULL,
           secret_hash = CASE WHEN provider = 'PASSWORD' THEN 'SHREDDED' END, is_active = FALSE
     WHERE crm_account_id = a.crm_account_id;
    UPDATE auth_session SET revoked_at = COALESCE(revoked_at, now()), client_ip = NULL WHERE crm_account_id = a.crm_account_id;
    UPDATE consent_record SET withdrawn_at = now() WHERE crm_account_id = a.crm_account_id AND withdrawn_at IS NULL;

    -- Saklanan kayıtlar ve süreleri başvuruya yazılır
    IF v_fin > current_date THEN v_keep := v_keep || format('finansal işlemler %s tarihine kadar', v_fin); END IF;
    IF v_inv > current_date THEN v_keep := v_keep || format('faturalar %s tarihine kadar', v_inv); END IF;
    IF EXISTS (SELECT 1 FROM kyc_document WHERE crm_account_id = a.crm_account_id) THEN
        v_kyc := fn_account_retention_until(a.crm_account_id, 'KYC');
        v_keep := v_keep || format('kimlik belgeleri (şifreli) %s tarihine kadar', v_kyc);
    END IF;
    v_status := CASE WHEN cardinality(v_keep) = 0 THEN 'COMPLETED' ELSE 'PARTIALLY_COMPLETED' END;
    UPDATE data_subject_request
       SET status = v_status, completed_at = now(),
           retention_reason = CASE WHEN cardinality(v_keep) > 0 THEN
               'Kişisel veriler yok edildi. Yasal saklama yükümlülüğüyle tutulanlar (takma adlı): ' || array_to_string(v_keep, '; ') END
     WHERE data_subject_request_id = p_request;
    -- Bekleyen bildirimler artık gönderilemez (adres yok)
    UPDATE notification SET status = 'FAILED' WHERE crm_account_id = a.crm_account_id AND status = 'QUEUED';
    RETURN v_status;
END $$;
REVOKE ALL ON FUNCTION fn_dsr_anonymize(BIGINT, BIGINT) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION fn_dsr_create(BIGINT, TEXT, TEXT), fn_dsr_review(BIGINT, TEXT, TEXT, BIGINT),
                          fn_dsr_anonymize(BIGINT, BIGINT), fn_dsr_export(BIGINT) TO magfi_app;
GRANT SELECT, INSERT, UPDATE ON data_subject_request TO magfi_app;
GRANT SELECT (data_subject_request_id, crm_account_id, request_type, legal_basis, received_at, due_at, status,
              retention_reason, completed_at, reviewed_by, reviewed_at, review_note) ON data_subject_request TO magfi_auditor;

-- Kişi kendi dökümünü indirir (erişim / taşınabilirlik); yönetici ve uyum da görebilir
CREATE FUNCTION fn_dsr_export_get(p_request BIGINT, p_actor BIGINT) RETURNS JSONB
LANGUAGE plpgsql STABLE SET search_path = magfi, public AS $$
DECLARE r RECORD;
BEGIN
    SELECT * INTO r FROM data_subject_request WHERE data_subject_request_id = p_request;
    IF NOT FOUND OR r.export_enc IS NULL THEN RAISE EXCEPTION 'Döküm bulunamadı' USING ERRCODE = 'P0002'; END IF;
    IF r.crm_account_id <> p_actor
       AND NOT EXISTS (SELECT 1 FROM crm_account WHERE crm_account_id = p_actor AND role IN ('PLATFORM_ADMIN','COMPLIANCE')) THEN
        RAISE EXCEPTION 'Bu döküm size ait değil' USING ERRCODE = 'MG018';
    END IF;
    RETURN pgp_sym_decrypt(r.export_enc, fn_data_key())::JSONB;
END $$;

-- Başvuru listesi: süresi geçen açık başvuru işaretlenir (FR-61 "tanımlı süre içinde cevaplandığı izlenmeli")
CREATE VIEW v_dsr_queue AS
SELECT r.data_subject_request_id, r.crm_account_id, a.display_name, a.public_ref, a.anonymized_at, j.iso_country_code,
       r.request_type, r.legal_basis, r.received_at, r.due_at, r.status, r.request_note, r.review_note, r.reviewed_at,
       rv.display_name AS reviewed_by_name, r.completed_at, r.retention_reason, r.export_enc IS NOT NULL AS has_export,
       r.status IN ('RECEIVED','IN_PROGRESS') AND r.due_at < now() AS is_overdue,
       COALESCE(r.completed_at, now()) <= r.due_at AS answered_in_time
  FROM data_subject_request r
  JOIN crm_account a ON a.crm_account_id = r.crm_account_id
  JOIN jurisdiction j ON j.jurisdiction_id = a.country_id
  LEFT JOIN crm_account rv ON rv.crm_account_id = r.reviewed_by;

-- ---------------------------------------------------------------------
-- Kişisel veri ihlali (FR-61): olay kaydı, ülkenin bildirim süresi, otoriteye bildirim ve kapanış
-- ---------------------------------------------------------------------
ALTER TABLE data_breach_incident
    ADD COLUMN reported_by          BIGINT REFERENCES crm_account(crm_account_id),
    ADD COLUMN affected_accounts    INT CHECK (affected_accounts >= 0),
    ADD COLUMN authority_reference  TEXT,
    ADD COLUMN notified_by          BIGINT REFERENCES crm_account(crm_account_id),
    ADD COLUMN closed_at            TIMESTAMPTZ,
    ADD COLUMN closing_note         TEXT,
    ADD CONSTRAINT breach_notified CHECK ((status = 'OPEN') = (notified_at IS NULL) OR status = 'CLOSED'),
    ADD CONSTRAINT breach_closed CHECK ((status = 'CLOSED') = (closed_at IS NOT NULL));

CREATE FUNCTION fn_breach_open(p_jurisdiction BIGINT, p_detected_at TIMESTAMPTZ, p_description TEXT, p_affected INT, p_actor BIGINT)
RETURNS BIGINT LANGUAGE plpgsql SET search_path = magfi, public AS $$
DECLARE v_hours SMALLINT; v_id BIGINT; v_deadline TIMESTAMPTZ; a RECORD;
BEGIN
    IF NOT EXISTS (SELECT 1 FROM crm_account WHERE crm_account_id = p_actor AND role IN ('PLATFORM_ADMIN','COMPLIANCE')) THEN
        RAISE EXCEPTION 'İhlal kaydını yalnız yönetici veya uyum ekibi açar' USING ERRCODE = '42501';
    END IF;
    IF length(trim(coalesce(p_description, ''))) < 10 THEN
        RAISE EXCEPTION 'İhlalin açıklaması zorunlu (en az 10 karakter)' USING ERRCODE = '23514';
    END IF;
    IF p_detected_at IS NULL OR p_detected_at > now() THEN
        RAISE EXCEPTION 'Tespit zamanı gelecekte olamaz' USING ERRCODE = '22023';
    END IF;
    SELECT breach_notify_hours INTO v_hours FROM jurisdiction WHERE jurisdiction_id = p_jurisdiction;
    IF v_hours IS NULL THEN
        RAISE EXCEPTION 'Ülkenin ihlal bildirim süresi tanımsız' USING ERRCODE = '22023',
              HINT = 'jurisdiction.breach_notify_hours doldurulmalı';
    END IF;
    v_deadline := p_detected_at + make_interval(hours => v_hours);
    INSERT INTO data_breach_incident (detected_at, description, jurisdiction_id, notification_deadline, reported_by, affected_accounts)
    VALUES (p_detected_at, trim(p_description), p_jurisdiction, v_deadline, p_actor, p_affected)
    RETURNING data_breach_incident_id INTO v_id;
    FOR a IN SELECT crm_account_id FROM crm_account WHERE role IN ('PLATFORM_ADMIN','COMPLIANCE') AND anonymized_at IS NULL LOOP
        PERFORM fn_notify(a.crm_account_id, 'BREACH_OPENED',
                          jsonb_build_object('incident', v_id, 'deadline', to_char(v_deadline AT TIME ZONE 'Europe/Istanbul', 'DD.MM.YYYY HH24:MI'),
                                             'hours', v_hours), 'DATA_BREACH', v_id);
    END LOOP;
    RETURN v_id;
END $$;

CREATE FUNCTION fn_breach_notified(p_incident BIGINT, p_reference TEXT, p_actor BIGINT)
RETURNS BOOLEAN LANGUAGE plpgsql SET search_path = magfi, public AS $$
DECLARE b RECORD;
BEGIN
    IF NOT EXISTS (SELECT 1 FROM crm_account WHERE crm_account_id = p_actor AND role IN ('PLATFORM_ADMIN','COMPLIANCE')) THEN
        RAISE EXCEPTION 'Yalnız yönetici veya uyum ekibi' USING ERRCODE = '42501';
    END IF;
    IF length(trim(coalesce(p_reference, ''))) < 3 THEN
        RAISE EXCEPTION 'Otoriteye bildirim referansı zorunlu' USING ERRCODE = '23514';
    END IF;
    SELECT * INTO b FROM data_breach_incident WHERE data_breach_incident_id = p_incident FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'İhlal kaydı bulunamadı' USING ERRCODE = 'P0002'; END IF;
    IF b.status <> 'OPEN' THEN RAISE EXCEPTION 'İhlal zaten bildirilmiş veya kapatılmış' USING ERRCODE = 'MG045'; END IF;
    UPDATE data_breach_incident SET status = 'NOTIFIED', notified_at = now(), notified_by = p_actor,
           authority_reference = trim(p_reference)
     WHERE data_breach_incident_id = p_incident;
    RETURN now() <= b.notification_deadline;   -- süresinde bildirildi mi
END $$;

CREATE FUNCTION fn_breach_close(p_incident BIGINT, p_note TEXT, p_actor BIGINT)
RETURNS VOID LANGUAGE plpgsql SET search_path = magfi, public AS $$
DECLARE b RECORD;
BEGIN
    IF NOT EXISTS (SELECT 1 FROM crm_account WHERE crm_account_id = p_actor AND role IN ('PLATFORM_ADMIN','COMPLIANCE')) THEN
        RAISE EXCEPTION 'Yalnız yönetici veya uyum ekibi' USING ERRCODE = '42501';
    END IF;
    IF length(trim(coalesce(p_note, ''))) < 5 THEN
        RAISE EXCEPTION 'Kapanış gerekçesi zorunlu' USING ERRCODE = '23514';
    END IF;
    SELECT * INTO b FROM data_breach_incident WHERE data_breach_incident_id = p_incident FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'İhlal kaydı bulunamadı' USING ERRCODE = 'P0002'; END IF;
    IF b.status = 'CLOSED' THEN RAISE EXCEPTION 'İhlal zaten kapatılmış' USING ERRCODE = 'MG045'; END IF;
    UPDATE data_breach_incident SET status = 'CLOSED', closed_at = now(), closing_note = trim(p_note)
     WHERE data_breach_incident_id = p_incident;
END $$;

CREATE VIEW v_breach_status AS
SELECT b.*, j.iso_country_code, j.breach_notify_hours, r.display_name AS reported_by_name,
       b.status = 'OPEN' AND now() > b.notification_deadline AS is_overdue,
       CASE WHEN b.notified_at IS NOT NULL THEN b.notified_at <= b.notification_deadline END AS notified_in_time,
       GREATEST(0, extract(epoch FROM b.notification_deadline - now()) / 3600)::NUMERIC(8,1) AS hours_left
  FROM data_breach_incident b
  JOIN jurisdiction j USING (jurisdiction_id)
  LEFT JOIN crm_account r ON r.crm_account_id = b.reported_by;

GRANT EXECUTE ON FUNCTION fn_dsr_export_get(BIGINT, BIGINT), fn_breach_open(BIGINT, TIMESTAMPTZ, TEXT, INT, BIGINT),
                          fn_breach_notified(BIGINT, TEXT, BIGINT), fn_breach_close(BIGINT, TEXT, BIGINT) TO magfi_app;
GRANT SELECT, INSERT, UPDATE ON data_breach_incident TO magfi_app;
GRANT SELECT ON v_dsr_queue, v_breach_status TO magfi_app, magfi_auditor;

-- ---------------------------------------------------------------------
-- segment_history: segment hiçbir fonksiyonda değişmiyordu; tarihçe de boştu. Komisyon oranı segmente bağlı olduğu
-- için (fn_payout_quote) değişiklik tek fonksiyondan yapılır, tetikleyici her değişikliği tarihçeye yazar.
-- ---------------------------------------------------------------------
INSERT INTO segment_history (crm_account_id, segment, valid_period)
SELECT crm_account_id, segment, daterange(created_at::DATE, NULL) FROM crm_account
 WHERE NOT EXISTS (SELECT 1 FROM segment_history h WHERE h.crm_account_id = crm_account.crm_account_id);

CREATE FUNCTION fn_segment_history() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = magfi, public AS $$
BEGIN
    IF TG_OP = 'INSERT' THEN   -- yeni hesap: tarihçe hesabın açıldığı günden başlar
        INSERT INTO segment_history (crm_account_id, segment, valid_period, changed_by)
        VALUES (NEW.crm_account_id, NEW.segment, daterange(COALESCE(NEW.created_at, now())::DATE, NULL),
                NULLIF(current_setting('magfi.actor_id', true), '')::BIGINT);
        RETURN NULL;
    END IF;
    IF NEW.segment IS NOT DISTINCT FROM OLD.segment THEN RETURN NULL; END IF;
    -- Aynı gün içindeki değişiklikler tek kayıtta birleşir (aralık en küçük bir gündür)
    DELETE FROM segment_history WHERE crm_account_id = NEW.crm_account_id AND lower(valid_period) = current_date;
    UPDATE segment_history SET valid_period = daterange(lower(valid_period), current_date)
     WHERE crm_account_id = NEW.crm_account_id AND upper_inf(valid_period);
    INSERT INTO segment_history (crm_account_id, segment, valid_period, changed_by)
    VALUES (NEW.crm_account_id, NEW.segment, daterange(current_date, NULL),
            NULLIF(current_setting('magfi.actor_id', true), '')::BIGINT);
    RETURN NULL;
END $$;
CREATE TRIGGER crm_account_segment_history AFTER INSERT OR UPDATE OF segment ON crm_account
    FOR EACH ROW EXECUTE FUNCTION fn_segment_history();

CREATE FUNCTION fn_account_set_segment(p_account BIGINT, p_segment TEXT, p_actor BIGINT)
RETURNS VOID LANGUAGE plpgsql SET search_path = magfi, public AS $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM crm_account WHERE crm_account_id = p_actor AND role IN ('PLATFORM_ADMIN','FINANCE')) THEN
        RAISE EXCEPTION 'Segmenti yalnız yönetici veya finans değiştirir' USING ERRCODE = '42501';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM commission_rule WHERE segment = upper(p_segment) AND valid_period @> current_date) THEN
        RAISE EXCEPTION 'Bu segment için geçerli komisyon kuralı yok: %', p_segment USING ERRCODE = '22023';
    END IF;
    PERFORM set_config('magfi.actor_id', p_actor::TEXT, true);
    UPDATE crm_account SET segment = upper(p_segment) WHERE crm_account_id = p_account;
    IF NOT FOUND THEN RAISE EXCEPTION 'Hesap bulunamadı' USING ERRCODE = 'P0002'; END IF;
END $$;
GRANT EXECUTE ON FUNCTION fn_account_set_segment(BIGINT, TEXT, BIGINT) TO magfi_app;
GRANT SELECT ON segment_history TO magfi_app;
