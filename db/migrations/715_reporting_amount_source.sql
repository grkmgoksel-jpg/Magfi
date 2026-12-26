-- =====================================================================
-- 715 · Topluluğun para birimi seçimi, işlemin beyan para birimindeki tutarı, yevmiye kaydının kaynağı
--   · FR-03: topluluk eklerken para birimi seçilir; seçilmezse ülkenin para birimidir.
--   · FR-26, DR-11: her işlem, ilgili ülkenin beyan para birimindeki tutarını ve kullanılan kuru taşır.
--   · NFR-01: mali işleme bağlı olmayan yevmiye kayıtları da (çekim blokesi, PSP ücreti …) kaynağını gösterir.
-- =====================================================================
SET search_path = magfi, public;

-- ---------------------------------------------------------------------
-- 1. Topluluğun para birimi (FR-03)
-- ---------------------------------------------------------------------
DO $do$
DECLARE v_def TEXT; p RECORD;
BEGIN
    SELECT pg_get_functiondef('fn_community_add'::regproc) INTO v_def;
    FOR p IN SELECT * FROM (VALUES
      ('p_actor bigint)', 'p_actor bigint, p_currency character DEFAULT NULL::bpchar)'),
      ('trim(p_title), a.country_id, a.country_currency,', 'trim(p_title), a.country_id, COALESCE(p_currency, a.country_currency),'),
      ($a$    v_ext := CASE WHEN$a$, $b$    IF p_currency IS NOT NULL AND NOT EXISTS (SELECT 1 FROM currency WHERE currency_code = p_currency AND is_active) THEN
        RAISE EXCEPTION 'Para birimi tanımlı veya aktif değil: %', p_currency USING ERRCODE = 'MGI02';
    END IF;
    v_ext := CASE WHEN$b$)) v(old, new) LOOP
        IF (length(v_def) - length(replace(v_def, p.old, ''))) / length(p.old) <> 1 THEN RAISE EXCEPTION 'fn_community_add beklenen biçimde değil: %', p.old; END IF;
        v_def := replace(v_def, p.old, p.new);
    END LOOP;
    DROP FUNCTION fn_community_add(TEXT, TEXT, TEXT, BIGINT);
    EXECUTE v_def;
END $do$;
GRANT EXECUTE ON FUNCTION fn_community_add(TEXT, TEXT, TEXT, BIGINT, CHAR) TO magfi_app;

-- ---------------------------------------------------------------------
-- 2. İşlemin beyan para birimindeki tutarı (FR-26, DR-11)
--    Yayın ödemesinde ve çekimde amount_local / fx_rate_id GERÇEKLEŞEN dönüşümdür (topluluğun ya da bankanın para birimi);
--    beyan tutarı bu yüzden ayrı sütundadır. Öbür türlerde dönüşüm yoktur, amount_local da beyan tutarını taşır.
-- ---------------------------------------------------------------------
ALTER TABLE financial_transaction
    ADD COLUMN reporting_amount        NUMERIC(19,4),
    ADD COLUMN reporting_currency_code CHAR(3) REFERENCES currency(currency_code),
    ADD COLUMN reporting_fx_rate_id    BIGINT  REFERENCES fx_rate(fx_rate_id),
    ADD CONSTRAINT ft_reporting_pair CHECK ((reporting_amount IS NULL) = (reporting_currency_code IS NULL));
COMMENT ON COLUMN financial_transaction.reporting_amount IS 'amount sütununun beyan para birimindeki karşılığı; ülke: ifa yeri, yoksa tüzel kişiliğin kayıtlı ülkesi';
COMMENT ON COLUMN financial_transaction.reporting_fx_rate_id IS 'reporting_amount için kullanılan kur; işlem zaten beyan para birimindeyse boştur';

