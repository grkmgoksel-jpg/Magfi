-- =====================================================================
-- 220 · Piyasa kuru ve yedek kaynak (FR-17)
--   Ana kaynak TCMB'dir (BUY/SELL). Frankfurter API'nin kurları saatlik çekilir, X/TRY olarak REFERENCE türüyle yazılır:
--   Kurlar sayfasında karşılaştırma için gösterilir ve TCMB kurunun süresi dolduğunda ödemelerde yedek olarak kullanılır.
-- =====================================================================
SET search_path = magfi, public;

INSERT INTO fx_provider (provider_code, name, provider_type, endpoint_url)
VALUES ('FRANKFURTER', 'Frankfurter API (piyasa kuru, yedek)', 'COMMERCIAL', 'https://api.frankfurter.dev/v2/rates')
ON CONFLICT (provider_code) DO NOTHING;

-- Gövde 110 ile aynı; yalnız güncel TCMB kuru bulunamadığında hata vermeden önce yedek kaynağa bakılır.
CREATE OR REPLACE FUNCTION fn_fx_rate(p_base CHAR(3), p_quote CHAR(3), OUT rate_id BIGINT, OUT rate NUMERIC)
LANGUAGE plpgsql SET search_path = magfi, public AS $$
DECLARE v_age INTERVAL; r1 RECORD; r2 RECORD; v_internal BIGINT; v_backup BOOLEAN := FALSE;
BEGIN
    SELECT COALESCE(min(a.max_rate_age), INTERVAL '72 hours') INTO v_age
      FROM fx_source_assignment a JOIN jurisdiction j USING (jurisdiction_id)
     WHERE j.iso_country_code = 'TR' AND a.purpose = 'TRANSACTION' AND a.valid_period @> current_date;
    -- TRY bacakları: X/TRY
    SELECT f.fx_rate_id, f.rate INTO r1 FROM fx_rate f
     WHERE f.base_currency = p_base AND f.quote_currency = p_quote AND f.rate_type = 'BUY'
       AND f.review_status = 'ACCEPTED' AND f.valid_from > now() - v_age ORDER BY f.valid_from DESC LIMIT 1;
    IF FOUND THEN rate_id := r1.fx_rate_id; rate := r1.rate; RETURN; END IF;
    SELECT f.fx_rate_id, f.rate INTO r1 FROM fx_rate f
     WHERE f.base_currency = p_quote AND f.quote_currency = p_base AND f.rate_type = 'SELL'
       AND f.review_status = 'ACCEPTED' AND f.valid_from > now() - v_age ORDER BY f.valid_from DESC LIMIT 1;
    IF FOUND THEN rate_id := r1.fx_rate_id; rate := round(1 / r1.rate, 10); RETURN; END IF;
    -- çapraz: base/TRY ÷ quote/TRY
    SELECT f.fx_rate_id, f.rate INTO r1 FROM fx_rate f
     WHERE f.base_currency = p_base AND f.quote_currency = 'TRY' AND f.rate_type = 'BUY'
       AND f.review_status = 'ACCEPTED' AND f.valid_from > now() - v_age ORDER BY f.valid_from DESC LIMIT 1;
    SELECT f.fx_rate_id, f.rate INTO r2 FROM fx_rate f
     WHERE f.base_currency = p_quote AND f.quote_currency = 'TRY' AND f.rate_type = 'SELL'
       AND f.review_status = 'ACCEPTED' AND f.valid_from > now() - v_age ORDER BY f.valid_from DESC LIMIT 1;
    -- FR-17 yedek: iki bacak da piyasa kurundan alınır (kaynaklar karıştırılmaz), en fazla 24 saatlik
    IF r1.fx_rate_id IS NULL OR r2.fx_rate_id IS NULL THEN
        v_backup := TRUE;
        SELECT f.fx_rate_id, f.rate INTO r1 FROM fx_rate f JOIN fx_provider p USING (fx_provider_id)
         WHERE p.provider_code = 'FRANKFURTER' AND f.base_currency = p_base AND f.quote_currency = 'TRY' AND f.rate_type = 'REFERENCE'
           AND f.review_status = 'ACCEPTED' AND f.valid_from > now() - INTERVAL '24 hours' ORDER BY f.valid_from DESC LIMIT 1;
        SELECT f.fx_rate_id, f.rate INTO r2 FROM fx_rate f JOIN fx_provider p USING (fx_provider_id)
         WHERE p.provider_code = 'FRANKFURTER' AND f.base_currency = p_quote AND f.quote_currency = 'TRY' AND f.rate_type = 'REFERENCE'
           AND f.review_status = 'ACCEPTED' AND f.valid_from > now() - INTERVAL '24 hours' ORDER BY f.valid_from DESC LIMIT 1;
        IF p_quote = 'TRY' AND r1.fx_rate_id IS NOT NULL THEN rate_id := r1.fx_rate_id; rate := r1.rate; RETURN; END IF;
        IF p_base = 'TRY' AND r2.fx_rate_id IS NOT NULL THEN rate_id := r2.fx_rate_id; rate := round(1 / r2.rate, 10); RETURN; END IF;
    END IF;
    IF r1.fx_rate_id IS NULL OR r2.fx_rate_id IS NULL THEN
        RAISE EXCEPTION 'Güncel kur yok: % → %', p_base, p_quote USING ERRCODE = 'MG007',
            HINT = 'Finans panelinden kurları güncelleyin.';
    END IF;
    rate := round(r1.rate / r2.rate, 10);
    SELECT fx_provider_id INTO v_internal FROM fx_provider WHERE provider_code = 'INTERNAL';
    INSERT INTO fx_rate (base_currency, quote_currency, rate, rate_type, fx_provider_id, valid_from, is_fallback)
    VALUES (p_base, p_quote, rate, 'REFERENCE', v_internal, now(), v_backup)
    ON CONFLICT (fx_provider_id, base_currency, quote_currency, rate_type, valid_from) DO NOTHING
    RETURNING fx_rate_id INTO rate_id;
END $$;
