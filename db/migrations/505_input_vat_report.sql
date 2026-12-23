-- =====================================================================
-- 505 · Vergi toplamı raporu girdi KDV'sini satış vergisinden ayırır (FR-40, FR-58 düzeltmesi)
--   425 alış KDV'sini ayrı bir tax_line satırı olarak yazıyor (is_input_vat), ama v_tax_totals bu satırları
--   tax_type = 'VAT' altında satış KDV'siyle aynı kovada topluyordu: Magfi'nin ÖDEDİĞİ KDV ile TAHSİL EDİP
--   BORÇLANDIĞI KDV toplanıyor, Finans → Raporlar → Vergi toplamları olduğundan yüksek çıkıyordu.
--   Çözüm: her iki görünüm de yönü ayrı bir boyut olarak taşır; satır sayısı artar, toplamlar karışmaz.
--   vat_direction: SALES (satış / stopaj), INPUT_DEDUCTIBLE (indirilecek KDV), INPUT_NON_DEDUCTIBLE (gider yazılan KDV).
--   Boyut tek ve NOT NULL olduğu için CONCURRENTLY yenilemenin istediği benzersiz indekse girebilir
--   (is_deductible tek başına NULL olabildiğinden indekste kullanılamaz).
-- =====================================================================
SET search_path = magfi, public;

DROP MATERIALIZED VIEW mv_tax_totals_monthly;

-- Yeni sütunlar sona eklenir (CREATE OR REPLACE VIEW mevcut sütunların sırasını ve tipini değiştirmeye izin vermez).
CREATE OR REPLACE VIEW v_tax_totals AS
SELECT date_trunc('month', t.tax_point_date)::date AS period_month,
       t.legal_entity_id, j.iso_country_code, t.tax_type, t.tax_class, t.liable_party,
       t.currency_code, SUM(t.tax_amount) AS tax_amount,
       t.local_currency_code, SUM(t.tax_amount_local) AS tax_amount_local, COUNT(*) AS line_count,
       t.is_input_vat, t.is_deductible
  FROM tax_line t JOIN jurisdiction j USING (jurisdiction_id)
 GROUP BY 1, 2, 3, 4, 5, 6, 7, 9, 12, 13;

CREATE MATERIALIZED VIEW mv_tax_totals_monthly AS
SELECT period_month, legal_entity_id, iso_country_code, tax_type, tax_class, liable_party,
       currency_code, COALESCE(local_currency_code, currency_code) AS local_currency_code,
       CASE WHEN NOT is_input_vat THEN 'SALES' WHEN is_deductible THEN 'INPUT_DEDUCTIBLE'
            ELSE 'INPUT_NON_DEDUCTIBLE' END AS vat_direction,
       SUM(tax_amount) AS tax_amount, SUM(tax_amount_local) AS tax_amount_local, SUM(line_count) AS line_count
  FROM v_tax_totals
 GROUP BY 1, 2, 3, 4, 5, 6, 7, 8, 9
WITH DATA;
CREATE UNIQUE INDEX mv_tax_totals_monthly_uq ON mv_tax_totals_monthly
    (period_month, legal_entity_id, iso_country_code, tax_type, tax_class, liable_party, currency_code,
     local_currency_code, vat_direction);
GRANT SELECT ON mv_tax_totals_monthly TO magfi_app;   -- 340'taki yetkiyle aynı; genişletilmedi

-- AB B2B ters yükümlülük listesi satış tarafıdır: alış KDV'si de reason_code = 'REVERSE_CHARGE' taşıdığı için
-- (425 TR-KDV-SORUMLU kuralı) AB'de bir alış kuralı tanımlandığı gün bu listeye sızardı. Bugün sızmıyor çünkü
-- kural TR'ye bağlı ve görünüm topluluk sahibiyle iç birleşim yapıyor; koşul yine de açıkça yazılır.
CREATE OR REPLACE VIEW v_eu_b2b_reverse_charge AS
SELECT t.transaction_id, t.transaction_occurred_at AS occurred_at, t.tax_point_date,
       date_trunc('month', t.tax_point_date)::date AS period_month,
       j.iso_country_code, le.legal_name AS legal_entity,
       c.crm_account_id, c.display_name AS customer, fn_tax_number(c.crm_account_id) AS customer_vat_number,
       f.owner_status AS customer_status, t.tax_type, t.taxable_base, t.rate, t.tax_amount, t.currency_code,
       t.liable_party, inv.invoice_number,
       t.reverses_tax_line_id IS NOT NULL AS is_reversal
  FROM tax_line t
  JOIN jurisdiction j ON j.jurisdiction_id = t.jurisdiction_id AND j.residency_region = 'EU'
  JOIN legal_entity le ON le.legal_entity_id = t.legal_entity_id
  JOIN financial_transaction f ON f.transaction_id = t.transaction_id AND f.occurred_at = t.transaction_occurred_at
  JOIN crm_account c ON c.crm_account_id = f.community_owner_id
  LEFT JOIN LATERAL (SELECT inv.invoice_number FROM invoice_line il JOIN invoice inv USING (invoice_id)
                      WHERE il.transaction_id = t.transaction_id AND il.transaction_occurred_at = t.transaction_occurred_at
                        AND inv.document_type = 'INVOICE' ORDER BY inv.invoice_id LIMIT 1) inv ON TRUE
 WHERE t.reason_code = 'REVERSE_CHARGE' AND f.owner_status = 'B2B' AND NOT t.is_input_vat;

-- Alış KDV'sinin belge kırılımı: Finans → Alış KDV'si ekranı ve mutabakat buradan okur.
-- Tedarikçi vergi numarası fn_pii'den geçer (515): bölge düğümü varsa değer düğümden gelir.
CREATE VIEW v_input_vat AS
SELECT t.tax_line_id, t.transaction_occurred_at, t.transaction_id, t.legal_entity_id,
       j.iso_country_code, t.tax_point_date, date_trunc('month', t.tax_point_date)::date AS period_month,
       t.purchase_doc_no, t.purchase_doc_date, t.taxable_base, t.rate, t.tax_amount, t.currency_code,
       t.tax_amount_local, t.local_currency_code, t.is_deductible, t.deduction_reason_code,
       t.reason_code = 'REVERSE_CHARGE' AS is_reverse_charge,
       t.reverses_tax_line_id IS NOT NULL AS is_reversal,
       CASE WHEN t.supplier_tax_no_enc IS NOT NULL
            THEN pgp_sym_decrypt(fn_pii(t.supplier_tax_no_enc), fn_data_key()) END AS supplier_tax_no
  FROM tax_line t JOIN jurisdiction j USING (jurisdiction_id)
 WHERE t.is_input_vat;
GRANT SELECT ON v_input_vat TO magfi_app, magfi_auditor;
