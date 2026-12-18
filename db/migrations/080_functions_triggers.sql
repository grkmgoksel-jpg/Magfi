-- =====================================================================
-- 080 · Fonksiyonlar, tetikleyiciler ve VTYS hata yönetimi
--   NFR-04/FR-45 append-only · DR-08 commit anında denge · DR-26 dönem kilidi
--   FR-08/09 durum makinesi · FR-43 boşluksuz numara · FR-13 + NFR-03 harcama
--   NFR-05 denetim izi · FR-65 tek kullanımlık kod · FR-66 TCMB XML içe aktarım
--   NFR-14 hata yönetimi: proje kodları MGxxx, error_log, api_* sarmalayıcıları
-- =====================================================================
SET search_path = magfi, public;

-- ---------------------------------------------------------------------
-- Hata günlüğü yardımcı fonksiyonu (NFR-14). EXCEPTION bloğu içinden çağrılır;
-- iç blok geri alındığı halde bu satır dış transaction'da kalır.
-- ---------------------------------------------------------------------
CREATE FUNCTION fn_log_error(p_sqlstate TEXT, p_routine TEXT, p_message TEXT, p_detail TEXT,
                             p_context TEXT, p_account BIGINT, p_request_ref TEXT,
                             p_handling TEXT DEFAULT 'USER_MESSAGE')
RETURNS BIGINT LANGUAGE plpgsql AS $$
DECLARE v_id BIGINT;
BEGIN
    INSERT INTO error_log (sqlstate, routine, message, detail, context, crm_account_id, request_ref, handling)
    VALUES (p_sqlstate, p_routine, left(p_message, 2000), left(p_detail, 2000), left(p_context, 4000),
            p_account, p_request_ref, p_handling)
    RETURNING error_log_id INTO v_id;
    RETURN v_id;
END $$;

CREATE FUNCTION fn_user_message(p_sqlstate TEXT) RETURNS TEXT LANGUAGE sql STABLE AS $$
    SELECT COALESCE((SELECT message_tr FROM error_code WHERE sqlstate = p_sqlstate),
                    'Beklenmeyen bir hata oluştu. Lütfen hata referansıyla destek ekibine başvurun.');
$$;

-- ---------------------------------------------------------------------
-- NFR-04, FR-45: yalnızca ekleme. Uygulama rolünde UPDATE/DELETE yetkisi zaten yok
-- (095); bu tetikleyici yetkili rollerde de değişikliği engeller.
-- ---------------------------------------------------------------------
CREATE FUNCTION fn_append_only() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    RAISE EXCEPTION 'Tablo yalnızca eklemeye açıktır: %.% (%)', TG_TABLE_SCHEMA, TG_TABLE_NAME, TG_OP
        USING ERRCODE = 'MG005', HINT = 'Düzeltme ters kayıtla yapılır (NFR-04).';
END $$;

DO $$
DECLARE t TEXT;
BEGIN
  FOREACH t IN ARRAY ARRAY['journal_entry','ledger_line','tax_line','fx_ledger','audit_log','state_history'] LOOP
    EXECUTE format('CREATE TRIGGER %I BEFORE UPDATE OR DELETE ON %I FOR EACH ROW EXECUTE FUNCTION fn_append_only()',
                   t || '_append_only', t);
    EXECUTE format('CREATE TRIGGER %I BEFORE TRUNCATE ON %I FOR EACH STATEMENT EXECUTE FUNCTION fn_append_only()',
                   t || '_no_truncate', t);
  END LOOP;
  -- Saklama süresi koruması: silinemez, durum alanı dışında değişmez (095 sütun yetkisi)
  FOREACH t IN ARRAY ARRAY['financial_transaction','invoice','invoice_line','credit_note'] LOOP
    EXECUTE format('CREATE TRIGGER %I BEFORE DELETE ON %I FOR EACH ROW EXECUTE FUNCTION fn_append_only()',
                   t || '_no_delete', t);
  END LOOP;
END $$;

