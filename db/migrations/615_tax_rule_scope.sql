-- FR-22, FR-24, FR-25, DR-05 (S1, S10, S27): vergi rejimi, vergi doğum tarihi ve dönemsel vergiler
--   · Rejim: kuraldaki entity_tax_regime, işlemi yapan tüzel kişiliğin o ülkedeki yükümlülüğünde yazılı rejimle eşleşir
--     (entity_jurisdiction_obligation.tax_regime). Rejime özel kural 'ANY' kuralından önce gelir.
--   · Vergi doğum tarihi: kuraldaki tax_point_basis'e göre ödeme, hizmetin ifası (reklamın yayınlandığı gün) ya da fatura günü.
--     Oran o güne göre seçilir; o günün vergi dönemi kapalıysa satır açık dönemin tarihiyle yazılır (FR-47).
--   · Dönemsel vergi tüzel kişilik ve dönem bazındadır; kurumlar vergisi (base_method PERIOD_PROFIT) defterdeki kazançtan hesaplanır.
--   · Aynı dönemsel verginin tarihleri çakışan iki kuralı, hizmetin yeri farklı olsa da olamaz: hasılat iki kez sayılıyordu.
SET search_path = magfi, public;

-- ---------------------------------------------------------------------
-- 1. Kısıtlar ve alanlar
-- ---------------------------------------------------------------------
DO $$ DECLARE v TEXT; BEGIN
    SELECT string_agg(format('%s v%s ↔ %s v%s', a.rule_code, a.version, b.rule_code, b.version), '; ') INTO v
      FROM tax_rule a JOIN tax_rule b ON b.tax_rule_id > a.tax_rule_id AND b.tax_class = 'PERIODIC' AND b.jurisdiction_id = a.jurisdiction_id
       AND b.tax_type = a.tax_type AND b.service_type = a.service_type AND b.entity_tax_regime = a.entity_tax_regime AND b.valid_period && a.valid_period
     WHERE a.tax_class = 'PERIODIC';
    IF v IS NOT NULL THEN
        RAISE EXCEPTION 'Dönemsel vergi iki kuraldan hesaplanıyor: %. Yanlış kuralın geçerliliğini bitirip yeniden çalıştırın.', v
            USING HINT = 'Finans > Kurallar sayfasındaki Bitir düğmesi ya da tax_rule.valid_period.';
    END IF;
END $$;
ALTER TABLE tax_rule ADD CONSTRAINT tax_rule_periodic_no_overlap EXCLUDE USING gist (
    jurisdiction_id WITH =, tax_type WITH =, service_type WITH =, entity_tax_regime WITH =, valid_period WITH &&) WHERE (tax_class = 'PERIODIC');
ALTER TABLE tax_rule DROP CONSTRAINT tax_rule_base_method_check;
ALTER TABLE tax_rule
    ADD CONSTRAINT tax_rule_base_method_check CHECK (base_method IN ('NET','GROSS_UP','INCLUDING_ISS','EXCLUDING_ISS','PERIOD_REVENUE','PERIOD_PROFIT')),
    ADD CONSTRAINT tax_rule_profit CHECK (base_method <> 'PERIOD_PROFIT' OR (tax_class = 'PERIODIC' AND place_of_supply_basis = 'ENTITY_COUNTRY')),
    ADD CONSTRAINT tax_rule_regime_code CHECK (entity_tax_regime ~ '^[A-Z0-9_-]{2,30}$') NOT VALID;

ALTER TABLE financial_transaction ADD COLUMN service_date DATE;
COMMENT ON COLUMN financial_transaction.service_date IS 'Reklamın yayınlandığı gün (hizmetin ifası, FR-24); teklifsiz ödemede boştur ve ödeme günü sayılır';
-- 620: ters yükümlülüğe çevrilen faturanın yerine kesilen fatura
ALTER TABLE invoice ADD COLUMN replaces_invoice_id BIGINT UNIQUE REFERENCES invoice;
COMMENT ON COLUMN invoice.replaces_invoice_id IS 'Düzeltme belgesiyle kapatılan ve yerine bu faturanın kesildiği fatura (FR-29, FR-49)';