CREATE FUNCTION fn_transaction_reporting() RETURNS TRIGGER
LANGUAGE plpgsql SET search_path = magfi, public AS $$
DECLARE v_country BIGINT; v_cur CHAR(3); x RECORD; r RECORD;
BEGIN
    v_country := COALESCE(fn_country_of(NEW.place_of_supply_id),
        (SELECT registration_country_id FROM legal_entity WHERE legal_entity_id = COALESCE(NEW.billing_entity_id, NEW.payout_entity_id, fn_default_entity())));
    SELECT reporting_currency INTO v_cur FROM jurisdiction WHERE jurisdiction_id = v_country;
    IF v_cur IS NULL THEN RETURN NEW; END IF;
    IF NEW.currency_code = v_cur THEN
        NEW.reporting_amount := NEW.amount; NEW.reporting_currency_code := v_cur;
        IF NEW.amount_local IS NULL AND NEW.transaction_type NOT IN ('PAYOUT','WITHDRAWAL') THEN
            NEW.amount_local := NEW.amount; NEW.local_currency_code := v_cur;
        END IF;
        RETURN NEW;
    END IF;
    SELECT * INTO x FROM fn_fx_pick(NEW.currency_code, v_cur, v_country, 'TAX_REPORTING', NEW.occurred_at);
    IF x.rate IS NOT NULL AND x.pivot IS NOT NULL AND NEW.occurred_at = now() THEN   -- çapraz kur da kayda bağlanır
        SELECT * INTO r FROM fn_fx_rate(NEW.currency_code, v_cur, v_country, 'TAX_REPORTING');
    ELSIF x.rate IS NOT NULL AND x.pivot IS NULL THEN
        SELECT x.rate_id AS rate_id, x.rate AS rate INTO r;
    ELSE   -- güncel kur yok: işlem bu yüzden durmaz (NFR-10), bilinen son kurla yazılır
        SELECT * INTO r FROM fn_fx_rate_at(NEW.currency_code, v_cur, NEW.occurred_at);
    END IF;
    IF r.rate IS NULL THEN RETURN NEW; END IF;
    NEW.reporting_amount := fn_round_money(NEW.amount * r.rate, v_cur, v_country);
    NEW.reporting_currency_code := v_cur;
    NEW.reporting_fx_rate_id := r.rate_id;
    IF NEW.amount_local IS NULL AND NEW.transaction_type NOT IN ('PAYOUT','WITHDRAWAL') THEN
        NEW.amount_local := NEW.reporting_amount; NEW.local_currency_code := v_cur; NEW.fx_rate_id := r.rate_id;
    END IF;
    RETURN NEW;
END $$;
-- ada göre fn_transaction_parties'ten sonra çalışır: ifa yeri orada dolar
CREATE TRIGGER financial_transaction_reporting BEFORE INSERT ON financial_transaction FOR EACH ROW EXECUTE FUNCTION fn_transaction_reporting();

-- Önceki işlemler: işlem anındaki kurla, yoksa bilinen en yakın kurla
UPDATE financial_transaction f SET reporting_amount = fn_round_money(f.amount * COALESCE(r.rate, 1), c.cur, c.country),
       reporting_currency_code = c.cur, reporting_fx_rate_id = r.rate_id
  FROM (SELECT t.transaction_id, t.occurred_at, j.jurisdiction_id AS country, j.reporting_currency AS cur, t.currency_code AS base
          FROM financial_transaction t
          JOIN jurisdiction j ON j.jurisdiction_id = COALESCE(fn_country_of(t.place_of_supply_id),
               (SELECT registration_country_id FROM legal_entity WHERE legal_entity_id = COALESCE(t.billing_entity_id, t.payout_entity_id, fn_default_entity())))) c
  LEFT JOIN LATERAL (SELECT k.rate_id, k.rate FROM fn_fx_rate_at(c.base, c.cur, c.occurred_at) k WHERE c.base <> c.cur) r ON TRUE
 WHERE f.transaction_id = c.transaction_id AND f.occurred_at = c.occurred_at AND c.cur IS NOT NULL AND (c.base = c.cur OR r.rate IS NOT NULL);
UPDATE financial_transaction SET amount_local = reporting_amount, local_currency_code = reporting_currency_code, fx_rate_id = reporting_fx_rate_id
 WHERE amount_local IS NULL AND reporting_amount IS NOT NULL AND transaction_type NOT IN ('PAYOUT','WITHDRAWAL');

