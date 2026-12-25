-- FR-61: aydınlatma metni sürümlüdür. Kayıtta kabul edilen sürüm yürürlükteki metindir; metin değişince kullanıcı profilinden yenisini onaylar.
SET search_path = magfi, public;

CREATE TABLE legal_text (
    text_type       TEXT NOT NULL CHECK (text_type IN ('PRIVACY_NOTICE')),
    version         TEXT NOT NULL CHECK (version ~ '^v[0-9]+\.[0-9]+$'),
    effective_from  DATE NOT NULL,
    summary         TEXT NOT NULL,
    PRIMARY KEY (text_type, version),
    UNIQUE (text_type, effective_from)
);
COMMENT ON TABLE legal_text IS 'FR-61: yayımlanan metin sürümleri; metnin kendisi app/templates/legal/ altında aynı sürüm adıyladır';
INSERT INTO legal_text (text_type, version, effective_from, summary) VALUES
 ('PRIVACY_NOTICE', 'v1.0', '2025-01-01', 'İlk sürüm'),
 ('PRIVACY_NOTICE', 'v1.1', '2026-12-01', 'Saklama süreleri, aktarım bölgeleri ve başvuru yolu ayrıntılandırıldı');

CREATE FUNCTION fn_legal_text_current(p_type TEXT) RETURNS TEXT
LANGUAGE sql STABLE SET search_path = magfi, public AS $$
    SELECT version FROM legal_text WHERE text_type = p_type AND effective_from <= current_date ORDER BY effective_from DESC LIMIT 1;
$$;

-- Yürürlükteki sürümü onaylar; zaten onaylıysa yeni satır yazmaz
CREATE FUNCTION fn_consent_accept(p_account BIGINT, p_type TEXT, p_channel TEXT) RETURNS TEXT
LANGUAGE plpgsql SECURITY DEFINER SET search_path = magfi, public AS $$
DECLARE v TEXT := fn_legal_text_current(p_type);
BEGIN
    IF v IS NULL THEN RAISE EXCEPTION 'Yürürlükte metin yok: %', p_type USING ERRCODE = 'P0002'; END IF;
    INSERT INTO consent_record (crm_account_id, consent_type, text_version, channel)
    SELECT p_account, p_type, v, p_channel
     WHERE NOT EXISTS (SELECT 1 FROM consent_record WHERE crm_account_id = p_account AND consent_type = p_type AND text_version = v AND withdrawn_at IS NULL);
    RETURN v;
END $$;

DO $$
DECLARE d TEXT; r REGPROCEDURE; n INT := 0;
BEGIN
    FOR r IN SELECT oid::regprocedure FROM pg_proc WHERE pronamespace = 'magfi'::regnamespace AND proname = 'fn_register_user' LOOP
        d := pg_get_functiondef(r);
        IF position('''PRIVACY_NOTICE'', ''v1.0''' IN d) = 0 THEN CONTINUE; END IF;
        EXECUTE replace(d, '''PRIVACY_NOTICE'', ''v1.0''', '''PRIVACY_NOTICE'', fn_legal_text_current(''PRIVACY_NOTICE'')');
        n := n + 1;
    END LOOP;
    IF n <> 1 THEN RAISE EXCEPTION 'fn_register_user: sürüm satırı bulunamadı (%)', n; END IF;
END $$;

REVOKE ALL ON legal_text FROM PUBLIC, magfi_app;
GRANT SELECT ON legal_text TO magfi_app, magfi_auditor, magfi_reporting;
REVOKE ALL ON FUNCTION fn_legal_text_current(TEXT), fn_consent_accept(BIGINT, TEXT, TEXT) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION fn_legal_text_current(TEXT), fn_consent_accept(BIGINT, TEXT, TEXT) TO magfi_app;