-- ---------------------------------------------------------------------
-- DR-07, DR-08: commit anında denge. Ertelenmiş kısıt tetikleyicisi.
-- ---------------------------------------------------------------------
CREATE FUNCTION fn_check_journal_balance() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE v_cur CHAR(3); v_diff NUMERIC;
BEGIN
    SELECT currency_code, SUM(debit) - SUM(credit) INTO v_cur, v_diff
      FROM ledger_line WHERE journal_entry_id = NEW.journal_entry_id
     GROUP BY currency_code HAVING SUM(debit) <> SUM(credit) LIMIT 1;
    IF FOUND THEN
        RAISE EXCEPTION 'Dengesiz yevmiye kaydı: journal_entry_id=%, para birimi=%, fark=%',
              NEW.journal_entry_id, v_cur, v_diff
            USING ERRCODE = 'MG004';
    END IF;
    RETURN NULL;
END $$;

CREATE CONSTRAINT TRIGGER ledger_line_balanced
    AFTER INSERT ON ledger_line DEFERRABLE INITIALLY DEFERRED
    FOR EACH ROW EXECUTE FUNCTION fn_check_journal_balance();

-- Satırsız yevmiye kaydı da reddedilir
CREATE FUNCTION fn_check_journal_has_lines() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    IF (SELECT count(*) FROM ledger_line WHERE journal_entry_id = NEW.journal_entry_id) < 2 THEN
        RAISE EXCEPTION 'Yevmiye kaydı en az iki satır içermelidir: journal_entry_id=%', NEW.journal_entry_id
            USING ERRCODE = 'MG004';
    END IF;
    RETURN NULL;
END $$;

CREATE CONSTRAINT TRIGGER journal_entry_has_lines
    AFTER INSERT ON journal_entry DEFERRABLE INITIALLY DEFERRED
    FOR EACH ROW EXECUTE FUNCTION fn_check_journal_has_lines();

-- ---------------------------------------------------------------------
-- DR-26, FR-47: kapalı döneme kayıt eklenemez
-- ---------------------------------------------------------------------
CREATE FUNCTION fn_check_period_open() RETURNS trigger LANGUAGE plpgsql AS $$
DECLARE v_date DATE; v_type TEXT; v_entity BIGINT;
BEGIN
    IF TG_TABLE_NAME = 'journal_entry' THEN
        v_date := NEW.entry_date; v_type := 'ACCOUNTING'; v_entity := NEW.legal_entity_id;
    ELSE
        v_date := NEW.tax_point_date; v_type := 'TAX'; v_entity := NEW.legal_entity_id;
    END IF;
    IF EXISTS (SELECT 1 FROM accounting_period p
                WHERE p.legal_entity_id = v_entity AND p.period_type = v_type
                  AND p.status = 'CLOSED' AND p.period @> v_date) THEN
        RAISE EXCEPTION 'Dönem kapalı: tüzel kişilik=%, dönem türü=%, tarih=%', v_entity, v_type, v_date
            USING ERRCODE = 'MG002', HINT = 'Düzeltmeyi açık dönemde ters kayıtla yapın (FR-47).';
    END IF;
    RETURN NEW;
END $$;

CREATE TRIGGER journal_entry_period_open BEFORE INSERT ON journal_entry
    FOR EACH ROW EXECUTE FUNCTION fn_check_period_open();
CREATE TRIGGER tax_line_period_open BEFORE INSERT ON tax_line
    FOR EACH ROW EXECUTE FUNCTION fn_check_period_open();

-- ---------------------------------------------------------------------
-- NFR-05, DR-15: kritik tablolarda değişiklik → audit_log (şifreli eski/yeni değer)
-- Oturumda: SET magfi.actor_id, magfi.reason; anahtar: magfi.audit_key (üretimde KMS)
-- ---------------------------------------------------------------------
CREATE FUNCTION fn_audit_row() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER
SET search_path = magfi, public AS $$
DECLARE v_key TEXT := current_setting('magfi.audit_key', true);
        v_pk  TEXT := TG_ARGV[0];
        v_old JSONB; v_new JSONB;
