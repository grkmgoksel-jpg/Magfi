-- =====================================================================
-- 540 · Veri sahibinin düzeltme talebi (FR-61)
--   Rapor erişim, düzeltme, taşınabilirlik ve silme taleplerini ister; 390 düzeltmeyi kabul etmiyordu.
--   Kişi alanı ve doğru değeri yazar (değer şifreli). Yönetici/uyum gerekçeyle onaylarsa değer hesaba işlenir, talepteki
--   kopyası silinir. "OTHER" için değişikliği yönetici elle yapar. Denetim izine alan adı yazılır, değer yazılmaz.
-- =====================================================================
SET search_path = magfi, public;

INSERT INTO error_code (sqlstate, name, category, http_status, is_retryable, message_tr, message_en) VALUES
 ('MG067','RECTIFICATION_INVALID','VALIDATION',422,FALSE,
  'Düzeltme talebi geçersiz: düzeltilecek alanı seçin ve doğru değeri bu alana uygun biçimde yazın.',
  'Invalid rectification request: choose the field to correct and enter a valid value for it.');
INSERT INTO notification_template (template_code, description) VALUES ('DSR_RECTIFIED', 'Kişisel veri düzeltme talebi uygulandı');

ALTER TABLE data_subject_request
    ADD COLUMN rectify_field TEXT CHECK (rectify_field IN ('NAME','EMAIL','TAX_NUMBER','ADDRESS','BIRTH_DATE','REGISTRATION_NO','OTHER')),
    ADD COLUMN rectify_value_enc BYTEA;
ALTER TABLE data_subject_request ADD CONSTRAINT dsr_rectify_field CHECK ((request_type = 'RECTIFICATION') = (rectify_field IS NOT NULL)) NOT VALID;
INSERT INTO pii_column (table_name, column_name, region_via) VALUES ('data_subject_request', 'rectify_value_enc', 'ACCOUNT');
GRANT SELECT (rectify_field) ON data_subject_request TO magfi_auditor;

-- Alanın kurallarına uyan, düzeltilmiş biçimiyle değer; uymuyorsa MG067
CREATE FUNCTION fn_dsr_rectify_check(p_account BIGINT, p_field TEXT, p_value TEXT) RETURNS TEXT
LANGUAGE plpgsql STABLE SET search_path = magfi, public AS $$
DECLARE v TEXT := btrim(COALESCE(p_value, '')); c crm_account; v_ok BOOLEAN := FALSE; v_date DATE;
BEGIN
    SELECT * INTO c FROM crm_account WHERE crm_account_id = p_account;
    CASE p_field
        WHEN 'NAME'       THEN v_ok := length(v) BETWEEN 2 AND 200;
        WHEN 'EMAIL'      THEN v := lower(v); v_ok := length(v) <= 254 AND v ~ '^[^@\s]+@[^@\s]+\.[^@\s]+$';
        WHEN 'TAX_NUMBER' THEN v := upper(regexp_replace(v, '[^A-Za-z0-9]', '', 'g')); v_ok := v ~ '^[A-Z0-9]{4,20}$';
        WHEN 'ADDRESS'    THEN v_ok := length(v) BETWEEN 10 AND 300;
        WHEN 'REGISTRATION_NO' THEN v_ok := c.party_type = 'COMPANY' AND length(v) BETWEEN 3 AND 40;
        WHEN 'BIRTH_DATE' THEN
            BEGIN
                IF v ~ '^\d{4}-\d{2}-\d{2}$' THEN v_date := v::DATE; END IF;
            EXCEPTION WHEN datetime_field_overflow OR invalid_datetime_format THEN v_date := NULL; END;
            v_ok := c.party_type = 'INDIVIDUAL' AND v_date BETWEEN DATE '1900-01-01' AND (current_date - INTERVAL '18 years')::DATE;
        WHEN 'OTHER'      THEN v_ok := length(v) BETWEEN 5 AND 500;
        ELSE v_ok := FALSE;
    END CASE;
    IF v_ok IS NOT TRUE THEN RAISE EXCEPTION 'Düzeltme talebi geçersiz: %', COALESCE(p_field, '-') USING ERRCODE = 'MG067'; END IF;
    RETURN v;
END $$;

