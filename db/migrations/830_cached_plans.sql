-- =====================================================================
-- 830 · NFR-08: her para işleminde defalarca çağrılan küçük fonksiyonların planı saklanır; sonuçları değişmez
--   PostgreSQL 18'den önce SQL dilindeki fonksiyonun sorgusu her çağrıda yeniden planlanır (730'da kur araması için de görülmüştü).
--   Bir yayın ödemesinin 15 ms'sinin 10 ms'si buna gidiyordu. Aşağıdaki 13 fonksiyon aynı sorguyla PL/pgSQL'e alınır:
--   ödeme 15 → 7 ms, harcama 5 → 2 ms, çekim talebi 8 → 3 ms (PostgreSQL 16, tek bağlantı).
-- =====================================================================
SET search_path = magfi, public;
DO $do$
DECLARE f RECORD; v_head TEXT; v_body TEXT; v_n INT := 0;
BEGIN
    FOR f IN SELECT p.oid, p.proretset, p.proargnames[p.pronargs + 1:] AS outs, replace(pg_get_functiondef(p.oid), chr(13), '') AS def,
                    rtrim(replace(p.prosrc, chr(13), ''), E' \n\t;') AS src
               FROM pg_proc p JOIN pg_language l ON l.oid = p.prolang AND l.lanname = 'sql' JOIN pg_type t ON t.oid = p.prorettype
              WHERE p.pronamespace = 'magfi'::regnamespace AND p.proname IN ('fn_applicable_taxes','fn_country_of','fn_default_entity','fn_entity_today','fn_fx_backup_leg',
                    'fn_fx_rate_at','fn_has_valid_tax_id','fn_jurisdiction_today','fn_round_money','fn_sale_rules','fn_select_entity','fn_service_date') LOOP
        v_head := split_part(f.def, E'\nAS $function$', 1);
        IF position(E'\n LANGUAGE sql\n' IN v_head) = 0 THEN RAISE EXCEPTION '830: % beklenen biçimde değil', f.oid::regprocedure; END IF;
        v_body := CASE WHEN f.proretset THEN 'RETURN QUERY' || f.src || ';'
                       WHEN f.outs <> '{}' THEN 'SELECT q.* INTO ' || array_to_string(f.outs, ', ') || ' FROM (' || f.src || E'\n    ) q;'
                       ELSE 'RETURN (' || f.src || E'\n    );' END;
        EXECUTE replace(v_head, E'\n LANGUAGE sql\n', E'\n LANGUAGE plpgsql\n') || E'\nAS $function$\n#variable_conflict use_column\nBEGIN\n    ' || v_body || E'\nEND $function$';
        v_n := v_n + 1;
    END LOOP;
    IF v_n <> 13 THEN RAISE EXCEPTION '830: 13 fonksiyon beklenirken % bulundu', v_n; END IF;
END $do$;
