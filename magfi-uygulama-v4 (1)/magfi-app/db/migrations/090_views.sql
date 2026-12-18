-- =====================================================================
-- 090 · Mutabakat sorguları (DR-09) ve analitik sorgular (FR-40, DR-18)
-- Mutabakat view'ları sapma yoksa 0 satır döndürür.
-- =====================================================================
SET search_path = magfi, public;

-- DR-09 (1): cüzdan bakiyesi = ledger toplamı (NFR-01)
CREATE VIEW v_recon_wallet_ledger AS
WITH bal AS (
    SELECT account_id, SUM(credit - debit) AS credit_balance FROM ledger_line GROUP BY account_id
)
SELECT w.wallet_id, x.component, x.stored, x.from_ledger, x.stored - x.from_ledger AS difference
  FROM wallet w
  CROSS JOIN LATERAL (VALUES
      ('AVAILABLE',  w.available_balance,  COALESCE((SELECT credit_balance FROM bal WHERE account_id = w.available_account_id), 0)),
      ('HELD',       w.held_balance,       COALESCE((SELECT credit_balance FROM bal WHERE account_id = w.held_account_id), 0)),
      -- alacak (receivable) bir varlıktır: borç bakiyesi
      ('RECEIVABLE', w.receivable_balance, -COALESCE((SELECT credit_balance FROM bal WHERE account_id = w.receivable_account_id), 0))
  ) AS x(component, stored, from_ledger)
 WHERE x.stored <> x.from_ledger;

-- DR-09 (2): emanet bakiyesi = ledger; kapanmış kampanyada emanet kalmamalı
CREATE VIEW v_recon_escrow AS
SELECT e.escrow_account_id, c.campaign_id, c.status AS campaign_status, e.balance AS stored,
       COALESCE(SUM(l.credit - l.debit), 0) AS from_ledger,
       CASE WHEN e.balance <> COALESCE(SUM(l.credit - l.debit), 0) THEN 'LEDGER_MISMATCH'
            ELSE 'BALANCE_ON_CLOSED_CAMPAIGN' END AS issue
  FROM escrow_account e
  JOIN campaign c USING (campaign_id)
  LEFT JOIN ledger_line l ON l.account_id = e.account_id
 GROUP BY e.escrow_account_id, c.campaign_id, c.status, e.balance
HAVING e.balance <> COALESCE(SUM(l.credit - l.debit), 0)
    OR (c.status IN ('COMPLETED','CANCELLED') AND e.balance <> 0);

-- DR-09 (3): outbox ile dış onaylar
CREATE VIEW v_recon_outbox AS
SELECT q.queue_id, q.target_system, q.reference_type, q.reference_id, q.status, q.attempts,
       now() - q.created_at AS age
  FROM external_compliance_queue q
 WHERE q.status IN ('MANUAL_REVIEW','REJECTED')
    OR (q.status IN ('PENDING','SENT') AND q.created_at < now() - INTERVAL '24 hours');

-- DR-09 (4): PSP/banka ekstresi ile ledger
CREATE VIEW v_recon_psp AS
SELECT s.psp_code, s.statement_date, l.psp_statement_line_id, l.line_no, l.psp_reference,
       l.amount, l.currency_code, l.match_status
  FROM psp_statement_line l JOIN psp_statement s USING (psp_statement_id)
 WHERE l.match_status NOT IN ('MATCHED','RESOLVED');

-- DR-07 güvence sorgusu: dengesiz kayıt (tetikleyici varken her zaman 0 satır)
CREATE VIEW v_recon_journal_balance AS
SELECT journal_entry_id, currency_code, SUM(debit) AS debit, SUM(credit) AS credit
  FROM ledger_line GROUP BY journal_entry_id, currency_code
HAVING SUM(debit) <> SUM(credit);

-- FR-40 (1): dönem, ülke, vergi türü bazında vergi toplamları
CREATE VIEW v_tax_totals AS
SELECT date_trunc('month', t.tax_point_date)::date AS period_month,
       t.legal_entity_id, j.iso_country_code, t.tax_type, t.tax_class, t.liable_party,
       t.currency_code, SUM(t.tax_amount) AS tax_amount,
       t.local_currency_code, SUM(t.tax_amount_local) AS tax_amount_local, COUNT(*) AS line_count
  FROM tax_line t JOIN jurisdiction j USING (jurisdiction_id)
 GROUP BY 1, 2, 3, 4, 5, 6, 7, 9;