-- ---------------------------------------------------------------------
-- 3. Yevmiye kaydının kaynağı (NFR-01)
--    source_transaction_id bilerek kullanılmaz: ters kayıt, o işlemin durumunu ve vergi satırlarını da ters çevirir.
-- ---------------------------------------------------------------------
ALTER TABLE journal_entry
    ADD COLUMN source_type TEXT CHECK (source_type IN ('TRANSACTION','WITHDRAWAL','TOPUP','CHARGEBACK','PAYOUT_HOLD','WALLET',
                                                       'ACCOUNTING_PERIOD','PSP_STATEMENT_LINE','LEDGER_LINE','JOURNAL_ENTRY','TICKET')),
    ADD COLUMN source_id   BIGINT,
    ADD CONSTRAINT je_source_id CHECK (source_type IS NULL OR (source_id IS NULL) = (source_type = 'TICKET'));
COMMENT ON COLUMN journal_entry.source_type IS 'Kaydı doğuran işlemin tablosu; TICKET ise başvuru numarası ticket_ref sütunundadır';

CREATE FUNCTION fn_journal_source() RETURNS TRIGGER
LANGUAGE plpgsql SET search_path = magfi, public AS $$
BEGIN
    IF NEW.source_type IS NOT NULL THEN RETURN NEW; END IF;
    IF NEW.source_transaction_id IS NOT NULL THEN
        NEW.source_type := 'TRANSACTION'; NEW.source_id := NEW.source_transaction_id;
    ELSIF NEW.reverses_entry_id IS NOT NULL THEN   -- ters kayıt, aslının kaynağını taşır
        SELECT o.source_type, o.source_id INTO NEW.source_type, NEW.source_id FROM journal_entry o WHERE o.journal_entry_id = NEW.reverses_entry_id;
        IF NEW.source_type IS NULL THEN   -- 715'ten önceki kayıt: kaynağı öbür tablolardaki bağlardan bulunur
            SELECT s.source_type, s.source_id INTO NEW.source_type, NEW.source_id FROM v_journal_source s WHERE s.journal_entry_id = NEW.reverses_entry_id;
        END IF;
        IF NEW.source_type IS NULL OR NEW.source_type = 'TICKET' THEN
            NEW.source_type := 'JOURNAL_ENTRY'; NEW.source_id := NEW.reverses_entry_id;
        END IF;
    ELSIF NEW.ticket_ref IS NOT NULL THEN
        NEW.source_type := 'TICKET';
    END IF;
    RETURN NEW;
END $$;

-- Yevmiye yalnız eklemeye açıktır (NFR-04), eski satırlar doldurulmaz; kaynakları var olan bağlardan okunur.
CREATE VIEW v_journal_source AS
SELECT j.journal_entry_id,
       COALESCE(j.source_type, CASE WHEN j.source_transaction_id IS NOT NULL THEN 'TRANSACTION' WHEN w.withdrawal_id IS NOT NULL THEN 'WITHDRAWAL'
           WHEN f.chargeback_id IS NOT NULL THEN 'CHARGEBACK' WHEN f.topup_id IS NOT NULL THEN 'TOPUP' WHEN h.payout_hold_id IS NOT NULL THEN 'PAYOUT_HOLD'
           WHEN v.accounting_period_id IS NOT NULL THEN 'ACCOUNTING_PERIOD' WHEN j.reverses_entry_id IS NOT NULL THEN 'JOURNAL_ENTRY'
           WHEN j.ticket_ref IS NOT NULL THEN 'TICKET' END) AS source_type,
       CASE WHEN j.source_type IS NOT NULL THEN j.source_id
            ELSE COALESCE(j.source_transaction_id, w.withdrawal_id, f.chargeback_id, f.topup_id, h.payout_hold_id, v.accounting_period_id, j.reverses_entry_id) END AS source_id
  FROM journal_entry j
  LEFT JOIN withdrawal w ON w.hold_entry_id = j.journal_entry_id
  LEFT JOIN psp_fee f ON f.journal_entry_id = j.journal_entry_id
  LEFT JOIN payout_hold h ON h.release_entry_id = j.journal_entry_id
  LEFT JOIN fx_revaluation v ON v.journal_entry_id = j.journal_entry_id;
