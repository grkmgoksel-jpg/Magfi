-- =====================================================================
-- 690 · Vergi kaydı kuralının eksik parçaları (FR-32, S4)
--   · Kazakistan ve Suudi Arabistan'da yabancı sağlayıcının tetikleyicisi hacim eşiği değil ilk B2C ödemesidir. Kazakistan'da
--     süre bir aydır; Suudi Arabistan'da kayıt yükümlülüğü ilk satış gününden başlar. Yerleşik tüzel kişilikte eşik vardır:
--     Kazakistan 43.250.000 KZT (10.000 AHE, 2026), Suudi Arabistan 375.000 SAR.
--   · Bu iki ülkenin KDV kuralı kayıt tamamlanınca devreye girer (requires_registration).
--   · Eşikli rejimde uyarı, eşiğin tanımlı oranında (registration_warn_ratio) üretilir.
--   · Kuralın başlangıcı veridir: kayıt tarihi ya da tetikleyici tarihi (registration_effective_basis); aradaki ödemelere düzeltme satırı yazılır.
--   · Son kayıt tarihi geçerse uyarı uyum sorumlusuna yükseltilir (REGISTRATION_OVERDUE).
--   · Tetikleyici ve kayıt günleri o ülkenin saatiyle hesaplanır (S4: Almatı saati); önceden tüzel kişiliğin günüydü.
--   · Tetikleyici, eşik, süre ve başlangıç Finans → Kurallar'dan girilir (fn_registration_rule_set).
-- =====================================================================
SET search_path = magfi, public;

ALTER TABLE entity_jurisdiction_obligation
    ADD COLUMN registration_warn_ratio NUMERIC(5,4) NOT NULL DEFAULT 1 CHECK (registration_warn_ratio > 0 AND registration_warn_ratio <= 1),
    ADD COLUMN registration_effective_basis TEXT NOT NULL DEFAULT 'REGISTRATION_DATE'
        CHECK (registration_effective_basis IN ('REGISTRATION_DATE','TRIGGER_DATE')),
    ADD COLUMN rules_effective_on DATE,
    ADD COLUMN registration_escalated_at TIMESTAMPTZ;
COMMENT ON COLUMN entity_jurisdiction_obligation.registration_warn_ratio IS 'FR-32: satış, eşiğin bu oranına ulaşınca uyarı üretilir (0,8 = %80)';
COMMENT ON COLUMN entity_jurisdiction_obligation.registration_effective_basis IS 'FR-32: kayda bağlı vergi kuralı kayıt tarihinden mi tetikleyici tarihinden mi uygulanır';
COMMENT ON COLUMN entity_jurisdiction_obligation.rules_effective_on IS 'Kayda bağlı kuralların uygulandığı ilk gün; kayıt girilince hesaplanır';
COMMENT ON COLUMN entity_jurisdiction_obligation.registration_escalated_at IS 'Son kayıt tarihi geçtiği için uyum sorumlusuna yükseltildiği an';

-- ---------- Ülke verisi (v2.1 §2.4, §2.5) ----------
-- Kayıtlı görünüp tarihi olmayan yükümlülük, başlangıcından beri kayıtlı sayılır: KDV'si kesilmeye devam eder
UPDATE entity_jurisdiction_obligation e SET registered_on = lower(e.valid_period)
  FROM jurisdiction j
 WHERE j.jurisdiction_id = e.jurisdiction_id AND j.level = 'COUNTRY' AND j.iso_country_code IN ('KZ','SA')
   AND e.registration_status = 'REGISTERED' AND e.registered_on IS NULL;
