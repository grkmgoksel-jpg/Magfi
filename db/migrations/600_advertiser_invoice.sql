-- FR-22, FR-27 (S2, S3, S5, S20, S27): reklamverene harcamanın tamamı için fatura; matrah yöntemi, fiyata gömülü vergi ve
-- müşterinin kestiği stopaj.
--   · Satış biçimi veridir (AS-6): reklamverenin ülkesinde hizmetin yeri "reklamverenin ülkesi" olan işlem vergisi kuralı varsa Magfi
--     hizmeti kendi adına satar ve faturayı harcamanın tamamı için reklamverene keser. Kural yoksa eskisi gibi topluluk sahibine
--     komisyon faturası kesilir. Aynı harcamaya iki fatura kesilmez, iki kez vergi hesaplanmaz.
--   · Matrah yöntemi (tax_rule.base_method): NET → vergi fiyata eklenir, kampanya bütçesinden alınır. INCLUDING_ISS → fiyata dahildir,
--     matrah ISS'yi içerir. EXCLUDING_ISS → fiyata dahildir, matrahtan ISS düşülür.
--   · EMBEDDED (PIS, COFINS): yalnız hesaplanır; Magfi'nin gideridir, faturada ek vergi olarak yer almaz (FR-25).
--   · Müşterinin kestiği stopaj: bütçeden o kadar eksik tahsil edilir, vergi alacağı yazılır ve belgesi beklenir (FR-50).
SET search_path = magfi, public;

-- ---------------------------------------------------------------------
-- 1. Kural ve işlem alanları
-- ---------------------------------------------------------------------
ALTER TABLE financial_transaction ADD COLUMN advertiser_billed BOOLEAN NOT NULL DEFAULT FALSE;
COMMENT ON COLUMN financial_transaction.advertiser_billed IS 'Harcamanın tamamı reklamverene faturalandı; komisyon faturası kesilmedi (AS-6)';

-- Aynı ülkede aynı vergi türü hem komisyon hem reklamveren faturası için tanımlanabilir
ALTER TABLE tax_rule DROP CONSTRAINT tax_rule_no_overlap;
ALTER TABLE tax_rule ADD CONSTRAINT tax_rule_no_overlap EXCLUDE USING gist (
    jurisdiction_id WITH =, tax_type WITH =, customer_status WITH =, service_type WITH =, entity_tax_regime WITH =,
    place_of_supply_basis WITH =, valid_period WITH &&);
ALTER TABLE tax_rule
    -- matrah yöntemi ve gömülü sınıf yalnız reklamveren faturasında anlamlıdır; başka yerde sessizce yok sayılmasın
    ADD CONSTRAINT tax_rule_sale_only CHECK (place_of_supply_basis = 'ADVERTISER_COUNTRY'
        OR (tax_class <> 'EMBEDDED' AND base_method NOT IN ('INCLUDING_ISS','EXCLUDING_ISS'))),
    ADD CONSTRAINT tax_rule_iss_base CHECK (tax_type <> 'ISS' OR base_method <> 'EXCLUDING_ISS'),
    -- reklamveren faturasında stopajı yalnız müşteri keser; müşterinin beyan ettiği diğer vergiler faturada %0 görünür
    ADD CONSTRAINT tax_rule_sale_liable CHECK (place_of_supply_basis <> 'ADVERTISER_COUNTRY' OR tax_class = 'PERIODIC'
        OR CASE WHEN tax_type = 'WHT' THEN liable_party = 'CUSTOMER' AND tax_class = 'LINE' ELSE liable_party = 'MAGFI' OR rate = 0 END);

INSERT INTO notification_template (template_code, description) VALUES
 ('WHT_CERT_MISSING',  'Reklamverenin kestiği stopajın belgesi gelmedi'),
 ('WHT_CERT_RECEIVED', 'Reklamverenin kestiği stopajın belgesi alındı');

