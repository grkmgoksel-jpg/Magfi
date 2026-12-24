-- =====================================================================
-- 545 · Saklama: en uzun süre, süre sonunda anonimleştirme, anahtarı silerek yok etme
--       (FR-44, FR-45, FR-46, DR-15, DR-16, DR-19, S16)
--   · Birden fazla yargı alanına bağlı kayıtta en uzun süre uygulanır: hesabın ülkesi, işlemin bağlantı noktaları
--     (FR-21) ve işlemi yapan Magfi tüzel kişiliğinin ülkesi. Önceden yalnız hesabın ülkesine bakılıyordu (S16:
--     Romanyalı sahibe TR tüzel kişiliği öderse 10 yıl).
--   · Süre dolunca kalan kişisel alanlar başvuru beklemeden kapatılır (fn_retention_expire, bildirim işçisi saatte bir).
--     Tutarlar, defter ve vergi satırları değişmez.
--   · Dış bildirim yükü kendi anahtarıyla şifrelenir; süre dolunca anahtar silinir (crypto-shredding).
--   · Her anonimleştirme denetim izine yazılır. Denetim izine kişisel veri konmaz: izlenen tablolar kural tablolarıdır.
-- =====================================================================
SET search_path = magfi, public;

ALTER TABLE crm_account
    ADD COLUMN relationship_ended_on DATE,          -- kapanan hesapta KYC süresinin başlangıcı; boşsa anonimleştirme günü
    ADD COLUMN residual_cleared_at   TIMESTAMPTZ;   -- saklanan kişisel alanların da kapatıldığı an
CREATE INDEX crm_account_residual_ix ON crm_account (anonymized_at) WHERE anonymized_at IS NOT NULL AND residual_cleared_at IS NULL;

-- ---------------------------------------------------------------------
-- (a) En uzun süre
-- ---------------------------------------------------------------------
-- Saklama kuralı ülke düzeyindedir; eyalet/belediye kaydı bağlı olduğu ülkenin kuralını kullanır (DR-02)
CREATE FUNCTION fn_country_of(p_jurisdiction BIGINT) RETURNS BIGINT LANGUAGE sql STABLE SET search_path = magfi, public AS $$
    WITH RECURSIVE up AS (
        SELECT jurisdiction_id, parent_jurisdiction_id FROM jurisdiction WHERE jurisdiction_id = p_jurisdiction
        UNION ALL
        SELECT j.jurisdiction_id, j.parent_jurisdiction_id FROM up JOIN jurisdiction j ON j.jurisdiction_id = up.parent_jurisdiction_id)
    SELECT jurisdiction_id FROM up WHERE parent_jurisdiction_id IS NULL
$$;

