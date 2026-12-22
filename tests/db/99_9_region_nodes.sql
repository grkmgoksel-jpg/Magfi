-- NFR-06 bölge düğümü (migration 500): katalog ve düğümsüz davranış. Her şey geri alınır.
-- Düğümün kendisi ayrı veritabanı istediği için uçtan uca deneme tests/test_region_node.py'dedir.
SET search_path = magfi, public;
SET magfi.audit_key = 'dev-only-audit-key';
SET magfi.data_key = 'dev';
\set ON_ERROR_STOP 1

BEGIN;
DO $$ DECLARE v_pat TEXT; v_bad TEXT; v_missing TEXT; BEGIN
  -- kişisel sütunu fn_pii'siz çözen fonksiyon kalmamalı (sonraki bir migration eski kopyayı geri getirirse yakalanır)
  SELECT '(pgp_sym_decrypt(?:_bytea)?)\(\s*((?:[a-z_][a-z0-9_]*\.)?(?:' || string_agg(DISTINCT column_name, '|') || '))\s*,'
    INTO v_pat FROM pii_column;
  SELECT string_agg(p.proname, ', ') INTO v_bad FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
   WHERE n.nspname = 'magfi' AND p.prosrc ~ v_pat;
  ASSERT v_bad IS NULL, 'fn_pii kullanmadan kişisel sütun çözen fonksiyon: ' || v_bad;
  -- her kişisel veri tablosunda yönlendirme tetikleyicisi
  SELECT string_agg(DISTINCT c.table_name, ', ') INTO v_missing FROM pii_column c
   WHERE NOT EXISTS (SELECT 1 FROM pg_trigger t WHERE t.tgrelid = ('magfi.' || c.table_name)::regclass
                        AND t.tgname = c.table_name || '_zz_region_route' AND NOT t.tgisinternal);
  ASSERT v_missing IS NULL, 'yönlendirme tetikleyicisi yok: ' || v_missing;
  -- pii_column'daki her sütun gerçekten var ve bytea
  ASSERT NOT EXISTS (SELECT 1 FROM pii_column c LEFT JOIN information_schema.columns i
                       ON i.table_schema = 'magfi' AND i.table_name = c.table_name AND i.column_name = c.column_name
                      WHERE i.data_type IS DISTINCT FROM 'bytea'), 'pii_column tanımı tabloyla uyuşmuyor';
  RAISE NOTICE 'PASS 500-a kişisel sütunları çözen bütün fonksiyonlar fn_pii''den geçer; her tabloda yönlendirme tetikleyicisi var';
END $$;

DO $$ DECLARE v_owner BIGINT; v_cp BIGINT; v_admin BIGINT; v_raw BYTEA; BEGIN
  ASSERT NOT EXISTS (SELECT 1 FROM region_node), 'demo kurulumunda bağlı düğüm yok';
  v_owner := fn_register_user('COMMUNITY_OWNER', 'kz_' || encode(gen_random_bytes(4), 'hex'), 'demo1234', 'KZ sahip', 'KZ', 'B2C', 'kz@ornek.kz');
  PERFORM fn_tax_id_record(v_owner, 'KZ123456789', 'TEST', 'VALID', NULL);
  SELECT contact_point_id, address_enc INTO v_cp, v_raw FROM contact_point WHERE crm_account_id = v_owner;
  ASSERT substring(v_raw FROM 1 FOR 7) <> 'MGNODE|'::BYTEA, 'düğüm yokken değer merkezde kalır';
  ASSERT fn_pii(v_raw) = v_raw AND fn_pii(NULL) IS NULL, 'işaretsiz değer aynen döner';
  ASSERT fn_contact_address(v_cp) = 'kz@ornek.kz' AND fn_tax_number(v_owner) = 'KZ123456789', 'okuma değişmedi';
  ASSERT fn_pii_put('KZ', 'crm_account', v_raw) = v_raw, 'düğüm yoksa yazma da değişmez';
  BEGIN
    PERFORM fn_pii(convert_to('MGNODE|KZ|' || gen_random_uuid(), 'UTF8'));
    ASSERT FALSE, 'tanımsız düğüm işareti MG064 vermeli';
  EXCEPTION WHEN SQLSTATE 'MG064' THEN NULL; END;
  SELECT crm_account_id INTO v_admin FROM crm_account WHERE role = 'PLATFORM_ADMIN' LIMIT 1;
  BEGIN
    PERFORM fn_region_node_attach('KZ', 'localhost', 5432, 'yok', 'u', 'p', ARRAY['crm_account'], v_owner);
    ASSERT FALSE, 'yönetici olmayan düğüm bağlayamamalı';
  EXCEPTION WHEN SQLSTATE 'MG018' THEN NULL; END;
  BEGIN
    PERFORM fn_region_node_attach('KZ', 'localhost', 5432, 'yok', 'u', 'p', ARRAY['ledger_line'], v_admin);
    ASSERT FALSE, 'kapsam yalnız kişisel veri tabloları';
  EXCEPTION WHEN SQLSTATE '22023' THEN NULL; END;
  RAISE NOTICE 'PASS 500-b düğüm yokken veri merkezde, okuma değişmez; tanımsız düğüm MG064; bağlama yalnız yönetici, kapsam yalnız kişisel tablolar';
END $$;
ROLLBACK;