-- DR-18: raporlama için materialized view; CONCURRENTLY için benzersiz indeks
CREATE MATERIALIZED VIEW mv_tax_totals_monthly AS
SELECT period_month, legal_entity_id, iso_country_code, tax_type, tax_class, liable_party,
       currency_code, COALESCE(local_currency_code, currency_code) AS local_currency_code,
       SUM(tax_amount) AS tax_amount, SUM(tax_amount_local) AS tax_amount_local, SUM(line_count) AS line_count
  FROM v_tax_totals
 GROUP BY 1, 2, 3, 4, 5, 6, 7, 8
WITH DATA;
CREATE UNIQUE INDEX mv_tax_totals_monthly_uq ON mv_tax_totals_monthly
    (period_month, legal_entity_id, iso_country_code, tax_type, tax_class, liable_party, currency_code, local_currency_code);

-- FR-40 (2): segment bazında komisyon geliri
CREATE VIEW v_commission_by_segment AS
SELECT date_trunc('month', je.entry_date)::date AS period_month, a.owner_legal_entity_id AS legal_entity_id,
       ca.segment, l.currency_code, SUM(l.credit - l.debit) AS commission_income
  FROM ledger_line l
  JOIN account a ON a.account_id = l.account_id AND a.account_type = 'COMMISSION_INCOME'
  JOIN journal_entry je ON je.journal_entry_id = l.journal_entry_id
  LEFT JOIN financial_transaction ft ON ft.transaction_id = je.source_transaction_id
                                    AND ft.occurred_at = je.source_transaction_at
  LEFT JOIN crm_account ca ON ca.crm_account_id = ft.advertiser_id
 GROUP BY 1, 2, 3, 4;

-- FR-40 (3): kur kaynağı bazında dönüşüm hacmi ve yedek kurla yapılanlar
CREATE VIEW v_fx_conversion_volume AS
SELECT date_trunc('month', l.posted_at)::date AS period_month, p.provider_code, r.is_fallback,
       r.base_currency, r.quote_currency, COUNT(DISTINCT l.journal_entry_id) AS conversions,
       SUM(l.debit + l.credit) AS volume
  FROM ledger_line l
  JOIN fx_rate r ON r.fx_rate_id = l.fx_rate_id
  JOIN fx_provider p ON p.fx_provider_id = r.fx_provider_id
 GROUP BY 1, 2, 3, 4, 5;

-- FR-40 (4): emanet bakiyelerinin yaşlandırması
CREATE VIEW v_escrow_aging AS
SELECT c.currency_code,
       CASE WHEN now() - COALESCE(c.starts_at, now()) <= INTERVAL '30 days' THEN '0-30'
            WHEN now() - c.starts_at <= INTERVAL '60 days' THEN '31-60'
            WHEN now() - c.starts_at <= INTERVAL '90 days' THEN '61-90'
            ELSE '90+' END AS age_bucket,
       COUNT(*) AS campaigns, SUM(e.balance) AS escrow_balance
  FROM escrow_account e JOIN campaign c USING (campaign_id)
 WHERE e.status = 'OPEN' AND e.balance > 0
 GROUP BY 1, 2;

-- FR-40 (5): bekleyen dış bildirimler
CREATE VIEW v_pending_outbox AS
SELECT target_system, status, COUNT(*) AS items, MIN(created_at) AS oldest, MAX(attempts) AS max_attempts
  FROM external_compliance_queue
 WHERE status IN ('PENDING','SENT','MANUAL_REVIEW')
 GROUP BY 1, 2;

-- NFR-14: son 24 saatte hata dağılımı (gözlemlenebilirlik, NFR-13)
CREATE VIEW v_error_summary_24h AS
SELECT e.sqlstate, c.name, c.category, COUNT(*) AS occurrences, MAX(e.occurred_at) AS last_seen
  FROM error_log e LEFT JOIN error_code c USING (sqlstate)
 WHERE e.occurred_at > now() - INTERVAL '24 hours'
 GROUP BY 1, 2, 3;
