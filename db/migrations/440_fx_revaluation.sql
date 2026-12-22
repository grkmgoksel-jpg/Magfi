-- =====================================================================
-- 440 · Dönem sonu kur değerlemesi (FR-20, S11, DR-13)
--   · Tüzel kişiliğin fonksiyonel para birimi dışındaki parasal hesapları (cüzdan, emanet, nakit/PSP, vergi, şirketler
--     arası alacak-borç) dönem sonu bakiyesiyle, kapanış kurundan yeniden değerlenir:
--         fark = (borç − alacak bakiyesi) × (kapanış kuru − taşıma kuru)
--     Varlıkta bakiye artı, yükümlülükte eksidir; kur artınca varlık kâr, yükümlülük zarar yazar. Farklar mahsup
--     EDİLMEZ: her hesap türü ve para birimi ayrı satırdır.
--         kâr: B FX_REVALUATION / A FX_GAIN_LOSS      zarar: B FX_GAIN_LOSS / A FX_REVALUATION
--   · Fark gerçekleşmemiştir: fx_ledger'a kind = 'UNREALIZED' yazılır, izleyen dönemin ilk günü ters kayıtla geri alınır.
--     Bu yüzden her dönem özgün taşıma kurundan değerlenir, farklar üst üste binmez; ödeme anındaki gerçekleşen
--     fark (370) da aynı taşıma kurunu kullanır ve iki kez sayılmaz.
--   · Taşıma kuru 370'teki gibi, hesaba giren tutarların ağırlıklı ortalama kurudur; emanet ve bloke bakiye, paranın geldiği
--     cüzdanın kurunu taşır.
--   · FX_CLEARING değerlenmez: parasal kalem değil, dönüşümün karşı bacağıdır (raporu: v_fx_difference).
--   · Değerleme fn_close_period içinde, dönem kapanmadan hemen önce ve aynı işlemde (transaction) çalışır: kapanış kuru yoksa
--     dönem de kapanmaz. Aynı dönem ikinci kez değerlenmez (MG056).
-- =====================================================================
SET search_path = magfi, public;

INSERT INTO error_code (sqlstate, name, category, http_status, is_retryable, message_tr, message_en) VALUES
 ('MG056','PERIOD_ALREADY_REVALUED','BUSINESS',409,FALSE,
  'Bu dönemin kur değerlemesi zaten yapılmış.', 'This period has already been revalued.'),
 ('MG057','CLOSING_RATE_MISSING','BUSINESS',422,FALSE,
  'Dönem sonu için kapanış kuru bulunamadı; kurlar yüklenmeden dönem kapatılamaz.',
  'No closing rate was found for the period end; the period cannot be closed until the rates are loaded.');

-- Farkın hangi tür hesaptan geldiği (varlık ve yükümlülük ayrı satır)
ALTER TABLE fx_ledger ADD COLUMN position_type TEXT;
ALTER TABLE fx_ledger ADD CONSTRAINT fx_ledger_unrealized_position CHECK (kind <> 'UNREALIZED' OR position_type IS NOT NULL);

CREATE TABLE fx_revaluation (
    accounting_period_id BIGINT      PRIMARY KEY REFERENCES accounting_period(accounting_period_id),   -- dönem başına bir kez
    journal_entry_id     BIGINT      NOT NULL UNIQUE REFERENCES journal_entry(journal_entry_id),
    reversal_entry_id    BIGINT      NOT NULL UNIQUE REFERENCES journal_entry(journal_entry_id),
    created_by           BIGINT      NOT NULL REFERENCES crm_account(crm_account_id),
    created_at           TIMESTAMPTZ NOT NULL DEFAULT now()
);
CREATE TRIGGER fx_revaluation_append_only BEFORE UPDATE OR DELETE ON fx_revaluation
    FOR EACH ROW EXECUTE FUNCTION fn_append_only();