BEGIN
    IF v_key IS NULL OR v_key = '' THEN
        RAISE EXCEPTION 'Denetim anahtarı tanımlı değil (magfi.audit_key)' USING ERRCODE = 'MG012';
    END IF;
    IF TG_OP <> 'INSERT' THEN v_old := to_jsonb(OLD); END IF;
    IF TG_OP <> 'DELETE' THEN v_new := to_jsonb(NEW); END IF;
    INSERT INTO audit_log (table_name, record_id, action, old_value_enc, new_value_enc, changed_by, reason)
    VALUES (TG_TABLE_NAME, COALESCE(v_new, v_old) ->> v_pk, TG_OP,
            CASE WHEN v_old IS NULL THEN NULL ELSE pgp_sym_encrypt(v_old::text, v_key) END,
            CASE WHEN v_new IS NULL THEN NULL ELSE pgp_sym_encrypt(v_new::text, v_key) END,
            NULLIF(current_setting('magfi.actor_id', true), '')::BIGINT,
            NULLIF(current_setting('magfi.reason', true), ''));
    RETURN NULL;
END $$;

DO $$
DECLARE r RECORD;
BEGIN
  FOR r IN SELECT * FROM (VALUES
      ('tax_rule','tax_rule_id'), ('commission_rule','commission_rule_id'),
      ('limit_fee_rule','limit_fee_rule_id'), ('fx_source_assignment','fx_source_assignment_id'),
      ('entity_jurisdiction_obligation','obligation_id'), ('retention_policy','retention_policy_id'),
      ('accounting_period','accounting_period_id'), ('state_transition_rule','state_transition_rule_id'),
      ('error_code','sqlstate')) AS t(tbl, pk)
  LOOP
    EXECUTE format('CREATE TRIGGER %I AFTER INSERT OR UPDATE OR DELETE ON %I FOR EACH ROW EXECUTE FUNCTION fn_audit_row(%L)',
                   r.tbl || '_audit', r.tbl, r.pk);
  END LOOP;
END $$;

-- ---------------------------------------------------------------------
-- FR-43, DR-25: boşluksuz belge numarası (satır kilidi; rollback'te numara geri döner)
-- ---------------------------------------------------------------------
CREATE FUNCTION fn_next_document_number(p_series_id BIGINT) RETURNS BIGINT LANGUAGE plpgsql AS $$
DECLARE v_no BIGINT;
BEGIN
    UPDATE invoice_series SET last_number = last_number + 1
     WHERE invoice_series_id = p_series_id
     RETURNING last_number INTO v_no;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Fatura serisi bulunamadı: %', p_series_id USING ERRCODE = 'P0002';
    END IF;
    RETURN v_no;
END $$;

-- ---------------------------------------------------------------------
-- FR-08, FR-09, DR-20: durum makinesi
-- ---------------------------------------------------------------------
CREATE FUNCTION fn_transition_state(p_entity_type TEXT, p_entity_id BIGINT, p_to_state TEXT,
                                    p_actor BIGINT, p_reason TEXT DEFAULT NULL)
RETURNS VOID LANGUAGE plpgsql AS $$
DECLARE v_from TEXT;
BEGIN
    IF p_entity_type = 'TOPUP' THEN
        SELECT status INTO v_from FROM topup WHERE topup_id = p_entity_id FOR UPDATE;
    ELSIF p_entity_type = 'WITHDRAWAL' THEN
        SELECT status INTO v_from FROM withdrawal WHERE withdrawal_id = p_entity_id FOR UPDATE;
    ELSE
        RAISE EXCEPTION 'Bilinmeyen varlık türü: %', p_entity_type USING ERRCODE = '22023';
    END IF;
    IF NOT FOUND THEN
        RAISE EXCEPTION '% bulunamadı: %', p_entity_type, p_entity_id USING ERRCODE = 'P0002';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM state_transition_rule
                    WHERE entity_type = p_entity_type AND from_state = v_from AND to_state = p_to_state) THEN
        RAISE EXCEPTION 'Geçersiz durum geçişi: % % → %', p_entity_type, v_from, p_to_state
            USING ERRCODE = 'MG003';
    END IF;
    IF p_entity_type = 'TOPUP' THEN
        UPDATE topup SET status = p_to_state, updated_at = now() WHERE topup_id = p_entity_id;
    ELSE
        UPDATE withdrawal SET status = p_to_state, updated_at = now() WHERE withdrawal_id = p_entity_id;
    END IF;
    INSERT INTO state_history (entity_type, entity_id, from_state, to_state, actor_id, reason)
    VALUES (p_entity_type, p_entity_id, v_from, p_to_state, p_actor, p_reason);
