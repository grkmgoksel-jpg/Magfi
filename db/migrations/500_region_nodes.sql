-- =====================================================================
-- 500 · Veri ikameti: bölge düğümü (NFR-06, DR-22)
--   Yerelleştirme ya da aktarım kısıtı olan bölgenin (ör. Kazakistan'da kişisel veri, Suudi Arabistan'da e-fatura
--   arşivi) kişisel verisi o bölgenin veritabanında (bölge düğümü) tutulur; merkezde yalnız takma adlı kimlik ve bir
--   işaret kalır.
--   · pii_column: kişisel veri taşıyan şifreli sütunlar ve satırın bölgesinin nereden okunduğu (kendi sütunu, hesap,
--     cüzdan). Yeni kişisel sütun bu tabloya bir satırla eklenir; tetikleyici kendiliğinden kurulur.
--   · region_node: bağlı bölge düğümleri (postgres_fdw sunucusu) ve kapsadığı tablolar (region_node_scope).
--     fn_region_node_attach düğümü bağlar ve bölgenin mevcut verisini düğüme taşır (scripts/region_node.py).
--   · Yazma: tetikleyici (BEFORE INSERT/UPDATE/DELETE) değeri düğümün kasasına (regional_vault) yazar, merkezdeki
--     sütuna 'MGNODE|<bölge>|<uuid>' işaretini koyar; değer değişince ya da silinince (anonimleştirme, saklama süresi)
--     düğümdeki eski değer de silinir. postgres_fdw uzak işlemi yerel işlemle birlikte onaylar ya da geri alır.
--   · Okuma: fn_pii(değer) işaretliyse düğümden getirir, değilse değeri aynen döndürür. Kişisel sütunu çözen bütün
--     fonksiyonlar fn_pii'den geçer (aşağıda yeniden tanımlanır; tests/db/99_9_region_nodes.sql katalogdan denetler).
--     Düğüme ulaşılamazsa MG064: veri sessizce boş görünmez.
--   Düğüm bağlanmamış bölgelerde hiçbir şey değişmez. Merkez yedeği (pg_dump) düğümdeki veriyi içermez; düğümün
--   yedeği bölgede alınır.
-- =====================================================================
SET search_path = magfi, public;

CREATE EXTENSION IF NOT EXISTS postgres_fdw WITH SCHEMA public;

INSERT INTO error_code (sqlstate, name, category, http_status, is_retryable, message_tr, message_en) VALUES
 ('MG064','REGION_NODE_UNAVAILABLE','EXTERNAL',503,TRUE,
  'Kişisel veri bölge düğümünde tutuluyor ve düğüme şu an ulaşılamıyor. Biraz sonra tekrar deneyin.',
  'This personal data is held in a regional node that cannot be reached right now. Please try again shortly.')
ON CONFLICT (sqlstate) DO NOTHING;

CREATE TABLE pii_column (
    table_name      TEXT NOT NULL,
    column_name     TEXT NOT NULL,
    region_via      TEXT NOT NULL CHECK (region_via IN ('SELF','ACCOUNT','WALLET')),
    PRIMARY KEY (table_name, column_name)
);
INSERT INTO pii_column VALUES
 ('crm_account','full_name_enc','SELF'), ('crm_account','tax_number_enc','SELF'), ('crm_account','address_enc','SELF'),
 ('crm_account','birth_date_enc','SELF'), ('crm_account','registration_no_enc','SELF'),
 ('contact_point','address_enc','ACCOUNT'), ('kyc_document','content_enc','ACCOUNT'),
 ('data_subject_request','export_enc','ACCOUNT'), ('withdrawal','bank_account_enc','WALLET'),
 ('external_compliance_queue','payload_enc','SELF');   -- e-belge ve bildirim yükleri (e-fatura arşivi)

CREATE TABLE region_node (
    region_code     TEXT PRIMARY KEY REFERENCES data_region(region_code),
    server_name     TEXT NOT NULL UNIQUE,
    vault_table     TEXT NOT NULL UNIQUE,
    host            TEXT NOT NULL,
    port            INT  NOT NULL,
    dbname          TEXT NOT NULL,
    attached_by     BIGINT REFERENCES crm_account(crm_account_id),
    attached_at     TIMESTAMPTZ NOT NULL DEFAULT now()
);
CREATE TABLE region_node_scope (
    region_code     TEXT NOT NULL REFERENCES region_node(region_code),
    table_name      TEXT NOT NULL,
    PRIMARY KEY (region_code, table_name)
);
GRANT SELECT ON pii_column, region_node, region_node_scope TO magfi_app, magfi_auditor, magfi_reporting;

