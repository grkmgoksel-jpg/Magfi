-- =====================================================================
-- 475 · Vergi kaydı eşiği ve kayıtla devreye giren kural (FR-32)
--   · Yükümlülükte kayıt tetikleyicisi THRESHOLD ise topluluk ülkesine yapılan son 12 aylık satış (yayın ödemesi brütü,
--     eşik para birimine çevrilmiş) eşiği aşınca; FIRST_B2C_PAYMENT ise ilk bireysel ödemede eşik aşılmış sayılır:
--     eşik tarihi ve son kayıt tarihi (eşik + registration_deadline, yoksa 30 gün) yazılır, durum PENDING olur ve
--     platform yöneticisi ile finans ekibine REGISTRATION_DEADLINE bildirimi gider. Uyarı yükümlülük başına bir kezdir.
--   · tax_rule.requires_registration: bu kural ancak Magfi o ülkede kayıtlıysa ve kayıt tarihinden itibaren uygulanır.
--   · fn_registration_record: kaydı geçerlilik (kayıt) tarihiyle girer. Kayıt tarihi geçmişteyse o tarihten bugüne
--     yapılmış ödemelere kayıtla devreye giren vergiler için düzeltme vergi satırı (is_correction) yazılır ve deftere
--     komisyon geliri (B) / ödenecek vergi (A) olarak işlenir; eski kayıtlar değişmez.
-- =====================================================================
SET search_path = magfi, public;

INSERT INTO error_code (sqlstate, name, category, http_status, is_retryable, message_tr, message_en) VALUES
 ('MG061','REGISTRATION_INVALID','BUSINESS',422,FALSE,
  'Vergi kaydı girilemez: yükümlülük zaten kayıtlı ya da kayıt tarihi gelecekte veya yükümlülük başlangıcından önce.',
  'Tax registration cannot be recorded: the obligation is already registered, or the date is in the future or before the obligation starts.')
ON CONFLICT (sqlstate) DO NOTHING;

ALTER TABLE entity_jurisdiction_obligation
    ADD COLUMN threshold_currency   CHAR(3) REFERENCES currency(currency_code),
    ADD COLUMN threshold_reached_on DATE,
    ADD COLUMN registration_due_on  DATE;
ALTER TABLE tax_rule ADD COLUMN requires_registration BOOLEAN NOT NULL DEFAULT FALSE;
ALTER TABLE tax_line ADD COLUMN is_correction BOOLEAN NOT NULL DEFAULT FALSE;