-- 370'teki tanım aynen; ters kayda position_type da taşınır
CREATE OR REPLACE FUNCTION fn_fx_ledger_reverse() RETURNS trigger LANGUAGE plpgsql SET search_path = magfi, public AS $$
BEGIN
    INSERT INTO fx_ledger (legal_entity_id, journal_entry_id, period_month, kind, functional_currency, amount, fx_rate_id,
                           source_currency, source_amount, carrying_rate, settlement_rate, reverses_fx_ledger_id, position_type)
    SELECT f.legal_entity_id, NEW.journal_entry_id, date_trunc('month', NEW.entry_date)::DATE, f.kind, f.functional_currency,
           -f.amount, f.fx_rate_id, f.source_currency, -f.source_amount, f.carrying_rate, f.settlement_rate, f.fx_ledger_id, f.position_type
      FROM fx_ledger f WHERE f.journal_entry_id = NEW.reverses_entry_id AND f.reverses_fx_ledger_id IS NULL;
    RETURN NULL;
END $$;

-- Kapanış kuru: p_before'dan önceki en son kabul edilmiş kur. Kaynağın kendi kuru yedek kura, CLOSING türü BUY'a tercih edilir.
-- Bayram tatilleri için en çok 10 gün geriye bakılır; daha eskisi kapanış kuru sayılmaz.
CREATE FUNCTION fn_fx_closing_rate(p_base CHAR(3), p_quote CHAR(3), p_before TIMESTAMPTZ, OUT rate_id BIGINT, OUT rate NUMERIC)
LANGUAGE sql STABLE SET search_path = magfi, public AS $$
    SELECT f.fx_rate_id, f.rate FROM fx_rate f
     WHERE f.base_currency = p_base AND f.quote_currency = p_quote AND f.rate_type IN ('CLOSING','BUY')
       AND f.review_status = 'ACCEPTED' AND f.valid_from < p_before AND f.valid_from >= p_before - INTERVAL '10 days'
     ORDER BY f.is_fallback, f.valid_from DESC, (f.rate_type = 'CLOSING') DESC LIMIT 1
$$;

-- Dönem sonundaki parasal yabancı para bakiyeleri: net = borç − alacak (varlık +, yükümlülük −) ve taşıma kuru
CREATE FUNCTION fn_fx_positions(p_entity BIGINT, p_end DATE)
RETURNS TABLE (account_id BIGINT, account_type TEXT, currency_code CHAR(3), net NUMERIC, carrying_rate NUMERIC)
LANGUAGE sql STABLE SET search_path = magfi, public AS $$
    WITH bal AS (
        SELECT a.account_id, a.account_type, a.currency_code, le.functional_currency AS fc, sum(l.debit - l.credit) AS net
          FROM ledger_line l JOIN journal_entry je USING (journal_entry_id) JOIN account a USING (account_id)
          JOIN legal_entity le ON le.legal_entity_id = je.legal_entity_id
         WHERE je.legal_entity_id = p_entity AND je.entry_date < p_end AND a.currency_code <> le.functional_currency
           AND a.account_type IN ('WALLET_AVAILABLE','WALLET_HELD','WALLET_RECEIVABLE','ESCROW','CASH','PSP_CLEARING',
                                  'TAX_PAYABLE','TAX_RECEIVABLE','INTERCOMPANY_RECEIVABLE','INTERCOMPANY_PAYABLE')
         GROUP BY 1, 2, 3, 4 HAVING sum(l.debit - l.credit) <> 0
    ), src AS (   -- taşıma kurunun okunacağı hesap: emanet → reklamverenin cüzdanı, bloke → aynı cüzdanın kullanılabilir hesabı
        SELECT b.*, COALESCE(CASE b.account_type
                   WHEN 'ESCROW' THEN (SELECT w.available_account_id FROM escrow_account e JOIN campaign c USING (campaign_id)
                                         JOIN wallet w ON w.crm_account_id = c.advertiser_id AND w.currency_code = e.currency_code
                                        WHERE e.account_id = b.account_id)
                   WHEN 'WALLET_HELD' THEN (SELECT w.available_account_id FROM wallet w WHERE w.held_account_id = b.account_id)
               END, b.account_id) AS carry_account
          FROM bal b
    )
    SELECT s.account_id, s.account_type, s.currency_code, s.net, c.rate
      FROM src s LEFT JOIN LATERAL (   -- bakiyeyi oluşturan yöndeki girişler: varlıkta borç, yükümlülükte alacak
           SELECT sum(x.amt * r.rate) / sum(x.amt) AS rate
             FROM (SELECT CASE WHEN s.net > 0 THEN l.debit ELSE l.credit END AS amt, l.posted_at
                     FROM ledger_line l JOIN journal_entry je USING (journal_entry_id)
                    WHERE l.account_id = s.carry_account AND je.legal_entity_id = p_entity AND je.entry_date < p_end) x
             CROSS JOIN LATERAL fn_fx_rate_at(s.currency_code, s.fc, x.posted_at) r
            WHERE x.amt > 0 AND r.rate IS NOT NULL) c ON TRUE
