-- FR-15, FR-16, FR-17 (S6, S24): kur kaynağı atama tablosundan seçilir; çapraz kurun ara para birimi ve bacakları saklanır.
--   · Kaynak sırası fx_source_assignment'tadır: işlemin ülkesi ve kullanım amacı (TRANSACTION, PERIOD_END, TAX_REPORTING) için
--     öncelik sırası. Ülkenin kaynaklarında güncel kur yoksa varsayılan tüzel kişiliğin ülkesindeki atamalara geçilir.
--   · Atanmamış sağlayıcının kuru kullanılmaz. Son çare, eskisi gibi en fazla 24 saatlik piyasa kurudur (FRANKFURTER) ve işaretlenir.
SET search_path = magfi, public;

INSERT INTO error_code (sqlstate, name, category, http_status, is_retryable, message_tr, message_en) VALUES
 ('MG077','FX_SOURCE_INVALID','VALIDATION',400,FALSE,
  'Kur kaynağı ataması geçersiz: sağlayıcı, öncelik (1-9), yaş sınırı (1-240 saat) ve bugünden önce olmayan başlangıç gerekir.',
  'The rate source assignment is invalid.');

ALTER TABLE fx_rate
    ADD COLUMN pivot_currency    CHAR(3) REFERENCES currency,
    ADD COLUMN base_leg_rate_id  BIGINT  REFERENCES fx_rate,
    ADD COLUMN quote_leg_rate_id BIGINT  REFERENCES fx_rate,
    ADD CONSTRAINT fx_rate_cross CHECK (num_nulls(pivot_currency, base_leg_rate_id, quote_leg_rate_id) IN (0, 3));
COMMENT ON COLUMN fx_rate.pivot_currency IS 'Çapraz kurda ara para birimi (FR-15); kur = base_leg ÷ quote_leg';

-- ---------------------------------------------------------------------
-- 1. Kaynak sırası ve kur seçimi (yazma yapmaz)
-- ---------------------------------------------------------------------
CREATE FUNCTION fn_fx_sources(p_country BIGINT, p_purpose TEXT, p_on DATE)
RETURNS TABLE (fx_provider_id BIGINT, source_rank INT, max_rate_age INTERVAL)
LANGUAGE sql STABLE SET search_path = magfi, public AS $$
    SELECT DISTINCT ON (a.fx_provider_id) a.fx_provider_id, a.priority + c.tier, a.max_rate_age
      FROM (SELECT p_country AS country_id, 0 AS tier
            UNION ALL SELECT registration_country_id, 1000 FROM legal_entity WHERE legal_entity_id = fn_default_entity()
            UNION ALL SELECT jurisdiction_id, 1000 FROM jurisdiction   -- tüzel kişilik henüz yoksa
                       WHERE level = 'COUNTRY' AND iso_country_code = 'TR' AND fn_default_entity() IS NULL) c
      JOIN fx_source_assignment a ON a.jurisdiction_id = c.country_id AND a.purpose = p_purpose AND a.valid_period @> p_on
      JOIN fx_provider p ON p.fx_provider_id = a.fx_provider_id
     ORDER BY a.fx_provider_id, a.priority + c.tier
$$;

CREATE FUNCTION fn_fx_leg(p_base CHAR(3), p_quote CHAR(3), p_side TEXT, p_country BIGINT, p_purpose TEXT, p_at TIMESTAMPTZ,
                          OUT rate_id BIGINT, OUT rate NUMERIC, OUT source_rank INT)
LANGUAGE sql STABLE SET search_path = magfi, public AS $$
    SELECT f.fx_rate_id, f.rate, s.source_rank FROM fn_fx_sources(p_country, p_purpose, p_at::DATE) s JOIN fx_rate f USING (fx_provider_id)
     WHERE f.base_currency = p_base AND f.quote_currency = p_quote AND f.rate_type IN (p_side, 'REFERENCE') AND f.review_status = 'ACCEPTED'
       AND f.valid_from <= p_at AND f.valid_from > p_at - s.max_rate_age
     ORDER BY s.source_rank, f.valid_from DESC, (f.rate_type = p_side) DESC LIMIT 1
$$;