END $$;

-- ---------------------------------------------------------------------
-- FR-04/05, FR-13, NFR-03: cüzdandan kampanya emanetine harcama
--   · idempotency: aynı (kaynak, anahtar) → ilk sonucu döndürür
--   · satır kilidi (FOR UPDATE) ile çifte harcama engellenir
--   · yetersiz bakiye → MG001
-- Bu sürüm aynı para birimli harcamayı kapsar; çapraz kur bacağı (FR-04, FR-15)
-- ayrı bir fonksiyonda FX clearing hesabı üzerinden planlanmıştır.
-- ---------------------------------------------------------------------
CREATE FUNCTION fn_wallet_spend(p_source TEXT, p_key TEXT, p_wallet_id BIGINT, p_campaign_id BIGINT,
                                p_amount NUMERIC, p_actor BIGINT)
RETURNS BIGINT LANGUAGE plpgsql AS $$
DECLARE
    v_hash   CHAR(64) := encode(digest(concat_ws('|', p_wallet_id, p_campaign_id, p_amount), 'sha256'), 'hex');
    v_key_id BIGINT; v_prev RECORD;
    v_w RECORD; v_e RECORD; v_tz TEXT; v_now TIMESTAMPTZ := now();
    v_txn BIGINT; v_je BIGINT;