-- Hesabın o türdeki kayıtlarının saklanması gereken son gün; kaydı yoksa NULL. Kaydın bağlı olduğu her yargı alanı
-- için süre ayrı hesaplanır, en geç biten geçerlidir. p_ended_on: iş ilişkisinin bittiği gün (yalnız KYC).
DROP FUNCTION fn_account_retention_until(BIGINT, TEXT);
CREATE FUNCTION fn_account_retention_until(p_account BIGINT, p_record_type TEXT DEFAULT 'FINANCIAL', p_ended_on DATE DEFAULT NULL)
RETURNS DATE LANGUAGE plpgsql STABLE SET search_path = magfi, public AS $$
DECLARE c crm_account; v_event DATE; v_until DATE;
BEGIN
    SELECT * INTO c FROM crm_account WHERE crm_account_id = p_account;
    IF NOT FOUND THEN RETURN NULL; END IF;
    IF p_record_type = 'INVOICE' THEN
        SELECT max(fn_retention_until(fn_country_of(x.j), 'INVOICE', x.d)) INTO v_until
          FROM (SELECT u.j, max(i.issue_date) AS d
                  FROM invoice i JOIN legal_entity e USING (legal_entity_id)
                 CROSS JOIN LATERAL unnest(ARRAY[c.country_id, i.jurisdiction_id, e.registration_country_id]) u(j)
                 WHERE i.counterparty_id = p_account AND u.j IS NOT NULL GROUP BY u.j) x;
        RETURN v_until;
    ELSIF p_record_type IN ('KYC', 'AML') THEN
        IF p_record_type = 'KYC' THEN
            IF NOT EXISTS (SELECT 1 FROM kyc_document WHERE crm_account_id = p_account) THEN RETURN NULL; END IF;
            v_event := COALESCE(p_ended_on, c.relationship_ended_on, c.anonymized_at::DATE, current_date);   -- iş ilişkisinin bittiği gün
        ELSE
            IF EXISTS (SELECT 1 FROM aml_case WHERE crm_account_id = p_account AND status IN ('OPEN','UNDER_REVIEW')) THEN
                RETURN 'infinity';   -- incelemesi süren vakanın verisi kapatılmaz
            END IF;
            SELECT max(GREATEST(opened_at, reviewed_at))::DATE INTO v_event FROM aml_case WHERE crm_account_id = p_account;
            IF v_event IS NULL THEN RETURN NULL; END IF;
        END IF;
        -- Yükümlü, belgeyi tutan Magfi tüzel kişiliğidir: hesabın ülkesi + hesapla işlem yapan tüzel kişiliklerin ülkeleri
        SELECT max(fn_retention_until(fn_country_of(x.j), p_record_type, v_event)) INTO v_until
          FROM (SELECT c.country_id AS j
                UNION
                SELECT e.registration_country_id
                  FROM (SELECT DISTINCT unnest(ARRAY[f.billing_entity_id, f.payout_entity_id]) AS id FROM financial_transaction f
                         WHERE f.advertiser_id = p_account OR f.community_owner_id = p_account) t
                  JOIN legal_entity e ON e.legal_entity_id = t.id) x;
        RETURN v_until;
    END IF;
    SELECT max(fn_retention_until(fn_country_of(x.j), p_record_type, x.d)) INTO v_until
      FROM (SELECT u.j, max(t.d) AS d
              FROM (SELECT f.advertiser_country_id, f.owner_country_id, f.place_of_supply_id,
                           f.billing_entity_id, f.payout_entity_id, f.counterparty_entity_id, max(f.occurred_at)::DATE AS d
                      FROM financial_transaction f
                     WHERE f.advertiser_id = p_account OR f.community_owner_id = p_account
                     GROUP BY 1, 2, 3, 4, 5, 6) t
             CROSS JOIN LATERAL (SELECT unnest(ARRAY[c.country_id, t.advertiser_country_id, t.owner_country_id, t.place_of_supply_id])
                                 UNION
                                 SELECT e.registration_country_id FROM legal_entity e
                                  WHERE e.legal_entity_id IN (t.billing_entity_id, t.payout_entity_id, t.counterparty_entity_id)) u(j)
             WHERE u.j IS NOT NULL GROUP BY u.j) x;
    RETURN v_until;
END $$;

-- 390'daki koruma + şüpheli işlem kayıtları; KYC belgesinde de en uzun süre
CREATE OR REPLACE FUNCTION fn_retention_guard() RETURNS trigger LANGUAGE plpgsql SET search_path = magfi, public AS $$
DECLARE v_until DATE; v_type TEXT;
BEGIN
    IF TG_TABLE_NAME = 'crm_account' THEN
        SELECT x.d, x.t INTO v_until, v_type
          FROM (SELECT t, fn_account_retention_until(OLD.crm_account_id, t) AS d
                  FROM unnest(ARRAY['FINANCIAL','INVOICE','KYC','AML']) t) x
         ORDER BY x.d DESC NULLS LAST LIMIT 1;
    ELSE
        v_type := 'KYC';
        v_until := fn_account_retention_until(OLD.crm_account_id, 'KYC');
    END IF;
    IF v_until IS NOT NULL AND v_until > current_date THEN
        RAISE EXCEPTION 'Saklama süresi dolmadı: % kayıtları % tarihine kadar saklanmalı', v_type, v_until
            USING ERRCODE = 'MG042';
    END IF;
    RETURN OLD;
END $$;