-- ---------------------------------------------------------------------
-- 2. Reklamveren faturasının vergi kuralları. p_all: koşulu (doğrulanmış numara, vergi kaydı) sağlanmayanlar da
-- ---------------------------------------------------------------------
CREATE FUNCTION fn_sale_rules(p_advertiser BIGINT, p_entity BIGINT, p_on DATE, p_all BOOLEAN DEFAULT FALSE) RETURNS SETOF tax_rule
LANGUAGE sql STABLE SET search_path = magfi, public AS $$
    WITH RECURSIVE area AS (
        SELECT country_id AS jurisdiction_id, 0 AS depth FROM crm_account WHERE crm_account_id = p_advertiser
        UNION ALL
        SELECT j.jurisdiction_id, area.depth + 1 FROM area JOIN jurisdiction j ON j.parent_jurisdiction_id = area.jurisdiction_id
    )
    SELECT DISTINCT ON (t.tax_type) t.*
      FROM area JOIN tax_rule t USING (jurisdiction_id) JOIN crm_account a ON a.crm_account_id = p_advertiser
           JOIN jurisdiction c ON c.jurisdiction_id = a.country_id
     WHERE t.valid_period @> p_on AND t.tax_class IN ('LINE','EMBEDDED')
       AND t.place_of_supply_basis = 'ADVERTISER_COUNTRY' AND t.service_type = 'ADVERTISING' AND t.entity_tax_regime = 'ANY'
       AND t.customer_status IN (a.b2b_status, 'ANY')
       AND (area.depth = 0 OR EXISTS (   -- eyalet ya da belediye kuralı: tüzel kişilik orada kayıtlıysa (S27)
             SELECT 1 FROM entity_jurisdiction_obligation e
              WHERE e.legal_entity_id = p_entity AND e.jurisdiction_id = area.jurisdiction_id AND e.valid_period @> p_on))
       -- müşteri stopajı yalnız yurt dışındaki tüzel kişiliğe ödemede keser (S5)
       AND (t.tax_type <> 'WHT' OR NOT EXISTS (
             SELECT 1 FROM legal_entity le WHERE le.legal_entity_id = p_entity AND le.registration_country_id = a.country_id))
       AND (p_all OR (
            -- doğrulama servisi olmayan ülkede numara aranmaz (jurisdiction.tax_id_service)
            (t.reason_code <> 'REVERSE_CHARGE' OR c.tax_id_service IS NULL OR fn_has_valid_tax_id(p_advertiser))
            AND (NOT t.requires_registration OR EXISTS (
                 SELECT 1 FROM entity_jurisdiction_obligation e
                  WHERE e.legal_entity_id = p_entity AND e.jurisdiction_id = a.country_id
                    AND e.registration_status = 'REGISTERED' AND e.registered_on <= p_on AND e.valid_period @> p_on))))
     ORDER BY t.tax_type, (t.reason_code = 'REVERSE_CHARGE') DESC, area.depth DESC, (t.customer_status = a.b2b_status) DESC;
$$;

-- ---------------------------------------------------------------------
-- 3. Reklamveren faturasının hesabı: önizleme, teklif ayırma ve ödeme aynı fonksiyonu kullanır
-- ---------------------------------------------------------------------
CREATE FUNCTION fn_sale_quote(p_campaign BIGINT, p_community BIGINT, p_gross NUMERIC,
    OUT billed BOOLEAN,        -- fatura reklamverene mi
    OUT country_id BIGINT, OUT tax_date DATE,
    OUT added NUMERIC,         -- fiyata eklenen vergi
    OUT included NUMERIC,      -- fiyatın içindeki vergi (ISS)
    OUT embedded NUMERIC,      -- fiyata gömülü vergi (PIS, COFINS): faturada yer almaz
    OUT withheld NUMERIC,      -- müşterinin kestiği stopaj
    OUT charge NUMERIC,        -- kampanya bütçesinden alınan
    OUT net NUMERIC, OUT tax NUMERIC, OUT taxes JSONB)
LANGUAGE plpgsql STABLE SET search_path = magfi, public AS $$
#variable_conflict use_column
DECLARE v RECORD; v_ent BIGINT; r tax_rule; v_rules tax_rule[]; v_iss NUMERIC := 0; v_iss_added BOOLEAN := FALSE; v_base NUMERIC; v_x NUMERIC;
        v_in BOOLEAN; v_raw NUMERIC := 0; v_sum NUMERIC := 0; v_top BIGINT; v_top_rate NUMERIC := -1; v_top_in BOOLEAN; v_diff NUMERIC;