-- ---------------------------------------------------------------------
-- 2. Yardımcılar
-- ---------------------------------------------------------------------
CREATE FUNCTION fn_entity_regime(p_entity BIGINT, p_country BIGINT, p_on DATE) RETURNS TEXT
LANGUAGE sql STABLE SET search_path = magfi, public AS $$
    SELECT NULLIF(upper(btrim(tax_regime)), '') FROM entity_jurisdiction_obligation
     WHERE legal_entity_id = p_entity AND jurisdiction_id = p_country AND valid_period @> p_on LIMIT 1
$$;

CREATE FUNCTION fn_tax_point(p_basis TEXT, p_payment DATE, p_service DATE, p_invoice DATE) RETURNS DATE
LANGUAGE sql IMMUTABLE AS $$
    SELECT CASE p_basis WHEN 'SERVICE' THEN COALESCE(p_service, p_payment) WHEN 'INVOICE' THEN COALESCE(p_invoice, p_payment) ELSE p_payment END
$$;

-- Vergi satırına yazılacak tarih: vergi dönemi kapanmışsa açık dönemdeki gün
CREATE FUNCTION fn_open_tax_date(p_entity BIGINT, p_on DATE, p_else DATE) RETURNS DATE
LANGUAGE sql STABLE SET search_path = magfi, public AS $$
    SELECT CASE WHEN EXISTS (SELECT 1 FROM accounting_period WHERE legal_entity_id = p_entity AND period_type = 'TAX' AND status = 'CLOSED'
                                AND period @> p_on) THEN p_else ELSE p_on END
$$;

-- Yayınlanmış ve henüz ödenmemiş teklifin yayın günü, verilen ülkenin takvimiyle
CREATE FUNCTION fn_service_date(p_campaign BIGINT, p_community BIGINT, p_country BIGINT) RETURNS DATE
LANGUAGE sql STABLE SET search_path = magfi, public AS $$
    SELECT (o.published_at AT TIME ZONE j.time_zone)::DATE FROM ad_offer o, jurisdiction j
     WHERE o.campaign_id = p_campaign AND o.community_id = p_community AND o.status = 'PUBLISHED' AND j.jurisdiction_id = p_country
     ORDER BY o.offer_id DESC LIMIT 1
$$;

-- ---------------------------------------------------------------------
-- 3. Kural seçimi. p_entity: faturayı kesen, p_payer: ödemeyi yapan (stopaj sorumlusu) tüzel kişilik
-- ---------------------------------------------------------------------
DROP FUNCTION fn_applicable_taxes(BIGINT, BIGINT, DATE);
CREATE FUNCTION fn_applicable_taxes(p_owner BIGINT, p_country BIGINT, p_on DATE, p_entity BIGINT DEFAULT NULL, p_payer BIGINT DEFAULT NULL,
                                    p_service DATE DEFAULT NULL, p_invoice DATE DEFAULT NULL) RETURNS SETOF tax_rule
LANGUAGE sql STABLE SET search_path = magfi, public AS $$
    WITH RECURSIVE area AS (
        SELECT p_country AS jurisdiction_id, 0 AS depth
        UNION ALL
        SELECT j.jurisdiction_id, area.depth + 1 FROM area JOIN jurisdiction j ON j.parent_jurisdiction_id = area.jurisdiction_id
    )
    SELECT DISTINCT ON (t.tax_type) t.*
      FROM area JOIN tax_rule t USING (jurisdiction_id) JOIN crm_account o ON o.crm_account_id = p_owner
           CROSS JOIN LATERAL (SELECT COALESCE(CASE WHEN t.tax_type = 'WHT' THEN p_payer ELSE p_entity END, fn_default_entity()) AS ent,
                                      fn_tax_point(t.tax_point_basis, p_on, p_service, p_invoice) AS day) x
     WHERE t.valid_period @> x.day AND t.tax_class = 'LINE'
       AND t.place_of_supply_basis = 'COMMUNITY_COUNTRY' AND t.service_type = 'ADVERTISING'
       AND (t.entity_tax_regime = 'ANY' OR t.entity_tax_regime = fn_entity_regime(x.ent, p_country, x.day))
       AND t.customer_status IN (o.b2b_status, 'ANY')
       AND (area.depth = 0 OR EXISTS (
             SELECT 1 FROM entity_jurisdiction_obligation e
              WHERE e.legal_entity_id = x.ent AND e.jurisdiction_id = area.jurisdiction_id AND e.valid_period @> x.day))
       AND (t.reason_code <> 'REVERSE_CHARGE' OR fn_has_valid_tax_id(p_owner))
       AND (t.tax_type <> 'WHT' OR EXISTS (
             SELECT 1 FROM entity_jurisdiction_obligation e
              WHERE e.legal_entity_id = x.ent AND e.jurisdiction_id = p_country AND e.is_withholding_agent AND e.valid_period @> x.day))
       AND (NOT t.requires_registration OR EXISTS (
             SELECT 1 FROM entity_jurisdiction_obligation e
              WHERE e.legal_entity_id = x.ent AND e.jurisdiction_id = p_country
                AND e.registration_status = 'REGISTERED' AND e.registered_on <= x.day AND e.valid_period @> x.day))
     ORDER BY t.tax_type, (t.reason_code = 'REVERSE_CHARGE') DESC, area.depth DESC, (t.entity_tax_regime <> 'ANY') DESC,
              (t.customer_status = o.b2b_status) DESC;
