-- =====================================================================
-- 735 · Beyan tutarı, alış kuru yayımlanmayan para çiftlerinde de yazılır (FR-26)
--   · USD → RON, KZT, BRL, MXN için alış kuru değil, merkez bankasının referans kuru ya da çapraz kur kaydı vardır. Güncel kur
--     bulunamayınca kullanılan "bilinen son kur" yalnız alış kuruna bakıyor, bu çiftlerde beyan tutarı boş kalıyordu.
--     715'ten önce yapılmış ödemelerin bir bölümünde de bu yüzden boştu; onlar burada doldurulur.
-- =====================================================================
SET search_path = magfi, public;

-- Verilen andaki kur: önce alış kuru (fn_fx_rate_at), o çiftin alış kuru hiç yoksa referans kuru
CREATE FUNCTION fn_fx_rate_known(p_base CHAR(3), p_quote CHAR(3), p_at TIMESTAMPTZ, OUT rate_id BIGINT, OUT rate NUMERIC)
LANGUAGE plpgsql STABLE SET search_path = magfi, public AS $$
BEGIN
    SELECT k.rate_id, k.rate INTO rate_id, rate FROM fn_fx_rate_at(p_base, p_quote, p_at) k;
    IF rate IS NULL THEN
        SELECT f.fx_rate_id, f.rate INTO rate_id, rate FROM fx_rate f
         WHERE f.base_currency = p_base AND f.quote_currency = p_quote AND f.rate_type = 'REFERENCE' AND f.review_status = 'ACCEPTED'
         ORDER BY (f.valid_from <= p_at) DESC, CASE WHEN f.valid_from <= p_at THEN f.valid_from END DESC NULLS LAST, f.valid_from
         LIMIT 1;
    END IF;
END $$;
REVOKE EXECUTE ON FUNCTION fn_fx_rate_known(CHAR, CHAR, TIMESTAMPTZ) FROM PUBLIC;   -- yalnız tetikleyici kullanır (720)

CREATE OR REPLACE FUNCTION fn_transaction_reporting() RETURNS TRIGGER
LANGUAGE plpgsql SET search_path = magfi, public AS $$
DECLARE v_country BIGINT; v_cur CHAR(3); x RECORD; r RECORD;
BEGIN
    v_country := COALESCE(fn_country_of(NEW.place_of_supply_id),
        (SELECT registration_country_id FROM legal_entity WHERE legal_entity_id = COALESCE(NEW.billing_entity_id, NEW.payout_entity_id, fn_default_entity())));
    SELECT reporting_currency INTO v_cur FROM jurisdiction WHERE jurisdiction_id = v_country;
    IF v_cur IS NULL THEN RETURN NEW; END IF;
    IF NEW.currency_code = v_cur THEN
        NEW.reporting_amount := NEW.amount; NEW.reporting_currency_code := v_cur;
        IF NEW.amount_local IS NULL AND NEW.transaction_type NOT IN ('PAYOUT','WITHDRAWAL') THEN
            NEW.amount_local := NEW.amount; NEW.local_currency_code := v_cur;
        END IF;
        RETURN NEW;
    END IF;
    SELECT * INTO x FROM fn_fx_pick(NEW.currency_code, v_cur, v_country, 'TAX_REPORTING', NEW.occurred_at);
    IF x.rate IS NOT NULL AND x.pivot IS NOT NULL AND NEW.occurred_at = now() THEN   -- çapraz kur da kayda bağlanır
        SELECT * INTO r FROM fn_fx_rate(NEW.currency_code, v_cur, v_country, 'TAX_REPORTING');
    ELSIF x.rate IS NOT NULL AND x.pivot IS NULL THEN
        SELECT x.rate_id AS rate_id, x.rate AS rate INTO r;
    ELSE   -- güncel kur yok: işlem bu yüzden durmaz (NFR-10), bilinen son kurla yazılır
        SELECT * INTO r FROM fn_fx_rate_known(NEW.currency_code, v_cur, NEW.occurred_at);
    END IF;
    IF r.rate IS NULL THEN RETURN NEW; END IF;
    NEW.reporting_amount := fn_round_money(NEW.amount * r.rate, v_cur, v_country);
    NEW.reporting_currency_code := v_cur;
    NEW.reporting_fx_rate_id := r.rate_id;
    IF NEW.amount_local IS NULL AND NEW.transaction_type NOT IN ('PAYOUT','WITHDRAWAL') THEN
        NEW.amount_local := NEW.reporting_amount; NEW.local_currency_code := v_cur; NEW.fx_rate_id := r.rate_id;
    END IF;
    RETURN NEW;
END $$;

-- Önceki işlemler: 715'in alış kuru olmadığı için boş bıraktıkları
UPDATE financial_transaction f SET reporting_amount = fn_round_money(f.amount * r.rate, c.cur, c.country),
       reporting_currency_code = c.cur, reporting_fx_rate_id = r.rate_id
  FROM (SELECT t.transaction_id, t.occurred_at, j.jurisdiction_id AS country, j.reporting_currency AS cur, t.currency_code AS base
          FROM financial_transaction t
          JOIN jurisdiction j ON j.jurisdiction_id = COALESCE(fn_country_of(t.place_of_supply_id),
               (SELECT registration_country_id FROM legal_entity WHERE legal_entity_id = COALESCE(t.billing_entity_id, t.payout_entity_id, fn_default_entity())))
         WHERE t.reporting_amount IS NULL) c
 CROSS JOIN LATERAL fn_fx_rate_known(c.base, c.cur, c.occurred_at) r
 WHERE f.transaction_id = c.transaction_id AND f.occurred_at = c.occurred_at AND r.rate IS NOT NULL;
UPDATE financial_transaction SET amount_local = reporting_amount, local_currency_code = reporting_currency_code, fx_rate_id = reporting_fx_rate_id
 WHERE amount_local IS NULL AND reporting_amount IS NOT NULL AND transaction_type NOT IN ('PAYOUT','WITHDRAWAL');