BEGIN
    billed := FALSE; added := 0; included := 0; embedded := 0; withheld := 0; charge := p_gross; net := p_gross; tax := 0; taxes := '[]';
    SELECT c.currency_code AS cur, c.advertiser_id, a.country_id AS country, a.b2b_status, cm.country_id AS owner_country INTO v
      FROM campaign c JOIN crm_account a ON a.crm_account_id = c.advertiser_id LEFT JOIN community cm ON cm.community_id = p_community
     WHERE c.campaign_id = p_campaign;
    IF NOT FOUND THEN RETURN; END IF;
    SELECT legal_entity_id INTO v_ent FROM fn_select_entity('BILLING', v.country, v.owner_country, v.b2b_status, v.cur, 'AD_PLACEMENT',
                                                            fn_entity_today(fn_default_entity()));
    country_id := v.country;
    tax_date := fn_jurisdiction_today(v.country);   -- FR-24: vergiyi uygulayan ülkenin günü
    billed := EXISTS (SELECT 1 FROM fn_sale_rules(v.advertiser_id, v_ent, tax_date, TRUE));
    IF NOT billed THEN RETURN; END IF;
    v_rules := ARRAY(SELECT t FROM fn_sale_rules(v.advertiser_id, v_ent, tax_date) t);
    SELECT fn_round_money(p_gross * t.rate, v.cur, v.country), t.base_method = 'NET' INTO v_iss, v_iss_added
      FROM unnest(v_rules) t WHERE t.tax_type = 'ISS' AND t.tax_class = 'LINE';
    v_iss := COALESCE(v_iss, 0); v_iss_added := COALESCE(v_iss_added, FALSE);

    FOREACH r IN ARRAY v_rules LOOP
        v_base := CASE WHEN r.tax_type <> 'ISS' AND r.base_method = 'INCLUDING_ISS' AND v_iss_added THEN p_gross + v_iss
                       WHEN r.base_method = 'EXCLUDING_ISS' AND NOT v_iss_added THEN p_gross - v_iss
                       ELSE p_gross END;
        v_x := fn_round_money(v_base * r.rate, v.cur, v.country);
        v_in := r.base_method IN ('INCLUDING_ISS','EXCLUDING_ISS');
        IF r.tax_type = 'WHT' THEN withheld := withheld + v_x;
        ELSIF r.tax_class = 'EMBEDDED' THEN embedded := embedded + v_x;
        ELSE
            IF v_in THEN included := included + v_x; ELSE added := added + v_x; END IF;
            IF r.rounding_level = 'INVOICE' THEN   -- NFR-02: bu düzeydeki vergiler toplamda bir kez yuvarlanır
                v_raw := v_raw + v_base * r.rate; v_sum := v_sum + v_x;
                IF r.rate > v_top_rate THEN v_top := r.tax_rule_id; v_top_rate := r.rate; v_top_in := v_in; END IF;
            END IF;
        END IF;
        taxes := taxes || jsonb_build_object('tax_rule_id', r.tax_rule_id, 'jurisdiction_id', r.jurisdiction_id, 'tax_type', r.tax_type,
            'tax_class', r.tax_class, 'base', v_base, 'rate', r.rate, 'amount', v_x, 'liable_party', r.liable_party,
            'reason_code', r.reason_code, 'in_price', v_in);
    END LOOP;
    v_diff := fn_round_money(v_raw, v.cur, v.country) - v_sum;
    IF v_diff <> 0 THEN
        IF v_top_in THEN included := included + v_diff; ELSE added := added + v_diff; END IF;
        SELECT jsonb_agg(CASE WHEN (x.o ->> 'tax_rule_id')::BIGINT = v_top THEN x.o || jsonb_build_object('amount', (x.o ->> 'amount')::NUMERIC + v_diff)
                              ELSE x.o END ORDER BY x.n) INTO taxes FROM jsonb_array_elements(taxes) WITH ORDINALITY x(o, n);
    END IF;
    tax := added + included;
    net := p_gross - included;
    charge := p_gross + added - withheld;
END $$;

-- Reklamveren faturasının vergi satırları ve defter kayıtları. Emanet satırını (charge) fn_campaign_payout yazar.
CREATE FUNCTION fn_sale_book(p_je BIGINT, p_txn BIGINT, p_at TIMESTAMPTZ, p_entity BIGINT, p_currency CHAR(3), p_country BIGINT,
                             p_tax_date DATE, p_taxes JSONB) RETURNS VOID