$$;

DROP FUNCTION fn_sale_rules(BIGINT, BIGINT, DATE, BOOLEAN);
CREATE FUNCTION fn_sale_rules(p_advertiser BIGINT, p_entity BIGINT, p_on DATE, p_all BOOLEAN DEFAULT FALSE,
                              p_service DATE DEFAULT NULL, p_invoice DATE DEFAULT NULL) RETURNS SETOF tax_rule
LANGUAGE sql STABLE SET search_path = magfi, public AS $$
    WITH RECURSIVE area AS (
        SELECT country_id AS jurisdiction_id, 0 AS depth FROM crm_account WHERE crm_account_id = p_advertiser
        UNION ALL
        SELECT j.jurisdiction_id, area.depth + 1 FROM area JOIN jurisdiction j ON j.parent_jurisdiction_id = area.jurisdiction_id
    )
    SELECT DISTINCT ON (t.tax_type) t.*
      FROM area JOIN tax_rule t USING (jurisdiction_id) JOIN crm_account a ON a.crm_account_id = p_advertiser
           JOIN jurisdiction c ON c.jurisdiction_id = a.country_id
           CROSS JOIN LATERAL (SELECT fn_tax_point(t.tax_point_basis, p_on, p_service, p_invoice) AS day) x
     WHERE t.valid_period @> x.day AND t.tax_class IN ('LINE','EMBEDDED')
       AND t.place_of_supply_basis = 'ADVERTISER_COUNTRY' AND t.service_type = 'ADVERTISING'
       AND (t.entity_tax_regime = 'ANY' OR t.entity_tax_regime = fn_entity_regime(p_entity, a.country_id, x.day))
       AND t.customer_status IN (a.b2b_status, 'ANY')
       AND (area.depth = 0 OR EXISTS (   -- eyalet ya da belediye kuralı: tüzel kişilik orada kayıtlıysa (S27)
             SELECT 1 FROM entity_jurisdiction_obligation e
              WHERE e.legal_entity_id = p_entity AND e.jurisdiction_id = area.jurisdiction_id AND e.valid_period @> x.day))
       -- müşteri stopajı yalnız yurt dışındaki tüzel kişiliğe ödemede keser (S5)
       AND (t.tax_type <> 'WHT' OR NOT EXISTS (
             SELECT 1 FROM legal_entity le WHERE le.legal_entity_id = p_entity AND le.registration_country_id = a.country_id))
       AND (p_all OR (
            -- doğrulama servisi olmayan ülkede numara aranmaz (jurisdiction.tax_id_service)
            (t.reason_code <> 'REVERSE_CHARGE' OR c.tax_id_service IS NULL OR fn_has_valid_tax_id(p_advertiser))
            AND (NOT t.requires_registration OR EXISTS (
                 SELECT 1 FROM entity_jurisdiction_obligation e
                  WHERE e.legal_entity_id = p_entity AND e.jurisdiction_id = a.country_id
                    AND e.registration_status = 'REGISTERED' AND e.registered_on <= x.day AND e.valid_period @> x.day))))
     ORDER BY t.tax_type, (t.reason_code = 'REVERSE_CHARGE') DESC, area.depth DESC, (t.entity_tax_regime <> 'ANY') DESC,
              (t.customer_status = a.b2b_status) DESC;
