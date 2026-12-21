-- =====================================================================
-- 360 · Kambiyo farkı raporu (DR-13)
--   Çapraz kurlu ödeme ve çekimde FX_CLEARING hesabında kaynak para alacak, hedef para borç olarak açık kalır. Bu iki
--   tutar güncel alış kuruyla tüzel kişiliğin para birimine çevrilir; aradaki fark kambiyo kârı (+) veya zararıdır (−).
--   Yalnız okur: yevmiye, bakiye ve fx_ledger değişmez. Tutar kesinleşmemiştir, kur güncellendikçe değişir.
-- =====================================================================
SET search_path = magfi, public;

CREATE VIEW v_fx_difference AS
WITH leg AS (   -- ters kayıt özgün kaydıyla birlikte sayılır; tamamı ters çevrilen dönüşüm sıfırlanıp düşer
    SELECT COALESCE(je.reverses_entry_id, je.journal_entry_id) AS entry_id, je.legal_entity_id, l.currency_code,
           SUM(l.credit - l.debit) AS net
      FROM ledger_line l
      JOIN account a USING (account_id)
      JOIN journal_entry je USING (journal_entry_id)
     WHERE a.account_type = 'FX_CLEARING'
     GROUP BY 1, 2, 3
    HAVING SUM(l.credit - l.debit) <> 0
), valued AS (
    SELECT leg.*, le.functional_currency, r.valid_from AS rate_at,
           leg.net * CASE WHEN leg.currency_code = le.functional_currency THEN 1 ELSE r.rate END AS net_functional
      FROM leg
      JOIN legal_entity le USING (legal_entity_id)
      LEFT JOIN LATERAL (   -- fn_fx_rate gibi en son kur; TCMB bülteni 15:30 damgalıdır, saati gelmeden de geçerli sayılır
           SELECT f.rate, f.valid_from FROM fx_rate f
            WHERE f.base_currency = leg.currency_code AND f.quote_currency = le.functional_currency
              AND f.rate_type = 'BUY' AND f.review_status = 'ACCEPTED'
            ORDER BY f.valid_from DESC LIMIT 1) r ON TRUE
), conversion AS (
    SELECT entry_id, legal_entity_id, functional_currency,
           MAX(currency_code) FILTER (WHERE net > 0) AS source_currency, SUM(net)  FILTER (WHERE net > 0) AS source_amount,
           MAX(currency_code) FILTER (WHERE net < 0) AS target_currency, -SUM(net) FILTER (WHERE net < 0) AS target_amount,
           -- bir bacağın kuru yoksa fark hesaplanmaz (NULL), eksik tutar gösterilmez
           CASE WHEN bool_and(net_functional IS NOT NULL) THEN SUM(net_functional) END AS fx_difference,
           MIN(rate_at) AS rate_at
      FROM valued GROUP BY 1, 2, 3
)
SELECT date_trunc('month', je.entry_date)::date AS period_month, c.legal_entity_id, c.source_currency, c.target_currency,
       COUNT(*) AS conversions, SUM(c.source_amount) AS source_amount, SUM(c.target_amount) AS target_amount,
       CASE WHEN bool_and(c.fx_difference IS NOT NULL) THEN fn_round_money(SUM(c.fx_difference), c.functional_currency) END
           AS fx_difference,
       c.functional_currency, MIN(c.rate_at) AS rate_at
  FROM conversion c JOIN journal_entry je ON je.journal_entry_id = c.entry_id
 GROUP BY 1, 2, 3, 4, c.functional_currency;

GRANT SELECT ON v_fx_difference TO magfi_app, magfi_auditor, magfi_reporting;
