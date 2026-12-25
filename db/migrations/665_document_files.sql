-- DR-27, FR-30, FR-51: mukimlik ve stopaj belgelerinin dosyası şifreli ve hesabın veri bölgesine uygun saklanır.
-- Kişinin kendi kaydettiği mukimlik belgesi incelenip onaylanmadan indirimli stopaj oranı uygulanmaz.
SET search_path = magfi, public;

CREATE TABLE document_file (
    document_file_id BIGINT GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    crm_account_id  BIGINT NOT NULL REFERENCES crm_account (crm_account_id),
    doc_kind        TEXT NOT NULL CHECK (doc_kind IN ('RESIDENCY','WITHHOLDING','OWNER_INVOICE')),
    file_name       TEXT NOT NULL,
    mime_type       TEXT NOT NULL CHECK (mime_type IN ('application/pdf','image/jpeg','image/png')),
    size_bytes      INT  NOT NULL CHECK (size_bytes BETWEEN 1 AND 5242880),
    sha256          CHAR(64) NOT NULL,
    content_enc     BYTEA NOT NULL,
    uploaded_by     BIGINT NOT NULL REFERENCES crm_account (crm_account_id),
    uploaded_at     TIMESTAMPTZ NOT NULL DEFAULT now()
);
COMMENT ON TABLE document_file IS 'DR-27: belge dosyaları; içerik pgcrypto ile şifreli, bölge düğümü olan ülkede değer o düğümde durur';
CREATE INDEX document_file_account_ix ON document_file (crm_account_id, uploaded_at DESC);
INSERT INTO pii_column (table_name, column_name, region_via) VALUES ('document_file', 'content_enc', 'ACCOUNT');
CREATE TRIGGER document_file_zz_region_route BEFORE INSERT OR UPDATE OR DELETE ON document_file FOR EACH ROW EXECUTE FUNCTION fn_pii_route();

ALTER TABLE withholding_certificate ADD COLUMN document_file_id BIGINT REFERENCES document_file (document_file_id) ON DELETE SET NULL;
ALTER TABLE residency_certificate
    ADD COLUMN document_file_id BIGINT REFERENCES document_file (document_file_id) ON DELETE SET NULL,
    ADD COLUMN review_status TEXT NOT NULL DEFAULT 'APPROVED' CHECK (review_status IN ('PENDING','APPROVED','REJECTED')),
    ADD COLUMN reviewed_by BIGINT REFERENCES crm_account (crm_account_id), ADD COLUMN reviewed_at TIMESTAMPTZ, ADD COLUMN review_note TEXT;
ALTER TABLE residency_certificate ALTER COLUMN review_status SET DEFAULT 'PENDING';
CREATE INDEX residency_certificate_review_ix ON residency_certificate (residency_certificate_id) WHERE review_status = 'PENDING';
CREATE TRIGGER residency_certificate_review_audit AFTER UPDATE OF review_status ON residency_certificate
    FOR EACH ROW WHEN (NEW.review_status IS DISTINCT FROM OLD.review_status) EXECUTE FUNCTION fn_audit_row('residency_certificate_id');
INSERT INTO notification_template (template_code, description) VALUES
 ('RESIDENCY_APPROVED', 'Mukimlik belgesi onaylandı'), ('RESIDENCY_REJECTED', 'Mukimlik belgesi reddedildi');