UPDATE entity_jurisdiction_obligation e
   SET registration_trigger = 'FIRST_B2C_PAYMENT',
       registration_deadline = CASE j.iso_country_code WHEN 'KZ' THEN INTERVAL '1 month' ELSE INTERVAL '0 days' END,
       registration_effective_basis = CASE j.iso_country_code WHEN 'KZ' THEN 'REGISTRATION_DATE' ELSE 'TRIGGER_DATE' END,
       registration_status = CASE e.registration_status WHEN 'NOT_REQUIRED' THEN 'NOT_REGISTERED' ELSE e.registration_status END
  FROM jurisdiction j, legal_entity le
 WHERE j.jurisdiction_id = e.jurisdiction_id AND j.level = 'COUNTRY' AND j.iso_country_code IN ('KZ','SA')
   AND le.legal_entity_id = e.legal_entity_id AND le.registration_country_id <> e.jurisdiction_id
   AND e.registration_trigger = 'NONE';
UPDATE entity_jurisdiction_obligation e
   SET registration_trigger = 'THRESHOLD',
       registration_threshold = CASE j.iso_country_code WHEN 'KZ' THEN 43250000 ELSE 375000 END, threshold_currency = j.reporting_currency,
       registration_status = CASE e.registration_status WHEN 'NOT_REQUIRED' THEN 'NOT_REGISTERED' ELSE e.registration_status END
  FROM jurisdiction j, legal_entity le
 WHERE j.jurisdiction_id = e.jurisdiction_id AND j.level = 'COUNTRY' AND j.iso_country_code IN ('KZ','SA')
   AND le.legal_entity_id = e.legal_entity_id AND le.registration_country_id = e.jurisdiction_id
   AND e.registration_trigger = 'NONE';
UPDATE tax_rule SET requires_registration = TRUE WHERE rule_code IN ('KZ-QQS','SA-VAT') AND NOT requires_registration;

-- ---------- Fonksiyonlar ----------
DO $do$
DECLARE p RECORD; v_def TEXT; v_a TEXT;
BEGIN
    FOR p IN SELECT * FROM (VALUES
        ('fn_applicable_taxes', 'e.registered_on <= x.day', 'COALESCE(e.rules_effective_on, e.registered_on) <= x.day'),
        ('fn_sale_rules',       'e.registered_on <= x.day', 'COALESCE(e.rules_effective_on, e.registered_on) <= x.day'),
        ('fn_registration_threshold_check', 'IF v_sales < o.registration_threshold THEN', 'IF v_sales < o.registration_threshold * o.registration_warn_ratio THEN'),
        ('fn_registration_threshold_check', 'v_today := fn_entity_today(v_ent);', 'v_today := fn_jurisdiction_today(o.jurisdiction_id);'),
        ('fn_registration_threshold_check', $a$format('satış %s %s ≥ eşik %s %s', trim_scale(round(v_sales, 2)), v_cur, trim_scale(o.registration_threshold), v_cur)$a$,
            $b$format('satış %s %s, eşik %s %s', trim_scale(round(v_sales, 2)), v_cur, trim_scale(o.registration_threshold), v_cur)$b$),
        ('fn_registration_record', 'v_n INT := 0; v_today DATE;', 'v_n INT := 0; v_today DATE; v_from DATE; v_tz TEXT;'),
        ('fn_registration_record', 'OR p_registered_on IS NULL OR p_registered_on > v_today', 'OR p_registered_on IS NULL OR p_registered_on > fn_jurisdiction_today(o.jurisdiction_id)'),
        ('fn_registration_record', $a$    UPDATE entity_jurisdiction_obligation SET registration_status = 'REGISTERED', registered_on = p_registered_on
     WHERE obligation_id = p_obligation;$a$, $b$    -- FR-32: kuralın başlangıcı kayıt tarihi ya da tetikleyici tarihidir
    v_from := CASE WHEN o.registration_effective_basis = 'TRIGGER_DATE' THEN LEAST(o.threshold_reached_on, p_registered_on) ELSE p_registered_on END;
    SELECT time_zone INTO v_tz FROM jurisdiction WHERE jurisdiction_id = o.jurisdiction_id;
    UPDATE entity_jurisdiction_obligation SET registration_status = 'REGISTERED', registered_on = p_registered_on, rules_effective_on = v_from
     WHERE obligation_id = p_obligation
        OR (legal_entity_id = o.legal_entity_id AND jurisdiction_id = o.jurisdiction_id AND registration_status IN ('NOT_REGISTERED','PENDING')
            AND valid_period && daterange(v_from, NULL));   -- tetikleyiciden sonra açılmış ya da kapanmış sürümler$b$),
        ('fn_registration_record', 'AND ft.occurred_at::DATE >= p_registered_on', 'AND (ft.occurred_at AT TIME ZONE v_tz)::DATE >= v_from'),
        ('fn_registration_record', 'fn_applicable_taxes(f.owner_id, o.jurisdiction_id, f.occurred_at::DATE,', 'fn_applicable_taxes(f.owner_id, o.jurisdiction_id, (f.occurred_at AT TIME ZONE v_tz)::DATE,'),
        ('fn_registration_record', 'fn_sale_registration_correct(o.legal_entity_id, o.jurisdiction_id, p_registered_on, p_actor)',
                                   'fn_sale_registration_correct(o.legal_entity_id, o.jurisdiction_id, v_from, p_actor)'),
        ('fn_obligation_set', 'threshold_reached_on, registration_due_on, valid_period)',
            'threshold_reached_on, registration_due_on, registration_warn_ratio, registration_effective_basis, rules_effective_on, registration_escalated_at, valid_period)'),
        ('fn_obligation_set', 'o.threshold_reached_on, o.registration_due_on, daterange(p_from, v_next))',
            $b$o.threshold_reached_on, o.registration_due_on, COALESCE(o.registration_warn_ratio, 1),
        COALESCE(o.registration_effective_basis, 'REGISTRATION_DATE'), o.rules_effective_on, o.registration_escalated_at, daterange(p_from, v_next))$b$)
      ) AS x(fn, a, b) LOOP
        SELECT pg_get_functiondef(f.oid) INTO STRICT v_def FROM pg_proc f WHERE f.proname = p.fn AND f.pronamespace = 'magfi'::regnamespace;
        v_def := replace(v_def, chr(13), '');
        v_a := replace(p.a, chr(13), '');
        IF (length(v_def) - length(replace(v_def, v_a, ''))) / length(v_a) <> 1 THEN
            RAISE EXCEPTION '690: % içinde beklenen parça bulunamadı: %', p.fn, p.a;
        END IF;
        EXECUTE replace(v_def, v_a, replace(p.b, chr(13), ''));
    END LOOP;
