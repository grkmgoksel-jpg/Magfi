-- 705: ülke verileri resmî kaynaklarla aynı (FR-22, FR-61)
SET search_path = magfi, public;

DO $$ DECLARE k TEXT := to_char(clock_timestamp(), 'HH24MISSUS'); a BIGINT; r BIGINT; BEGIN
  -- Kazakistan 3 iş günü, Brezilya 15 gün (LGPD m. 19), GDPR, KVKK ve PDPL 30 gün
  ASSERT (SELECT array_agg(dsr_due_days ORDER BY iso_country_code) FROM jurisdiction
           WHERE level = 'COUNTRY' AND iso_country_code IN ('BR','KZ','RO','SA','TR')) = ARRAY[15,3,30,30,30]::SMALLINT[], 'başvuru süreleri';
  a := fn_register_user('ADVERTISER', 'kz_' || k, 'demo1234', 'KZ müşterisi', 'KZ', 'B2C', NULL);
  r := fn_dsr_create(a, 'ACCESS', NULL);
  ASSERT (SELECT due_at - now() FROM data_subject_request WHERE data_subject_request_id = r) BETWEEN INTERVAL '2 days 23 hours' AND INTERVAL '3 days 1 hour', 'KZ başvurusunun son tarihi';
  RAISE NOTICE '705-a PASS (KZ başvurusu 3 gün)';

  -- Romanya'da %21, 01.08.2025'ten önce uygulanmaz
  ASSERT NOT EXISTS (SELECT 1 FROM tax_rule t JOIN jurisdiction j USING (jurisdiction_id)
                      WHERE j.iso_country_code = 'RO' AND t.rule_code IN ('RO-TVA','RO-SATIS-TVA') AND t.rate = 0.21 AND t.valid_period @> DATE '2025-07-31'), 'RO %21 erken başlıyor';
  RAISE NOTICE '705-b PASS (RO %%21 KDV 01.08.2025)';
END $$;