BEGIN
    IF p_amount IS NULL OR p_amount <= 0 THEN
        RAISE EXCEPTION 'Tutar pozitif olmalıdır' USING ERRCODE = '22023';
    END IF;

    INSERT INTO idempotency_key (source_system, idem_key, request_hash)
    VALUES (p_source, p_key, v_hash)
    ON CONFLICT (source_system, idem_key) DO NOTHING
    RETURNING idempotency_key_id INTO v_key_id;

    IF v_key_id IS NULL THEN                      -- tekrar istek (FR-13)
        SELECT request_hash, status, response INTO v_prev
          FROM idempotency_key WHERE source_system = p_source AND idem_key = p_key;
        IF v_prev.request_hash <> v_hash THEN
            RAISE EXCEPTION 'Aynı idempotency key farklı içerikle gönderildi' USING ERRCODE = 'MG010';
        END IF;
        RETURN (v_prev.response ->> 'transaction_id')::BIGINT;
    END IF;

    SELECT w.*, a.owner_legal_entity_id AS legal_entity_id
      INTO v_w
      FROM wallet w JOIN account a ON a.account_id = w.available_account_id
     WHERE w.wallet_id = p_wallet_id
       FOR UPDATE OF w;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Cüzdan bulunamadı: %', p_wallet_id USING ERRCODE = 'P0002';
    END IF;
    IF v_w.available_balance < p_amount THEN
        RAISE EXCEPTION 'Yetersiz bakiye' USING ERRCODE = 'MG001',
            DETAIL = format('wallet=%s istenen=%s kullanılabilir=%s', p_wallet_id, p_amount, v_w.available_balance);
    END IF;

    SELECT * INTO v_e FROM escrow_account WHERE campaign_id = p_campaign_id FOR UPDATE;
    IF NOT FOUND OR v_e.status <> 'OPEN' THEN
        RAISE EXCEPTION 'Kampanya emanet hesabı açık değil: %', p_campaign_id USING ERRCODE = 'P0002';
    END IF;
    IF v_e.currency_code <> v_w.currency_code THEN
        RAISE EXCEPTION 'Para birimi uyuşmuyor (%/%); çapraz kur fonksiyonu kullanılmalı',
              v_w.currency_code, v_e.currency_code USING ERRCODE = '22023';
    END IF;

    SELECT j.time_zone INTO v_tz
      FROM legal_entity le JOIN jurisdiction j ON j.jurisdiction_id = le.registration_country_id
     WHERE le.legal_entity_id = v_w.legal_entity_id;

    INSERT INTO financial_transaction (occurred_at, transaction_type, idempotency_key_id, advertiser_id,
                                       campaign_id, amount, currency_code, billing_entity_id)
    VALUES (v_now, 'SPEND', v_key_id, v_w.crm_account_id, p_campaign_id, p_amount, v_w.currency_code,
            v_w.legal_entity_id)
    RETURNING transaction_id INTO v_txn;

    INSERT INTO journal_entry (legal_entity_id, entry_date, entry_type, description,
                               source_transaction_id, source_transaction_at, created_by)
    VALUES (v_w.legal_entity_id, (v_now AT TIME ZONE v_tz)::date, 'SPEND',
            format('Kampanya %s emanete aktarım', p_campaign_id), v_txn, v_now, p_actor)
    RETURNING journal_entry_id INTO v_je;

    INSERT INTO ledger_line (posted_at, journal_entry_id, line_no, account_id, currency_code, debit, credit) VALUES
        (v_now, v_je, 1, v_w.available_account_id, v_w.currency_code, p_amount, 0),
        (v_now, v_je, 2, v_e.account_id,           v_w.currency_code, 0, p_amount);

    UPDATE wallet SET available_balance = available_balance - p_amount WHERE wallet_id = p_wallet_id;
    UPDATE escrow_account SET balance = balance + p_amount WHERE escrow_account_id = v_e.escrow_account_id;

    UPDATE idempotency_key
       SET status = 'COMPLETED',
           response = jsonb_build_object('transaction_id', v_txn, 'occurred_at', v_now, 'journal_entry_id', v_je)
     WHERE idempotency_key_id = v_key_id;
    RETURN v_txn;
END $$;

-- ---------------------------------------------------------------------
-- NFR-14: uygulama katmanına açılan sarmalayıcı. İş hatasını yakalar, günlüğe yazar,
-- kullanıcı mesajıyla döner. 40001/40P01 yeniden fırlatılır: uygulama sınırlı
-- sayıda (3) yeniden dener (bkz. Rapor §4.3.4).
-- ---------------------------------------------------------------------
CREATE FUNCTION api_wallet_spend(p_source TEXT, p_key TEXT, p_wallet_id BIGINT, p_campaign_id BIGINT,
                                 p_amount NUMERIC, p_actor BIGINT)
RETURNS TABLE (ok BOOLEAN, transaction_id BIGINT, sqlstate CHAR(5), user_message TEXT, error_ref BIGINT)
LANGUAGE plpgsql AS $$
DECLARE v_txn BIGINT; v_state TEXT; v_msg TEXT; v_detail TEXT; v_ctx TEXT; v_log BIGINT;
BEGIN
    BEGIN
        v_txn := fn_wallet_spend(p_source, p_key, p_wallet_id, p_campaign_id, p_amount, p_actor);
        RETURN QUERY SELECT TRUE, v_txn, NULL::CHAR(5), NULL::TEXT, NULL::BIGINT;
    EXCEPTION
        WHEN serialization_failure OR deadlock_detected THEN
            RAISE;
        WHEN OTHERS THEN
            GET STACKED DIAGNOSTICS v_state = RETURNED_SQLSTATE, v_msg = MESSAGE_TEXT,
                                    v_detail = PG_EXCEPTION_DETAIL, v_ctx = PG_EXCEPTION_CONTEXT;
            v_log := fn_log_error(v_state, 'api_wallet_spend', v_msg, v_detail, v_ctx, p_actor,
                                  p_source || ':' || p_key);
            RETURN QUERY SELECT FALSE, NULL::BIGINT, v_state::CHAR(5), fn_user_message(v_state), v_log;
    END;