CREATE FUNCTION fn_fx_backup_leg(p_base CHAR(3), p_quote CHAR(3), p_at TIMESTAMPTZ, OUT rate_id BIGINT, OUT rate NUMERIC)
LANGUAGE sql STABLE SET search_path = magfi, public AS $$
    SELECT f.fx_rate_id, f.rate FROM fx_rate f JOIN fx_provider p USING (fx_provider_id)
     WHERE p.provider_code = 'FRANKFURTER' AND f.base_currency = p_base AND f.quote_currency = p_quote AND f.rate_type = 'REFERENCE'
       AND f.review_status = 'ACCEPTED' AND f.valid_from <= p_at AND f.valid_from > p_at - INTERVAL '24 hours'
     ORDER BY f.valid_from DESC LIMIT 1
$$;

-- Kur kaydı varsa rate_id dolar (ters kayıtta oran 1/kur). Çapraz kurda rate_id boş, bacaklar doludur. Kur yoksa rate boştur.
CREATE FUNCTION fn_fx_pick(p_base CHAR(3), p_quote CHAR(3), p_country BIGINT, p_purpose TEXT, p_at TIMESTAMPTZ,
    OUT rate NUMERIC, OUT rate_id BIGINT, OUT pivot CHAR(3), OUT base_leg BIGINT, OUT quote_leg BIGINT, OUT is_backup BOOLEAN)
LANGUAGE plpgsql STABLE SET search_path = magfi, public AS $$
DECLARE a RECORD; b RECORD; v TEXT;
BEGIN
    is_backup := FALSE;
    IF p_base = p_quote THEN rate := 1; RETURN; END IF;
    SELECT * INTO a FROM fn_fx_leg(p_base, p_quote, 'BUY', p_country, p_purpose, p_at);
    SELECT * INTO b FROM fn_fx_leg(p_quote, p_base, 'SELL', p_country, p_purpose, p_at);
    IF a.rate_id IS NOT NULL AND (b.rate_id IS NULL OR a.source_rank <= b.source_rank) THEN rate_id := a.rate_id; rate := a.rate; RETURN; END IF;
    IF b.rate_id IS NOT NULL THEN rate_id := b.rate_id; rate := round(1 / b.rate, 10); RETURN; END IF;
    FOREACH v IN ARRAY ARRAY['TRY','EUR','USD'] LOOP   -- çapraz: base/ara ÷ quote/ara
        CONTINUE WHEN v IN (p_base, p_quote);
        SELECT * INTO a FROM fn_fx_leg(p_base, v::CHAR(3), 'BUY', p_country, p_purpose, p_at);
        SELECT * INTO b FROM fn_fx_leg(p_quote, v::CHAR(3), 'SELL', p_country, p_purpose, p_at);
        IF a.rate_id IS NOT NULL AND b.rate_id IS NOT NULL THEN
            rate := round(a.rate / b.rate, 10); pivot := v; base_leg := a.rate_id; quote_leg := b.rate_id;
            RETURN;
        END IF;
    END LOOP;
    -- FR-17 yedek: iki bacak da piyasa kurundan (kaynaklar karıştırılmaz)
    is_backup := TRUE;
    IF p_quote = 'TRY' THEN
        SELECT x.rate_id, x.rate INTO rate_id, rate FROM fn_fx_backup_leg(p_base, 'TRY', p_at) x;
    ELSIF p_base = 'TRY' THEN
        SELECT x.rate_id, round(1 / x.rate, 10) INTO rate_id, rate FROM fn_fx_backup_leg(p_quote, 'TRY', p_at) x;
    ELSE
        SELECT * INTO a FROM fn_fx_backup_leg(p_base, 'TRY', p_at);
        SELECT * INTO b FROM fn_fx_backup_leg(p_quote, 'TRY', p_at);
        IF a.rate_id IS NOT NULL AND b.rate_id IS NOT NULL THEN
            rate := round(a.rate / b.rate, 10); pivot := 'TRY'; base_leg := a.rate_id; quote_leg := b.rate_id;
        END IF;
    END IF;
END $$;

-- ---------------------------------------------------------------------
-- 2. Dönüşümde kullanılan kur: çapraz kur kaydedilir, kayıt bacaklarını gösterir
-- ---------------------------------------------------------------------
DROP FUNCTION fn_fx_rate(CHAR, CHAR);
CREATE FUNCTION fn_fx_rate(p_base CHAR(3), p_quote CHAR(3), p_country BIGINT DEFAULT NULL, p_purpose TEXT DEFAULT 'TRANSACTION',
                           OUT rate_id BIGINT, OUT rate NUMERIC)