-- Okuma: işaretli değeri düğümden getirir. Kişisel sütunu çözen her ifade bunu kullanır: pgp_sym_decrypt(fn_pii(x), …).
CREATE FUNCTION fn_pii(p_value BYTEA) RETURNS BYTEA LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = magfi, public AS $$
DECLARE v_parts TEXT[]; v_vault TEXT; v_out BYTEA;
BEGIN
    IF p_value IS NULL OR substring(p_value FROM 1 FOR 7) <> 'MGNODE|'::BYTEA THEN RETURN p_value; END IF;
    v_parts := string_to_array(convert_from(p_value, 'UTF8'), '|');
    SELECT vault_table INTO v_vault FROM region_node WHERE region_code = v_parts[2];
    IF v_vault IS NULL THEN
        RAISE EXCEPTION 'Bölge düğümü tanımlı değil: %', v_parts[2] USING ERRCODE = 'MG064';
    END IF;
    BEGIN
        EXECUTE format('SELECT value FROM %I WHERE vault_id = $1', v_vault) INTO v_out USING v_parts[3]::UUID;
    EXCEPTION WHEN OTHERS THEN
        IF SQLSTATE LIKE '08%' OR SQLSTATE = 'HV00N' THEN
            RAISE EXCEPTION 'Bölge düğümüne ulaşılamadı: %', v_parts[2] USING ERRCODE = 'MG064';
        END IF;
        RAISE;
    END;
    IF v_out IS NULL THEN
        RAISE EXCEPTION 'Bölge düğümünde kayıt yok: %', v_parts[2] USING ERRCODE = 'MG064';
    END IF;
    RETURN v_out;
END $$;
GRANT EXECUTE ON FUNCTION fn_pii(BYTEA) TO magfi_app, magfi_auditor, magfi_reporting;

-- Yazma: bölgenin düğümü bu tabloyu kapsıyorsa değeri kasaya yazar ve işareti döndürür.
CREATE FUNCTION fn_pii_put(p_region TEXT, p_table TEXT, p_value BYTEA) RETURNS BYTEA LANGUAGE plpgsql SECURITY DEFINER
SET search_path = magfi, public AS $$
DECLARE v_vault TEXT; v_id UUID := gen_random_uuid();
BEGIN
    IF p_value IS NULL OR substring(p_value FROM 1 FOR 7) = 'MGNODE|'::BYTEA THEN RETURN p_value; END IF;
    SELECT n.vault_table INTO v_vault FROM region_node n JOIN region_node_scope s USING (region_code)
     WHERE n.region_code = p_region AND s.table_name = p_table;
    IF v_vault IS NULL THEN RETURN p_value; END IF;
    BEGIN
        EXECUTE format('INSERT INTO %I (vault_id, value) VALUES ($1, $2)', v_vault) USING v_id, p_value;
    EXCEPTION WHEN OTHERS THEN
        IF SQLSTATE LIKE '08%' OR SQLSTATE = 'HV00N' THEN
            RAISE EXCEPTION 'Bölge düğümüne ulaşılamadı: %', p_region USING ERRCODE = 'MG064';
        END IF;
        RAISE;
    END;
    RETURN convert_to('MGNODE|' || p_region || '|' || v_id, 'UTF8');
END $$;

CREATE FUNCTION fn_pii_drop(p_value BYTEA) RETURNS VOID LANGUAGE plpgsql SECURITY DEFINER
SET search_path = magfi, public AS $$
DECLARE v_parts TEXT[]; v_vault TEXT;
BEGIN
    IF p_value IS NULL OR substring(p_value FROM 1 FOR 7) <> 'MGNODE|'::BYTEA THEN RETURN; END IF;
    v_parts := string_to_array(convert_from(p_value, 'UTF8'), '|');
    SELECT vault_table INTO v_vault FROM region_node WHERE region_code = v_parts[2];
    IF v_vault IS NULL THEN
        RAISE EXCEPTION 'Bölge düğümü tanımlı değil: %', v_parts[2] USING ERRCODE = 'MG064';
    END IF;
    EXECUTE format('DELETE FROM %I WHERE vault_id = $1', v_vault) USING v_parts[3]::UUID;
END $$;