$$;

-- Yükümlülük kaydında rejim. p_regime NULL: önceki sürümdeki rejim korunur; boş metin: rejim yok
DROP FUNCTION fn_obligation_set(BIGINT, BIGINT, BOOLEAN, BOOLEAN, BOOLEAN, BOOLEAN, TEXT, TEXT, TEXT, DATE, BIGINT);
CREATE FUNCTION fn_obligation_set(p_entity BIGINT, p_jurisdiction BIGINT, p_tax_agent BOOLEAN, p_withholding BOOLEAN, p_local_rep BOOLEAN,
    p_einvoice BOOLEAN, p_format TEXT, p_filing TEXT, p_interest TEXT, p_from DATE, p_actor BIGINT, p_regime TEXT DEFAULT NULL) RETURNS BIGINT
LANGUAGE plpgsql SET search_path = magfi, public AS $$
DECLARE o entity_jurisdiction_obligation; v_id BIGINT; v_format TEXT := NULLIF(upper(btrim(COALESCE(p_format, ''))), ''); v_next DATE; v_regime TEXT;
BEGIN
    IF NOT fn_is_finance(p_actor) THEN RAISE EXCEPTION 'Yükümlülük tanımlama yetkisi yok' USING ERRCODE = '42501'; END IF;
    v_regime := NULLIF(upper(btrim(p_regime)), '');
    IF p_from IS NULL OR p_from < fn_entity_today(p_entity) OR (p_einvoice AND v_format IS NULL) OR v_regime !~ '^[A-Z0-9_-]{2,30}$' OR v_regime = 'ANY'
       OR v_format !~ '^[A-Z0-9-]{2,20}$' OR EXISTS (SELECT 1 FROM edocument_format ef WHERE ef.format_code = v_format AND ef.kind <> 'INVOICE') THEN
        RAISE EXCEPTION 'Yükümlülük geçersiz: başlangıç %, biçim %, rejim %', p_from, v_format, v_regime USING ERRCODE = 'MG071';
    END IF;
    SELECT * INTO o FROM entity_jurisdiction_obligation WHERE legal_entity_id = p_entity AND jurisdiction_id = p_jurisdiction
       AND valid_period @> p_from FOR UPDATE;
    IF p_regime IS NULL THEN v_regime := o.tax_regime; END IF;
    IF o.obligation_id IS NOT NULL AND lower(o.valid_period) = p_from THEN   -- henüz başlamış sürüm yerinde düzeltilir
        UPDATE entity_jurisdiction_obligation SET is_tax_agent = p_tax_agent, is_withholding_agent = p_withholding, needs_local_representative = p_local_rep,
               einvoice_required = p_einvoice, einvoice_format = v_format, filing_method = p_filing, interest_policy = p_interest, tax_regime = v_regime
         WHERE obligation_id = o.obligation_id;
        RETURN o.obligation_id;
    END IF;
    SELECT min(lower(valid_period)) INTO v_next FROM entity_jurisdiction_obligation
     WHERE legal_entity_id = p_entity AND jurisdiction_id = p_jurisdiction AND lower(valid_period) > p_from;
    IF o.obligation_id IS NOT NULL THEN
        UPDATE entity_jurisdiction_obligation SET valid_period = daterange(lower(o.valid_period), p_from) WHERE obligation_id = o.obligation_id;
    END IF;
    INSERT INTO entity_jurisdiction_obligation (legal_entity_id, jurisdiction_id, tax_regime, is_tax_agent, is_withholding_agent, needs_local_representative,
        einvoice_required, einvoice_format, filing_method, interest_policy, registration_trigger, registration_threshold, registration_deadline,
        registration_status, registered_on, threshold_currency, threshold_reached_on, registration_due_on, valid_period)
    VALUES (p_entity, p_jurisdiction, v_regime, p_tax_agent, p_withholding, p_local_rep, p_einvoice, v_format, p_filing, p_interest,
        COALESCE(o.registration_trigger, 'NONE'), o.registration_threshold, o.registration_deadline, COALESCE(o.registration_status, 'NOT_REQUIRED'),
        o.registered_on, o.threshold_currency, o.threshold_reached_on, o.registration_due_on, daterange(p_from, v_next))
    RETURNING obligation_id INTO v_id;
    RETURN v_id;