LANGUAGE plpgsql SET search_path = magfi, public AS $$
DECLARE x RECORD; v_internal BIGINT;
BEGIN
    SELECT * INTO x FROM fn_fx_pick(p_base, p_quote, p_country, p_purpose, now());
    IF x.rate IS NULL THEN
        RAISE EXCEPTION 'Güncel kur yok: % → %', p_base, p_quote USING ERRCODE = 'MG007',
            HINT = 'Finans panelinden kurları güncelleyin, kaynak atamalarını kontrol edin.';
    END IF;
    rate := x.rate; rate_id := x.rate_id;
    IF x.pivot IS NULL THEN RETURN; END IF;
    SELECT fx_provider_id INTO v_internal FROM fx_provider WHERE provider_code = 'INTERNAL';
    -- aynı işlemde aynı bacaklardan ikinci kez istenirse ilk kayıt kullanılır
    SELECT f.fx_rate_id INTO rate_id FROM fx_rate f
     WHERE f.fx_provider_id = v_internal AND f.base_currency = p_base AND f.quote_currency = p_quote AND f.valid_from >= now()
       AND f.base_leg_rate_id = x.base_leg AND f.quote_leg_rate_id = x.quote_leg LIMIT 1;
    IF rate_id IS NOT NULL THEN RETURN; END IF;
    INSERT INTO fx_rate (base_currency, quote_currency, rate, rate_type, fx_provider_id, valid_from, is_fallback, pivot_currency, base_leg_rate_id, quote_leg_rate_id)
    VALUES (p_base, p_quote, rate, 'REFERENCE', v_internal, now(), x.is_backup, x.pivot, x.base_leg, x.quote_leg)
    ON CONFLICT (fx_provider_id, base_currency, quote_currency, rate_type, valid_from) DO NOTHING
    RETURNING fx_rate_id INTO rate_id;
    IF rate_id IS NULL THEN   -- aynı anda başka ülkenin kaynağından hesaplanmış kur var
        INSERT INTO fx_rate (base_currency, quote_currency, rate, rate_type, fx_provider_id, valid_from, is_fallback, pivot_currency, base_leg_rate_id, quote_leg_rate_id)
        VALUES (p_base, p_quote, rate, 'REFERENCE', v_internal, clock_timestamp(), x.is_backup, x.pivot, x.base_leg, x.quote_leg)
        RETURNING fx_rate_id INTO rate_id;
    END IF;
END $$;

-- Dönem sonu kuru: PERIOD_END atamasının sırasıyla, dönem bitmeden önceki son kapanış (tatiller için en az 10 gün geriye bakılır)
DROP FUNCTION fn_fx_closing_rate(CHAR, CHAR, TIMESTAMPTZ);
CREATE FUNCTION fn_fx_closing_rate(p_base CHAR(3), p_quote CHAR(3), p_before TIMESTAMPTZ, p_country BIGINT DEFAULT NULL,
                                   OUT rate_id BIGINT, OUT rate NUMERIC)
LANGUAGE sql STABLE SET search_path = magfi, public AS $$
    SELECT f.fx_rate_id, f.rate FROM fn_fx_sources(p_country, 'PERIOD_END', (p_before - INTERVAL '1 second')::DATE) s JOIN fx_rate f USING (fx_provider_id)
     WHERE f.base_currency = p_base AND f.quote_currency = p_quote AND f.rate_type IN ('CLOSING','BUY') AND f.review_status = 'ACCEPTED'
       AND f.valid_from < p_before AND f.valid_from >= p_before - greatest(INTERVAL '10 days', s.max_rate_age)
     ORDER BY s.source_rank, f.valid_from DESC, (f.rate_type = 'CLOSING') DESC LIMIT 1
$$;

