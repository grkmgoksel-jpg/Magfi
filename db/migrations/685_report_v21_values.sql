-- =====================================================================
-- 685 · Rapor sürümleri arasında değişen değerler son rapora (v2.1) göre (FR-22, FR-27, FR-44, DR-19)
--   · Suudi Arabistan finansal kayıt ve fatura saklama süresi 10 → 6 yıl (VAT Uygulama Yönetmeliği m. 66).
--     KYC ve AML 10 yıldır; ayrı kayıt türüdür, ayrı kanuna dayanır ve değişmez.
--   · Romanya mali tabloları 10 yıl (muhasebe kayıtları 5 yıl kalır).
--   · Kazakistan stopajı %15 → %20 (2026'dan itibaren reklam, yurt dışında ifa edilse de Kazakistan kaynaklıdır).
--   · Suudi Arabistan stopajı %20 → %5: v2.1 oranı ödeme türüne göre ayırır, %20 yalnız yönetim ücretidir; reklam hizmeti S5'te %5'tir.
--   · Türkiye'de %0 stopaj yalnız tam mükellef kurumadır; dar mükellef kuruma %15 (KVK m. 30). Kural artık ödemeyi alanın
--     o ülkede mukim olup olmadığına da bakar (tax_rule.recipient_residency).
--   Elle değiştirilmiş satırlara dokunulmaz. Vergi satırında kullanılmış oran yerinde değişmez: eski sürüm bugün kapanır,
--   yenisi bugünden başlar (S10). Saklama satırı 525'teki gerekçeyle yerinde düzeltilir.
-- =====================================================================
SET search_path = magfi, public;

-- ---------- Saklama süreleri ----------
UPDATE retention_policy p
   SET retention_years = 6, legal_basis = 'VAT Uygulama Yönetmeliği m. 66 (en az 6 yıl)'
  FROM jurisdiction j
 WHERE j.jurisdiction_id = p.jurisdiction_id AND j.iso_country_code = 'SA' AND j.level = 'COUNTRY'
   AND p.record_type IN ('FINANCIAL', 'INVOICE')
   AND p.retention_years = 10 AND p.legal_basis = 'Ticari Defterler Kanunu';

INSERT INTO retention_policy (jurisdiction_id, record_type, retention_years, start_rule, legal_basis, valid_period)
SELECT j.jurisdiction_id, 'FINANCIAL_STATEMENT', 10, 'NEXT_FY_JULY_1', 'Legea 82/1991 (yıllık mali tablolar)', daterange('2025-01-01', NULL)
  FROM jurisdiction j
 WHERE j.iso_country_code = 'RO' AND j.level = 'COUNTRY'
   AND NOT EXISTS (SELECT 1 FROM retention_policy p WHERE p.jurisdiction_id = j.jurisdiction_id AND p.record_type = 'FINANCIAL_STATEMENT');

-- ---------- Stopaj kuralı ödemeyi alanın mukimliğine de bağlanır ----------
ALTER TABLE tax_rule ADD COLUMN recipient_residency TEXT NOT NULL DEFAULT 'ANY'
    CHECK (recipient_residency IN ('ANY','RESIDENT','NON_RESIDENT'));
COMMENT ON COLUMN tax_rule.recipient_residency IS
    'Ödemeyi alan kuralın ülkesinde vergi mukimi mi: ANY fark etmez, RESIDENT yalnız tam mükellef, NON_RESIDENT yalnız dar mükellef';
ALTER TABLE tax_rule DROP CONSTRAINT tax_rule_no_overlap;
ALTER TABLE tax_rule ADD CONSTRAINT tax_rule_no_overlap EXCLUDE USING gist (jurisdiction_id WITH =, tax_type WITH =, customer_status WITH =,
    service_type WITH =, entity_tax_regime WITH =, place_of_supply_basis WITH =, recipient_residency WITH =, valid_period WITH &&);
UPDATE tax_rule SET recipient_residency = 'RESIDENT' WHERE rule_code = 'TR-STOPAJ-KURUM' AND rate = 0;

-- ---------- Oranlar ----------
DO $do$
DECLARE x RECORD; r tax_rule; v_day DATE;
BEGIN
    FOR x IN SELECT * FROM (VALUES ('KZ-WHT', 0.15, 0.20), ('SA-WHT', 0.20, 0.05)) AS v(code, old_rate, new_rate) LOOP
        SELECT * INTO r FROM tax_rule WHERE rule_code = x.code AND rate = x.old_rate AND upper_inf(valid_period) ORDER BY version DESC LIMIT 1;
        CONTINUE WHEN NOT FOUND;
        v_day := fn_jurisdiction_today(r.jurisdiction_id);
        IF lower(r.valid_period) >= v_day OR NOT EXISTS (SELECT 1 FROM tax_line WHERE tax_rule_id = r.tax_rule_id) THEN
            UPDATE tax_rule SET rate = x.new_rate WHERE tax_rule_id = r.tax_rule_id;
            CONTINUE;
        END IF;
        UPDATE tax_rule SET valid_period = daterange(lower(r.valid_period), v_day) WHERE tax_rule_id = r.tax_rule_id;
        INSERT INTO tax_rule (rule_code, version, jurisdiction_id, tax_type, tax_class, customer_status, service_type, entity_tax_regime,
            place_of_supply_basis, rate, base_method, liable_party, reason_code, rounding_level, tax_point_basis, threshold_amount, valid_period,
            requires_registration, borne_by_payer, global_threshold_amount, global_threshold_currency, recipient_residency)
        VALUES (r.rule_code, (SELECT max(version) + 1 FROM tax_rule WHERE rule_code = r.rule_code), r.jurisdiction_id, r.tax_type, r.tax_class,
            r.customer_status, r.service_type, r.entity_tax_regime, r.place_of_supply_basis, x.new_rate, r.base_method, r.liable_party, r.reason_code,
            r.rounding_level, r.tax_point_basis, r.threshold_amount, daterange(v_day, NULL), r.requires_registration, r.borne_by_payer,
            r.global_threshold_amount, r.global_threshold_currency, r.recipient_residency);
    END LOOP;
END $do$;

-- ---------- Kural seçimi ve yeni sürüm ----------
DO $do$
DECLARE p RECORD; v_def TEXT; v_a TEXT;
BEGIN
    FOR p IN SELECT * FROM (VALUES
        ('fn_applicable_taxes', $a$AND t.customer_status IN (o.b2b_status, 'ANY')$a$,
            $b$AND t.customer_status IN (o.b2b_status, 'ANY')
       AND t.recipient_residency IN ('ANY', CASE WHEN COALESCE(o.tax_residence_country_id, o.country_id) = p_country THEN 'RESIDENT' ELSE 'NON_RESIDENT' END)$b$),
        ('fn_applicable_taxes', '(t.customer_status = o.b2b_status) DESC;', $b$(t.customer_status = o.b2b_status) DESC, (t.recipient_residency <> 'ANY') DESC;$b$),
        -- Yeni sürüm, girilmeyen mukimlik ve kayıt koşulunu önceki sürümden alır: koşul sessizce düşmesin
        ('fn_tax_rule_add', 'DECLARE v INT;', 'DECLARE v INT; o tax_rule;'),
        ('fn_tax_rule_add', '    INSERT INTO tax_rule (', '    SELECT * INTO o FROM tax_rule WHERE rule_code = p_code ORDER BY version DESC LIMIT 1;
    INSERT INTO tax_rule ('),
        ('fn_tax_rule_add', 'tax_point_basis, entity_tax_regime, valid_period)', 'tax_point_basis, entity_tax_regime, recipient_residency, requires_registration, valid_period)'),
        ('fn_tax_rule_add', 'r.entity_tax_regime, daterange(p_from, p_to))',
            $b$r.entity_tax_regime, COALESCE(r.recipient_residency, o.recipient_residency, 'ANY'),
            COALESCE(r.requires_registration, o.requires_registration, FALSE), daterange(p_from, p_to))$b$)
      ) AS x(fn, a, b) LOOP
        SELECT pg_get_functiondef(f.oid) INTO STRICT v_def FROM pg_proc f WHERE f.proname = p.fn AND f.pronamespace = 'magfi'::regnamespace;
        v_def := replace(v_def, chr(13), '');
        v_a := replace(p.a, chr(13), '');
        IF (length(v_def) - length(replace(v_def, v_a, ''))) / length(v_a) <> 1 THEN
            RAISE EXCEPTION '685: % içinde beklenen parça bulunamadı: %', p.fn, p.a;
        END IF;
        EXECUTE replace(v_def, v_a, replace(p.b, chr(13), ''));
    END LOOP;
END $do$;
