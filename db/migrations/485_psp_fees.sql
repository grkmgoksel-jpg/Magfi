-- =====================================================================
-- 485 · PSP ücretleri ayrı gider kalemi (FR-55)
--   · psp_fee_rule: ödeme sağlayıcısının ücret tarifesi (TRANSACTION: onaylanan her kart yüklemesi; CHARGEBACK: her ters
--     ibraz), para birimine göre oran + sabit tutar, geçerlilik aralıklı ve çakışmasız; finans tanımlar (MG062).
--   · Ücret, olayla aynı işlemde ayrı bir FEE yevmiye kaydıyla yazılır: PSP ücret gideri (FEE_EXPENSE, B) / PSP takas (A),
--     çünkü sağlayıcı ücreti takas tutarından düşer. Reklamverenin cüzdanını ve platformun hizmet bedeli gelirini
--     (FEE_INCOME) değiştirmez; psp_fee tablosu her ücreti kural sürümüyle tutar.
--   · v_psp_fees: aylık, türe ve para birimine göre PSP ücret gideri.
-- =====================================================================
SET search_path = magfi, public;

INSERT INTO error_code (sqlstate, name, category, http_status, is_retryable, message_tr, message_en) VALUES
 ('MG062','PSP_FEE_RULE_INVALID','BUSINESS',422,FALSE,
  'PSP ücret kuralı geçersiz: oran 0–%20, sabit tutar 0 veya pozitif olmalı ve kural bugünden ya da ileri bir tarihten başlamalı.',
  'Invalid PSP fee rule: the rate must be 0–20%, the fixed amount 0 or positive, and the rule must start today or later.')
ON CONFLICT (sqlstate) DO NOTHING;

CREATE TABLE psp_fee_rule (
    psp_fee_rule_id BIGINT        GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    fee_type        TEXT          NOT NULL CHECK (fee_type IN ('TRANSACTION','CHARGEBACK')),
    currency_code   CHAR(3)       NOT NULL REFERENCES currency(currency_code),
    rate            NUMERIC(9,6)  NOT NULL DEFAULT 0 CHECK (rate BETWEEN 0 AND 0.2),
    fixed_amount    NUMERIC(19,4) NOT NULL DEFAULT 0 CHECK (fixed_amount >= 0),
    valid_period    DATERANGE     NOT NULL CHECK (NOT isempty(valid_period)),
    created_by      BIGINT        REFERENCES crm_account(crm_account_id),
    created_at      TIMESTAMPTZ   NOT NULL DEFAULT now(),
    CONSTRAINT psp_fee_rule_no_overlap EXCLUDE USING gist (fee_type WITH =, currency_code WITH =, valid_period WITH &&)
);
CREATE TRIGGER psp_fee_rule_audit AFTER INSERT OR UPDATE OR DELETE ON psp_fee_rule
    FOR EACH ROW EXECUTE FUNCTION fn_audit_row('psp_fee_rule_id');

CREATE TABLE psp_fee (
    psp_fee_id       BIGINT        GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    fee_type         TEXT          NOT NULL CHECK (fee_type IN ('TRANSACTION','CHARGEBACK')),
    psp_fee_rule_id  BIGINT        NOT NULL REFERENCES psp_fee_rule(psp_fee_rule_id),
    topup_id         BIGINT        NOT NULL REFERENCES topup(topup_id),
    chargeback_id    BIGINT        REFERENCES chargeback(chargeback_id),
    base_amount      NUMERIC(19,4) NOT NULL CHECK (base_amount > 0),
    amount           NUMERIC(19,4) NOT NULL CHECK (amount > 0),
    currency_code    CHAR(3)       NOT NULL REFERENCES currency(currency_code),
    journal_entry_id BIGINT        NOT NULL REFERENCES journal_entry(journal_entry_id),
    created_at       TIMESTAMPTZ   NOT NULL DEFAULT now(),
    CONSTRAINT psp_fee_chargeback_link CHECK ((fee_type = 'CHARGEBACK') = (chargeback_id IS NOT NULL))
);
CREATE UNIQUE INDEX psp_fee_once_ix ON psp_fee (fee_type, topup_id, COALESCE(chargeback_id, 0));
CREATE TRIGGER psp_fee_append_only BEFORE UPDATE OR DELETE ON psp_fee FOR EACH ROW EXECUTE FUNCTION fn_append_only();

CREATE FUNCTION fn_psp_fee_rule_set(p_type TEXT, p_currency CHAR(3), p_rate NUMERIC, p_fixed NUMERIC, p_from DATE, p_actor BIGINT)
RETURNS BIGINT LANGUAGE plpgsql SET search_path = magfi, public AS $$
DECLARE v_id BIGINT;
BEGIN
    IF NOT EXISTS (SELECT 1 FROM crm_account WHERE crm_account_id = p_actor AND role IN ('FINANCE','PLATFORM_ADMIN')) THEN
        RAISE EXCEPTION 'PSP ücretini yalnız finans veya yönetici tanımlar' USING ERRCODE = '42501';
    END IF;
    IF p_type NOT IN ('TRANSACTION','CHARGEBACK') OR p_rate IS NULL OR p_rate < 0 OR p_rate > 0.2
       OR p_fixed IS NULL OR p_fixed < 0 OR (p_rate = 0 AND p_fixed = 0) OR p_from IS NULL OR p_from < current_date THEN
        RAISE EXCEPTION 'PSP ücret kuralı geçersiz' USING ERRCODE = 'MG062';
    END IF;
    UPDATE psp_fee_rule SET valid_period = daterange(lower(valid_period), p_from)
     WHERE fee_type = p_type AND currency_code = p_currency AND upper_inf(valid_period) AND lower(valid_period) < p_from;
    INSERT INTO psp_fee_rule (fee_type, currency_code, rate, fixed_amount, valid_period, created_by)
    VALUES (p_type, p_currency, p_rate, fn_round_money(p_fixed, p_currency), daterange(p_from, NULL), p_actor)
    RETURNING psp_fee_rule_id INTO v_id;
    RETURN v_id;