END $$;

-- ---------------------------------------------------------------------
-- 4. Hesap ve kayıt fonksiyonları. Parça beklenen sayıda bulunmazsa migration durur.
-- ---------------------------------------------------------------------
DO $do$ DECLARE v_def TEXT; v_a TEXT; p RECORD; BEGIN
    FOR p IN SELECT * FROM (VALUES
        ('fn_sale_quote', 1, 'v_diff NUMERIC;', 'v_diff NUMERIC; v_service DATE; v_invoice DATE := fn_entity_today(fn_default_entity());'),
        ('fn_sale_quote', 1, 'billed := EXISTS (SELECT 1 FROM fn_sale_rules(v.advertiser_id, v_ent, tax_date, TRUE));',
            $b$v_service := fn_service_date(p_campaign, p_community, v.country);
    billed := EXISTS (SELECT 1 FROM fn_sale_rules(v.advertiser_id, v_ent, tax_date, TRUE, v_service, v_invoice));$b$),
        ('fn_sale_quote', 1, 'fn_sale_rules(v.advertiser_id, v_ent, tax_date) t)', 'fn_sale_rules(v.advertiser_id, v_ent, tax_date, FALSE, v_service, v_invoice) t)'),
        ('fn_sale_quote', 1, $a$'in_price', v_in);$a$,
            $b$'in_price', v_in, 'tax_date', fn_open_tax_date(v_ent, fn_tax_point(r.tax_point_basis, tax_date, v_service, v_invoice), tax_date));$b$),
        ('fn_sale_book', 1, 'in_price BOOLEAN)', 'in_price BOOLEAN, tax_date DATE)'),
        ('fn_sale_book', 1, 'x.tax_class, p_tax_date, x.base', 'x.tax_class, COALESCE(x.tax_date, p_tax_date), x.base'),
        ('fn_payout_quote', 1, 'v_diff NUMERIC := 0; j BIGINT;', 'v_diff NUMERIC := 0; j BIGINT; v_day DATE; v_service DATE; v_bill BIGINT; v_payer BIGINT; v_adv RECORD;'),
        ('fn_payout_quote', 1, 'fn_applicable_taxes(v_owner.crm_account_id, v_cm.country_id, fn_jurisdiction_today(v_cm.country_id)) t);',
                               'fn_applicable_taxes(v_owner.crm_account_id, v_cm.country_id, v_day, v_bill, v_payer, v_service, v_today) t);'),
        ('fn_payout_quote', 1, '    v_rules := ARRAY(SELECT t FROM fn_applicable_taxes',
$b$    v_day := fn_jurisdiction_today(v_cm.country_id);
    v_service := fn_service_date(p_campaign, p_community, v_cm.country_id);
    SELECT a.country_id, a.b2b_status INTO v_adv FROM crm_account a WHERE a.crm_account_id = v_c.advertiser_id;
    SELECT e.legal_entity_id INTO v_bill FROM fn_select_entity('BILLING', v_adv.country_id, v_cm.country_id, v_adv.b2b_status, cur, 'AD_PLACEMENT', v_today) e;
    SELECT e.legal_entity_id INTO v_payer FROM fn_select_entity('PAYOUT', v_adv.country_id, v_cm.country_id, v_owner.b2b_status, local_cur, 'AD_PLACEMENT', v_today) e;
    v_rules := ARRAY(SELECT t FROM fn_applicable_taxes$b$),
        ('fn_payout_quote', 1, $a$'borne', r.borne_by_payer);$a$,
            $b$'borne', r.borne_by_payer, 'tax_date', fn_open_tax_date(CASE WHEN r.tax_type = 'WHT' THEN v_payer ELSE v_bill END,
                                                      fn_tax_point(r.tax_point_basis, v_day, v_service, v_today), v_day));$b$),
        ('fn_campaign_payout', 1, 'withholding_amount, billing_rule_id, payout_rule_id, advertiser_billed)', 'withholding_amount, billing_rule_id, payout_rule_id, advertiser_billed, service_date)'),
        ('fn_campaign_payout', 1, 'v_bill.entity_rule_id, v_pay.entity_rule_id, s.billed)',
            'v_bill.entity_rule_id, v_pay.entity_rule_id, s.billed, fn_service_date(p_campaign, p_community, CASE WHEN s.billed THEN s.country_id ELSE v_cm.country_id END))'),
        ('fn_campaign_payout', 1, 'reason_code TEXT, borne BOOLEAN)', 'reason_code TEXT, borne BOOLEAN, tax_date DATE)'),
        -- stopajı kesen, ödemeyi yapan tüzel kişiliktir
        ('fn_campaign_payout', 1, 'VALUES (v_now, v_txn, v_bill.legal_entity_id, (SELECT t.jurisdiction_id',
            $b$VALUES (v_now, v_txn, CASE WHEN x.tax_type = 'WHT' THEN v_pay.legal_entity_id ELSE v_bill.legal_entity_id END, (SELECT t.jurisdiction_id$b$),
        ('fn_campaign_payout', 1, $a$'LINE', fn_jurisdiction_today(v_cm.country_id), x.base$a$, $b$'LINE', x.tax_date, x.base$b$),
        ('fn_registration_record', 1, 'fn_applicable_taxes(f.owner_id, o.jurisdiction_id, f.occurred_at::DATE)',
            'fn_applicable_taxes(f.owner_id, o.jurisdiction_id, f.occurred_at::DATE, o.legal_entity_id, o.legal_entity_id, f.service_date)'),
        ('fn_sale_registration_correct', 1, 'fn_sale_rules(f.advertiser_id, p_entity, f.local_day)',
            'fn_sale_rules(f.advertiser_id, p_entity, f.local_day, FALSE, f.service_date)')
      ) AS x(fn, n, a, b) LOOP
        SELECT pg_get_functiondef(f.oid) INTO STRICT v_def FROM pg_proc f WHERE f.proname = p.fn AND f.pronamespace = 'magfi'::regnamespace;
        v_def := replace(v_def, chr(13), '');
        v_a := replace(p.a, chr(13), '');
        IF (length(v_def) - length(replace(v_def, v_a, ''))) / length(v_a) <> p.n THEN
            RAISE EXCEPTION '615: % içinde beklenen parça bulunamadı: %', p.fn, p.a;
        END IF;
        EXECUTE replace(v_def, v_a, replace(p.b, chr(13), ''));
    END LOOP;
END $do$;

-- ---------------------------------------------------------------------
-- 5. Dönemsel vergiler, tüzel kişilik ve ay bazında
-- ---------------------------------------------------------------------
-- Tüzel kişiliğin aylık kazancı (gelir − gider), fonksiyonel para biriminde. Dönemsel vergilerin kendisi deftere yazılmaz, düşülmez.
CREATE VIEW v_entity_profit AS
SELECT x.legal_entity_id, x.period_month, x.functional_currency, sum(x.amount * COALESCE(x.rate, 0)) AS profit,
       count(*) FILTER (WHERE x.rate IS NULL) AS missing_rates
  FROM (SELECT je.legal_entity_id, date_trunc('month', je.entry_date)::DATE AS period_month, le.functional_currency, l.currency_code, l.posted_at,
               sum(l.credit - l.debit) AS amount,
               CASE WHEN l.currency_code = le.functional_currency THEN 1
                    ELSE (SELECT r.rate FROM fn_fx_rate_at(l.currency_code, le.functional_currency, l.posted_at) r) END AS rate
          FROM ledger_line l JOIN account a USING (account_id) JOIN journal_entry je USING (journal_entry_id) JOIN legal_entity le ON le.legal_entity_id = je.legal_entity_id
         WHERE a.account_type IN ('COMMISSION_INCOME','FX_SPREAD_INCOME','FEE_INCOME','INTERCOMPANY_INCOME','FX_GAIN_LOSS','ROUNDING','FEE_EXPENSE',
                                  'WRITE_OFF','SALES_TAX_EXPENSE','WHT_EXPENSE','PROMOTION_EXPENSE','INTERCOMPANY_EXPENSE')
         GROUP BY 1, 2, 3, 4, 5) x
 GROUP BY 1, 2, 3;

CREATE OR REPLACE VIEW v_periodic_tax AS
WITH rev AS (
    SELECT t.rule_code, t.version, t.tax_type, t.rate, t.threshold_amount, j.iso_country_code, j.reporting_currency,
           COALESCE(f.billing_entity_id, i.legal_entity_id) AS legal_entity_id, date_trunc('month', p.day)::DATE AS period_month,
           -- reklamverene satışta hasılat harcamanın tamamıdır, fiyatın içindeki ISS düşülmez (S27)
           (CASE WHEN f.advertiser_billed THEN f.amount - f.corrected_amount
                 ELSE l.net_amount - COALESCE((SELECT sum(cn.net_amount) FROM credit_note cn WHERE cn.original_invoice_id = l.invoice_id AND cn.status = 'ISSUED'), 0) END
            * CASE WHEN f.currency_code = j.reporting_currency THEN 1 ELSE fx.rate END * sh.share) AS revenue
      FROM tax_rule t JOIN jurisdiction j USING (jurisdiction_id)
      JOIN financial_transaction f ON f.transaction_type = 'PAYOUT' AND f.status = 'POSTED'
      JOIN invoice_line l ON l.transaction_id = f.transaction_id AND l.transaction_occurred_at = f.occurred_at
      JOIN invoice i ON i.invoice_id = l.invoice_id AND i.direction = 'ISSUED_BY_MAGFI'
       AND NOT EXISTS (SELECT 1 FROM invoice n WHERE n.replaces_invoice_id = i.invoice_id)   -- yerine yenisi kesilen fatura iki kez sayılmaz
      CROSS JOIN LATERAL (SELECT fn_tax_point(t.tax_point_basis, f.tax_point_date, f.service_date, i.issue_date) AS day) p
      CROSS JOIN LATERAL (SELECT fn_supply_share(t.place_of_supply_basis, t.jurisdiction_id, f.campaign_id, f.community_id,
                                                 f.owner_country_id, f.advertiser_country_id, f.billing_entity_id) AS share) sh
      LEFT JOIN LATERAL (SELECT COALESCE((SELECT k.rate FROM fn_fx_pick(f.currency_code, j.reporting_currency, t.jurisdiction_id, 'TAX_REPORTING', f.occurred_at) k),
                                         (SELECT r.rate FROM fx_rate r WHERE r.base_currency = f.currency_code AND r.quote_currency = j.reporting_currency
                                             AND r.rate_type = 'BUY' AND r.review_status = 'ACCEPTED' AND r.valid_from <= f.occurred_at
                                           ORDER BY r.valid_from DESC LIMIT 1)) AS rate
                          WHERE f.currency_code <> j.reporting_currency AND sh.share > 0) fx ON TRUE
     WHERE t.tax_class = 'PERIODIC' AND t.base_method <> 'PERIOD_PROFIT' AND t.valid_period @> p.day AND sh.share > 0
       AND t.customer_status IN ('ANY', CASE WHEN f.advertiser_billed THEN f.advertiser_status ELSE f.owner_status END)
       AND (t.entity_tax_regime = fn_entity_regime(COALESCE(f.billing_entity_id, i.legal_entity_id), t.jurisdiction_id, p.day)
            OR (t.entity_tax_regime = 'ANY' AND NOT EXISTS (   -- rejime özel kural varsa genel kural uygulanmaz
                 SELECT 1 FROM tax_rule s WHERE s.tax_class = 'PERIODIC' AND s.jurisdiction_id = t.jurisdiction_id AND s.tax_type = t.tax_type
                    AND s.service_type = t.service_type AND s.valid_period @> p.day
                    AND s.entity_tax_regime = fn_entity_regime(COALESCE(f.billing_entity_id, i.legal_entity_id), t.jurisdiction_id, p.day))))
), m AS (
    SELECT rule_code, version, tax_type, rate, threshold_amount, iso_country_code, reporting_currency, legal_entity_id, period_month,
           round(sum(revenue), 2) AS revenue, count(*) FILTER (WHERE revenue IS NULL) AS missing_rates
      FROM rev GROUP BY 1, 2, 3, 4, 5, 6, 7, 8, 9
), y AS (
    SELECT m.*, sum(m.revenue) OVER (PARTITION BY m.legal_entity_id, m.iso_country_code, m.tax_type, date_part('year', m.period_month) ORDER BY m.period_month) AS year_to_date,
           COALESCE((SELECT sum(p.revenue) FROM m p WHERE p.legal_entity_id = m.legal_entity_id AND p.iso_country_code = m.iso_country_code AND p.tax_type = m.tax_type
                        AND date_part('year', p.period_month) = date_part('year', m.period_month) - 1), 0) AS previous_year
      FROM m
), profit AS (   -- kurumlar vergisi: yılbaşından biriken kazanç üzerinden; önceki aylarda hesaplanan düşülür, zarar önceki kazancı azaltır
    SELECT t.rule_code, t.version, t.tax_type, t.rate, t.threshold_amount, j.iso_country_code, e.functional_currency, e.legal_entity_id, e.period_month,
           round(e.profit, 2) AS profit, e.missing_rates,
           round(sum(e.profit) OVER w, 2) AS ytd
      FROM v_entity_profit e JOIN legal_entity le USING (legal_entity_id) JOIN jurisdiction j ON j.jurisdiction_id = le.registration_country_id
      JOIN tax_rule t ON t.jurisdiction_id = j.jurisdiction_id AND t.tax_class = 'PERIODIC' AND t.base_method = 'PERIOD_PROFIT' AND t.valid_period @> e.period_month
       AND (t.entity_tax_regime = fn_entity_regime(e.legal_entity_id, j.jurisdiction_id, e.period_month)
            OR (t.entity_tax_regime = 'ANY' AND NOT EXISTS (SELECT 1 FROM tax_rule s WHERE s.tax_class = 'PERIODIC' AND s.jurisdiction_id = t.jurisdiction_id
                 AND s.tax_type = t.tax_type AND s.service_type = t.service_type AND s.valid_period @> e.period_month
                 AND s.entity_tax_regime = fn_entity_regime(e.legal_entity_id, j.jurisdiction_id, e.period_month))))
    WINDOW w AS (PARTITION BY e.legal_entity_id, t.tax_type, date_part('year', e.period_month) ORDER BY e.period_month)
), due AS (
    SELECT p.*, p.ytd > COALESCE(p.threshold_amount, 0) AS is_due,
           CASE WHEN p.ytd > COALESCE(p.threshold_amount, 0) THEN round(p.ytd * p.rate, 2) ELSE 0 END AS tax_ytd FROM profit p
)
SELECT y.period_month, y.iso_country_code, y.tax_type, y.rule_code, y.version, y.rate, y.reporting_currency AS currency_code, y.revenue, y.year_to_date,
       y.threshold_amount, (GREATEST(y.year_to_date, y.previous_year) > COALESCE(y.threshold_amount, 0)) AS is_due,
       CASE WHEN GREATEST(y.year_to_date, y.previous_year) > COALESCE(y.threshold_amount, 0) THEN round(y.revenue * y.rate, 2) ELSE 0 END AS tax_amount,
       y.missing_rates, y.legal_entity_id, le.legal_name AS legal_entity
  FROM y JOIN legal_entity le USING (legal_entity_id)
UNION ALL
SELECT d.period_month, d.iso_country_code, d.tax_type, d.rule_code, d.version, d.rate, d.functional_currency, d.profit, d.ytd, d.threshold_amount, d.is_due,
       d.tax_ytd - COALESCE(lag(d.tax_ytd) OVER (PARTITION BY d.legal_entity_id, d.tax_type, date_part('year', d.period_month) ORDER BY d.period_month), 0),
       d.missing_rates, d.legal_entity_id, le.legal_name
  FROM due d JOIN legal_entity le USING (legal_entity_id);

GRANT SELECT ON v_entity_profit TO magfi_app, magfi_reporting, magfi_auditor;
GRANT EXECUTE ON FUNCTION fn_entity_regime(BIGINT, BIGINT, DATE), fn_tax_point(TEXT, DATE, DATE, DATE), fn_open_tax_date(BIGINT, DATE, DATE),
    fn_service_date(BIGINT, BIGINT, BIGINT), fn_applicable_taxes(BIGINT, BIGINT, DATE, BIGINT, BIGINT, DATE, DATE),
    fn_sale_rules(BIGINT, BIGINT, DATE, BOOLEAN, DATE, DATE),
    fn_obligation_set(BIGINT, BIGINT, BOOLEAN, BOOLEAN, BOOLEAN, BOOLEAN, TEXT, TEXT, TEXT, DATE, BIGINT, TEXT) TO magfi_app;