-- ---------------------------------------------------------------------
-- (b) Dış bildirim yükü: satır başına anahtar (DR-16). Yük anahtarla, anahtar ana veri anahtarıyla şifrelenir; anahtar
--     satırı silinince yük, bölge düğümündeki ve yedekteki kopyası dahil, okunamaz. Uygulama rolü tabloyu göremez.
-- ---------------------------------------------------------------------
CREATE TABLE outbox_payload_key (
    queue_id    BIGINT      PRIMARY KEY REFERENCES external_compliance_queue(queue_id) ON DELETE CASCADE
                            DEFERRABLE INITIALLY DEFERRED,      -- anahtar, kuyruk satırından önce yazılır (BEFORE INSERT)
    key_enc     BYTEA       NOT NULL,
    created_at  TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE FUNCTION fn_outbox_payload_seal(p_queue BIGINT, p_payload BYTEA) RETURNS BYTEA
LANGUAGE plpgsql SECURITY DEFINER SET search_path = magfi, public AS $$
DECLARE v_key TEXT := encode(gen_random_bytes(32), 'hex');
BEGIN
    INSERT INTO outbox_payload_key (queue_id, key_enc) VALUES (p_queue, pgp_sym_encrypt(v_key, fn_data_key()));
    RETURN pgp_sym_encrypt(pgp_sym_decrypt(fn_pii(p_payload), fn_data_key()), v_key);
END $$;
REVOKE ALL ON FUNCTION fn_outbox_payload_seal(BIGINT, BYTEA) FROM PUBLIC;

CREATE FUNCTION fn_outbox_payload_key() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = magfi, public AS $$
BEGIN
    NEW.payload_enc := fn_outbox_payload_seal(NEW.queue_id, NEW.payload_enc);
    RETURN NEW;
END $$;
-- Adı bölge yönlendirmesinden (…_zz_region_route) önce gelir: düğüme de anahtarlı yük gider
CREATE TRIGGER external_compliance_queue_payload_key BEFORE INSERT ON external_compliance_queue
    FOR EACH ROW WHEN (NEW.payload_enc IS NOT NULL) EXECUTE FUNCTION fn_outbox_payload_key();

-- Yükün açık hâli; anahtarı silinmişse NULL
CREATE FUNCTION fn_outbox_payload(p_queue BIGINT) RETURNS TEXT
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = magfi, public AS $$
    SELECT pgp_sym_decrypt(fn_pii(q.payload_enc), pgp_sym_decrypt(k.key_enc, fn_data_key()))
      FROM external_compliance_queue q JOIN outbox_payload_key k USING (queue_id)
     WHERE q.queue_id = p_queue AND q.payload_enc IS NOT NULL
$$;
REVOKE ALL ON FUNCTION fn_outbox_payload(BIGINT) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION fn_outbox_payload(BIGINT) TO magfi_app;

UPDATE external_compliance_queue SET payload_enc = fn_outbox_payload_seal(queue_id, payload_enc) WHERE payload_enc IS NOT NULL;
SET CONSTRAINTS ALL IMMEDIATE;   -- bekleyen anahtar denetimi: aynı transaction'da tablo değişikliğini engellemesin

-- ---------------------------------------------------------------------
-- (c) Yalnız eklemeye açık iki tabloda kişisel sütun tek bir sabit değere çevrilebilir; başka hiçbir değişiklik geçmez
-- ---------------------------------------------------------------------
CREATE FUNCTION fn_append_only_anonymize() RETURNS trigger LANGUAGE plpgsql SET search_path = magfi, public AS $$
BEGIN
    IF TG_OP = 'UPDATE' AND to_jsonb(NEW) - TG_ARGV[0] = to_jsonb(OLD) - TG_ARGV[0]
       AND to_jsonb(NEW) -> TG_ARGV[0] = TG_ARGV[1]::JSONB THEN
        RETURN NEW;
    END IF;
    RAISE EXCEPTION 'Tablo yalnızca eklemeye açıktır: %.% (%)', TG_TABLE_SCHEMA, TG_TABLE_NAME, TG_OP
        USING ERRCODE = 'MG005', HINT = 'Yalnız saklama süresi sonunda anonimleştirme yapılabilir (FR-46).';
END $$;
DROP TRIGGER residency_history_append_only ON residency_certificate_history;
CREATE TRIGGER residency_history_append_only BEFORE UPDATE OR DELETE ON residency_certificate_history
    FOR EACH ROW EXECUTE FUNCTION fn_append_only_anonymize('document_ref', '"ANONIM"');
DROP TRIGGER sanctions_screening_append_only ON sanctions_screening;
CREATE TRIGGER sanctions_screening_append_only BEFORE UPDATE OR DELETE ON sanctions_screening
    FOR EACH ROW EXECUTE FUNCTION fn_append_only_anonymize('matches', '[{"anonymized": true}]');

-- Banka hesabı kapatılmış eski çekim DAC7 listesini durdurmasın
CREATE OR REPLACE FUNCTION fn_seller_iban(p_account BIGINT) RETURNS TEXT LANGUAGE sql STABLE SET search_path = magfi, public AS $$
    SELECT CASE WHEN length(w.bank_account_enc) > 0 THEN pgp_sym_decrypt(fn_pii(w.bank_account_enc), fn_data_key()) END
      FROM withdrawal w JOIN wallet wl USING (wallet_id)
     WHERE wl.crm_account_id = p_account AND w.status = 'COMPLETED'
     ORDER BY w.withdrawal_id DESC LIMIT 1
$$;

-- ---------------------------------------------------------------------
-- (d) Anonimleştirme
-- ---------------------------------------------------------------------
-- Finansal kayıt olmayan kişisel veriler (S16 a). 390 fn_dsr_anonymize'ın gövdesinden ayrıldı: süre sonunda da kullanılır.
CREATE FUNCTION fn_account_shred(p_account BIGINT) RETURNS VOID
LANGUAGE plpgsql SECURITY DEFINER SET search_path = magfi, public AS $$
BEGIN
    UPDATE crm_account
       SET display_name = 'Anonim hesap #' || crm_account_id, full_name_enc = NULL, tax_number_enc = NULL,
           tax_number_hash = NULL, risk_score = NULL,
           data_key_ref = CASE WHEN data_key_ref LIKE 'SHREDDED:%' THEN data_key_ref ELSE 'SHREDDED:' || to_char(now(), 'YYYY-MM-DD') END,
           anonymized_at = COALESCE(anonymized_at, now())
     WHERE crm_account_id = p_account;
    -- İletişim adresleri: şifreli metin boşaltılır, eşleştirme özeti rastgele değer olur (geri bulunamaz)
    UPDATE contact_point SET address_enc = '\x'::BYTEA, address_hash = encode(gen_random_bytes(32), 'hex'),
           is_verified = FALSE, verified_at = NULL, is_primary = FALSE
     WHERE crm_account_id = p_account;
    -- Giriş: kullanıcı adı, Telegram kimliği ve şifre özeti kapatılır; açık oturumlar sonlanır
    UPDATE auth_identity SET provider_user_id = 'anon-' || gen_random_uuid(), provider_username = NULL,
           secret_hash = CASE WHEN provider = 'PASSWORD' THEN 'SHREDDED' END, is_active = FALSE
     WHERE crm_account_id = p_account;
    UPDATE auth_session SET revoked_at = COALESCE(revoked_at, now()), client_ip = NULL WHERE crm_account_id = p_account;
    UPDATE consent_record SET withdrawn_at = now() WHERE crm_account_id = p_account AND withdrawn_at IS NULL;
    -- Önceki başvuruların dökümü kişinin bütün verisini taşır; notlar serbest metindir
    UPDATE data_subject_request SET export_enc = NULL, request_note = NULL, rectify_value_enc = NULL WHERE crm_account_id = p_account;
    -- Açık kalan erişim/düzeltme/taşınabilirlik başvurusunun konusu kalmaz; sonradan onaylanıp hesaba veri yazamaz
    UPDATE data_subject_request SET status = 'REJECTED', reviewed_at = COALESCE(reviewed_at, now()), completed_at = now(),
           review_note = 'Hesap anonimleştirildi'
     WHERE crm_account_id = p_account AND request_type <> 'ERASURE' AND status IN ('RECEIVED','IN_PROGRESS');
    UPDATE report_export SET status = 'FAILED', content = NULL, ready_at = NULL, error = 'Hesap anonimleştirildi'
     WHERE crm_account_id = p_account AND status <> 'FAILED';
    UPDATE community SET title = 'Anonim topluluk #' || community_id, external_id = 'anon-' || gen_random_uuid(), description = NULL,
           review_note = NULL, is_active = FALSE, is_listed = FALSE
     WHERE owner_id = p_account;
    -- Bekleyen bildirimler artık gönderilemez (adres yok)
    UPDATE notification SET status = CASE WHEN status = 'QUEUED' THEN 'FAILED' ELSE status END, template_params = '{}'
     WHERE crm_account_id = p_account;
END $$;
REVOKE ALL ON FUNCTION fn_account_shred(BIGINT) FROM PUBLIC;

-- Parası veya borcu olan hesap kapatılamaz: kişi parasına bir daha ulaşamaz, borç sahipsiz kalır
CREATE FUNCTION fn_account_has_money(p_account BIGINT) RETURNS BOOLEAN LANGUAGE sql STABLE SET search_path = magfi, public AS $$
    SELECT EXISTS (SELECT 1 FROM wallet WHERE crm_account_id = p_account
                      AND (available_balance <> 0 OR held_balance <> 0 OR receivable_balance <> 0))
        OR EXISTS (SELECT 1 FROM withdrawal x JOIN wallet w USING (wallet_id)
                    WHERE w.crm_account_id = p_account AND x.status IN ('REQUESTED','PENDING_APPROVAL','PROCESSING'))
$$;

CREATE OR REPLACE FUNCTION fn_dsr_anonymize(p_request BIGINT, p_actor BIGINT)
RETURNS TEXT LANGUAGE plpgsql SECURITY DEFINER SET search_path = magfi, public AS $$
DECLARE r RECORD; a RECORD; v_fin DATE; v_inv DATE; v_kyc DATE; v_aml DATE; v_keep TEXT[] := '{}'; v_status TEXT;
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
    IF fn_account_has_money(a.crm_account_id) THEN
        RAISE EXCEPTION 'Bakiye, bekleyen çekim veya açık borç var' USING ERRCODE = 'MG043';
    END IF;

    v_fin := fn_account_retention_until(a.crm_account_id, 'FINANCIAL');
    v_inv := fn_account_retention_until(a.crm_account_id, 'INVOICE');
    v_kyc := fn_account_retention_until(a.crm_account_id, 'KYC');
    v_aml := fn_account_retention_until(a.crm_account_id, 'AML');
    PERFORM fn_account_shred(a.crm_account_id);

    -- Saklanan kayıtlar ve süreleri başvuruya yazılır. Şüpheli işlem kaydının varlığı kişiye açıklanamaz, genel ifade kullanılır.
    IF v_fin > current_date THEN v_keep := v_keep || format('finansal işlemler %s tarihine kadar', v_fin); END IF;
    IF v_inv > current_date THEN v_keep := v_keep || format('faturalar %s tarihine kadar', v_inv); END IF;
    IF v_kyc > current_date THEN v_keep := v_keep || format('kimlik belgeleri (şifreli) %s tarihine kadar', v_kyc); END IF;
    IF v_aml > current_date AND cardinality(v_keep) = 0 THEN v_keep := v_keep || 'yasal yükümlülükle tutulan diğer kayıtlar'::TEXT; END IF;
    v_status := CASE WHEN cardinality(v_keep) = 0 THEN 'COMPLETED' ELSE 'PARTIALLY_COMPLETED' END;
    UPDATE data_subject_request
       SET status = v_status, completed_at = now(),
           retention_reason = CASE WHEN cardinality(v_keep) > 0 THEN
               'Kişisel veriler yok edildi. Yasal saklama yükümlülüğüyle tutulanlar (takma adlı): ' || array_to_string(v_keep, '; ') END
     WHERE data_subject_request_id = p_request;
    PERFORM fn_privacy_audit(a.crm_account_id, p_actor, format('FR-46 silme başvurusu #%s: kişisel veriler anonimleştirildi', p_request));
    RETURN v_status;
END $$;

-- Saklama süresi dolan hesaplar (S16 b). Döner: işlem yapılan hesap sayısı. Art arda çalıştırmak güvenlidir.
--   1. Başvurusu olmayan, süre boyunca işlemi ve oturumu bulunmayan hesap anonimleştirilir (parası olana dokunulmaz).
--   2. Anonim hesapta saklanan kişisel alanlar, her kayıt türü kendi süresi dolunca kapatılır.
CREATE FUNCTION fn_retention_expire(p_limit INT DEFAULT 100) RETURNS INT
LANGUAGE plpgsql SECURITY DEFINER SET search_path = magfi, public AS $$
DECLARE a RECORD; v_cut TIMESTAMPTZ; v_last DATE; v_until DATE; v_fin DATE; v_aml DATE; v_kyc DATE; v_done TEXT[]; v_n INT := 0; v_rows INT;
BEGIN
    SELECT now() - make_interval(years => min(retention_years)) INTO v_cut FROM retention_policy;
    FOR a IN SELECT c.* FROM crm_account c
              WHERE c.role IN ('ADVERTISER','COMMUNITY_OWNER') AND c.anonymized_at IS NULL AND c.created_at < v_cut
                AND NOT EXISTS (SELECT 1 FROM auth_session s WHERE s.crm_account_id = c.crm_account_id AND s.created_at >= v_cut)
                AND NOT EXISTS (SELECT 1 FROM financial_transaction f WHERE f.advertiser_id = c.crm_account_id AND f.occurred_at >= v_cut)
                AND NOT EXISTS (SELECT 1 FROM financial_transaction f WHERE f.community_owner_id = c.crm_account_id AND f.occurred_at >= v_cut)
              ORDER BY c.crm_account_id LOOP
        EXIT WHEN v_n >= p_limit;
        -- Son etkinlik: iş ilişkisinin bittiği gün sayılır
        SELECT GREATEST(a.created_at, (SELECT max(created_at) FROM auth_session WHERE crm_account_id = a.crm_account_id),
                        (SELECT max(occurred_at) FROM financial_transaction WHERE advertiser_id = a.crm_account_id),
                        (SELECT max(occurred_at) FROM financial_transaction WHERE community_owner_id = a.crm_account_id))::DATE INTO v_last;
        v_until := GREATEST(fn_retention_until(a.country_id, 'FINANCIAL', v_last),
                            fn_account_retention_until(a.crm_account_id, 'FINANCIAL'), fn_account_retention_until(a.crm_account_id, 'INVOICE'),
                            fn_account_retention_until(a.crm_account_id, 'KYC', v_last), fn_account_retention_until(a.crm_account_id, 'AML'));
        CONTINUE WHEN v_until IS NULL OR v_until > current_date;
        -- Cüzdanlar kilitlenir, para denetimi kilit altında yapılır: arada para hareketi olamaz
        PERFORM 1 FROM crm_account WHERE crm_account_id = a.crm_account_id AND anonymized_at IS NULL FOR UPDATE SKIP LOCKED;
        CONTINUE WHEN NOT FOUND;
        PERFORM 1 FROM wallet WHERE crm_account_id = a.crm_account_id FOR UPDATE;
        CONTINUE WHEN fn_account_has_money(a.crm_account_id);
        UPDATE crm_account SET relationship_ended_on = v_last WHERE crm_account_id = a.crm_account_id;
        PERFORM fn_account_shred(a.crm_account_id);
        UPDATE data_subject_request SET status = 'COMPLETED', reviewed_at = COALESCE(reviewed_at, now()), completed_at = now()
         WHERE crm_account_id = a.crm_account_id AND request_type = 'ERASURE' AND status IN ('RECEIVED','IN_PROGRESS');
        PERFORM fn_privacy_audit(a.crm_account_id, NULL, format('FR-46 saklama süresi %s tarihinde doldu: kişisel veriler anonimleştirildi', v_until));
        v_n := v_n + 1;
    END LOOP;

    FOR a IN SELECT c.* FROM crm_account c WHERE c.anonymized_at IS NOT NULL AND c.residual_cleared_at IS NULL
              ORDER BY c.crm_account_id FOR UPDATE OF c SKIP LOCKED LOOP
        v_done := '{}';
        v_kyc := fn_account_retention_until(a.crm_account_id, 'KYC');
        v_aml := fn_account_retention_until(a.crm_account_id, 'AML');
        -- DAC7 yükü işlemden sonra oluşur; kendi tarihinden sayılır
        v_fin := GREATEST(fn_account_retention_until(a.crm_account_id, 'FINANCIAL'), fn_account_retention_until(a.crm_account_id, 'INVOICE'),
                          (SELECT max(fn_retention_until(j, 'FINANCIAL', q.created_at::DATE))
                             FROM dac7_submission d JOIN external_compliance_queue q USING (queue_id)
                            CROSS JOIN LATERAL (SELECT a.country_id UNION SELECT registration_country_id FROM legal_entity) x(j)
                            WHERE d.crm_account_id = a.crm_account_id));
        IF v_kyc <= current_date THEN
            DELETE FROM kyc_document WHERE crm_account_id = a.crm_account_id;
            v_done := v_done || 'kimlik belgeleri'::TEXT; v_kyc := NULL;
        END IF;
        IF COALESCE(v_aml, '-infinity') <= current_date THEN
            UPDATE aml_case SET client_ip = NULL, details = '{}', review_result = NULL
             WHERE crm_account_id = a.crm_account_id AND (client_ip IS NOT NULL OR details <> '{}' OR review_result IS NOT NULL);
            GET DIAGNOSTICS v_rows = ROW_COUNT;
            UPDATE sanctions_screening SET matches = '[{"anonymized": true}]'
             WHERE crm_account_id = a.crm_account_id AND result = 'MATCH' AND matches <> '[{"anonymized": true}]';
            DELETE FROM outbox_payload_key k USING aml_case x WHERE x.crm_account_id = a.crm_account_id AND k.queue_id = x.str_queue_id;
            IF v_rows > 0 THEN v_done := v_done || 'şüpheli işlem kayıtları'::TEXT; END IF;
            v_aml := NULL;
        END IF;
        -- Banka hesabı ve IP hem finansal kaydın hem açık vakanın parçasıdır: ikisinin de süresi dolmalı
        IF COALESCE(v_fin, '-infinity') <= current_date AND v_aml IS NULL THEN
            UPDATE withdrawal w SET bank_account_enc = '\x'::BYTEA, bank_account_hash = encode(gen_random_bytes(32), 'hex')
              FROM wallet x WHERE x.wallet_id = w.wallet_id AND x.crm_account_id = a.crm_account_id AND length(w.bank_account_enc) > 0;
            UPDATE topup t SET client_ip = NULL FROM wallet x
             WHERE x.wallet_id = t.wallet_id AND x.crm_account_id = a.crm_account_id AND t.client_ip IS NOT NULL;
            UPDATE tax_id_validation_history SET tax_number_hash = NULL, response_ref = NULL WHERE crm_account_id = a.crm_account_id;
            UPDATE residency_certificate SET document_ref = 'ANONIM' WHERE crm_account_id = a.crm_account_id AND document_ref <> 'ANONIM';
            UPDATE residency_certificate_history SET document_ref = 'ANONIM' WHERE crm_account_id = a.crm_account_id AND document_ref <> 'ANONIM';
            DELETE FROM outbox_payload_key k USING dac7_submission d WHERE d.crm_account_id = a.crm_account_id AND k.queue_id = d.queue_id;
            v_done := v_done || 'finansal kayıtlardaki kişisel alanlar'::TEXT;
            IF v_kyc IS NULL THEN UPDATE crm_account SET residual_cleared_at = now() WHERE crm_account_id = a.crm_account_id; END IF;
            PERFORM fn_privacy_audit(a.crm_account_id, NULL, 'FR-46 saklama süresi doldu, kapatıldı: ' || array_to_string(v_done, ', '));
            v_n := v_n + 1;
        ELSIF cardinality(v_done) > 0 THEN
            PERFORM fn_privacy_audit(a.crm_account_id, NULL, 'FR-46 saklama süresi doldu, kapatıldı: ' || array_to_string(v_done, ', '));
            v_n := v_n + 1;
        END IF;
    END LOOP;
    RETURN v_n;
END $$;
REVOKE ALL ON FUNCTION fn_retention_expire(INT) FROM PUBLIC;

-- Bu migration'dan önce anonimleştirilmiş hesaplarda kalan döküm, not, topluluk adı ve bildirim parametreleri
SELECT fn_account_shred(crm_account_id) FROM crm_account WHERE anonymized_at IS NOT NULL;

GRANT EXECUTE ON FUNCTION fn_retention_expire(INT), fn_country_of(BIGINT), fn_account_has_money(BIGINT) TO magfi_app;
