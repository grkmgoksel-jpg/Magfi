-- =====================================================================
-- 515 · Tedarikçi vergi numarası bölge düğümüne yönlendirilir (NFR-06, DR-22, FR-58 düzeltmesi)
--   425 `tax_line.supplier_tax_no_enc` sütununu ekledi: şifreli, ama `pii_column` dışında kaldığı için
--   veri ikameti akışının dışındaydı; bölge düğümü bağlıyken bile değer merkezde duruyordu.
--   Gerekçe olarak "satır bir hesaba bağlı değildir" yazılmıştı: doğru, alış satırının reklamvereni ya da
--   topluluk sahibi yok. Ama satırın bir yargı çevresi (jurisdiction_id) var ve `jurisdiction.residency_region`
--   zaten tanımlı (160). Alış KDV'si Magfi'nin kendi ülkesinde doğduğu için doğru bölge budur.
--   Bu yüzden yeni bir çözüm yolu eklenir: region_via = 'JURISDICTION'.
--
--   İki yan düzeltme bununla birlikte gelir:
--   1) `tax_line` aylık bölümlere ayrılmış bir tablodur. Satır tetikleyicisi bölümlere kopyalanır ve
--      tetikleyici içinde TG_TABLE_NAME bölümün adını (tax_line_2026_12) verir; `pii_column` araması
--      kök tablonun adıyla yapılmalıdır, yoksa hiçbir sütun eşleşmez ve yönlendirme sessizce çalışmaz.
--   2) `tax_line` yalnız eklemeye açıktır (080, MG005). Düğüm bağlanırken yapılan toplu taşıma UPDATE'tir;
--      bu tabloda MG005'e çarpar ve düğüm bağlama işi tümden düşerdi. Artık böyle tablolar atlanır.
-- =====================================================================
SET search_path = magfi, public;

ALTER TABLE pii_column DROP CONSTRAINT pii_column_region_via_check;
ALTER TABLE pii_column ADD CONSTRAINT pii_column_region_via_check
    CHECK (region_via IN ('SELF','ACCOUNT','WALLET','JURISDICTION'));

INSERT INTO pii_column VALUES ('tax_line','supplier_tax_no_enc','JURISDICTION');

-- Satırın bölgesi: yargı çevresinin bölgesi de bir yol (tax_line gibi hesaba bağlı olmayan satırlar için)
CREATE OR REPLACE FUNCTION fn_pii_region(p_table TEXT, p_row JSONB) RETURNS TEXT LANGUAGE plpgsql STABLE
SET search_path = magfi, public AS $$
DECLARE v_via TEXT;
BEGIN
    SELECT max(region_via) INTO v_via FROM pii_column WHERE table_name = p_table;
    RETURN CASE v_via
        WHEN 'SELF'         THEN p_row ->> 'residency_region'
        WHEN 'ACCOUNT'      THEN (SELECT residency_region FROM crm_account WHERE crm_account_id = (p_row ->> 'crm_account_id')::BIGINT)
        WHEN 'WALLET'       THEN (SELECT residency_region FROM wallet WHERE wallet_id = (p_row ->> 'wallet_id')::BIGINT)
        WHEN 'JURISDICTION' THEN (SELECT residency_region FROM jurisdiction WHERE jurisdiction_id = (p_row ->> 'jurisdiction_id')::BIGINT)
    END;
END $$;

-- Bölümlü tabloda tetikleyici her bölüme kopyalanır; arama kök tablonun adıyla yapılır.
CREATE OR REPLACE FUNCTION fn_pii_route() RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER
SET search_path = magfi, public AS $$
DECLARE v_new JSONB; v_old JSONB; v_region TEXT; c TEXT; v_val BYTEA; v_prev BYTEA; v_put BYTEA; v_changed BOOLEAN := FALSE;
        v_table TEXT;
BEGIN
    IF NOT EXISTS (SELECT 1 FROM region_node) THEN   -- düğüm yoksa (çoğu kurulum) iş yok
        RETURN CASE WHEN TG_OP = 'DELETE' THEN OLD ELSE NEW END;
    END IF;
    SELECT COALESCE((SELECT c.relname FROM pg_inherits i JOIN pg_class c ON c.oid = i.inhparent WHERE i.inhrelid = TG_RELID),
                    TG_TABLE_NAME) INTO v_table;
    IF TG_OP <> 'INSERT' THEN v_old := to_jsonb(OLD); END IF;
    IF TG_OP = 'DELETE' THEN
        FOR c IN SELECT column_name FROM pii_column WHERE table_name = v_table LOOP
            PERFORM fn_pii_drop(decode(substr(v_old ->> c, 3), 'hex'));
        END LOOP;
        RETURN OLD;
    END IF;
    v_new := to_jsonb(NEW);
    v_region := fn_pii_region(v_table, v_new);
    FOR c IN SELECT column_name FROM pii_column WHERE table_name = v_table LOOP
        v_val := decode(substr(v_new ->> c, 3), 'hex');           -- bytea JSON'da '\x…' metni olarak durur
        v_prev := CASE WHEN v_old IS NOT NULL THEN decode(substr(v_old ->> c, 3), 'hex') END;
        CONTINUE WHEN TG_OP = 'UPDATE' AND v_val IS NOT DISTINCT FROM v_prev;
        IF v_prev IS NOT NULL THEN PERFORM fn_pii_drop(v_prev); END IF;   -- eski değer düğümdeyse silinir
        v_put := fn_pii_put(v_region, v_table, v_val);
        CONTINUE WHEN v_put IS NOT DISTINCT FROM v_val;
        v_new := jsonb_set(v_new, ARRAY[c], to_jsonb('\x' || encode(v_put, 'hex')));
        v_changed := TRUE;
    END LOOP;
    IF v_changed THEN NEW := jsonb_populate_record(NEW, v_new); END IF;
    RETURN NEW;
END $$;

-- tax_line yalnız eklemeye açıktır: UPDATE ve DELETE zaten MG005'e çarpar, tetikleyici yalnız INSERT'tedir.
CREATE TRIGGER tax_line_zz_region_route BEFORE INSERT ON tax_line
    FOR EACH ROW EXECUTE FUNCTION fn_pii_route();
CREATE OR REPLACE FUNCTION fn_region_node_attach(p_region TEXT, p_host TEXT, p_port INT, p_dbname TEXT, p_user TEXT, p_password TEXT,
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
            WHEN 'WALLET'  THEN '(SELECT residency_region FROM wallet w WHERE w.wallet_id = x.wallet_id)'
            WHEN 'JURISDICTION' THEN '(SELECT residency_region FROM jurisdiction d WHERE d.jurisdiction_id = x.jurisdiction_id)' END;
        -- Yalnız eklemeye açık tabloda (tax_line, ledger_line …) mevcut satır UPDATE edilemez: MG005 geçmişi korur.
        -- Bu tablolarda düğüm bağlandıktan SONRA yazılan satırlar tetikleyiciyle düğüme gider; eski satırların
        -- şifreli metni merkezde kalır. Taşımak geçmişi değiştirmek olurdu (NFR-04), o yüzden tablo atlanır.
        CONTINUE WHEN EXISTS (SELECT 1 FROM pg_trigger
                               WHERE tgrelid = format('%I.%I', 'magfi', t.table_name)::regclass
                                 AND tgname = t.table_name || '_append_only' AND NOT tgisinternal);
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
