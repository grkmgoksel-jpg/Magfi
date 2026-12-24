-- NFR-02, DR-23: yuvarlama modu ve düzeyi yargı alanı kuralından, kalan kuruş yuvarlama hesabına.
-- FR-06, AS-10: komisyon kuralı reklamverenin segmentine göre de uygulanır.
SET search_path = magfi, public;

INSERT INTO error_code (sqlstate, name, category, http_status, is_retryable, message_tr, message_en) VALUES
 ('MG074','COMMISSION_RULE_INVALID','VALIDATION',400,FALSE,
  'Komisyon kuralı geçersiz: oran %0 ile %100 arasında, başlangıç bugün ya da sonrası, hacim üst sınırı alttan büyük olmalıdır.',
  'Invalid commission rule: the rate must be between 0% and 100%, the start date today or later, and the upper volume above the lower one.');

-- ---------------------------------------------------------------------
-- 1. Yuvarlama kuralı. Düzey (LINE / INVOICE) tax_rule.rounding_level'dadır; mod ülkenindir, alt yargı alanı üst alandan alır.
-- ---------------------------------------------------------------------
ALTER TABLE jurisdiction ADD COLUMN rounding_mode TEXT
    CHECK (rounding_mode IN ('HALF_UP','HALF_EVEN','UP','DOWN'));   -- NULL: üst yargı alanı, o da yoksa HALF_UP

CREATE FUNCTION fn_round_money(p_amount NUMERIC, p_currency CHAR(3), p_jurisdiction BIGINT) RETURNS NUMERIC
LANGUAGE sql STABLE SET search_path = magfi, public AS $$
    WITH RECURSIVE up AS (
        SELECT jurisdiction_id, parent_jurisdiction_id, rounding_mode, 1 AS n FROM jurisdiction WHERE jurisdiction_id = p_jurisdiction
        UNION ALL
        SELECT j.jurisdiction_id, j.parent_jurisdiction_id, j.rounding_mode, up.n + 1
          FROM up JOIN jurisdiction j ON j.jurisdiction_id = up.parent_jurisdiction_id WHERE up.rounding_mode IS NULL
    ), m AS (
        SELECT COALESCE((SELECT rounding_mode FROM up WHERE rounding_mode IS NOT NULL ORDER BY n LIMIT 1), 'HALF_UP') AS mode,
               minor_unit AS d, trunc(p_amount, minor_unit) AS t, power(10::NUMERIC, -minor_unit) AS unit
          FROM currency WHERE currency_code = p_currency)
    SELECT CASE
             WHEN mode = 'DOWN' THEN t
             WHEN mode = 'UP' THEN round(t + CASE WHEN p_amount = t THEN 0 ELSE sign(p_amount) * unit END, d)
             WHEN mode = 'HALF_EVEN' AND abs(p_amount - t) * 2 = unit
                  THEN round(t + CASE WHEN mod(abs(t) / unit, 2) = 1 THEN sign(p_amount) * unit ELSE 0 END, d)
             ELSE round(p_amount, d) END
      FROM m
$$;

CREATE FUNCTION fn_rounding_mode_set(p_jurisdiction BIGINT, p_mode TEXT, p_actor BIGINT) RETURNS VOID
LANGUAGE plpgsql SECURITY DEFINER SET search_path = magfi, public AS $$
BEGIN
    IF NOT fn_is_finance(p_actor) THEN RAISE EXCEPTION 'Yuvarlama kuralını finans tanımlar' USING ERRCODE = '42501'; END IF;
    UPDATE jurisdiction SET rounding_mode = p_mode WHERE jurisdiction_id = p_jurisdiction;
    IF NOT FOUND THEN RAISE EXCEPTION 'Yargı alanı bulunamadı' USING ERRCODE = 'P0002'; END IF;
END $$;
CREATE TRIGGER jurisdiction_audit AFTER INSERT OR UPDATE OR DELETE ON jurisdiction
    FOR EACH ROW EXECUTE FUNCTION fn_audit_row('jurisdiction_id');

-- ---------------------------------------------------------------------
-- 2. Komisyon kuralı: taraf, ülke ve işlem hacmiyle
-- ---------------------------------------------------------------------
CREATE FUNCTION fn_commission_rule_set(p_applies_to TEXT, p_segment TEXT, p_jurisdiction BIGINT, p_from_volume NUMERIC, p_to_volume NUMERIC,
                                       p_rate NUMERIC, p_from DATE, p_actor BIGINT) RETURNS BIGINT
