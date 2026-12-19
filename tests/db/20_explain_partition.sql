-- =====================================================================
-- 20 · Aylık RANGE Partition Pruning Doğrulaması (EXPLAIN ANALYZE, BUFFERS)
--
-- Amaç (DR-17):
--   financial_transaction, ledger_line ve tax_line tablolarında tek aylık
--   tarih aralığı sorgularının yalnızca ilgili aylık bölüme (202612) yönlenip
--   diğer tüm 36 aylık/default bölümü budadığını (partition pruning) kanıtlamak.
--
-- Not: 00_fixture.sql (ve istenirse 10_tests.sql) yüklü izole magfi_team_test
--      veritabanında çalıştırılır.
-- =====================================================================
SET search_path = magfi, public;
\set ON_ERROR_STOP 1

ANALYZE financial_transaction;
ANALYZE ledger_line;
ANALYZE tax_line;

\echo ''
\echo '=== [1/3] financial_transaction · Tek Ay (2026-12) Partition Pruning ==='
EXPLAIN (ANALYZE, BUFFERS)
SELECT transaction_id, occurred_at, transaction_type, amount, currency_code, status
  FROM financial_transaction
 WHERE occurred_at >= TIMESTAMPTZ '2026-12-02 00:00:00+00'
   AND occurred_at <  TIMESTAMPTZ '2026-12-30 00:00:00+00';

\echo ''
\echo '=== [2/3] ledger_line · Tek Ay (2026-12) Partition Pruning ==='
EXPLAIN (ANALYZE, BUFFERS)
SELECT ledger_line_id, posted_at, journal_entry_id, account_id, debit, credit, currency_code
  FROM ledger_line
 WHERE posted_at >= TIMESTAMPTZ '2026-12-02 00:00:00+00'
   AND posted_at <  TIMESTAMPTZ '2026-12-30 00:00:00+00';

\echo ''
\echo '=== [3/3] tax_line · Tek Ay (2026-12) Partition Pruning ==='
EXPLAIN (ANALYZE, BUFFERS)
SELECT tax_line_id, transaction_occurred_at, transaction_id, tax_type, tax_amount, currency_code
  FROM tax_line
 WHERE transaction_occurred_at >= TIMESTAMPTZ '2026-12-02 00:00:00+00'
   AND transaction_occurred_at <  TIMESTAMPTZ '2026-12-30 00:00:00+00';

-- ---------------------------------------------------------------------
-- Otomatik JSON plan doğrulaması: her üç sorguda da yalnızca *_202612
-- bölümünün tarandığını ve komşu/default bölümlerin budandığını doğrular.
-- ---------------------------------------------------------------------
DO $$
DECLARE
    v_plan_ft TEXT;
    v_plan_ll TEXT;
    v_plan_tl TEXT;
BEGIN
    EXECUTE $q$
        EXPLAIN (FORMAT JSON)
        SELECT transaction_id FROM financial_transaction
         WHERE occurred_at >= TIMESTAMPTZ '2026-12-02 00:00:00+00'
           AND occurred_at <  TIMESTAMPTZ '2026-12-30 00:00:00+00'
    $q$ INTO v_plan_ft;

    EXECUTE $q$
        EXPLAIN (FORMAT JSON)
        SELECT ledger_line_id FROM ledger_line
         WHERE posted_at >= TIMESTAMPTZ '2026-12-02 00:00:00+00'
           AND posted_at <  TIMESTAMPTZ '2026-12-30 00:00:00+00'
    $q$ INTO v_plan_ll;

    EXECUTE $q$
        EXPLAIN (FORMAT JSON)
        SELECT tax_line_id FROM tax_line
         WHERE transaction_occurred_at >= TIMESTAMPTZ '2026-12-02 00:00:00+00'
           AND transaction_occurred_at <  TIMESTAMPTZ '2026-12-30 00:00:00+00'
    $q$ INTO v_plan_tl;

    ASSERT v_plan_ft LIKE '%financial_transaction_202612%'
       AND v_plan_ft NOT LIKE '%financial_transaction_202611%'
       AND v_plan_ft NOT LIKE '%financial_transaction_202701%'
       AND v_plan_ft NOT LIKE '%financial_transaction_default%',
        'financial_transaction partition pruning başarısız: ' || v_plan_ft;

    ASSERT v_plan_ll LIKE '%ledger_line_202612%'
       AND v_plan_ll NOT LIKE '%ledger_line_202611%'
       AND v_plan_ll NOT LIKE '%ledger_line_202701%'
       AND v_plan_ll NOT LIKE '%ledger_line_default%',
        'ledger_line partition pruning başarısız: ' || v_plan_ll;

    ASSERT v_plan_tl LIKE '%tax_line_202612%'
       AND v_plan_tl NOT LIKE '%tax_line_202611%'
       AND v_plan_tl NOT LIKE '%tax_line_202701%'
       AND v_plan_tl NOT LIKE '%tax_line_default%',
        'tax_line partition pruning başarısız: ' || v_plan_tl;

    RAISE NOTICE 'PASS PARTITION PRUNING: financial_transaction_202612, ledger_line_202612 ve tax_line_202612 tek bölüm olarak doğrulandı';
END $$;
