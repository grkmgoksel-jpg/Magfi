-- S19 (Performans ve Raporlama Yükü) bölümleme bacağı.
-- DR-17: tarih süzgeçli sorgu aylık bölümlerden yalnız ilgili olanı tarar (partition pruning).
-- Önce okunur EXPLAIN çıktısı, sonra aynı planın JSON'u üzerinde otomatik denetim.
SET search_path = magfi, public;
\set ON_ERROR_STOP 1

EXPLAIN (ANALYZE, BUFFERS) SELECT * FROM financial_transaction
  WHERE occurred_at >= '2026-12-01' AND occurred_at < '2027-01-01';
EXPLAIN (ANALYZE, BUFFERS) SELECT * FROM ledger_line
  WHERE posted_at >= '2026-12-01' AND posted_at < '2027-01-01';
EXPLAIN (ANALYZE, BUFFERS) SELECT * FROM tax_line
  WHERE transaction_occurred_at >= '2026-12-01' AND transaction_occurred_at < '2027-01-01';

DO $$
DECLARE t RECORD; v_plan JSON; v_scanned TEXT[]; v_total INT;
BEGIN
  SELECT count(*) INTO v_total FROM pg_inherits
   WHERE inhparent IN ('financial_transaction'::regclass, 'ledger_line'::regclass, 'tax_line'::regclass);
  ASSERT v_total = 111, format('111 bölüm beklenir, %s var', v_total);
  FOR t IN SELECT * FROM (VALUES ('financial_transaction','occurred_at'), ('ledger_line','posted_at'),
                                 ('tax_line','transaction_occurred_at')) AS x(tbl, col) LOOP
    -- süzgeçsiz sorgu tüm bölümleri tarar: denetimin kendisi çalışıyor mu?
    EXECUTE format('EXPLAIN (FORMAT JSON) SELECT * FROM %I', t.tbl) INTO v_plan;
    SELECT array_agg(DISTINCT r #>> '{}') INTO v_scanned FROM jsonb_path_query(v_plan::jsonb, '$.**."Relation Name"') r;
    ASSERT cardinality(v_scanned) = 37, format('%s: süzgeçsiz 37 bölüm beklenir: %s', t.tbl, v_scanned);

    EXECUTE format('EXPLAIN (ANALYZE, BUFFERS, FORMAT JSON) SELECT * FROM %I WHERE %I >= %L AND %I < %L',
                   t.tbl, t.col, '2026-12-01', t.col, '2027-01-01') INTO v_plan;
    SELECT array_agg(DISTINCT r #>> '{}') INTO v_scanned FROM jsonb_path_query(v_plan::jsonb, '$.**."Relation Name"') r;
    ASSERT v_scanned = ARRAY[t.tbl || '_202612'], format('%s: taranan bölümler %s', t.tbl, v_scanned);
    RAISE NOTICE 'PASS DR-17 % → yalnız % (% ms)', t.tbl, v_scanned[1], v_plan -> 0 ->> 'Execution Time';
  END LOOP;
END $$;