$$;

-- Dönemi değerler; değerleme kaydının numarasını döndürür (değerlenecek fark yoksa NULL, kayıt yazılmaz)
CREATE FUNCTION fn_fx_revalue(p_period BIGINT, p_actor BIGINT) RETURNS BIGINT LANGUAGE plpgsql
SET search_path = magfi, public AS $$
DECLARE p RECORD; v_fc CHAR(3); v_end DATE; v_before TIMESTAMPTZ; v_now TIMESTAMPTZ := now(); g RECORD; r RECORD;
        v_diff NUMERIC; v_je BIGINT; v_rev BIGINT; v_label TEXT;
BEGIN
    IF NOT fn_is_finance(p_actor) THEN RAISE EXCEPTION 'Kur değerlemesi yetkisi yok' USING ERRCODE = '42501'; END IF;
    SELECT * INTO p FROM accounting_period WHERE accounting_period_id = p_period AND period_type = 'ACCOUNTING' FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'Muhasebe dönemi bulunamadı: %', p_period USING ERRCODE = 'P0002'; END IF;
    IF EXISTS (SELECT 1 FROM fx_revaluation WHERE accounting_period_id = p_period) THEN
        RAISE EXCEPTION 'Dönem zaten değerlenmiş: %', p_period USING ERRCODE = 'MG056';
    END IF;
    v_end := upper(p.period);   -- izleyen dönemin ilk günü
    IF v_end IS NULL OR v_end > fn_entity_today(p.legal_entity_id) THEN
        RAISE EXCEPTION 'Dönem henüz bitmedi: %', p.period USING ERRCODE = '22023';
    END IF;
    SELECT le.functional_currency, v_end::TIMESTAMP AT TIME ZONE j.time_zone INTO v_fc, v_before
      FROM legal_entity le JOIN jurisdiction j ON j.jurisdiction_id = le.registration_country_id
     WHERE le.legal_entity_id = p.legal_entity_id;
    v_label := to_char(v_end - 1, 'YYYY-MM');

    FOR g IN SELECT x.account_type, x.currency_code, sum(x.net) AS net, sum(x.net * x.carrying_rate) AS carried,
                    bool_or(x.carrying_rate IS NULL) AS no_rate
               FROM fn_fx_positions(p.legal_entity_id, v_end) x GROUP BY 1, 2 ORDER BY 2, 1 LOOP
        SELECT * INTO r FROM fn_fx_closing_rate(g.currency_code, v_fc, v_before);
        IF r.rate IS NULL OR g.no_rate THEN
            RAISE EXCEPTION 'Kapanış ya da taşıma kuru yok: %/%, dönem %', g.currency_code, v_fc, v_label USING ERRCODE = 'MG057';
        END IF;
        v_diff := fn_round_money(g.net * r.rate - g.carried, v_fc);
        CONTINUE WHEN v_diff = 0;
        IF v_je IS NULL THEN
            INSERT INTO journal_entry (legal_entity_id, entry_date, posted_at, entry_type, description, created_by)
            VALUES (p.legal_entity_id, v_end - 1, v_now, 'FX_REVALUATION', format('Dönem sonu kur değerlemesi %s', v_label), p_actor)
            RETURNING journal_entry_id INTO v_je;
        END IF;
        PERFORM fn_line(v_je, fn_sys_account(CASE WHEN v_diff > 0 THEN 'FX_REVALUATION' ELSE 'FX_GAIN_LOSS' END, v_fc), v_fc, abs(v_diff), 0, v_now, r.rate_id);
        PERFORM fn_line(v_je, fn_sys_account(CASE WHEN v_diff > 0 THEN 'FX_GAIN_LOSS' ELSE 'FX_REVALUATION' END, v_fc), v_fc, 0, abs(v_diff), v_now, r.rate_id);
        INSERT INTO fx_ledger (legal_entity_id, journal_entry_id, period_month, kind, functional_currency, amount, fx_rate_id,
                               source_currency, source_amount, carrying_rate, settlement_rate, position_type)
        VALUES (p.legal_entity_id, v_je, date_trunc('month', v_end - 1)::DATE, 'UNREALIZED', v_fc, v_diff, r.rate_id,
                g.currency_code, g.net, CASE WHEN g.net <> 0 THEN round(g.carried / g.net, 10) END, r.rate, g.account_type);
    END LOOP;
    IF v_je IS NULL THEN RETURN NULL; END IF;

    -- İzleyen dönemin ilk günü ters kayıt; fx_ledger'ın eksi satırlarını journal_entry_fx_ledger_reverse tetikleyicisi yazar
    INSERT INTO journal_entry (legal_entity_id, entry_date, posted_at, entry_type, description, reverses_entry_id, created_by)
    VALUES (p.legal_entity_id, v_end, v_now, 'REVERSAL', format('Kur değerlemesi tersi %s (#%s)', v_label, v_je), v_je, p_actor)
    RETURNING journal_entry_id INTO v_rev;
    INSERT INTO ledger_line (posted_at, journal_entry_id, line_no, account_id, currency_code, debit, credit, fx_rate_id)
    SELECT v_now, v_rev, line_no, account_id, currency_code, credit, debit, fx_rate_id FROM ledger_line WHERE journal_entry_id = v_je;
    INSERT INTO fx_revaluation (accounting_period_id, journal_entry_id, reversal_entry_id, created_by) VALUES (p_period, v_je, v_rev, p_actor);
    RETURN v_je;