-- ---------------------------------------------------------------------
-- 3. Atamayı finans değiştirir; eski sürüm silinmez, başlangıç gününde kapanır. Sağlayıcı boşsa o sıra kapatılır.
-- ---------------------------------------------------------------------
CREATE FUNCTION fn_fx_source_set(p_country BIGINT, p_purpose TEXT, p_priority INT, p_provider BIGINT, p_max_hours INT, p_from DATE, p_actor BIGINT)
RETURNS BIGINT LANGUAGE plpgsql SECURITY DEFINER SET search_path = magfi, public AS $$
DECLARE v_id BIGINT; a fx_source_assignment; v_next DATE; v_dev NUMERIC;
BEGIN
    IF NOT fn_is_finance(p_actor) THEN RAISE EXCEPTION 'Kur kaynağı atama yetkisi yok' USING ERRCODE = '42501'; END IF;
    IF p_from IS NULL OR p_from < fn_entity_today(fn_default_entity()) OR p_priority IS NULL OR p_priority NOT BETWEEN 1 AND 9
       OR p_purpose IS NULL OR p_purpose NOT IN ('TRANSACTION','PERIOD_END','TAX_REPORTING')
       OR NOT EXISTS (SELECT 1 FROM jurisdiction WHERE jurisdiction_id = p_country AND level = 'COUNTRY')
       OR (p_provider IS NOT NULL AND (p_max_hours IS NULL OR p_max_hours NOT BETWEEN 1 AND 240
           OR NOT EXISTS (SELECT 1 FROM fx_provider WHERE fx_provider_id = p_provider AND provider_code <> 'INTERNAL'))) THEN
        RAISE EXCEPTION 'Kur kaynağı ataması geçersiz: % % % %', p_country, p_purpose, p_priority, p_from USING ERRCODE = 'MG077';
    END IF;
    SELECT * INTO a FROM fx_source_assignment WHERE jurisdiction_id = p_country AND purpose = p_purpose AND priority = p_priority
       AND valid_period @> p_from FOR UPDATE;
    v_dev := COALESCE(a.max_deviation_pct, 0.05);
    IF a.fx_source_assignment_id IS NOT NULL AND lower(a.valid_period) = p_from THEN
        IF p_provider IS NULL THEN DELETE FROM fx_source_assignment WHERE fx_source_assignment_id = a.fx_source_assignment_id; RETURN NULL; END IF;
        UPDATE fx_source_assignment SET fx_provider_id = p_provider, max_rate_age = make_interval(hours => p_max_hours)
         WHERE fx_source_assignment_id = a.fx_source_assignment_id;
        RETURN a.fx_source_assignment_id;
    END IF;
    IF a.fx_source_assignment_id IS NOT NULL THEN
        UPDATE fx_source_assignment SET valid_period = daterange(lower(valid_period), p_from) WHERE fx_source_assignment_id = a.fx_source_assignment_id;
    END IF;
    IF p_provider IS NULL THEN RETURN NULL; END IF;
    SELECT min(lower(valid_period)) INTO v_next FROM fx_source_assignment
     WHERE jurisdiction_id = p_country AND purpose = p_purpose AND priority = p_priority AND lower(valid_period) > p_from;
    INSERT INTO fx_source_assignment (jurisdiction_id, purpose, fx_provider_id, priority, max_rate_age, max_deviation_pct, valid_period)
    VALUES (p_country, p_purpose, p_provider, p_priority, make_interval(hours => p_max_hours), v_dev, daterange(p_from, v_next))
    RETURNING fx_source_assignment_id INTO v_id;
    RETURN v_id;
END $$;