END $$;

-- ---------------------------------------------------------------------
-- FR-65 (FR-37): tek kullanımlık kod üretimi ve doğrulaması.
-- Kodun açık hali yalnızca dönüş değerindedir; tabloda bcrypt özeti tutulur.
-- ---------------------------------------------------------------------
CREATE FUNCTION fn_issue_otp(p_account BIGINT, p_purpose TEXT, p_related_type TEXT, p_related_id BIGINT,
                             p_contact_point_id BIGINT, p_ttl INTERVAL DEFAULT INTERVAL '5 minutes')
RETURNS TEXT LANGUAGE plpgsql AS $$
DECLARE v_code TEXT; v_cp RECORD; v_notif BIGINT;
BEGIN
    SELECT * INTO v_cp FROM contact_point
     WHERE contact_point_id = p_contact_point_id AND crm_account_id = p_account AND is_verified;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Doğrulanmış iletişim noktası yok' USING ERRCODE = 'MG011';
    END IF;
    -- önceki etkin kod geçersiz kılınır
    UPDATE one_time_code SET consumed_at = now()
     WHERE crm_account_id = p_account AND purpose = p_purpose AND consumed_at IS NULL
       AND related_type IS NOT DISTINCT FROM p_related_type AND related_id IS NOT DISTINCT FROM p_related_id;

    v_code := lpad(((('x' || encode(gen_random_bytes(4), 'hex'))::bit(32)::bigint) % 1000000)::text, 6, '0');

    INSERT INTO notification (crm_account_id, contact_point_id, channel, template_code, related_type, related_id)
    VALUES (p_account, p_contact_point_id, v_cp.channel,
            CASE p_purpose WHEN 'WITHDRAWAL_2FA' THEN 'OTP_WITHDRAWAL' ELSE 'OTP_CONTACT_VERIFY' END,
            p_related_type, p_related_id)
    RETURNING notification_id INTO v_notif;

    INSERT INTO one_time_code (crm_account_id, purpose, related_type, related_id, code_hash, notification_id, expires_at)
    VALUES (p_account, p_purpose, p_related_type, p_related_id, crypt(v_code, gen_salt('bf', 8)), v_notif, now() + p_ttl);
    RETURN v_code;
END $$;

-- Yanlış kod istisna fırlatmaz (FALSE döner); böylece deneme sayacı geri alınmaz.
CREATE FUNCTION fn_verify_otp(p_account BIGINT, p_purpose TEXT, p_related_type TEXT, p_related_id BIGINT, p_code TEXT)
RETURNS BOOLEAN LANGUAGE plpgsql AS $$
DECLARE v RECORD;
BEGIN
    SELECT * INTO v FROM one_time_code
     WHERE crm_account_id = p_account AND purpose = p_purpose AND consumed_at IS NULL
       AND related_type IS NOT DISTINCT FROM p_related_type AND related_id IS NOT DISTINCT FROM p_related_id
       FOR UPDATE;
    IF NOT FOUND OR v.expires_at < now() OR v.attempts >= v.max_attempts THEN
        RAISE EXCEPTION 'Kodun süresi dolmuş veya deneme hakkı bitmiş' USING ERRCODE = 'MG009';
    END IF;
    IF crypt(p_code, v.code_hash) <> v.code_hash THEN
        UPDATE one_time_code SET attempts = attempts + 1 WHERE one_time_code_id = v.one_time_code_id;
        RETURN FALSE;
    END IF;
    UPDATE one_time_code SET consumed_at = now() WHERE one_time_code_id = v.one_time_code_id;
    IF p_purpose = 'WITHDRAWAL_2FA' AND p_related_type = 'WITHDRAWAL' THEN
        UPDATE withdrawal SET two_factor_verified_at = now(), updated_at = now() WHERE withdrawal_id = p_related_id;
    END IF;
    RETURN TRUE;