END $$;

-- Ücreti hesaplar ve ayrı FEE kaydıyla deftere yazar; kural yoksa ya da ücret 0 ise bir şey yapmaz
CREATE FUNCTION fn_psp_fee_post(p_type TEXT, p_topup BIGINT, p_chargeback BIGINT, p_base NUMERIC, p_currency CHAR(3),
                                p_ref TEXT, p_actor BIGINT) RETURNS NUMERIC
LANGUAGE plpgsql SET search_path = magfi, public AS $$
DECLARE r psp_fee_rule; v_fee NUMERIC; v_ent BIGINT := fn_default_entity(); v_je BIGINT; v_now TIMESTAMPTZ := now();
BEGIN
    SELECT * INTO r FROM psp_fee_rule WHERE fee_type = p_type AND currency_code = p_currency
       AND valid_period @> fn_entity_today(v_ent);
    IF NOT FOUND THEN RETURN 0; END IF;
    v_fee := fn_round_money(p_base * r.rate + r.fixed_amount, p_currency);
    IF v_fee <= 0 THEN RETURN 0; END IF;
    INSERT INTO journal_entry (legal_entity_id, entry_date, entry_type, description, created_by)
    VALUES (v_ent, fn_entity_today(v_ent), 'FEE',
            format('PSP %s ücreti: yükleme #%s (%s)', CASE p_type WHEN 'CHARGEBACK' THEN 'ters ibraz' ELSE 'işlem' END,
                   p_topup, COALESCE(p_ref, '–')), p_actor)
    RETURNING journal_entry_id INTO v_je;
    PERFORM fn_line(v_je, fn_sys_account('FEE_EXPENSE', p_currency), p_currency, v_fee, 0, v_now);
    PERFORM fn_line(v_je, fn_sys_account('PSP_CLEARING', p_currency), p_currency, 0, v_fee, v_now);
    INSERT INTO psp_fee (fee_type, psp_fee_rule_id, topup_id, chargeback_id, base_amount, amount, currency_code, journal_entry_id)
    VALUES (p_type, r.psp_fee_rule_id, p_topup, p_chargeback, p_base, v_fee, p_currency, v_je);
    RETURN v_fee;
END $$;

CREATE FUNCTION fn_psp_fee_on_topup() RETURNS TRIGGER LANGUAGE plpgsql SET search_path = magfi, public AS $$
BEGIN
    IF NEW.payment_method = 'CARD' THEN
        PERFORM fn_psp_fee_post('TRANSACTION', NEW.topup_id, NULL, NEW.amount, NEW.currency_code, NEW.psp_reference, NULL);
    END IF;
    RETURN NULL;
END $$;
CREATE TRIGGER topup_psp_fee AFTER UPDATE OF status ON topup
    FOR EACH ROW WHEN (NEW.status = 'CONFIRMED' AND OLD.status IN ('PENDING','ON_HOLD')) EXECUTE FUNCTION fn_psp_fee_on_topup();

CREATE FUNCTION fn_psp_fee_on_chargeback() RETURNS TRIGGER LANGUAGE plpgsql SET search_path = magfi, public AS $$
BEGIN
    PERFORM fn_psp_fee_post('CHARGEBACK', NEW.topup_id, NEW.chargeback_id, NEW.amount, NEW.currency_code,
                            (SELECT psp_reference FROM topup WHERE topup_id = NEW.topup_id), NEW.opened_by);
    RETURN NULL;
END $$;
CREATE TRIGGER chargeback_psp_fee AFTER INSERT ON chargeback FOR EACH ROW EXECUTE FUNCTION fn_psp_fee_on_chargeback();

CREATE VIEW v_psp_fees AS
SELECT date_trunc('month', f.created_at)::DATE AS month, f.fee_type, f.currency_code,
       count(*) AS fee_count, sum(f.amount) AS fee_total
  FROM psp_fee f GROUP BY 1, 2, 3;

GRANT SELECT ON psp_fee_rule, psp_fee, v_psp_fees TO magfi_app, magfi_auditor, magfi_reporting;
GRANT INSERT ON psp_fee TO magfi_app;
GRANT INSERT, UPDATE (valid_period) ON psp_fee_rule TO magfi_app;
GRANT EXECUTE ON FUNCTION fn_psp_fee_rule_set(TEXT, CHAR, NUMERIC, NUMERIC, DATE, BIGINT),
                          fn_psp_fee_post(TEXT, BIGINT, BIGINT, NUMERIC, CHAR, TEXT, BIGINT) TO magfi_app;