END $do$;

-- Kayıt kuralını tanımlar. Kayıtlı ya da kaydı bekleyen yükümlülüğün durumu değişmez
CREATE FUNCTION fn_registration_rule_set(p_obligation BIGINT, p_trigger TEXT, p_threshold NUMERIC, p_currency TEXT, p_warn_ratio NUMERIC,
                                         p_deadline INTERVAL, p_basis TEXT, p_actor BIGINT) RETURNS VOID
LANGUAGE plpgsql SECURITY DEFINER SET search_path = magfi, public AS $$
BEGIN
    IF NOT fn_is_finance(p_actor) THEN RAISE EXCEPTION 'Kayıt kuralını finans tanımlar' USING ERRCODE = '42501'; END IF;
    IF p_trigger IS NULL OR p_trigger NOT IN ('NONE','THRESHOLD','FIRST_B2C_PAYMENT') OR COALESCE(p_basis, '') NOT IN ('REGISTRATION_DATE','TRIGGER_DATE')
       OR (p_trigger = 'THRESHOLD' AND (COALESCE(p_threshold, 0) <= 0 OR p_currency IS NULL))
       OR (p_trigger <> 'NONE' AND (p_deadline IS NULL OR p_deadline < INTERVAL '0' OR p_deadline > INTERVAL '1 year'))
       OR COALESCE(p_warn_ratio, 1) <= 0 OR COALESCE(p_warn_ratio, 1) > 1 THEN
        RAISE EXCEPTION 'Kayıt kuralı geçersiz: % / % / %', p_trigger, p_threshold, p_deadline USING ERRCODE = 'MG090';
    END IF;
    UPDATE entity_jurisdiction_obligation
       SET registration_trigger = p_trigger,
           registration_threshold = CASE WHEN p_trigger = 'THRESHOLD' THEN p_threshold END,
           threshold_currency = CASE WHEN p_trigger = 'THRESHOLD' THEN p_currency END,
           registration_warn_ratio = CASE WHEN p_trigger = 'THRESHOLD' THEN COALESCE(p_warn_ratio, 1) ELSE 1 END,
           registration_deadline = CASE WHEN p_trigger <> 'NONE' THEN p_deadline END,
           registration_effective_basis = p_basis,
           registration_status = CASE WHEN registration_status IN ('REGISTERED','PENDING') THEN registration_status
                                      WHEN p_trigger = 'NONE' THEN 'NOT_REQUIRED' ELSE 'NOT_REGISTERED' END
     WHERE obligation_id = p_obligation;
    IF NOT FOUND THEN RAISE EXCEPTION 'Yükümlülük bulunamadı' USING ERRCODE = 'P0002'; END IF;