END $$;

-- ---------------------------------------------------------------------
-- FR-66 (FR-15, FR-16, FR-53): TCMB günlük kur XML'inin içe aktarımı.
-- Satır bazında EXCEPTION bloğu: hatalı satır data_exchange_error'a yazılır, iş durmaz.
-- Kur sapması (FR-53) eşiği fx_source_assignment.max_deviation_pct'den alınır.
-- ---------------------------------------------------------------------
CREATE FUNCTION fn_import_tcmb_xml(p_job_id BIGINT, p_xml XML) RETURNS INTEGER LANGUAGE plpgsql AS $$
DECLARE
    v_provider BIGINT; v_date DATE; v_valid_from TIMESTAMPTZ; v_max_dev NUMERIC;
    v_node XML; v_row INT := 0; v_ok INT := 0; v_err INT := 0;
    v_code TEXT; v_unit NUMERIC; v_buy NUMERIC; v_sell NUMERIC; v_last NUMERIC; v_review TEXT;
    v_state TEXT; v_msg TEXT;
BEGIN
    UPDATE data_exchange_job SET status = 'RUNNING', started_at = now() WHERE data_exchange_job_id = p_job_id;
    SELECT fx_provider_id INTO v_provider FROM fx_provider WHERE provider_code = 'TCMB';
    SELECT COALESCE(min(a.max_deviation_pct), 0.05) INTO v_max_dev
      FROM fx_source_assignment a JOIN jurisdiction j USING (jurisdiction_id)
     WHERE j.iso_country_code = 'TR' AND j.level = 'COUNTRY' AND a.fx_provider_id = v_provider
       AND a.valid_period @> current_date;

    v_date := to_date((xpath('/Tarih_Date/@Tarih', p_xml))[1]::text, 'DD.MM.YYYY');
    v_valid_from := (v_date + TIME '15:30') AT TIME ZONE 'Europe/Istanbul';

    FOREACH v_node IN ARRAY xpath('/Tarih_Date/Currency', p_xml) LOOP
        v_row := v_row + 1;
        BEGIN
            v_code := (xpath('/Currency/@CurrencyCode', v_node))[1]::text;
            v_unit := NULLIF((xpath('/Currency/Unit/text()', v_node))[1]::text, '')::NUMERIC;
            v_buy  := NULLIF((xpath('/Currency/ForexBuying/text()', v_node))[1]::text, '')::NUMERIC / v_unit;
            v_sell := NULLIF((xpath('/Currency/ForexSelling/text()', v_node))[1]::text, '')::NUMERIC / v_unit;
            IF v_buy IS NULL OR v_sell IS NULL THEN
                CONTINUE;            -- TCMB bazı kalemlerde döviz kuru yayımlamaz (ör. XDR); hata değil
            END IF;
            IF NOT EXISTS (SELECT 1 FROM currency WHERE currency_code = v_code AND is_active) THEN
                v_err := v_err + 1;
                INSERT INTO data_exchange_error (data_exchange_job_id, row_no, field_name, raw_value, sqlstate, message)
                VALUES (p_job_id, v_row, 'CurrencyCode', v_code, 'MGI02', fn_user_message('MGI02'));
                CONTINUE;
            END IF;
            SELECT rate INTO v_last FROM fx_rate
             WHERE base_currency = v_code AND quote_currency = 'TRY' AND rate_type = 'BUY'
               AND review_status = 'ACCEPTED' ORDER BY valid_from DESC LIMIT 1;
            v_review := CASE WHEN v_last IS NOT NULL AND abs(v_buy / v_last - 1) > v_max_dev
                             THEN 'MANUAL_REVIEW' ELSE 'ACCEPTED' END;
            INSERT INTO fx_rate (base_currency, quote_currency, rate, rate_type, fx_provider_id, valid_from, review_status)
            VALUES (v_code, 'TRY', v_buy,  'BUY',  v_provider, v_valid_from, v_review),
                   (v_code, 'TRY', v_sell, 'SELL', v_provider, v_valid_from, v_review);
            v_ok := v_ok + 1;
        EXCEPTION
            WHEN unique_violation THEN
                v_err := v_err + 1;
                INSERT INTO data_exchange_error (data_exchange_job_id, row_no, field_name, raw_value, sqlstate, message)
                VALUES (p_job_id, v_row, 'CurrencyCode', v_code, 'MGI03', fn_user_message('MGI03'));
            WHEN invalid_text_representation OR numeric_value_out_of_range OR division_by_zero
                 OR check_violation THEN
                GET STACKED DIAGNOSTICS v_state = RETURNED_SQLSTATE, v_msg = MESSAGE_TEXT;
                v_err := v_err + 1;
                INSERT INTO data_exchange_error (data_exchange_job_id, row_no, field_name, raw_value, sqlstate, message)
                VALUES (p_job_id, v_row, 'ForexBuying/ForexSelling', v_code, 'MGI01',
                        fn_user_message('MGI01') || ' (' || v_state || ': ' || v_msg || ')');
        END;
    END LOOP;

    UPDATE data_exchange_job
       SET total_rows = v_row, ok_rows = v_ok, error_rows = v_err, finished_at = now(),
           status = CASE WHEN v_err = 0 THEN 'COMPLETED' WHEN v_ok = 0 THEN 'FAILED' ELSE 'COMPLETED_WITH_ERRORS' END
     WHERE data_exchange_job_id = p_job_id;
    RETURN v_ok;