CREATE FUNCTION fn_document_file_add(p_account BIGINT, p_kind TEXT, p_name TEXT, p_mime TEXT, p_content BYTEA, p_actor BIGINT) RETURNS BIGINT
LANGUAGE plpgsql SECURITY DEFINER SET search_path = magfi, public AS $$
DECLARE v_id BIGINT; v_size INT := octet_length(p_content);
BEGIN
    IF p_actor IS DISTINCT FROM p_account AND NOT EXISTS (SELECT 1 FROM crm_account WHERE crm_account_id = p_actor
                                                            AND role IN ('PLATFORM_ADMIN','FINANCE','COMPLIANCE')) THEN
        RAISE EXCEPTION 'Belge size ait değil' USING ERRCODE = 'MG018';
    END IF;
    IF p_mime NOT IN ('application/pdf','image/jpeg','image/png') OR COALESCE(v_size, 0) = 0 OR v_size > 5242880 THEN
        RAISE EXCEPTION 'Belge biçimi/boyutu geçersiz: % % bayt', p_mime, v_size USING ERRCODE = 'MG038';
    END IF;
    INSERT INTO document_file (crm_account_id, doc_kind, file_name, mime_type, size_bytes, sha256, content_enc, uploaded_by)
    VALUES (p_account, p_kind, left(coalesce(nullif(btrim(p_name), ''), 'belge'), 200), p_mime, v_size,
            encode(digest(p_content, 'sha256'), 'hex'), pgp_sym_encrypt_bytea(p_content, fn_data_key()), p_actor)
    RETURNING document_file_id INTO v_id;
    RETURN v_id;
END $$;

-- İçeriği belge sahibi ve görevli ekipler (denetçi dahil değil) açar; dosya yoksa satır dönmez
CREATE FUNCTION fn_document_file_get(p_file BIGINT, p_actor BIGINT) RETURNS TABLE (file_name TEXT, mime_type TEXT, content BYTEA)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = magfi, public AS $$
    SELECT d.file_name, d.mime_type, pgp_sym_decrypt_bytea(fn_pii(d.content_enc), fn_data_key()) FROM document_file d
     WHERE d.document_file_id = p_file
       AND (d.crm_account_id = p_actor OR EXISTS (SELECT 1 FROM crm_account a WHERE a.crm_account_id = p_actor AND a.role IN ('PLATFORM_ADMIN','FINANCE','COMPLIANCE')));
$$;

-- Kişi kendi belgesini kaydeder ya da düzeltirse belge yeniden incelenir; görevlinin kaydettiği belge onaylıdır
CREATE FUNCTION fn_residency_review_reset() RETURNS trigger LANGUAGE plpgsql SET search_path = magfi, public AS $$
DECLARE v_actor BIGINT := NULLIF(current_setting('magfi.actor_id', TRUE), '')::BIGINT;
BEGIN
    IF TG_OP = 'UPDATE' AND (NEW.country_id, NEW.valid_period, NEW.received_on, NEW.document_ref, NEW.document_file_id)
       IS NOT DISTINCT FROM (OLD.country_id, OLD.valid_period, OLD.received_on, OLD.document_ref, OLD.document_file_id) THEN RETURN NEW; END IF;
    IF NEW.document_ref = 'ANONIM' THEN RETURN NEW; END IF;   -- saklama süresi dolan kaydın kapatılması
    IF v_actor IS DISTINCT FROM NEW.crm_account_id AND EXISTS (SELECT 1 FROM crm_account WHERE crm_account_id = v_actor AND role IN ('PLATFORM_ADMIN','FINANCE','COMPLIANCE')) THEN
        NEW.review_status := 'APPROVED'; NEW.reviewed_by := v_actor; NEW.reviewed_at := now(); NEW.review_note := NULL;
    ELSE
        NEW.review_status := 'PENDING'; NEW.reviewed_by := NULL; NEW.reviewed_at := NULL; NEW.review_note := NULL;
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER residency_certificate_review_reset BEFORE INSERT OR UPDATE ON residency_certificate FOR EACH ROW EXECUTE FUNCTION fn_residency_review_reset();

-- Tarihçe yalnız belgenin kendisi değişince yazılır; inceleme kararı denetim izindedir
DO $$
DECLARE d TEXT := pg_get_functiondef((SELECT oid FROM pg_proc WHERE proname = 'fn_residency_history' AND pronamespace = 'magfi'::regnamespace));
        o TEXT := 'INSERT INTO residency_certificate_history';