END $$;

-- S4: son kayıt tarihine kadar kayıt girilmediyse uyarı uyum sorumlusuna yükseltilir (yükümlülük başına bir kez)
CREATE FUNCTION fn_registration_escalate() RETURNS INT LANGUAGE plpgsql SECURITY DEFINER SET search_path = magfi, public AS $$
DECLARE o RECORD; s RECORD; v_n INT := 0;
BEGIN
    FOR o IN SELECT e.obligation_id, e.registration_due_on, j.name AS country
               FROM entity_jurisdiction_obligation e JOIN jurisdiction j USING (jurisdiction_id)
              WHERE e.registration_status = 'PENDING' AND e.registration_escalated_at IS NULL
                AND e.registration_due_on < fn_jurisdiction_today(e.jurisdiction_id) AND e.valid_period @> fn_jurisdiction_today(e.jurisdiction_id)
                FOR UPDATE OF e LOOP
        PERFORM set_config('magfi.reason', 'Son kayıt tarihi geçti (otomatik)', true);
        UPDATE entity_jurisdiction_obligation SET registration_escalated_at = now() WHERE obligation_id = o.obligation_id;
        FOR s IN SELECT crm_account_id FROM crm_account WHERE role IN ('COMPLIANCE','PLATFORM_ADMIN') AND anonymized_at IS NULL LOOP
            PERFORM fn_notify(s.crm_account_id, 'REGISTRATION_OVERDUE',
                              jsonb_build_object('country', o.country, 'due', to_char(o.registration_due_on, 'DD.MM.YYYY')), 'OBLIGATION', o.obligation_id);
        END LOOP;
        v_n := v_n + 1;
    END LOOP;
    RETURN v_n;
END $$;

INSERT INTO notification_template (template_code, description) VALUES ('REGISTRATION_OVERDUE', 'Vergi kaydının son tarihi geçti');
INSERT INTO error_code (sqlstate, name, category, http_status, is_retryable, message_tr, message_en) VALUES
 ('MG090','REGISTRATION_RULE_INVALID','VALIDATION',400,FALSE,
  'Kayıt kuralı geçersiz: eşikli tetikleyicide tutar ve para birimi, her tetikleyicide en çok bir yıllık süre gerekir; uyarı oranı %1–100 olmalıdır.',
  'Invalid registration rule: a threshold trigger needs an amount and currency, every trigger needs a period of at most one year, and the warning ratio must be 1–100%.');

REVOKE ALL ON FUNCTION fn_registration_rule_set(BIGINT, TEXT, NUMERIC, TEXT, NUMERIC, INTERVAL, TEXT, BIGINT), fn_registration_escalate() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION fn_registration_rule_set(BIGINT, TEXT, NUMERIC, TEXT, NUMERIC, INTERVAL, TEXT, BIGINT), fn_registration_escalate() TO magfi_app;
