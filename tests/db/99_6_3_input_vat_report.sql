-- FR-40, FR-58, S18
-- Vergi toplamı raporu girdi KDV'sini satış vergisinden ayırır (migration 505). 00_fixture sonrası çalışır; her şey geri alınır.
SET search_path = magfi, public;
SET magfi.audit_key = 'dev-only-audit-key';
SET magfi.data_key = 'dev';
\set ON_ERROR_STOP 1

BEGIN;
DO $$
DECLARE k TEXT := encode(gen_random_bytes(5), 'hex'); v_fin BIGINT := 2; t BIGINT; t2 BIGINT; je BIGINT; r BIGINT;
        v_today DATE := fn_entity_today(fn_default_entity()); v_month DATE; l RECORD;
        v_sales NUMERIC; v_ded NUMERIC; v_non NUMERIC;   -- taban: tablo boş olmayabilir, fark ölçülür
BEGIN
  v_month := date_trunc('month', v_today)::DATE;
  SELECT COALESCE(sum(tax_amount) FILTER (WHERE NOT is_input_vat), 0),
         COALESCE(sum(tax_amount) FILTER (WHERE is_input_vat AND is_deductible), 0),
         COALESCE(sum(tax_amount) FILTER (WHERE is_input_vat AND NOT is_deductible), 0)
    INTO v_sales, v_ded, v_non
    FROM v_tax_totals WHERE period_month = v_month AND tax_type = 'VAT';

  -- indirilebilir girdi KDV'si: 1000 × %20 = 200
  t := fn_input_vat_record('TEST', 'r' || k, 1000, 'TRY', TRUE, TRUE, 'BUSINESS_USE', 'INV-R1', v_today, '1234567890', v_fin);
  ASSERT (SELECT COALESCE(sum(tax_amount), 0) FROM v_tax_totals
           WHERE period_month = v_month AND tax_type = 'VAT' AND NOT is_input_vat) = v_sales,
         'satış KDV toplamı girdi KDV kaydından etkilenmemeli';
  ASSERT (SELECT COALESCE(sum(tax_amount), 0) FROM v_tax_totals
           WHERE period_month = v_month AND tax_type = 'VAT' AND is_input_vat AND is_deductible) = v_ded + 200,
         'girdi KDV ayrı satırda 200,00 artar';
  RAISE NOTICE 'PASS 505-a S18 girdi KDV satış KDV toplamına eklenmez, kendi satırında durur';

  -- indirilemeyen girdi KDV'si üçüncü bir kovadır: 500 × %20 = 100
  t2 := fn_input_vat_record('TEST', 's' || k, 500, 'TRY', FALSE, FALSE, 'NON_BUSINESS', 'INV-R2', v_today, '9876543210', v_fin);
  ASSERT (SELECT COALESCE(sum(tax_amount), 0) FROM v_tax_totals
           WHERE period_month = v_month AND tax_type = 'VAT' AND is_input_vat AND NOT is_deductible) = v_non + 100,
         'indirilemeyen girdi KDV kendi kovasında 100,00 artar';
  ASSERT (SELECT count(DISTINCT (is_input_vat, is_deductible)) FROM v_tax_totals
           WHERE period_month = v_month AND tax_type = 'VAT') = 3, 'satış + indirilebilir + indirilemeyen';
  RAISE NOTICE 'PASS 505-b satış, indirilebilir ve indirilemeyen KDV üç ayrı kovada toplanır';

  -- mv_tax_totals_monthly aynı ayrımı taşır ve benzersiz indeksi CONCURRENTLY yenilemeye yeter
  ASSERT (SELECT count(*) FROM pg_matviews WHERE schemaname = 'magfi' AND matviewname = 'mv_tax_totals_monthly') = 1;
  ASSERT (SELECT count(*) FROM pg_attribute WHERE attrelid = 'mv_tax_totals_monthly'::regclass
            AND attname = 'vat_direction' AND NOT attisdropped) = 1, 'yön sütunu özet görünümde';
  ASSERT (SELECT indisunique FROM pg_index WHERE indexrelid = 'mv_tax_totals_monthly_uq'::regclass), 'benzersiz indeks';
  ASSERT 'vat_direction' = ANY (SELECT a.attname FROM pg_index i JOIN pg_attribute a
            ON a.attrelid = i.indrelid AND a.attnum = ANY (i.indkey)
           WHERE i.indexrelid = 'mv_tax_totals_monthly_uq'::regclass), 'yön indeksin anahtarında';
  RAISE NOTICE 'PASS 505-c özet görünüm yönü taşır; benzersiz indeks yönü de kapsar (CONCURRENTLY yenileme)';

  -- v_input_vat: belge kırılımı ve şifreli vergi numarasının çözülmesi
  SELECT * INTO l FROM v_input_vat WHERE transaction_id = t;
  ASSERT l.purchase_doc_no = 'INV-R1' AND l.tax_amount = 200 AND l.is_deductible AND l.is_reverse_charge
     AND l.deduction_reason_code = 'BUSINESS_USE' AND l.supplier_tax_no = '1234567890' AND NOT l.is_reversal,
         'alış KDV görünümü';
  ASSERT (SELECT NOT is_reverse_charge FROM v_input_vat WHERE transaction_id = t2), 'yurt içi alış sorumlu sıfatıyla değil';
  ASSERT NOT EXISTS (SELECT 1 FROM v_input_vat v JOIN tax_line x USING (tax_line_id, transaction_occurred_at)
                      WHERE NOT x.is_input_vat), 'görünümde yalnız alış KDV satırları var';
  RAISE NOTICE 'PASS 505-d v_input_vat belgeyi, indirilebilirliği ve şifreli tedarikçi vergi no''sunu verir';

  -- ters kayıt görünümde işaretlenir ve toplamı sıfırlar
  SELECT journal_entry_id INTO je FROM journal_entry WHERE source_transaction_id = t;
  CALL sp_reverse_journal_entry(je, v_fin, 'yanlış belge', r);
  ASSERT (SELECT count(*) FILTER (WHERE is_reversal) = 1 AND sum(tax_amount) = 0
            FROM v_input_vat WHERE transaction_id = t), 'ters kayıt görünümde';
  ASSERT (SELECT COALESCE(sum(tax_amount), 0) FROM v_tax_totals
           WHERE period_month = v_month AND tax_type = 'VAT' AND is_input_vat AND is_deductible) = v_ded,
         'ters kayıttan sonra indirilebilir girdi KDV tabana döner';
  RAISE NOTICE 'PASS 505-e ters kayıt alış KDV görünümünde işaretlenir ve toplamı sıfırlar';

  -- AB B2B listesi satış tarafıdır: girdi KDV satırı oraya düşmez
  ASSERT (SELECT count(*) FROM v_eu_b2b_reverse_charge WHERE transaction_id IN (t, t2)) = 0,
         'girdi KDV AB B2B ters yükümlülük listesine sızmaz';
  RAISE NOTICE 'PASS 505-f girdi KDV AB B2B ters yükümlülük raporuna girmez';
END $$;
ROLLBACK;