COMMENT ON VIEW v_journal_source IS 'NFR-01: her yevmiye kaydının, dolayısıyla her defter satırının kaynak işlemi';
GRANT SELECT ON v_journal_source TO magfi_app, magfi_auditor, magfi_reporting;

CREATE TRIGGER journal_entry_source BEFORE INSERT ON journal_entry FOR EACH ROW EXECUTE FUNCTION fn_journal_source();

DO $do$
DECLARE v_def TEXT; p RECORD;
BEGIN
    FOR p IN SELECT * FROM (VALUES
      ('fn_withdrawal_request', 'entry_type, description, created_by)', 'entry_type, description, source_type, source_id, created_by)',
       $a$format('Çekim #%s bloke', v_id), p_actor)$a$, $b$format('Çekim #%s bloke', v_id), 'WITHDRAWAL', v_id, p_actor)$b$),
      ('fn_psp_fee_post', 'entry_type, description, created_by)', 'entry_type, description, source_type, source_id, created_by)',
       $a$COALESCE(p_ref, '–')), p_actor)$a$, $b$COALESCE(p_ref, '–')),
            CASE WHEN p_chargeback IS NULL THEN 'TOPUP' ELSE 'CHARGEBACK' END, COALESCE(p_chargeback, p_topup), p_actor)$b$),
      ('fn_payout_release', 'entry_type, description, created_by)', 'entry_type, description, source_type, source_id, created_by)',
       $a$serbest bırakıldı', p_hold), p_actor)$a$, $b$serbest bırakıldı', p_hold), 'PAYOUT_HOLD', p_hold, p_actor)$b$),
      ('fn_wallet_debt_offset', 'entry_type, description, created_by)', 'entry_type, description, source_type, source_id, created_by)',
       $a$yeni hakedişten', p_wallet), p_actor)$a$, $b$yeni hakedişten', p_wallet), 'WALLET', p_wallet, p_actor)$b$),
      ('fn_debt_write_off', 'entry_type, description, ticket_ref,', 'entry_type, description, source_type, source_id, ticket_ref,',
       $a$'WRITE_OFF', btrim(p_reason), btrim(p_ticket),$a$, $b$'WRITE_OFF', btrim(p_reason), 'WALLET', p_wallet, btrim(p_ticket),$b$),
      ('fn_recon_resolve', 'entry_type, description, ticket_ref,', 'entry_type, description, source_type, source_id, ticket_ref,',
       $a$btrim(p_reason)), btrim(p_ticket), p_maker$a$, $b$btrim(p_reason)), CASE WHEN p_statement_line IS NULL THEN 'LEDGER_LINE' ELSE 'PSP_STATEMENT_LINE' END,
                COALESCE(p_statement_line, p_ledger_line), btrim(p_ticket), p_maker$b$),
      ('fn_fx_revalue', 'entry_type, description, created_by)', 'entry_type, description, source_type, source_id, created_by)',
       $a$kur değerlemesi %s', v_label), p_actor)$a$, $b$kur değerlemesi %s', v_label), 'ACCOUNTING_PERIOD', p_period, p_actor)$b$)
      ) v(fn, o1, n1, o2, n2) LOOP
        SELECT pg_get_functiondef(p.fn::regproc) INTO v_def;
        IF (length(v_def) - length(replace(v_def, p.o1, ''))) / length(p.o1) <> 1 OR (length(v_def) - length(replace(v_def, p.o2, ''))) / length(p.o2) <> 1 THEN
            RAISE EXCEPTION '% beklenen biçimde değil', p.fn;
        END IF;
        EXECUTE replace(replace(v_def, p.o1, p.n1), p.o2, p.n2);
    END LOOP;
END $do$;