LANGUAGE plpgsql SET search_path = magfi, public AS $$
DECLARE x RECORD; v_local CHAR(3); v_rate NUMERIC := 1; v_rate_id BIGINT;
BEGIN
    IF jsonb_array_length(p_taxes) = 0 THEN RETURN; END IF;
    SELECT reporting_currency INTO v_local FROM jurisdiction WHERE jurisdiction_id = p_country;
    IF v_local <> p_currency THEN   -- FR-26: beyan para birimindeki tutar ve kur kaydı
        SELECT q.rate_id, q.rate INTO v_rate_id, v_rate FROM fn_fx_rate(p_currency, v_local) q;
    END IF;
    FOR x IN SELECT * FROM jsonb_to_recordset(p_taxes) AS t(tax_rule_id BIGINT, jurisdiction_id BIGINT, tax_type TEXT, tax_class TEXT, base NUMERIC,
                                                            rate NUMERIC, amount NUMERIC, liable_party TEXT, reason_code TEXT, in_price BOOLEAN) LOOP
        IF x.tax_type = 'WHT' THEN   -- belgesi gelince mahsup edilecek vergi alacağı
            PERFORM fn_line(p_je, fn_sys_account('TAX_RECEIVABLE', p_currency), p_currency, x.amount, 0, p_at, NULL, x.tax_rule_id);
        ELSE
            PERFORM fn_line(p_je, fn_sys_account('TAX_PAYABLE', p_currency), p_currency, 0, x.amount, p_at, NULL, x.tax_rule_id);
            IF x.in_price OR x.tax_class = 'EMBEDDED' THEN   -- fiyatın içindeki vergi müşteriden ayrıca alınmaz
                PERFORM fn_line(p_je, fn_sys_account('SALES_TAX_EXPENSE', p_currency), p_currency, x.amount, 0, p_at, NULL, x.tax_rule_id);
            END IF;
        END IF;
        INSERT INTO tax_line (transaction_occurred_at, transaction_id, legal_entity_id, jurisdiction_id, tax_rule_id, tax_type, tax_class,
            tax_point_date, taxable_base, rate, tax_amount, currency_code, tax_amount_local, local_currency_code, fx_rate_id, liable_party, reason_code)
        VALUES (p_at, p_txn, p_entity, x.jurisdiction_id, x.tax_rule_id, x.tax_type, x.tax_class, p_tax_date, x.base, x.rate, x.amount, p_currency,
            fn_round_money(x.amount * v_rate, v_local, p_country), v_local, v_rate_id, x.liable_party, x.reason_code);
    END LOOP;
END $$;

-- FR-32, S4: vergi kaydı geçmiş tarihle girilince reklamveren faturalarının eksik vergisi. Fatura kesilmiş ve bedeli alınmış
-- olduğu için vergi müşteriden istenmez, Magfi'nin gideridir.
CREATE FUNCTION fn_sale_registration_correct(p_entity BIGINT, p_country BIGINT, p_from DATE, p_actor BIGINT) RETURNS INT
LANGUAGE plpgsql SET search_path = magfi, public AS $$
DECLARE f RECORD; r tax_rule; v_tax NUMERIC; v_base NUMERIC; v_je BIGINT; v_n INT := 0; v_today DATE := fn_entity_today(p_entity);
BEGIN
    FOR f IN SELECT ft.*, (ft.occurred_at AT TIME ZONE j.time_zone)::DATE AS local_day FROM financial_transaction ft
               JOIN jurisdiction j ON j.jurisdiction_id = p_country
              WHERE ft.transaction_type = 'PAYOUT' AND ft.status = 'POSTED' AND ft.advertiser_billed AND ft.advertiser_country_id = p_country
                AND ft.billing_entity_id = p_entity AND (ft.occurred_at AT TIME ZONE j.time_zone)::DATE >= p_from ORDER BY ft.occurred_at LOOP
        FOR r IN SELECT t.* FROM fn_sale_rules(f.advertiser_id, p_entity, f.local_day) t
                  WHERE t.requires_registration AND t.tax_type <> 'WHT' AND t.liable_party = 'MAGFI'
                    AND NOT EXISTS (SELECT 1 FROM tax_line l WHERE l.transaction_id = f.transaction_id
                                       AND l.transaction_occurred_at = f.occurred_at AND l.tax_type = t.tax_type) LOOP
            v_base := f.amount - f.corrected_amount;
            v_tax := fn_round_money(v_base * r.rate, f.currency_code, p_country);
            CONTINUE WHEN v_tax = 0;
            INSERT INTO tax_line (transaction_occurred_at, transaction_id, legal_entity_id, jurisdiction_id, tax_rule_id, tax_type, tax_class,
                tax_point_date, taxable_base, rate, tax_amount, currency_code, liable_party, reason_code, is_correction)
            VALUES (f.occurred_at, f.transaction_id, p_entity, r.jurisdiction_id, r.tax_rule_id, r.tax_type, r.tax_class, v_today, v_base, r.rate,
                v_tax, f.currency_code, r.liable_party, r.reason_code, TRUE);
            INSERT INTO journal_entry (legal_entity_id, entry_date, entry_type, description, source_transaction_id, source_transaction_at, created_by)
            VALUES (p_entity, v_today, 'TAX', format('Geriye dönük vergi düzeltmesi: %s, ödeme #%s (kayıt %s)', r.rule_code, f.transaction_id, p_from),
                    f.transaction_id, f.occurred_at, p_actor) RETURNING journal_entry_id INTO v_je;
            PERFORM fn_line(v_je, fn_sys_account('SALES_TAX_EXPENSE', f.currency_code), f.currency_code, v_tax, 0, now(), NULL, r.tax_rule_id);
            PERFORM fn_line(v_je, fn_sys_account('TAX_PAYABLE', f.currency_code), f.currency_code, 0, v_tax, now(), NULL, r.tax_rule_id);
            v_n := v_n + 1;
        END LOOP;
    END LOOP;
    RETURN v_n;