-- Satırın bölgesi (pii_column.region_via)
CREATE FUNCTION fn_pii_region(p_table TEXT, p_row JSONB) RETURNS TEXT LANGUAGE plpgsql STABLE
SET search_path = magfi, public AS $$
DECLARE v_via TEXT;
BEGIN
    SELECT max(region_via) INTO v_via FROM pii_column WHERE table_name = p_table;
    RETURN CASE v_via
        WHEN 'SELF'    THEN p_row ->> 'residency_region'
        WHEN 'ACCOUNT' THEN (SELECT residency_region FROM crm_account WHERE crm_account_id = (p_row ->> 'crm_account_id')::BIGINT)
        WHEN 'WALLET'  THEN (SELECT residency_region FROM wallet WHERE wallet_id = (p_row ->> 'wallet_id')::BIGINT)
    END;
END $$;

CREATE FUNCTION fn_pii_route() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER
SET search_path = magfi, public AS $$
DECLARE v_new JSONB; v_old JSONB; v_region TEXT; c TEXT; v_val BYTEA; v_prev BYTEA; v_put BYTEA; v_changed BOOLEAN := FALSE;
BEGIN
    IF NOT EXISTS (SELECT 1 FROM region_node) THEN   -- düğüm yoksa (çoğu kurulum) iş yok
        RETURN CASE WHEN TG_OP = 'DELETE' THEN OLD ELSE NEW END;
    END IF;
    IF TG_OP <> 'INSERT' THEN v_old := to_jsonb(OLD); END IF;
    IF TG_OP = 'DELETE' THEN
        FOR c IN SELECT column_name FROM pii_column WHERE table_name = TG_TABLE_NAME LOOP
            PERFORM fn_pii_drop(decode(substr(v_old ->> c, 3), 'hex'));
        END LOOP;
        RETURN OLD;
    END IF;
    v_new := to_jsonb(NEW);
    v_region := fn_pii_region(TG_TABLE_NAME, v_new);
    FOR c IN SELECT column_name FROM pii_column WHERE table_name = TG_TABLE_NAME LOOP
        v_val := decode(substr(v_new ->> c, 3), 'hex');           -- bytea JSON'da '\x…' metni olarak durur
        v_prev := CASE WHEN v_old IS NOT NULL THEN decode(substr(v_old ->> c, 3), 'hex') END;
        CONTINUE WHEN TG_OP = 'UPDATE' AND v_val IS NOT DISTINCT FROM v_prev;
        IF v_prev IS NOT NULL THEN PERFORM fn_pii_drop(v_prev); END IF;   -- eski değer düğümdeyse silinir
        v_put := fn_pii_put(v_region, TG_TABLE_NAME, v_val);
        CONTINUE WHEN v_put IS NOT DISTINCT FROM v_val;
        v_new := jsonb_set(v_new, ARRAY[c], to_jsonb('\x' || encode(v_put, 'hex')));
        v_changed := TRUE;
    END LOOP;
    IF v_changed THEN NEW := jsonb_populate_record(NEW, v_new); END IF;
    RETURN NEW;
END $$;

-- Tetikleyiciler: adı 'zz_' ile başlar, öteki BEFORE tetikleyicilerden (ör. anonimleştirmede silme) sonra çalışır.
DO $$
DECLARE t TEXT;
BEGIN
    FOR t IN SELECT DISTINCT table_name FROM pii_column LOOP
        EXECUTE format('CREATE TRIGGER %I BEFORE INSERT OR UPDATE OR DELETE ON %I FOR EACH ROW EXECUTE FUNCTION fn_pii_route()',
                       t || '_zz_region_route', t);
    END LOOP;
END $$;

-- Düğümü bağlar, kapsadığı tablolardaki bölge verisini taşır; taşınan değer sayısını döndürür.
CREATE FUNCTION fn_region_node_attach(p_region TEXT, p_host TEXT, p_port INT, p_dbname TEXT, p_user TEXT, p_password TEXT,
                                      p_tables TEXT[], p_actor BIGINT)
RETURNS INT LANGUAGE plpgsql SECURITY DEFINER SET search_path = magfi, public AS $$
DECLARE v_server TEXT := 'magfi_node_' || lower(p_region); v_vault TEXT := 'vault_' || lower(p_region);
        t RECORD; v_n INT := 0; v_cnt INT; v_region_sql TEXT; v_sets TEXT;