DROP FUNCTION fn_dsr_create(BIGINT, TEXT, TEXT);
CREATE FUNCTION fn_dsr_create(p_account BIGINT, p_type TEXT, p_note TEXT DEFAULT NULL, p_field TEXT DEFAULT NULL, p_value TEXT DEFAULT NULL)
RETURNS BIGINT LANGUAGE plpgsql SET search_path = magfi, public AS $$
DECLARE c RECORD; v_id BIGINT; v_value TEXT;
BEGIN
    IF p_type IS NULL OR p_type NOT IN ('ACCESS','RECTIFICATION','ERASURE','PORTABILITY') THEN
        RAISE EXCEPTION 'Başvuru türü: erişim, düzeltme, silme veya taşınabilirlik' USING ERRCODE = '22023';
    END IF;
    SELECT a.*, j.dsr_legal_basis, j.dsr_due_days INTO c
      FROM crm_account a JOIN jurisdiction j ON j.jurisdiction_id = a.country_id WHERE a.crm_account_id = p_account;
    IF NOT FOUND THEN RAISE EXCEPTION 'Hesap bulunamadı' USING ERRCODE = 'P0002'; END IF;
    IF c.anonymized_at IS NOT NULL THEN RAISE EXCEPTION 'Hesap anonimleştirilmiş' USING ERRCODE = 'MG044'; END IF;
    IF c.dsr_legal_basis IS NULL THEN
        RAISE EXCEPTION 'Ülkenin veri koruma kuralı tanımsız' USING ERRCODE = '22023',
              HINT = 'jurisdiction.dsr_legal_basis ve dsr_due_days doldurulmalı';
    END IF;
    IF p_type = 'RECTIFICATION' THEN v_value := fn_dsr_rectify_check(p_account, p_field, p_value); END IF;
    INSERT INTO data_subject_request (crm_account_id, request_type, legal_basis, due_at, request_note, rectify_field, rectify_value_enc)
    VALUES (p_account, p_type, c.dsr_legal_basis, now() + make_interval(days => c.dsr_due_days), nullif(trim(p_note), ''),
            CASE WHEN p_type = 'RECTIFICATION' THEN p_field END,
            CASE WHEN v_value IS NOT NULL THEN pgp_sym_encrypt(v_value, fn_data_key()) END)
    RETURNING data_subject_request_id INTO v_id;
    RETURN v_id;
END $$;

-- İstenen yeni değer: yalnız kişinin kendisi ve kararı verecek yönetici/uyum görür
CREATE FUNCTION fn_dsr_rectify_value(p_request BIGINT, p_actor BIGINT) RETURNS TEXT
LANGUAGE plpgsql STABLE SET search_path = magfi, public AS $$
DECLARE r RECORD;
BEGIN
    SELECT crm_account_id, rectify_value_enc INTO r FROM data_subject_request WHERE data_subject_request_id = p_request;
    IF NOT FOUND THEN RAISE EXCEPTION 'Başvuru bulunamadı' USING ERRCODE = 'P0002'; END IF;
    IF r.crm_account_id <> p_actor
       AND NOT EXISTS (SELECT 1 FROM crm_account WHERE crm_account_id = p_actor AND role IN ('PLATFORM_ADMIN','COMPLIANCE')) THEN
        RAISE EXCEPTION 'Bu başvuru size ait değil' USING ERRCODE = 'MG018';
    END IF;
    RETURN pgp_sym_decrypt(fn_pii(r.rectify_value_enc), fn_data_key());
END $$;

-- Kişisel veri işleminin denetim kaydı (DR-15): ne yapıldığı yazılır, verinin kendisi yazılmaz
CREATE FUNCTION fn_privacy_audit(p_account BIGINT, p_actor BIGINT, p_reason TEXT) RETURNS VOID
LANGUAGE sql SECURITY DEFINER SET search_path = magfi, public AS $$
    INSERT INTO audit_log (table_name, record_id, action, changed_by, reason) VALUES ('crm_account', p_account::TEXT, 'UPDATE', p_actor, p_reason)
$$;
REVOKE ALL ON FUNCTION fn_privacy_audit(BIGINT, BIGINT, TEXT) FROM PUBLIC;

-- Onaylanan düzeltmeyi hesaba işler. Yalnız fn_dsr_review çağırır (yetki ve gerekçe orada denetlenir).
CREATE FUNCTION fn_dsr_rectify_apply(p_request BIGINT, p_actor BIGINT) RETURNS VOID
LANGUAGE plpgsql SECURITY DEFINER SET search_path = magfi, public AS $$
DECLARE r RECORD; v TEXT; v_enc BYTEA; v_contact BIGINT;
BEGIN
    SELECT * INTO r FROM data_subject_request WHERE data_subject_request_id = p_request;
    IF r.request_type IS DISTINCT FROM 'RECTIFICATION' OR r.status <> 'RECEIVED' OR NOT EXISTS (
        SELECT 1 FROM crm_account WHERE crm_account_id = p_actor AND role IN ('PLATFORM_ADMIN','COMPLIANCE')) THEN
        RAISE EXCEPTION 'Düzeltme uygulanamaz' USING ERRCODE = 'MG044';
    END IF;
    v := fn_dsr_rectify_check(r.crm_account_id, r.rectify_field, fn_dsr_rectify_value(p_request, p_actor));
    v_enc := pgp_sym_encrypt(v, fn_data_key());
    CASE r.rectify_field
        WHEN 'NAME' THEN UPDATE crm_account SET display_name = v, full_name_enc = v_enc WHERE crm_account_id = r.crm_account_id;
        -- Özet değişince eski KDV numarası doğrulaması geçersiz kalır; yeni numara yeniden doğrulanır (FR-29)
        WHEN 'TAX_NUMBER' THEN UPDATE crm_account SET tax_number_enc = v_enc, tax_number_hash = encode(digest(v, 'sha256'), 'hex')
                                WHERE crm_account_id = r.crm_account_id;
        WHEN 'ADDRESS' THEN UPDATE crm_account SET address_enc = v_enc WHERE crm_account_id = r.crm_account_id;
        WHEN 'BIRTH_DATE' THEN UPDATE crm_account SET birth_date_enc = v_enc WHERE crm_account_id = r.crm_account_id;
        WHEN 'REGISTRATION_NO' THEN UPDATE crm_account SET registration_no_enc = v_enc WHERE crm_account_id = r.crm_account_id;
        WHEN 'EMAIL' THEN
            SELECT contact_point_id INTO v_contact FROM contact_point WHERE crm_account_id = r.crm_account_id AND channel = 'EMAIL'
             ORDER BY is_primary DESC, contact_point_id LIMIT 1;
            IF v_contact IS NULL THEN
                INSERT INTO contact_point (crm_account_id, channel, address_enc, address_hash, is_verified, verified_at, is_primary)
                VALUES (r.crm_account_id, 'EMAIL', v_enc, encode(digest(v, 'sha256'), 'hex'), TRUE, now(),
                        NOT EXISTS (SELECT 1 FROM contact_point WHERE crm_account_id = r.crm_account_id AND is_primary));
            ELSE
                UPDATE contact_point SET address_enc = v_enc, address_hash = encode(digest(v, 'sha256'), 'hex'), is_verified = TRUE, verified_at = now()
                 WHERE contact_point_id = v_contact;
            END IF;
        ELSE NULL;   -- OTHER: yönetici elle düzeltir
    END CASE;
    PERFORM fn_privacy_audit(r.crm_account_id, p_actor, format('FR-61 düzeltme talebi #%s uygulandı: %s', p_request, r.rectify_field));
