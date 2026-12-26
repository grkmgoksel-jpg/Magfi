-- =====================================================================
-- 835 · FR-20, FR-47, NFR-08: dönem kapanışı ve kur araması defter ve kur geçmişi büyüdükçe uzamaz
--   · Verilen andaki kur (fn_fx_rate_at) aranırken para biriminin bütün kur geçmişi okunuyordu. Aynı kur artık dizinden bulunur.
--     Bu aramayı her yayın ödemesi, e-belge ve rapor kullanır. Aynı anda yayımlanmış iki kurdan önce kaydedilen seçilir.
--   · Dönem sonu değerlemesi (fn_fx_positions, 440) bu aramayı her defter satırı için yineliyordu: 1 milyon satır ve iki yıllık kur
--     geçmişinde dönem kapanmıyordu. Kur yalnız yayımlandığı anda değiştiği için satırlar artık kur dönemine göre toplanır ve
--     defter bir kez okunur. Sonuç aynıdır.
-- =====================================================================
SET search_path = magfi, public;

-- Verilen anda geçerli son alış kuru; o andan önce kur yoksa ilk kur
CREATE OR REPLACE FUNCTION fn_fx_rate_at(p_base CHAR(3), p_quote CHAR(3), p_at TIMESTAMPTZ, OUT rate_id BIGINT, OUT rate NUMERIC)
LANGUAGE plpgsql STABLE SET search_path = magfi, public AS $$
BEGIN
    SELECT f.fx_rate_id, f.rate INTO rate_id, rate FROM fx_rate f
     WHERE f.base_currency = p_base AND f.quote_currency = p_quote AND f.rate_type = 'BUY' AND f.review_status = 'ACCEPTED'
       AND f.valid_from <= p_at
     ORDER BY f.valid_from DESC, f.fx_rate_id LIMIT 1;
    IF NOT FOUND THEN
        SELECT f.fx_rate_id, f.rate INTO rate_id, rate FROM fx_rate f
         WHERE f.base_currency = p_base AND f.quote_currency = p_quote AND f.rate_type = 'BUY' AND f.review_status = 'ACCEPTED'
         ORDER BY f.valid_from, f.fx_rate_id LIMIT 1;
    END IF;
END $$;

-- Dönem sonundaki parasal yabancı para bakiyeleri: net = borç − alacak (varlık +, yükümlülük −) ve taşıma kuru
CREATE OR REPLACE FUNCTION fn_fx_positions(p_entity BIGINT, p_end DATE)
RETURNS TABLE (account_id BIGINT, account_type TEXT, currency_code CHAR(3), net NUMERIC, carrying_rate NUMERIC)
LANGUAGE sql STABLE SET search_path = magfi, public AS $$
    WITH published AS (   -- kur yalnız yayımlandığı anda değişir: para birimi başına yayın anları, sıralı
        SELECT f.base_currency, array_agg(DISTINCT f.valid_from) AS at
          FROM fx_rate f JOIN legal_entity le ON le.functional_currency = f.quote_currency
         WHERE le.legal_entity_id = p_entity AND f.rate_type = 'BUY' AND f.review_status = 'ACCEPTED' GROUP BY 1
    ), rates AS (
        SELECT p.base_currency, t.n, r.rate
          FROM published p JOIN legal_entity le ON le.legal_entity_id = p_entity
         CROSS JOIN LATERAL unnest(p.at) WITH ORDINALITY t(at, n)
         CROSS JOIN LATERAL fn_fx_rate_at(p.base_currency, le.functional_currency, t.at) r
         WHERE r.rate IS NOT NULL
    ), moves AS (   -- hesap ve kur dönemi başına toplam; defter bir kez okunur
        SELECT a.account_id, a.account_type, a.currency_code, GREATEST(width_bucket(l.posted_at, p.at), 1) AS n,
               sum(l.debit) AS debit, sum(l.credit) AS credit
          FROM ledger_line l JOIN journal_entry je USING (journal_entry_id) JOIN account a USING (account_id)
          JOIN legal_entity le ON le.legal_entity_id = je.legal_entity_id
          LEFT JOIN published p ON p.base_currency = a.currency_code
         WHERE je.legal_entity_id = p_entity AND je.entry_date < p_end AND a.currency_code <> le.functional_currency
           AND a.account_type IN ('WALLET_AVAILABLE','WALLET_HELD','WALLET_RECEIVABLE','ESCROW','CASH','PSP_CLEARING',
                                  'TAX_PAYABLE','TAX_RECEIVABLE','INTERCOMPANY_RECEIVABLE','INTERCOMPANY_PAYABLE')
         GROUP BY 1, 2, 3, 4
    ), bal AS (
        SELECT m.account_id, m.account_type, m.currency_code, sum(m.debit - m.credit) AS net
          FROM moves m GROUP BY 1, 2, 3 HAVING sum(m.debit - m.credit) <> 0
    ), src AS (   -- taşıma kurunun okunacağı hesap: emanet → reklamverenin cüzdanı, bloke → aynı cüzdanın kullanılabilir hesabı
        SELECT b.*, COALESCE(CASE b.account_type
                   WHEN 'ESCROW' THEN (SELECT w.available_account_id FROM escrow_account e JOIN campaign c USING (campaign_id)
                                         JOIN wallet w ON w.crm_account_id = c.advertiser_id AND w.currency_code = e.currency_code
                                        WHERE e.account_id = b.account_id)
                   WHEN 'WALLET_HELD' THEN (SELECT w.available_account_id FROM wallet w WHERE w.held_account_id = b.account_id)
               END, b.account_id) AS carry_account
          FROM bal b
    )
    SELECT s.account_id, s.account_type, s.currency_code, s.net,   -- bakiyeyi oluşturan yöndeki girişler: varlıkta borç, yükümlülükte alacak
           sum(v.amt * r.rate) / NULLIF(sum(v.amt) FILTER (WHERE r.rate IS NOT NULL), 0)
      FROM src s LEFT JOIN moves m ON m.account_id = s.carry_account
      LEFT JOIN rates r ON r.base_currency = m.currency_code AND r.n = m.n
     CROSS JOIN LATERAL (SELECT CASE WHEN s.net > 0 THEN m.debit ELSE m.credit END AS amt) v
     GROUP BY 1, 2, 3, 4
$$;