END $$;

-- 080'deki tanım; kapanmadan önce kur değerlemesi eklendi. Bitmemiş dönem değerlenmez; yeniden açılıp kapatılan dönemde
-- ilk değerleme geçerli kalır.
CREATE OR REPLACE FUNCTION fn_close_period(p_period_id BIGINT, p_actor BIGINT) RETURNS VOID LANGUAGE plpgsql
SET search_path = magfi, public AS $$
BEGIN
    PERFORM set_config('magfi.actor_id', p_actor::text, true);
    IF EXISTS (SELECT 1 FROM accounting_period p WHERE p.accounting_period_id = p_period_id AND p.status = 'OPEN'
                  AND p.period_type = 'ACCOUNTING' AND upper(p.period) <= fn_entity_today(p.legal_entity_id))
       AND NOT EXISTS (SELECT 1 FROM fx_revaluation WHERE accounting_period_id = p_period_id) THEN
        PERFORM fn_fx_revalue(p_period_id, p_actor);
    END IF;
    UPDATE accounting_period SET status = 'CLOSED', closed_by = p_actor, closed_at = now()
     WHERE accounting_period_id = p_period_id AND status = 'OPEN';
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Açık dönem bulunamadı: %', p_period_id USING ERRCODE = 'P0002';
    END IF;
END $$;

-- Dönem başına değerleme sonucu (Finans → Dönemler)
CREATE VIEW v_fx_revaluation AS
SELECT v.accounting_period_id, v.journal_entry_id, v.reversal_entry_id, f.functional_currency,
       COALESCE(sum(f.amount) FILTER (WHERE f.amount > 0), 0) AS gain, COALESCE(sum(f.amount) FILTER (WHERE f.amount < 0), 0) AS loss,
       sum(f.amount) AS net
  FROM fx_revaluation v JOIN fx_ledger f USING (journal_entry_id)
 GROUP BY 1, 2, 3, 4;

GRANT SELECT ON fx_revaluation, v_fx_revaluation TO magfi_app, magfi_auditor, magfi_reporting;
GRANT INSERT ON fx_revaluation TO magfi_app;
GRANT EXECUTE ON FUNCTION fn_fx_closing_rate(CHAR, CHAR, TIMESTAMPTZ), fn_fx_positions(BIGINT, DATE), fn_fx_revalue(BIGINT, BIGINT) TO magfi_app;