LANGUAGE plpgsql SECURITY DEFINER SET search_path = magfi, public AS $$
DECLARE v_seg TEXT := NULLIF(upper(btrim(COALESCE(p_segment, ''))), ''); v_range NUMRANGE; v_id BIGINT;
BEGIN
    IF NOT fn_is_finance(p_actor) THEN RAISE EXCEPTION 'Komisyon kuralını finans tanımlar' USING ERRCODE = '42501'; END IF;
    IF v_seg IS NULL OR p_applies_to IS NULL OR p_applies_to NOT IN ('ADVERTISER','COMMUNITY_OWNER') OR p_rate IS NULL OR p_rate NOT BETWEEN 0 AND 1
       OR p_from IS NULL OR p_from < fn_entity_today(fn_default_entity()) OR COALESCE(p_from_volume, 0) < 0
       OR p_to_volume <= COALESCE(p_from_volume, 0) THEN
        RAISE EXCEPTION 'Komisyon kuralı geçersiz: % % %', p_applies_to, v_seg, p_rate USING ERRCODE = 'MG074';
    END IF;
    v_range := numrange(COALESCE(p_from_volume, 0), p_to_volume);
    -- Aynı kapsamdaki süresiz kural başlangıç gününde kapanır; hacim aralığı kısmen çakışan kuralı veritabanı reddeder
    UPDATE commission_rule SET valid_period = daterange(lower(valid_period), p_from)
     WHERE applies_to = p_applies_to AND segment = v_seg AND jurisdiction_id IS NOT DISTINCT FROM p_jurisdiction AND volume_range = v_range
       AND upper_inf(valid_period) AND lower(valid_period) < p_from;
    INSERT INTO commission_rule (applies_to, segment, jurisdiction_id, volume_range, rate, valid_period)
    VALUES (p_applies_to, v_seg, p_jurisdiction, v_range, p_rate, daterange(p_from, NULL)) RETURNING commission_rule_id INTO v_id;
    RETURN v_id;
END $$;