END $$;
REVOKE ALL ON FUNCTION fn_dsr_rectify_apply(BIGINT, BIGINT) FROM PUBLIC;

-- 390'daki karar + düzeltme
CREATE OR REPLACE FUNCTION fn_dsr_review(p_request BIGINT, p_decision TEXT, p_note TEXT, p_actor BIGINT)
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

    IF p_decision = 'APPROVE' AND r.request_type = 'RECTIFICATION' THEN PERFORM fn_dsr_rectify_apply(p_request, p_actor); END IF;
    v_status := CASE WHEN p_decision = 'REJECT' THEN 'REJECTED'
                     WHEN r.request_type = 'ERASURE' THEN 'IN_PROGRESS' ELSE 'COMPLETED' END;
    UPDATE data_subject_request
       SET status = v_status, reviewed_by = p_actor, reviewed_at = now(), review_note = trim(p_note),
           completed_at = CASE WHEN v_status IN ('COMPLETED','REJECTED') THEN now() END,
           rectify_value_enc = NULL,
           export_enc = CASE WHEN v_status = 'COMPLETED' AND r.request_type <> 'RECTIFICATION'
                             THEN pgp_sym_encrypt(fn_dsr_export(r.crm_account_id)::TEXT, fn_data_key()) END
     WHERE data_subject_request_id = p_request;
    PERFORM fn_notify(r.crm_account_id,
                      CASE WHEN v_status = 'REJECTED' THEN 'DSR_REJECTED' WHEN v_status = 'IN_PROGRESS' THEN 'DSR_APPROVED'
                           WHEN r.request_type = 'RECTIFICATION' THEN 'DSR_RECTIFIED' ELSE 'DSR_COMPLETED' END,
                      jsonb_build_object('type', r.request_type, 'note', trim(p_note),
                          'kind', CASE r.request_type WHEN 'ACCESS' THEN 'erişim' WHEN 'ERASURE' THEN 'silme'
                                                      WHEN 'RECTIFICATION' THEN 'düzeltme' ELSE 'taşınabilirlik' END),
                      'DATA_SUBJECT_REQUEST', p_request);
    RETURN v_status;
END $$;

-- 390'daki liste + düzeltilecek alan
CREATE OR REPLACE VIEW v_dsr_queue AS
SELECT r.data_subject_request_id, r.crm_account_id, a.display_name, a.public_ref, a.anonymized_at, j.iso_country_code,
       r.request_type, r.legal_basis, r.received_at, r.due_at, r.status, r.request_note, r.review_note, r.reviewed_at,
       rv.display_name AS reviewed_by_name, r.completed_at, r.retention_reason, r.export_enc IS NOT NULL AS has_export,
       r.status IN ('RECEIVED','IN_PROGRESS') AND r.due_at < now() AS is_overdue,
       COALESCE(r.completed_at, now()) <= r.due_at AS answered_in_time,
       r.rectify_field
  FROM data_subject_request r
  JOIN crm_account a ON a.crm_account_id = r.crm_account_id
  JOIN jurisdiction j ON j.jurisdiction_id = a.country_id
  LEFT JOIN crm_account rv ON rv.crm_account_id = r.reviewed_by;

GRANT EXECUTE ON FUNCTION fn_dsr_create(BIGINT, TEXT, TEXT, TEXT, TEXT), fn_dsr_rectify_check(BIGINT, TEXT, TEXT),
                          fn_dsr_rectify_value(BIGINT, BIGINT), fn_dsr_rectify_apply(BIGINT, BIGINT) TO magfi_app;