-- ---------------------------------------------------------------------
-- 4. Çağıranlar ülkeyi ve amacı bildirir. Parça beklenen sayıda bulunmazsa migration durur.
-- ---------------------------------------------------------------------
DO $do$ DECLARE v_def TEXT; v_a TEXT; p RECORD; BEGIN
    FOR p IN SELECT * FROM (VALUES
        ('fn_payout_quote', 1, 'fn_fx_rate(v_c.currency_code, v_cm.currency_code)', 'fn_fx_rate(v_c.currency_code, v_cm.currency_code, v_cm.country_id)'),
        ('fn_fx_quote_create', 1, 'fn_fx_rate(w.currency_code, p_target)', 'fn_fx_rate(w.currency_code, p_target, w.country_id)'),
        ('fn_withdrawal_set_target', 1, 'fn_fx_rate(v.currency_code, p_target)',
            'fn_fx_rate(v.currency_code, p_target, (SELECT ca.country_id FROM withdrawal wd JOIN wallet wa USING (wallet_id) JOIN crm_account ca USING (crm_account_id) WHERE wd.withdrawal_id = p_withdrawal))'),
        ('fn_input_vat_record', 1, 'fn_fx_rate(p_currency, v_ent.functional_currency)',
            $b$fn_fx_rate(p_currency, v_ent.functional_currency, v_ent.registration_country_id, 'TAX_REPORTING')$b$),
        ('fn_registration_sales', 1, 'fn_fx_rate(s.currency_code, p_currency)', $b$fn_fx_rate(s.currency_code, p_currency, p_juris, 'TAX_REPORTING')$b$),
        ('fn_sale_book', 1, 'fn_fx_rate(p_currency, v_local)', $b$fn_fx_rate(p_currency, v_local, p_country, 'TAX_REPORTING')$b$),
        ('fn_fx_revalue', 1, 'fn_fx_closing_rate(g.currency_code, v_fc, v_before)',
            'fn_fx_closing_rate(g.currency_code, v_fc, v_before, (SELECT registration_country_id FROM legal_entity WHERE legal_entity_id = p.legal_entity_id))'),
        -- vergi satırının beyan tutarı beyan kuruyla
        ('fn_campaign_payout', 1, 's RECORD; v_borne', 's RECORD; tr RECORD; v_borne'),
        ('fn_campaign_payout', 1, '    FOR x IN SELECT * FROM jsonb_to_recordset(q.taxes)',
$b$    SELECT NULL::BIGINT AS rate_id, 1::NUMERIC AS rate INTO tr;
    IF v_cm.currency_code <> v_c.currency_code AND jsonb_array_length(q.taxes) > 0 THEN   -- FR-16: beyan amacının kaynağı
        SELECT * INTO tr FROM fn_fx_rate(v_c.currency_code, v_cm.currency_code, v_cm.country_id, 'TAX_REPORTING');
    END IF;
    FOR x IN SELECT * FROM jsonb_to_recordset(q.taxes)$b$),
        ('fn_campaign_payout', 1, 'x.amount * COALESCE(q.fx_rate, 1)', 'x.amount * tr.rate'),
        ('fn_campaign_payout', 1, 'q.fx_rate_id, x.liable_party', 'tr.rate_id, x.liable_party'),
        -- e-belge, vergi satırında kayıtlı kuru kullanır; yoksa işlem günündeki kur
        ('fn_edocument_data', 1, $a$        SELECT rate INTO v_rate FROM fn_fx_rate_at(i.currency_code, v_cur, v_at);$a$,
$b$        SELECT CASE WHEN r.base_currency = i.currency_code THEN r.rate ELSE round(1 / r.rate, 10) END INTO v_rate
          FROM tax_line tl JOIN fx_rate r ON r.fx_rate_id = tl.fx_rate_id
         WHERE tl.transaction_id = f.transaction_id AND tl.transaction_occurred_at = f.occurred_at AND tl.reverses_tax_line_id IS NULL AND NOT tl.is_input_vat
           AND i.currency_code IN (r.base_currency, r.quote_currency) AND v_cur IN (r.base_currency, r.quote_currency) ORDER BY tl.tax_line_id LIMIT 1;
        IF v_rate IS NULL THEN SELECT rate INTO v_rate FROM fn_fx_rate_at(i.currency_code, v_cur, v_at); END IF;$b$)
      ) AS x(fn, n, a, b) LOOP
        SELECT pg_get_functiondef(f.oid) INTO STRICT v_def FROM pg_proc f WHERE f.proname = p.fn AND f.pronamespace = 'magfi'::regnamespace;
        v_def := replace(v_def, chr(13), '');
        v_a := replace(p.a, chr(13), '');
        IF (length(v_def) - length(replace(v_def, v_a, ''))) / length(v_a) <> p.n THEN
            RAISE EXCEPTION '610: % içinde beklenen parça bulunamadı: %', p.fn, p.a;
        END IF;
        EXECUTE replace(v_def, v_a, replace(p.b, chr(13), ''));
    END LOOP;
END $do$;

GRANT EXECUTE ON FUNCTION fn_fx_sources(BIGINT, TEXT, DATE), fn_fx_leg(CHAR, CHAR, TEXT, BIGINT, TEXT, TIMESTAMPTZ), fn_fx_backup_leg(CHAR, CHAR, TIMESTAMPTZ),
    fn_fx_pick(CHAR, CHAR, BIGINT, TEXT, TIMESTAMPTZ), fn_fx_rate(CHAR, CHAR, BIGINT, TEXT), fn_fx_closing_rate(CHAR, CHAR, TIMESTAMPTZ, BIGINT),
    fn_fx_source_set(BIGINT, TEXT, INT, BIGINT, INT, DATE, BIGINT) TO magfi_app;