-- Kayıtla devreye giren kural yalnız kayıt tarihinden sonra uygulanır (210'daki tanım + bu koşul)
CREATE OR REPLACE FUNCTION fn_applicable_taxes(p_owner BIGINT, p_country BIGINT, p_on DATE) RETURNS SETOF tax_rule
LANGUAGE sql STABLE SET search_path = magfi, public AS $$
    SELECT DISTINCT ON (t.tax_type) t.*
      FROM tax_rule t JOIN crm_account o ON o.crm_account_id = p_owner
     WHERE t.jurisdiction_id = p_country AND t.valid_period @> p_on AND t.tax_class = 'LINE'
       AND t.place_of_supply_basis = 'COMMUNITY_COUNTRY' AND t.service_type = 'ADVERTISING' AND t.entity_tax_regime = 'ANY'
       AND t.customer_status IN (o.b2b_status, 'ANY')
       AND (t.reason_code <> 'REVERSE_CHARGE' OR fn_has_valid_tax_id(p_owner))
       AND (t.tax_type <> 'WHT' OR EXISTS (
             SELECT 1 FROM entity_jurisdiction_obligation e
              WHERE e.legal_entity_id = fn_default_entity() AND e.jurisdiction_id = p_country
                AND e.is_withholding_agent AND e.valid_period @> p_on))
       AND (NOT t.requires_registration OR EXISTS (
             SELECT 1 FROM entity_jurisdiction_obligation e
              WHERE e.legal_entity_id = fn_default_entity() AND e.jurisdiction_id = p_country
                AND e.registration_status = 'REGISTERED' AND e.registered_on <= p_on AND e.valid_period @> p_on))
     ORDER BY t.tax_type, (t.reason_code = 'REVERSE_CHARGE') DESC, (t.customer_status = o.b2b_status) DESC;
$$;

-- Son 12 ayda ülkeye yapılan satış, eşik para biriminde (kuru bulunamayan para birimi sayılmaz)
CREATE FUNCTION fn_registration_sales(p_entity BIGINT, p_juris BIGINT, p_currency CHAR(3)) RETURNS NUMERIC
LANGUAGE plpgsql STABLE SET search_path = magfi, public AS $$
DECLARE s RECORD; v_total NUMERIC := 0; v_rate NUMERIC;
BEGIN
    FOR s IN SELECT currency_code, sum(amount) AS amount FROM financial_transaction
              WHERE transaction_type = 'PAYOUT' AND status = 'POSTED' AND owner_country_id = p_juris
                AND COALESCE(billing_entity_id, fn_default_entity()) = p_entity AND occurred_at > now() - INTERVAL '12 months'
              GROUP BY currency_code LOOP
        IF s.currency_code = p_currency THEN v_total := v_total + s.amount; CONTINUE; END IF;
        BEGIN
            SELECT rate INTO v_rate FROM fn_fx_rate(s.currency_code, p_currency);
            v_total := v_total + s.amount * v_rate;
        EXCEPTION WHEN OTHERS THEN NULL;
        END;
    END LOOP;
    RETURN v_total;
END $$;

CREATE FUNCTION fn_registration_threshold_check() RETURNS TRIGGER LANGUAGE plpgsql SET search_path = magfi, public AS $$
DECLARE o RECORD; v_ent BIGINT := COALESCE(NEW.billing_entity_id, fn_default_entity()); v_today DATE; v_due DATE;
        v_sales NUMERIC; v_cur CHAR(3); s RECORD;
BEGIN
    IF NEW.owner_country_id IS NULL THEN RETURN NULL; END IF;
    SELECT e.*, j.name AS country, j.reporting_currency INTO o
      FROM entity_jurisdiction_obligation e JOIN jurisdiction j USING (jurisdiction_id)
     WHERE e.legal_entity_id = v_ent AND e.jurisdiction_id = NEW.owner_country_id AND e.valid_period @> current_date
       AND e.registration_status = 'NOT_REGISTERED' AND e.threshold_reached_on IS NULL
       AND e.registration_trigger IN ('THRESHOLD','FIRST_B2C_PAYMENT')
       FOR UPDATE OF e;
    IF NOT FOUND THEN RETURN NULL; END IF;
    v_cur := COALESCE(o.threshold_currency, o.reporting_currency);
    IF o.registration_trigger = 'THRESHOLD' THEN
        v_sales := fn_registration_sales(v_ent, NEW.owner_country_id, v_cur);
        IF v_sales < o.registration_threshold THEN RETURN NULL; END IF;
    ELSIF NEW.owner_status IS DISTINCT FROM 'B2C' THEN
        RETURN NULL;
    END IF;
    v_today := fn_entity_today(v_ent);
    v_due := (v_today + COALESCE(o.registration_deadline, INTERVAL '30 days'))::DATE;
    UPDATE entity_jurisdiction_obligation SET threshold_reached_on = v_today, registration_due_on = v_due, registration_status = 'PENDING'
     WHERE obligation_id = o.obligation_id;
    FOR s IN SELECT crm_account_id FROM crm_account WHERE role IN ('PLATFORM_ADMIN','FINANCE') LOOP
        PERFORM fn_notify(s.crm_account_id, 'REGISTRATION_DEADLINE',
            jsonb_build_object('country', o.country, 'due', to_char(v_due, 'DD.MM.YYYY'),
                               'reason', CASE o.registration_trigger WHEN 'THRESHOLD'
                                    THEN format('satış %s %s ≥ eşik %s %s', trim_scale(round(v_sales, 2)), v_cur, trim_scale(o.registration_threshold), v_cur)
                                    ELSE 'ilk bireysel ödeme' END),
            'OBLIGATION', o.obligation_id);
    END LOOP;
    RETURN NULL;
END $$;
CREATE TRIGGER financial_transaction_registration_check AFTER INSERT ON financial_transaction
    FOR EACH ROW WHEN (NEW.transaction_type = 'PAYOUT') EXECUTE FUNCTION fn_registration_threshold_check();

-- Kaydı geçerlilik tarihiyle girer; geçmişe dönük farkları düzeltme vergi satırı olarak yazar. Düzeltilen ödeme sayısını döndürür.
CREATE FUNCTION fn_registration_record(p_obligation BIGINT, p_registered_on DATE, p_actor BIGINT) RETURNS INT
LANGUAGE plpgsql SET search_path = magfi, public AS $$
DECLARE o RECORD; f RECORD; r tax_rule; v_rates NUMERIC; v_net NUMERIC; v_tax NUMERIC; v_je BIGINT; v_n INT := 0; v_today DATE;
BEGIN
    IF NOT EXISTS (SELECT 1 FROM crm_account WHERE crm_account_id = p_actor AND role IN ('FINANCE','PLATFORM_ADMIN')) THEN
        RAISE EXCEPTION 'Yetki yok' USING ERRCODE = 'MG018';
    END IF;
    SELECT * INTO o FROM entity_jurisdiction_obligation WHERE obligation_id = p_obligation FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'Yükümlülük bulunamadı' USING ERRCODE = 'P0002'; END IF;
    v_today := fn_entity_today(o.legal_entity_id);
    IF o.registration_status = 'REGISTERED' OR p_registered_on IS NULL OR p_registered_on > v_today
       OR p_registered_on < lower(o.valid_period) THEN
        RAISE EXCEPTION 'Kayıt girilemez (durum %, tarih %)', o.registration_status, p_registered_on USING ERRCODE = 'MG061';
    END IF;
    UPDATE entity_jurisdiction_obligation SET registration_status = 'REGISTERED', registered_on = p_registered_on
     WHERE obligation_id = p_obligation;

    -- Kayıt tarihinden bugüne yapılmış ödemeler: kayıtla devreye giren vergiler eksikse düzeltme satırı
    FOR f IN SELECT ft.*, cm.owner_id FROM financial_transaction ft JOIN community cm USING (community_id)
              WHERE ft.transaction_type = 'PAYOUT' AND ft.status = 'POSTED' AND ft.owner_country_id = o.jurisdiction_id
                AND COALESCE(ft.billing_entity_id, fn_default_entity()) = o.legal_entity_id
                AND ft.occurred_at::DATE >= p_registered_on AND COALESCE(ft.commission_rate, 0) > 0
              ORDER BY ft.occurred_at LOOP
        FOR r IN SELECT t.* FROM fn_applicable_taxes(f.owner_id, o.jurisdiction_id, f.occurred_at::DATE) t
                  WHERE t.requires_registration AND t.tax_type <> 'WHT'
                    AND NOT EXISTS (SELECT 1 FROM tax_line l WHERE l.transaction_id = f.transaction_id
                                       AND l.transaction_occurred_at = f.occurred_at AND l.tax_type = t.tax_type) LOOP
            -- komisyonun içindeki vergi: ödemedeki vergiler + bu vergi aynı net tutardan (210'daki yöntem)
            SELECT COALESCE(sum(rate), 0) INTO v_rates FROM tax_line
             WHERE transaction_id = f.transaction_id AND transaction_occurred_at = f.occurred_at AND tax_type <> 'WHT';
            v_net := fn_round_money(f.amount * f.commission_rate, f.currency_code) / (1 + v_rates + r.rate);
            v_tax := fn_round_money(v_net * r.rate, f.currency_code);
            CONTINUE WHEN v_tax = 0;
            INSERT INTO tax_line (transaction_occurred_at, transaction_id, legal_entity_id, jurisdiction_id, tax_rule_id, tax_type,
                tax_class, tax_point_date, taxable_base, rate, tax_amount, currency_code, liable_party, reason_code, is_correction)
            VALUES (f.occurred_at, f.transaction_id, o.legal_entity_id, o.jurisdiction_id, r.tax_rule_id, r.tax_type, 'LINE',
                v_today, fn_round_money(v_net, f.currency_code), r.rate, v_tax, f.currency_code, r.liable_party, r.reason_code, TRUE);
            INSERT INTO journal_entry (legal_entity_id, entry_date, entry_type, description, source_transaction_id, source_transaction_at, created_by)
            VALUES (o.legal_entity_id, v_today, 'TAX',
                    format('Geriye dönük vergi düzeltmesi: %s, ödeme #%s (kayıt %s)', r.rule_code, f.transaction_id, p_registered_on),
                    f.transaction_id, f.occurred_at, p_actor)
            RETURNING journal_entry_id INTO v_je;
            PERFORM fn_line(v_je, fn_sys_account('COMMISSION_INCOME', f.currency_code), f.currency_code, v_tax, 0, now());
            PERFORM fn_line(v_je, fn_sys_account('TAX_PAYABLE', f.currency_code), f.currency_code, 0, v_tax, now(), NULL, r.tax_rule_id);
            v_n := v_n + 1;
        END LOOP;
    END LOOP;
    RETURN v_n;
END $$;

INSERT INTO notification_template (template_code, description) VALUES ('REGISTRATION_DEADLINE', 'Vergi kaydı için son tarih yaklaşıyor')
ON CONFLICT DO NOTHING;

GRANT EXECUTE ON FUNCTION fn_registration_sales(BIGINT, BIGINT, CHAR), fn_registration_record(BIGINT, DATE, BIGINT) TO magfi_app;
