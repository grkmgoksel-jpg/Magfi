-- =====================================================================
-- 815 · FR-35, S6: hesabın çekim toplamı doğrudan kuru olmayan para birimlerinde de ölçülür
--   710 başka cüzdandaki çekimi yalnız iki para birimi arasında geçerli bir işlem kuru varsa çeviriyordu. S6'daki gibi kurlar dolar
--   karşılığı olarak girildiğinde (BRL → KZT kuru yok) ikinci çekimden sonra eşiğin altında da belge isteniyordu.
--   Artık bilinen son kur, onun tersi ve USD, TRY ya da EUR üzerinden çapraz kur da kullanılır; hiçbiri yoksa yine belge istenir.
--   Kimlik ekranı da aynı toplamı gösterir (fn_kyc_used).
-- =====================================================================
SET search_path = magfi, public;

-- Para bu kurla çevrilmez, yalnız eşikle karşılaştırılır; bu yüzden kur kaydı oluşturulmaz.
CREATE FUNCTION fn_kyc_rate(p_base CHAR(3), p_quote CHAR(3), p_country BIGINT, p_cross BOOLEAN DEFAULT TRUE) RETURNS NUMERIC
LANGUAGE plpgsql STABLE SET search_path = magfi, public AS $$
DECLARE v_rate NUMERIC; v TEXT;
BEGIN
    IF p_base = p_quote THEN RETURN 1; END IF;
    v_rate := COALESCE((fn_fx_pick(p_base, p_quote, p_country, 'TRANSACTION', now())).rate, (fn_fx_rate_known(p_base, p_quote, now())).rate,
                       1 / (fn_fx_rate_known(p_quote, p_base, now())).rate);
    IF v_rate IS NULL AND p_cross THEN
        FOREACH v IN ARRAY ARRAY['USD','TRY','EUR'] LOOP
            CONTINUE WHEN v IN (p_base, p_quote);
            v_rate := fn_kyc_rate(p_base, v::CHAR(3), p_country, FALSE) * fn_kyc_rate(v::CHAR(3), p_quote, p_country, FALSE);
            EXIT WHEN v_rate IS NOT NULL;
        END LOOP;
    END IF;
    RETURN v_rate;
END $$;

-- Hesabın penceredeki bütün çekimleri, verilen cüzdanın para biriminde; bir kur bile bulunamazsa boş
CREATE FUNCTION fn_kyc_used(p_wallet BIGINT, p_window_days INT) RETURNS NUMERIC
LANGUAGE plpgsql STABLE SET search_path = magfi, public AS $$
DECLARE w RECORD; x RECORD; v_rate NUMERIC; v_sum NUMERIC := 0;
BEGIN
    SELECT k.currency_code, k.crm_account_id, c.country_id INTO w FROM wallet k JOIN crm_account c USING (crm_account_id) WHERE k.wallet_id = p_wallet;
    FOR x IN SELECT k.currency_code, array_agg(d.amount) AS amounts FROM withdrawal d JOIN wallet k USING (wallet_id)
              WHERE k.crm_account_id = w.crm_account_id AND d.status NOT IN ('CANCELLED','FAILED')
                AND d.created_at > now() - make_interval(days => p_window_days) GROUP BY k.currency_code LOOP
        v_rate := fn_kyc_rate(x.currency_code, w.currency_code, w.country_id);
        IF v_rate IS NULL THEN RETURN NULL; END IF;
        v_sum := v_sum + (SELECT sum(fn_round_money(a * v_rate, w.currency_code)) FROM unnest(x.amounts) a);   -- S6: her bacak ayrı yuvarlanır
    END LOOP;
    RETURN v_sum;
END $$;
REVOKE ALL ON FUNCTION fn_kyc_rate(CHAR, CHAR, BIGINT, BOOLEAN), fn_kyc_used(BIGINT, INT) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION fn_kyc_rate(CHAR, CHAR, BIGINT, BOOLEAN), fn_kyc_used(BIGINT, INT), fn_fx_rate_known(CHAR, CHAR, TIMESTAMPTZ) TO magfi_app;

CREATE OR REPLACE FUNCTION fn_kyc_required(p_wallet BIGINT, p_amount NUMERIC) RETURNS BOOLEAN
LANGUAGE plpgsql STABLE SET search_path = magfi, public AS $$
DECLARE v_limit RECORD;
BEGIN
    IF (SELECT c.kyc_status FROM wallet w JOIN crm_account c USING (crm_account_id) WHERE w.wallet_id = p_wallet) = 'VERIFIED' THEN RETURN FALSE; END IF;
    SELECT * INTO v_limit FROM fn_kyc_threshold(p_wallet);   -- bu cüzdanın para biriminde
    RETURN COALESCE(fn_kyc_used(p_wallet, v_limit.window_days) + p_amount > v_limit.amount, TRUE);   -- kur yoksa ihtiyatlı davran: belge iste
END $$;

-- Eşik de aynı kurla çevrilir: iki taraf farklı kurla karşılaştırılmaz, ekranı açmak kur kaydı yazmaz
DO $do$
DECLARE v_def TEXT := replace(pg_get_functiondef('fn_kyc_threshold'::regproc), chr(13), '');
        a TEXT := $a$        BEGIN
            SELECT fn_round_money(amount * r.rate, v_w.currency_code) INTO amount FROM fn_fx_rate(v_cur, v_w.currency_code) r;
        EXCEPTION WHEN OTHERS THEN amount := 0;   -- kur yoksa ihtiyatlı davran: belge iste
        END;$a$;
BEGIN
    a := replace(a, chr(13), '');
    IF (length(v_def) - length(replace(v_def, a, ''))) / length(a) <> 1 THEN RAISE EXCEPTION '815: fn_kyc_threshold beklenen biçimde değil'; END IF;
    EXECUTE replace(v_def, a, '        amount := fn_round_money(amount * fn_kyc_rate(v_cur, v_w.currency_code, v_w.country_id), v_w.currency_code);   -- kur yoksa 0: belge istenir');
END $do$;