BEGIN
    IF position(o IN d) = 0 THEN RAISE EXCEPTION 'fn_residency_history: kayıt satırı bulunamadı'; END IF;
    EXECUTE replace(d, o, 'IF TG_OP = ''UPDATE'' AND (NEW.country_id, NEW.valid_period, NEW.received_on, NEW.document_ref)
           IS NOT DISTINCT FROM (OLD.country_id, OLD.valid_period, OLD.received_on, OLD.document_ref) THEN RETURN NULL; END IF;
    ' || o);
END $$;

CREATE FUNCTION fn_residency_file_set(p_certificate BIGINT, p_file BIGINT, p_actor BIGINT) RETURNS VOID
LANGUAGE plpgsql SECURITY DEFINER SET search_path = magfi, public AS $$
BEGIN
    PERFORM set_config('magfi.actor_id', p_actor::TEXT, TRUE);
    UPDATE residency_certificate c SET document_file_id = p_file FROM document_file d
     WHERE c.residency_certificate_id = p_certificate AND d.document_file_id = p_file AND d.crm_account_id = c.crm_account_id AND d.doc_kind = 'RESIDENCY'
       AND (c.crm_account_id = p_actor OR EXISTS (SELECT 1 FROM crm_account a WHERE a.crm_account_id = p_actor AND a.role IN ('PLATFORM_ADMIN','FINANCE','COMPLIANCE')));
    IF NOT FOUND THEN RAISE EXCEPTION 'Belge bulunamadı' USING ERRCODE = 'P0002'; END IF;
END $$;

CREATE FUNCTION fn_residency_review(p_certificate BIGINT, p_approve BOOLEAN, p_note TEXT, p_actor BIGINT) RETURNS VOID
LANGUAGE plpgsql SECURITY DEFINER SET search_path = magfi, public AS $$
DECLARE c RECORD;
BEGIN
    IF NOT EXISTS (SELECT 1 FROM crm_account WHERE crm_account_id = p_actor AND role IN ('PLATFORM_ADMIN','FINANCE','COMPLIANCE')) THEN
        RAISE EXCEPTION 'Mukimlik belgesini yalnız finans, uyum veya yönetici inceler' USING ERRCODE = '42501';
    END IF;
    IF NOT p_approve AND length(btrim(COALESCE(p_note, ''))) < 3 THEN RAISE EXCEPTION 'Ret gerekçesi zorunlu' USING ERRCODE = '23514'; END IF;
    SELECT r.*, j.iso_country_code INTO c FROM residency_certificate r JOIN jurisdiction j ON j.jurisdiction_id = r.country_id
     WHERE r.residency_certificate_id = p_certificate FOR UPDATE OF r;
    IF NOT FOUND OR c.review_status <> 'PENDING' THEN RAISE EXCEPTION 'İncelenecek belge yok' USING ERRCODE = 'MG039'; END IF;
    PERFORM set_config('magfi.reason', COALESCE(NULLIF(btrim(p_note), ''), 'Mukimlik belgesi onaylandı'), TRUE);
    UPDATE residency_certificate SET review_status = CASE WHEN p_approve THEN 'APPROVED' ELSE 'REJECTED' END, reviewed_by = p_actor,
           reviewed_at = now(), review_note = NULLIF(btrim(p_note), '') WHERE residency_certificate_id = p_certificate;
    PERFORM fn_notify(c.crm_account_id, CASE WHEN p_approve THEN 'RESIDENCY_APPROVED' ELSE 'RESIDENCY_REJECTED' END,
                      jsonb_build_object('country', c.iso_country_code, 'note', COALESCE(btrim(p_note), '')), 'RESIDENCY', p_certificate);
END $$;

-- FR-30: indirimli oran yalnız onaylı belgeyle
CREATE OR REPLACE FUNCTION fn_dtt_rate(p_account BIGINT, p_source BIGINT, p_on DATE) RETURNS NUMERIC
LANGUAGE sql STABLE SET search_path = magfi, public AS $$
    SELECT min(d.rate)
      FROM residency_certificate c
      JOIN dtt_rate d ON d.residence_country_id = c.country_id AND d.source_country_id = p_source AND d.valid_period @> p_on
     WHERE c.crm_account_id = p_account AND c.valid_period @> p_on AND c.review_status = 'APPROVED';
$$;

-- Stopaj belgesinin dosyası, aynı belge numarasıyla işlenen satırlara bağlanır
CREATE FUNCTION fn_wht_file_set(p_owner BIGINT, p_month DATE, p_currency CHAR(3), p_document_ref TEXT, p_file BIGINT, p_actor BIGINT) RETURNS INT
LANGUAGE plpgsql SECURITY DEFINER SET search_path = magfi, public AS $$
DECLARE v_n INT;
BEGIN
    IF NOT fn_is_finance(p_actor) THEN RAISE EXCEPTION 'Stopaj belgesini yalnız finans ekibi işler' USING ERRCODE = '42501'; END IF;
    UPDATE withholding_certificate SET document_file_id = p_file
     WHERE community_owner_id = p_owner AND period_month = date_trunc('month', p_month)::DATE AND currency_code = p_currency
       AND document_ref = btrim(p_document_ref) AND status = 'RECEIVED'
       AND EXISTS (SELECT 1 FROM document_file WHERE document_file_id = p_file AND crm_account_id = p_owner AND doc_kind = 'WITHHOLDING');
    GET DIAGNOSTICS v_n = ROW_COUNT;
    IF v_n = 0 THEN RAISE EXCEPTION 'Belge bulunamadı' USING ERRCODE = 'P0002'; END IF;
    RETURN v_n;
END $$;

DO $$
DECLARE d TEXT; o TEXT;
BEGIN
    d := pg_get_functiondef((SELECT oid FROM pg_proc WHERE proname = 'fn_retention_expire' AND pronamespace = 'magfi'::regnamespace));
    o := 'DELETE FROM kyc_document WHERE crm_account_id = a.crm_account_id;';
    IF position(o IN d) = 0 THEN RAISE EXCEPTION 'fn_retention_expire: belge satırı bulunamadı'; END IF;
    EXECUTE replace(d, o, o || '
            DELETE FROM document_file WHERE crm_account_id = a.crm_account_id;');
    d := pg_get_functiondef((SELECT oid FROM pg_proc WHERE proname = 'fn_dsr_export' AND pronamespace = 'magfi'::regnamespace));
    o := '''kyc_documents'', COALESCE(';
    IF position(o IN d) = 0 THEN RAISE EXCEPTION 'fn_dsr_export: belge satırı bulunamadı'; END IF;
    EXECUTE replace(d, o, '''document_files'', COALESCE((SELECT jsonb_agg(jsonb_build_object(''type'', doc_kind, ''file_name'', file_name,
                        ''uploaded_at'', uploaded_at)) FROM document_file WHERE crm_account_id = p_account), ''[]''),
        ' || o);
END $$;

REVOKE ALL ON document_file FROM PUBLIC, magfi_app;
GRANT SELECT (document_file_id, crm_account_id, doc_kind, file_name, mime_type, size_bytes, sha256, uploaded_by, uploaded_at) ON document_file
    TO magfi_app, magfi_auditor, magfi_reporting;
REVOKE ALL ON FUNCTION fn_document_file_add(BIGINT, TEXT, TEXT, TEXT, BYTEA, BIGINT), fn_document_file_get(BIGINT, BIGINT),
    fn_residency_file_set(BIGINT, BIGINT, BIGINT), fn_residency_review(BIGINT, BOOLEAN, TEXT, BIGINT),
    fn_wht_file_set(BIGINT, DATE, CHAR, TEXT, BIGINT, BIGINT) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION fn_document_file_add(BIGINT, TEXT, TEXT, TEXT, BYTEA, BIGINT), fn_document_file_get(BIGINT, BIGINT),
    fn_residency_file_set(BIGINT, BIGINT, BIGINT), fn_residency_review(BIGINT, BOOLEAN, TEXT, BIGINT),
    fn_wht_file_set(BIGINT, DATE, CHAR, TEXT, BIGINT, BIGINT) TO magfi_app;