END $$;

-- ---------------------------------------------------------------------
-- FR-47: dönem kapatma / yeniden açma (denetim izi accounting_period_audit tetikleyicisinden)
-- ---------------------------------------------------------------------
CREATE FUNCTION fn_close_period(p_period_id BIGINT, p_actor BIGINT) RETURNS VOID LANGUAGE plpgsql AS $$
BEGIN
    PERFORM set_config('magfi.actor_id', p_actor::text, true);
    UPDATE accounting_period SET status = 'CLOSED', closed_by = p_actor, closed_at = now()
     WHERE accounting_period_id = p_period_id AND status = 'OPEN';
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Açık dönem bulunamadı: %', p_period_id USING ERRCODE = 'P0002';
    END IF;
END $$;

CREATE FUNCTION fn_reopen_period(p_period_id BIGINT, p_actor BIGINT, p_reason TEXT) RETURNS VOID LANGUAGE plpgsql AS $$
BEGIN
    IF p_reason IS NULL OR length(trim(p_reason)) = 0 THEN
        RAISE EXCEPTION 'Yeniden açma gerekçesi zorunludur' USING ERRCODE = '22023';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM crm_account WHERE crm_account_id = p_actor AND role IN ('FINANCE','PLATFORM_ADMIN')) THEN
        RAISE EXCEPTION 'Dönemi yeniden açma yetkisi yok' USING ERRCODE = '42501';
    END IF;
    PERFORM set_config('magfi.actor_id', p_actor::text, true);
    PERFORM set_config('magfi.reason', p_reason, true);
    UPDATE accounting_period SET status = 'OPEN', closed_by = NULL, closed_at = NULL, reopen_reason = p_reason
     WHERE accounting_period_id = p_period_id AND status = 'CLOSED';
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Kapalı dönem bulunamadı: %', p_period_id USING ERRCODE = 'P0002';
    END IF;
END $$;

-- Tüm fonksiyonlar sabit search_path ile çalışır (çağıranın ayarından bağımsız, güvenlik)
DO $$
DECLARE f RECORD;
BEGIN
  FOR f IN SELECT p.oid::regprocedure AS sig FROM pg_proc p
            WHERE p.pronamespace = 'magfi'::regnamespace AND p.prokind = 'f' LOOP
    EXECUTE format('ALTER FUNCTION %s SET search_path = magfi, public', f.sig);
  END LOOP;
END $$;