-- ---------------------------------------------------------------------
-- 3. Ödeme hesabı (420'deki tanım + reklamveren segmenti, yuvarlama modu ve düzeyi, yuvarlama farkı)
-- ---------------------------------------------------------------------
DROP FUNCTION fn_payout_quote(BIGINT, BIGINT, NUMERIC);
CREATE FUNCTION fn_payout_quote(p_campaign BIGINT, p_community BIGINT, p_gross NUMERIC,
    OUT cur CHAR(3), OUT local_cur CHAR(3), OUT commission_rule_id BIGINT, OUT commission_rate NUMERIC,
    OUT commission NUMERIC, OUT tax NUMERIC, OUT net_commission NUMERIC,
    OUT share_gross NUMERIC, OUT withholding NUMERIC, OUT share NUMERIC, OUT taxes JSONB,
    OUT fx_rate_id BIGINT, OUT fx_rate NUMERIC, OUT share_local NUMERIC,
    OUT spread_rule_id BIGINT, OUT spread_rate NUMERIC, OUT customer_rate NUMERIC, OUT spread_local NUMERIC,
    OUT rounding NUMERIC)   -- net komisyonun içindeki yuvarlama farkı; ROUNDING hesabına yazılır (DR-23)
LANGUAGE plpgsql SET search_path = magfi, public AS $$
#variable_conflict use_column
DECLARE
    v_c RECORD; v_cm RECORD; v_owner RECORD; v_cr RECORD; r tax_rule; v_rules tax_rule[];
    v_today DATE := fn_entity_today(fn_default_entity()); v_net NUMERIC; v_base NUMERIC; v_tax NUMERIC;
    v_adv_segment TEXT; v_adjust BIGINT; v_diff NUMERIC := 0; j BIGINT;
BEGIN
    IF p_gross IS NULL OR p_gross <= 0 THEN RAISE EXCEPTION 'Tutar pozitif olmalı' USING ERRCODE = '22023'; END IF;
    SELECT * INTO v_c FROM campaign c WHERE c.campaign_id = p_campaign;
    IF NOT FOUND THEN RAISE EXCEPTION 'Kampanya bulunamadı' USING ERRCODE = 'P0002'; END IF;
    SELECT * INTO v_cm FROM community cm WHERE cm.community_id = p_community AND cm.is_active;
    IF NOT FOUND THEN RAISE EXCEPTION 'Topluluk bulunamadı' USING ERRCODE = 'P0002'; END IF;
    SELECT * INTO v_owner FROM crm_account a WHERE a.crm_account_id = v_cm.owner_id;
    cur := v_c.currency_code;
    local_cur := v_cm.currency_code;
    j := v_cm.country_id;   -- yuvarlama modu reklamın yayınlandığı ülkenin kuralı (fn_round_money)
    SELECT segment INTO v_adv_segment FROM crm_account WHERE crm_account_id = v_c.advertiser_id;

    -- komisyon kuralı (FR-06, AS-10): segmentin hangi tarafa ait olduğu kuraldadır. Reklamverenin segmentine tanımlı kural
    -- topluluk sahibininkinden, ülkeye özel kural genel kuraldan önce gelir
    commission := 0;
    SELECT * INTO v_cr FROM commission_rule r
     WHERE r.segment = CASE r.applies_to WHEN 'ADVERTISER' THEN v_adv_segment ELSE v_owner.segment END AND r.valid_period @> v_today
       AND r.volume_range @> p_gross AND (r.jurisdiction_id IS NULL OR r.jurisdiction_id = v_cm.country_id)
     ORDER BY (r.applies_to = 'ADVERTISER') DESC, r.jurisdiction_id NULLS LAST LIMIT 1;
    IF FOUND THEN
        commission_rule_id := v_cr.commission_rule_id;
        commission_rate := v_cr.rate;
        commission := fn_round_money(p_gross * v_cr.rate, cur, j);
    END IF;

    v_rules := ARRAY(SELECT t FROM fn_applicable_taxes(v_owner.crm_account_id, v_cm.country_id, v_today) t);
    -- Komisyonun içindeki vergiler aynı net tutar üzerinden hesaplanır: net = komisyon ÷ (1 + oranlar toplamı)
    SELECT commission / (1 + COALESCE(sum(t.rate), 0)) INTO v_net FROM unnest(v_rules) t WHERE t.tax_type <> 'WHT';
    -- Yuvarlama düzeyi kuraldadır (NFR-02). LINE: her vergi ayrı yuvarlanır. INVOICE: bu düzeydeki vergilerin toplamı bir kez
    -- yuvarlanır; satırların toplamıyla farkı en yüksek oranlı satıra eklenir, satırlar fatura toplamını tutar.
    SELECT COALESCE(sum(fn_round_money(v_net * t.rate, cur, j)), 0),
           COALESCE(fn_round_money(sum(v_net * t.rate) FILTER (WHERE t.rounding_level = 'INVOICE'), cur, j), 0)
           - COALESCE(sum(fn_round_money(v_net * t.rate, cur, j)) FILTER (WHERE t.rounding_level = 'INVOICE'), 0),
           (array_agg(t.tax_rule_id ORDER BY t.rate DESC, t.tax_rule_id) FILTER (WHERE t.rounding_level = 'INVOICE'))[1]
      INTO tax, v_diff, v_adjust FROM unnest(v_rules) t WHERE t.tax_type <> 'WHT';
    tax := tax + v_diff;
    net_commission := commission - tax;
    rounding := net_commission - fn_round_money(v_net, cur, j);
    share_gross := p_gross - commission;
    withholding := 0;
    taxes := '[]'::jsonb;
    FOREACH r IN ARRAY v_rules LOOP
        IF r.tax_type = 'WHT' THEN
            r := fn_dtt_apply(r, v_owner.crm_account_id, v_today);   -- FR-30/FR-51: geçerli mukimlik belgesi → anlaşma oranı
            v_base := share_gross;
            v_tax := fn_round_money(share_gross * r.rate, cur, j);
            withholding := withholding + v_tax;
        ELSE
            CONTINUE WHEN commission = 0;
            v_base := net_commission;
            v_tax := fn_round_money(v_net * r.rate, cur, j) + CASE WHEN r.tax_rule_id = v_adjust THEN v_diff ELSE 0 END;
        END IF;
        taxes := taxes || jsonb_build_object('tax_rule_id', r.tax_rule_id, 'tax_type', r.tax_type, 'base', v_base, 'rate', r.rate,
                                             'amount', v_tax, 'liable_party', r.liable_party, 'reason_code', r.reason_code);
    END LOOP;
    share := share_gross - withholding;

    -- topluluk para birimine dönüşüm (FR-15–17)
    IF v_cm.currency_code <> v_c.currency_code THEN
        SELECT r.rate_id, r.rate INTO fx_rate_id, fx_rate FROM fn_fx_rate(v_c.currency_code, v_cm.currency_code) r;
        -- FR-19: referans kurun üzerine makas; topluluk sahibi müşteri kuruyla alır, fark kambiyo geliridir
        SELECT s.spread_rule_id, s.rate INTO spread_rule_id, spread_rate FROM fn_fx_spread(v_cm.country_id, v_owner.segment, v_today) s;
        spread_rate := COALESCE(spread_rate, 0);
        customer_rate := round(fx_rate * (1 - spread_rate), 10);
        share_local := fn_round_money(share * fx_rate * (1 - spread_rate), local_cur, j);
        spread_local := fn_round_money(share * fx_rate, local_cur, j) - share_local;
    ELSE
        share_local := share;
        spread_rate := 0;
        spread_local := 0;
    END IF;
END $$;

-- ---------------------------------------------------------------------
-- 4. Aynı kuralın geçtiği diğer yerler. Fonksiyonların kalanı değişmez; her parça beklenen sayıda bulunmazsa migration durur.
-- ---------------------------------------------------------------------
DO $do$ DECLARE p RECORD; v_def TEXT; BEGIN
    FOR p IN SELECT * FROM (VALUES
        -- net komisyon geliri yuvarlanmış tutardır, kalan kuruş ROUNDING hesabına yazılır (DR-23)
        ('fn_campaign_payout', 1, $a$v_c.currency_code, 0, q.net_commission, v_now);$a$,
$b$v_c.currency_code, 0, q.net_commission - q.rounding, v_now);
    IF q.rounding <> 0 THEN
        PERFORM fn_line(v_je, fn_sys_account('ROUNDING', v_c.currency_code), v_c.currency_code, greatest(-q.rounding, 0), greatest(q.rounding, 0), v_now);
    END IF;$b$),
        ('fn_campaign_payout', 1, 'fn_round_money(x.amount * COALESCE(q.fx_rate, 1), v_cm.currency_code)',
                                  'fn_round_money(x.amount * COALESCE(q.fx_rate, 1), v_cm.currency_code, v_cm.country_id)'),
        -- ters ibrazda komisyonla birlikte yuvarlama farkı da geri alınır
        ('fn_payout_correction_post', 1, $a$NOT IN ('COMMISSION_INCOME','TAX_PAYABLE');
            v_loss := v_loss + l.x;$a$, $b$NOT IN ('COMMISSION_INCOME','TAX_PAYABLE','ROUNDING');
            v_loss := v_loss + CASE WHEN l.credit > 0 THEN l.x ELSE -l.x END;$b$),
        ('fn_registration_record', 1, 'fn_round_money(v_net * r.rate, f.currency_code)', 'fn_round_money(v_net * r.rate, f.currency_code, o.jurisdiction_id)'),
        ('fn_input_vat_record', 1, 'fn_round_money(p_base * v_rule.rate, p_currency)', 'fn_round_money(p_base * v_rule.rate, p_currency, v_ent.registration_country_id)')
      ) AS x(fn, n, a, b) LOOP
        SELECT pg_get_functiondef(f.oid) INTO STRICT v_def FROM pg_proc f WHERE f.proname = p.fn AND f.pronamespace = 'magfi'::regnamespace;
        IF (length(v_def) - length(replace(v_def, p.a, ''))) / length(p.a) <> p.n THEN
            RAISE EXCEPTION '575: % içinde beklenen parça bulunamadı: %', p.fn, p.a;
        END IF;
        EXECUTE replace(v_def, p.a, p.b);
    END LOOP;
END $do$;

REVOKE ALL ON FUNCTION fn_round_money(NUMERIC, CHAR, BIGINT), fn_rounding_mode_set(BIGINT, TEXT, BIGINT),
    fn_commission_rule_set(TEXT, TEXT, BIGINT, NUMERIC, NUMERIC, NUMERIC, DATE, BIGINT), fn_payout_quote(BIGINT, BIGINT, NUMERIC) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION fn_round_money(NUMERIC, CHAR, BIGINT), fn_rounding_mode_set(BIGINT, TEXT, BIGINT),
    fn_commission_rule_set(TEXT, TEXT, BIGINT, NUMERIC, NUMERIC, NUMERIC, DATE, BIGINT), fn_payout_quote(BIGINT, BIGINT, NUMERIC) TO magfi_app;