END $$;

-- Açık tekliflerin bütçeden alacağı tutar: vergi dahil, müşterinin keseceği stopaj hariç
CREATE OR REPLACE FUNCTION fn_campaign_committed(p_campaign BIGINT) RETURNS NUMERIC
LANGUAGE sql STABLE SET search_path = magfi, public AS $$
    SELECT COALESCE(sum((SELECT s.charge FROM fn_sale_quote(o.campaign_id, o.community_id, o.amount) s)), 0) FROM ad_offer o
     WHERE o.campaign_id = p_campaign AND o.status IN ('PENDING','ACCEPTED','PUBLISHED');
$$;

-- ---------------------------------------------------------------------
-- 4. Aynı hesabın geçtiği diğer yerler. Fonksiyonların kalanı değişmez; parça beklenen sayıda bulunmazsa migration durur.
-- ---------------------------------------------------------------------
DO $do$ DECLARE v_check TEXT; v_def TEXT; v_a TEXT; p RECORD; BEGIN
    SELECT pg_get_constraintdef(oid) INTO STRICT v_check FROM pg_constraint WHERE conrelid = 'account'::regclass AND conname = 'account_account_type_check';
    ALTER TABLE account DROP CONSTRAINT account_account_type_check;
    EXECUTE 'ALTER TABLE account ADD CONSTRAINT account_account_type_check ' || replace(v_check, '''WRITE_OFF''::text', '''WRITE_OFF''::text, ''SALES_TAX_EXPENSE''::text');

    FOR p IN SELECT * FROM (VALUES
        ('fn_sys_account', 1, $a$'WHT_EXPENSE',$a$, $b$'WHT_EXPENSE','SALES_TAX_EXPENSE',$b$),
        ('fn_offer_create', 1, 'fn_campaign_committed(p_campaign) + p_amount',
                               'fn_campaign_committed(p_campaign) + (SELECT s.charge FROM fn_sale_quote(p_campaign, p_community, p_amount) s)'),
        -- fatura reklamverene kesiliyorsa sahibe komisyon hizmeti satılmaz: komisyondan vergi hesaplanmaz, sahibin stopajı kalır
        ('fn_payout_quote', 1, $a$    -- Komisyonun içindeki vergiler aynı net$a$,
$b$    IF (SELECT s.billed FROM fn_sale_quote(p_campaign, p_community, p_gross) s) THEN
        v_rules := ARRAY(SELECT t FROM unnest(v_rules) t WHERE t.tax_type = 'WHT');
    END IF;
    -- Komisyonun içindeki vergiler aynı net$b$),
        ('fn_campaign_payout', 1, 'v_pay RECORD;', 'v_pay RECORD; s RECORD;'),
        ('fn_campaign_payout', 1, $a$    IF v_e.balance < p_gross THEN
        RAISE EXCEPTION 'Emanet yetersiz: % < %', v_e.balance, p_gross$a$, $b$    SELECT * INTO s FROM fn_sale_quote(p_campaign, p_community, p_gross);
    IF v_e.balance < s.charge THEN
        RAISE EXCEPTION 'Emanet yetersiz: % < %', v_e.balance, s.charge$b$),
        ('fn_campaign_payout', 1, 'billing_rule_id, payout_rule_id)', 'billing_rule_id, payout_rule_id, advertiser_billed)'),
        ('fn_campaign_payout', 1, 'v_bill.entity_rule_id, v_pay.entity_rule_id)', 'v_bill.entity_rule_id, v_pay.entity_rule_id, s.billed)'),
        ('fn_campaign_payout', 1, 'v_owner.b2b_status, v_cm.country_id, fn_jurisdiction_today(v_cm.country_id),',
            'v_owner.b2b_status, CASE WHEN s.billed THEN s.country_id ELSE v_cm.country_id END, CASE WHEN s.billed THEN s.tax_date ELSE fn_jurisdiction_today(v_cm.country_id) END,'),
        ('fn_campaign_payout', 1, 'v_e.account_id, v_c.currency_code, p_gross, 0, v_now);', $b$v_e.account_id, v_c.currency_code, s.charge, 0, v_now);
    PERFORM fn_sale_book(v_je, v_txn, v_now, v_bill.legal_entity_id, v_c.currency_code, s.country_id, s.tax_date, s.taxes);$b$),
        ('fn_campaign_payout', 1, 'SET balance = balance - p_gross', 'SET balance = balance - s.charge'),
        ('fn_campaign_payout', 1, 'IF q.commission > 0 THEN', 'IF q.commission > 0 OR s.billed THEN'),
        ('fn_campaign_payout', 1, $a$v_issuer, v_owner.crm_account_id, 'INVOICE'$a$,
            $b$v_issuer, CASE WHEN s.billed THEN v_adv.crm_account_id ELSE v_owner.crm_account_id END, 'INVOICE'$b$),
        ('fn_campaign_payout', 1, 'q.net_commission, q.tax, q.commission, v_owner.residency_region)',
            $b$CASE WHEN s.billed THEN s.net ELSE q.net_commission END, CASE WHEN s.billed THEN s.tax ELSE q.tax END,
            CASE WHEN s.billed THEN s.net + s.tax ELSE q.commission END, CASE WHEN s.billed THEN v_adv.residency_region ELSE v_owner.residency_region END)$b$),
        ('fn_campaign_payout', 1, $a$format('Reklam aracılık komisyonu – %s', v_c.title), q.net_commission, q.tax);$a$,
            $b$CASE WHEN s.billed THEN format('Reklam yayını – %s (%s)', v_c.title, v_cm.title) ELSE format('Reklam aracılık komisyonu – %s', v_c.title) END,
            CASE WHEN s.billed THEN s.net ELSE q.net_commission END, CASE WHEN s.billed THEN s.tax ELSE q.tax END);$b$),
        -- ters ibraz: satış vergisi, gideri ve müşterinin stopajı da geri alınır; fark eksi de olabilir
        ('fn_payout_correction_post', 1, $a$'ROUNDING','WHT_EXPENSE')$a$, $b$'ROUNDING','WHT_EXPENSE','SALES_TAX_EXPENSE','TAX_RECEIVABLE')$b$),
        ('fn_payout_correction_post', 1, 'IF v_loss > 0 THEN', 'IF v_loss <> 0 THEN'),
        ('fn_payout_correction_post', 1, 'f.currency_code, 0, v_loss, v_now);', 'f.currency_code, greatest(-v_loss, 0), greatest(v_loss, 0), v_now);'),
        -- düzeltme belgesinde de gömülü vergi yer almaz
        ('fn_payout_correction_post', 1, $a$t.transaction_occurred_at = f.occurred_at AND t.tax_type <> 'WHT'$a$,
            $b$t.transaction_occurred_at = f.occurred_at AND t.tax_type <> 'WHT' AND t.tax_class <> 'EMBEDDED'$b$),
        -- e-belge verisi: gömülü vergi "class" ile ayrılır, fatura vergisine katılmaz
        ('fn_edocument_data', 1, 'SELECT t.tax_type, t.rate, t.reason_code,', 'SELECT t.tax_type, t.tax_class, t.rate, t.reason_code,'),
        ('fn_edocument_data', 2, $a$jsonb_build_object('type', tax_type,$a$, $b$jsonb_build_object('type', tax_type, 'class', tax_class,$b$),
        ('fn_edocument_data', 1, 'COALESCE(sum(fn_round_money(amount * v_rate, v_cur)), 0)',
                                 $b$COALESCE(sum(fn_round_money(amount * v_rate, v_cur)) FILTER (WHERE tax_class <> 'EMBEDDED'), 0)$b$),
        ('fn_edocument_data', 1, 'COALESCE(sum(fn_round_money(amount_after * v_rate, v_cur)), 0)',
                                 $b$COALESCE(sum(fn_round_money(amount_after * v_rate, v_cur)) FILTER (WHERE tax_class <> 'EMBEDDED'), 0)$b$),
        -- stopaj beyanı Magfi'nin kestiği stopajdır
        ('fn_declaration_data', 1, $a$t.tax_type = 'WHT'$a$, $b$t.tax_type = 'WHT' AND t.liable_party = 'MAGFI'$b$),
        -- vergi kaydı eşiği: satış, faturanın kesildiği tarafın ülkesindedir
        ('fn_registration_sales', 1, 'owner_country_id = p_juris', 'CASE WHEN advertiser_billed THEN advertiser_country_id ELSE owner_country_id END = p_juris'),
        ('fn_registration_threshold_check', 3, 'NEW.owner_country_id', '(CASE WHEN NEW.advertiser_billed THEN NEW.advertiser_country_id ELSE NEW.owner_country_id END)'),
        ('fn_registration_threshold_check', 1, 'NEW.owner_status', '(CASE WHEN NEW.advertiser_billed THEN NEW.advertiser_status ELSE NEW.owner_status END)'),
        ('fn_registration_record', 1, 'ft.owner_country_id = o.jurisdiction_id', 'NOT ft.advertiser_billed AND ft.owner_country_id = o.jurisdiction_id'),
        ('fn_registration_record', 1, 'RETURN v_n;', 'RETURN v_n + fn_sale_registration_correct(o.legal_entity_id, o.jurisdiction_id, p_registered_on, p_actor);'),
        -- stopaj belgesi, stopajı kesenindir: müşteri kestiyse reklamverenden beklenir (FR-50)
        ('fn_wht_certificate_track', 1, 'c.crm_account_id = f.community_owner_id',
            $b$c.crm_account_id = CASE NEW.liable_party WHEN 'CUSTOMER' THEN f.advertiser_id ELSE f.community_owner_id END$b$),
        ('fn_wht_certificate_track', 1, 'ORDER BY w.withholding_certificate_id LIMIT 1',
            'ORDER BY (w.tax_line_id = NEW.reverses_tax_line_id) DESC NULLS LAST, w.withholding_certificate_id LIMIT 1'),
        ('fn_wht_record_certificate', 1, $a$'WHT_CERT_READY'$a$,
            $b$CASE WHEN EXISTS (SELECT 1 FROM crm_account WHERE crm_account_id = p_owner AND role = 'ADVERTISER') THEN 'WHT_CERT_RECEIVED' ELSE 'WHT_CERT_READY' END$b$),
        ('fn_wht_mark_overdue', 1, $a$PERFORM fn_notify(v_g.community_owner_id, 'WHT_CERT_OVERDUE'$a$,
            $b$PERFORM fn_notify(v_g.community_owner_id, CASE WHEN EXISTS (SELECT 1 FROM crm_account WHERE crm_account_id = v_g.community_owner_id AND role = 'ADVERTISER')
                                                    THEN 'WHT_CERT_MISSING' ELSE 'WHT_CERT_OVERDUE' END$b$)
      ) AS x(fn, n, a, b) LOOP
        SELECT pg_get_functiondef(f.oid) INTO STRICT v_def FROM pg_proc f WHERE f.proname = p.fn AND f.pronamespace = 'magfi'::regnamespace;
        v_def := replace(v_def, chr(13), '');
        v_a := replace(p.a, chr(13), '');
        IF (length(v_def) - length(replace(v_def, v_a, ''))) / length(v_a) <> p.n THEN
            RAISE EXCEPTION '600: % içinde beklenen parça bulunamadı: %', p.fn, p.a;
        END IF;
        EXECUTE replace(v_def, v_a, replace(p.b, chr(13), ''));
    END LOOP;
END $do$;

-- ---------------------------------------------------------------------
-- 5. Raporlar
-- ---------------------------------------------------------------------
-- 505'teki görünüm; reklamverene kesilen faturada müşteri reklamverendir (S3)
CREATE OR REPLACE VIEW v_eu_b2b_reverse_charge AS
SELECT t.transaction_id, t.transaction_occurred_at AS occurred_at, t.tax_point_date,
       date_trunc('month', t.tax_point_date)::date AS period_month,
       j.iso_country_code, le.legal_name AS legal_entity,
       c.crm_account_id, c.display_name AS customer, fn_tax_number(c.crm_account_id) AS customer_vat_number,
       CASE WHEN f.advertiser_billed THEN f.advertiser_status ELSE f.owner_status END AS customer_status,
       t.tax_type, t.taxable_base, t.rate, t.tax_amount, t.currency_code,
       t.liable_party, inv.invoice_number,
       t.reverses_tax_line_id IS NOT NULL AS is_reversal
  FROM tax_line t
  JOIN jurisdiction j ON j.jurisdiction_id = t.jurisdiction_id AND j.residency_region = 'EU'
  JOIN legal_entity le ON le.legal_entity_id = t.legal_entity_id
  JOIN financial_transaction f ON f.transaction_id = t.transaction_id AND f.occurred_at = t.transaction_occurred_at
  JOIN crm_account c ON c.crm_account_id = CASE WHEN f.advertiser_billed THEN f.advertiser_id ELSE f.community_owner_id END
  LEFT JOIN LATERAL (SELECT inv.invoice_number FROM invoice_line il JOIN invoice inv USING (invoice_id)
                      WHERE il.transaction_id = t.transaction_id AND il.transaction_occurred_at = t.transaction_occurred_at
                        AND inv.document_type = 'INVOICE' ORDER BY inv.invoice_id LIMIT 1) inv ON TRUE
 WHERE t.reason_code = 'REVERSE_CHARGE' AND NOT t.is_input_vat
   AND CASE WHEN f.advertiser_billed THEN f.advertiser_status ELSE f.owner_status END = 'B2B';

-- 590'daki görünüm; reklamverene satışta hasılat harcamanın tamamıdır, fiyatın içindeki ISS düşülmez (S27)
CREATE OR REPLACE VIEW v_periodic_tax AS
WITH rev AS (
         SELECT t.rule_code,
            t.version,
            t.tax_type,
            t.rate,
            t.threshold_amount,
            j.iso_country_code,
            j.reporting_currency,
            (date_trunc('month'::text, (f.tax_point_date)::timestamp with time zone))::date AS period_month,
            (CASE WHEN f.advertiser_billed THEN f.amount - f.corrected_amount
                  ELSE l.net_amount - COALESCE(( SELECT sum(cn.net_amount) FROM credit_note cn WHERE cn.original_invoice_id = l.invoice_id AND cn.status = 'ISSUED'), 0) END *
                CASE
                    WHEN (f.currency_code = j.reporting_currency) THEN (1)::numeric
                    ELSE fx.rate
                END * sh.share) AS revenue
           FROM (((((tax_rule t
             JOIN jurisdiction j USING (jurisdiction_id))
             JOIN financial_transaction f ON (((f.transaction_type = 'PAYOUT'::text) AND (f.status = 'POSTED'::text) AND (t.valid_period @> f.tax_point_date))))
             JOIN invoice_line l ON (((l.transaction_id = f.transaction_id) AND (l.transaction_occurred_at = f.occurred_at))))
             JOIN invoice i ON (((i.invoice_id = l.invoice_id) AND (i.direction = 'ISSUED_BY_MAGFI'::text))))
             LEFT JOIN LATERAL ( SELECT r.rate
                   FROM fx_rate r
                  WHERE ((r.base_currency = f.currency_code) AND (r.quote_currency = j.reporting_currency) AND (r.rate_type = 'BUY'::text) AND (r.review_status = 'ACCEPTED'::text) AND (r.valid_from <= f.occurred_at))
                  ORDER BY r.valid_from DESC
                 LIMIT 1) fx ON (true))
             CROSS JOIN LATERAL ( SELECT fn_supply_share(t.place_of_supply_basis, t.jurisdiction_id, f.campaign_id, f.community_id,
                        f.owner_country_id, f.advertiser_country_id, f.billing_entity_id) AS share) sh
          WHERE ((t.tax_class = 'PERIODIC'::text) AND (sh.share > 0))
        ), m AS (
         SELECT rev.rule_code,
            rev.version,
            rev.tax_type,
            rev.rate,
            rev.threshold_amount,
            rev.iso_country_code,
            rev.reporting_currency,
            rev.period_month,
            round(sum(rev.revenue), 2) AS revenue,
            count(*) FILTER (WHERE (rev.revenue IS NULL)) AS missing_rates
           FROM rev
          GROUP BY rev.rule_code, rev.version, rev.tax_type, rev.rate, rev.threshold_amount, rev.iso_country_code, rev.reporting_currency, rev.period_month
        ), y AS (
         SELECT m.rule_code,
            m.version,
            m.tax_type,
            m.rate,
            m.threshold_amount,
            m.iso_country_code,
            m.reporting_currency,
            m.period_month,
            m.revenue,
            m.missing_rates,
            sum(m.revenue) OVER (PARTITION BY m.iso_country_code, m.tax_type, (date_part('year'::text, m.period_month)) ORDER BY m.period_month) AS year_to_date,
            COALESCE(( SELECT sum(p.revenue) AS sum
                   FROM m p
                  WHERE ((p.iso_country_code = m.iso_country_code) AND (p.tax_type = m.tax_type) AND (date_part('year'::text, p.period_month) = (date_part('year'::text, m.period_month) - (1)::double precision)))), (0)::numeric) AS previous_year
           FROM m
        )
 SELECT period_month,
    iso_country_code,
    tax_type,
    rule_code,
    version,
    rate,
    reporting_currency AS currency_code,
    revenue,
    year_to_date,
    threshold_amount,
    (GREATEST(year_to_date, previous_year) > COALESCE(threshold_amount, (0)::numeric)) AS is_due,
        CASE
            WHEN (GREATEST(year_to_date, previous_year) > COALESCE(threshold_amount, (0)::numeric)) THEN round((revenue * rate), 2)
            ELSE (0)::numeric
        END AS tax_amount,
    missing_rates
   FROM y;

GRANT EXECUTE ON FUNCTION fn_sale_rules(BIGINT, BIGINT, DATE, BOOLEAN), fn_sale_quote(BIGINT, BIGINT, NUMERIC),
    fn_sale_book(BIGINT, BIGINT, TIMESTAMPTZ, BIGINT, CHAR, BIGINT, DATE, JSONB), fn_sale_registration_correct(BIGINT, BIGINT, DATE, BIGINT) TO magfi_app;