BEGIN
    IF NOT EXISTS (SELECT 1 FROM crm_account WHERE crm_account_id = p_actor AND role = 'PLATFORM_ADMIN') THEN
        RAISE EXCEPTION 'Bölge düğümünü yalnız platform yöneticisi bağlar' USING ERRCODE = 'MG018';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM data_region WHERE region_code = p_region) THEN
        RAISE EXCEPTION 'Bölge tanımlı değil: %', p_region USING ERRCODE = 'P0002';
    END IF;
    IF EXISTS (SELECT 1 FROM region_node WHERE region_code = p_region) THEN
        RAISE EXCEPTION 'Bölgenin düğümü zaten bağlı: %', p_region USING ERRCODE = '23505';
    END IF;
    IF p_tables IS NULL OR cardinality(p_tables) = 0
       OR EXISTS (SELECT 1 FROM unnest(p_tables) x WHERE x NOT IN (SELECT table_name FROM pii_column)) THEN
        RAISE EXCEPTION 'Kapsam yalnız kişisel veri tablolarından oluşur (pii_column)' USING ERRCODE = '22023';
    END IF;
    EXECUTE format('CREATE SERVER %I FOREIGN DATA WRAPPER postgres_fdw OPTIONS (host %L, port %L, dbname %L)',
                   v_server, p_host, p_port::TEXT, p_dbname);
    EXECUTE format('CREATE USER MAPPING FOR PUBLIC SERVER %I OPTIONS (user %L, password %L)', v_server, p_user, p_password);
    EXECUTE format('CREATE FOREIGN TABLE %I (vault_id UUID NOT NULL, value BYTEA NOT NULL) '   -- stored_at düğümde varsayılanla dolar
                   'SERVER %I OPTIONS (schema_name %L, table_name %L)', v_vault, v_server, 'public', 'regional_vault');
    EXECUTE format('REVOKE ALL ON %I FROM PUBLIC', v_vault);
    BEGIN   -- düğüme ulaşılıp ulaşılamadığı ilk sorguda belli olur
        EXECUTE format('SELECT count(*) FROM %I', v_vault) INTO v_cnt;
    EXCEPTION WHEN OTHERS THEN
        RAISE EXCEPTION 'Bölge düğümüne bağlanılamadı (%): %', p_region, SQLERRM USING ERRCODE = 'MG064';
    END;
    INSERT INTO region_node (region_code, server_name, vault_table, host, port, dbname, attached_by)
    VALUES (p_region, v_server, v_vault, p_host, p_port, p_dbname, p_actor);
    INSERT INTO region_node_scope SELECT p_region, x FROM unnest(p_tables) x ON CONFLICT DO NOTHING;
    -- mevcut veri: değer düğüme yazılır, merkezde işaret kalır (tetikleyiciyle aynı fonksiyon)
    FOR t IN SELECT table_name, max(region_via) AS via, array_agg(column_name) AS cols FROM pii_column
              WHERE table_name = ANY (p_tables) GROUP BY table_name LOOP
        v_region_sql := CASE t.via
            WHEN 'SELF'    THEN 'x.residency_region'
            WHEN 'ACCOUNT' THEN '(SELECT residency_region FROM crm_account a WHERE a.crm_account_id = x.crm_account_id)'
            WHEN 'WALLET'  THEN '(SELECT residency_region FROM wallet w WHERE w.wallet_id = x.wallet_id)' END;
        SELECT string_agg(format('%1$I = fn_pii_put(%2$L, %3$L, x.%1$I)', col, p_region, t.table_name), ', ')
          INTO v_sets FROM unnest(t.cols) col;
        EXECUTE format('UPDATE %I x SET %s WHERE %s = %L AND (%s)', t.table_name, v_sets, v_region_sql, p_region,
                       (SELECT string_agg(format('(x.%I IS NOT NULL AND substring(x.%I FROM 1 FOR 7) <> %L::BYTEA)', col, col, 'MGNODE|'), ' OR ')
                          FROM unnest(t.cols) col));
        GET DIAGNOSTICS v_cnt = ROW_COUNT;
        v_n := v_n + v_cnt;
    END LOOP;
    RETURN v_n;
END $$;

-- Kişisel sütunu çözen fonksiyonlar fn_pii'den geçecek biçimde yeniden tanımlanır:
--   pgp_sym_decrypt(c.full_name_enc, …) → pgp_sym_decrypt(fn_pii(c.full_name_enc), …)
DO $$
DECLARE f RECORD; v_pat TEXT;
BEGIN
    SELECT '(pgp_sym_decrypt(?:_bytea)?)\(\s*((?:[a-z_][a-z0-9_]*\.)?(?:' || string_agg(DISTINCT column_name, '|') || '))\s*,'
      INTO v_pat FROM pii_column;
    FOR f IN SELECT p.oid FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
              WHERE n.nspname = 'magfi' AND p.prokind = 'f' AND p.prosrc ~ v_pat LOOP
        EXECUTE regexp_replace(pg_get_functiondef(f.oid), v_pat, '\1(fn_pii(\2),', 'g');
    END LOOP;
END $$;
