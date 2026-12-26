-- =====================================================================
-- 825 · NFR-08, NFR-09: defter büyüdükçe yavaşlayan iki sorgu
--   · Çekim denetimi (fn_aml_check_withdrawal) cüzdanın yüklemelerini ararken o ayın bütün işlemlerini okuyordu: çekim talebi defter
--     büyüdükçe yavaşlıyor, aynı anda yapılan her para hareketiyle de çakışıyordu (40001). Artık yüklemenin işlemi dizinden bulunur.
--   · Yevmiye denetimi (DR-07) bütün defteri tek seferde kayıt numarasına göre sıralıyordu. Artık her aylık bölüm kendi içinde
--     toplanır, dengesiz görünen kayıt bütün bölümlerde yeniden denetlenir. Sonuç aynıdır: toplamı dengesiz olan kaydın en az bir
--     andaki toplamı da dengesizdir.
-- =====================================================================
SET search_path = magfi, public;

CREATE INDEX financial_transaction_topup_ix ON financial_transaction (topup_id) WHERE topup_id IS NOT NULL;

CREATE OR REPLACE VIEW v_recon_journal_balance AS
SELECT l.journal_entry_id, l.currency_code, SUM(l.debit) AS debit, SUM(l.credit) AS credit
  FROM ledger_line l
 WHERE l.journal_entry_id IN (SELECT s.journal_entry_id FROM ledger_line s
                               GROUP BY s.posted_at, s.journal_entry_id, s.currency_code HAVING SUM(s.debit) <> SUM(s.credit))
 GROUP BY l.journal_entry_id, l.currency_code
HAVING SUM(l.debit) <> SUM(l.credit);
