-- =====================================================================
-- 435 · Şirketler arası işlemler ve transfer fiyatlandırma kuralı (FR-62 [C], S22)
--   · transfer_pricing_rule: iki tüzel kişilik (hizmeti veren → alan), hizmet türü, OECD yöntemi, oran ve geçerlilik
--     aralığı. Aynı ikili ve hizmet için aralıklar çakışmaz. Kural değişince yeni sürüm eklenir, eskinin yalnız
--     bitiş tarihi kapanır (fn_tp_rule_add); oran, yöntem ve taraflar değiştirilemez. Böylece eski işlemler eski sürüme
--     bağlı kalır (S22: 01.01.2027'deki değişiklik önceki işlemleri değiştirmez).
--   · fn_intercompany_post: işlem tarihindeki kuralla bedeli hesaplar (bedel = matrah × (1 + oran)), tek bir
--     INTERCOMPANY financial_transaction yazar (karşı tüzel kişilik, kural ve sürümü kayıtta) ve İKİ tüzel kişilikte de
--     dengeli journal_entry açar:
--       hizmet bedeli : veren  B şirketler arası alacak / A şirketler arası gelir
--                       alan   B şirketler arası gider  / A şirketler arası borç
--       nakit transferi: veren  B şirketler arası alacak / A kasa
--                       alan   B kasa                   / A şirketler arası borç
--     Kural yoksa MG055. Düzeltme ters kayıtla yapılır (sp_reverse_journal_entry).
--   · v_intercompany: şirketler arası işlemlerin ayrı raporu; v_transfer_pricing_rules: kuralların salt okunur listesi.
--   Belgelendirme OECD Transfer Pricing Guidelines'a (Bölüm 6.6) göre yapılır; kuralın documentation_ref alanı belgeyi gösterir.
-- =====================================================================
SET search_path = magfi, public;

INSERT INTO error_code (sqlstate, name, category, http_status, is_retryable, message_tr, message_en) VALUES
 ('MG055','TRANSFER_PRICING_RULE_MISSING','BUSINESS',422,FALSE,
  'Bu tüzel kişilikler ve hizmet türü için işlem tarihinde geçerli bir transfer fiyatlandırma kuralı yok.',
  'There is no transfer pricing rule valid on the transaction date for these legal entities and service type.');

-- Şirketler arası hesap türleri (370'teki liste aynen, sona dört tür eklendi)
ALTER TABLE account DROP CONSTRAINT account_account_type_check;
ALTER TABLE account ADD CONSTRAINT account_account_type_check CHECK (account_type IN (
    'WALLET_AVAILABLE','WALLET_HELD','WALLET_RECEIVABLE','ESCROW',
    'COMMISSION_INCOME','FX_SPREAD_INCOME','FEE_INCOME','FEE_EXPENSE',
    'TAX_PAYABLE','TAX_RECEIVABLE','FX_GAIN_LOSS','FX_CLEARING','ROUNDING',
    'CASH','PSP_CLEARING','WRITE_OFF','PROMOTION_EXPENSE',
    'FX_REVALUATION',
    'INTERCOMPANY_RECEIVABLE','INTERCOMPANY_PAYABLE','INTERCOMPANY_INCOME','INTERCOMPANY_EXPENSE'));

-- Yevmiye türü (040'taki liste aynen, sona INTERCOMPANY eklendi)
ALTER TABLE journal_entry DROP CONSTRAINT journal_entry_entry_type_check;
ALTER TABLE journal_entry ADD CONSTRAINT journal_entry_entry_type_check CHECK (entry_type IN (
    'TOPUP','SPEND','PAYOUT','WITHDRAWAL','REFUND','CHARGEBACK','ADJUSTMENT',
    'FX_REVALUATION','REVERSAL','WRITE_OFF','FEE','TAX','INTERCOMPANY'));

-- ---------------------------------------------------------------------
-- Transfer fiyatlandırma kuralı (geçerlilik tarihli, sürümlü)
-- ---------------------------------------------------------------------
CREATE TABLE transfer_pricing_rule (
    transfer_pricing_rule_id BIGINT     GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    rule_code            TEXT        NOT NULL,
    version              INT         NOT NULL CHECK (version > 0),
    provider_entity_id   BIGINT      NOT NULL REFERENCES legal_entity(legal_entity_id),   -- hizmeti veren / parayı gönderen
    recipient_entity_id  BIGINT      NOT NULL REFERENCES legal_entity(legal_entity_id),   -- hizmeti alan / parayı alan
    service_type         TEXT        NOT NULL CHECK (service_type IN ('GROUP_SERVICE','FX_CONVERSION','CASH_TRANSFER')),
    -- OECD yöntemleri: karşılaştırılabilir fiyat, maliyet artı, yeniden satış fiyatı, işlemsel net kâr marjı, kâr bölüşümü
    method               TEXT        NOT NULL CHECK (method IN ('CUP','COST_PLUS','RESALE_PRICE','TNMM','PROFIT_SPLIT')),
    rate                 NUMERIC(9,6) NOT NULL CHECK (rate BETWEEN -1 AND 1),                -- matraha eklenen pay (0,05 = %5)
    valid_period         DATERANGE   NOT NULL CHECK (NOT isempty(valid_period) AND lower(valid_period) IS NOT NULL),
    documentation_ref    TEXT        NOT NULL CHECK (length(trim(documentation_ref)) > 0), -- TP belgesi (OECD TPG Bölüm 6.6)
    created_by           BIGINT      REFERENCES crm_account(crm_account_id),
    created_at           TIMESTAMPTZ NOT NULL DEFAULT now(),
    UNIQUE (rule_code, version),
    CONSTRAINT tp_two_entities CHECK (provider_entity_id <> recipient_entity_id),
    CONSTRAINT tp_no_overlap EXCLUDE USING gist (provider_entity_id WITH =, recipient_entity_id WITH =,
                                                 service_type WITH =, valid_period WITH &&)
);

-- Kural sabittir: yalnız açık bitiş tarihi kapatılabilir; silinemez
CREATE FUNCTION fn_tp_rule_guard() RETURNS trigger LANGUAGE plpgsql AS $$
BEGIN
    IF TG_OP = 'DELETE' THEN
        RAISE EXCEPTION 'Transfer fiyatlandırma kuralı silinemez' USING ERRCODE = 'MG005';
    END IF;
    IF (to_jsonb(NEW) - 'valid_period') <> (to_jsonb(OLD) - 'valid_period')
       OR lower(NEW.valid_period) <> lower(OLD.valid_period)
       OR NOT upper_inf(OLD.valid_period) THEN
        RAISE EXCEPTION 'Transfer fiyatlandırma kuralı değiştirilemez; yeni sürüm ekleyin' USING ERRCODE = 'MG005',
              HINT = 'Eski işlemler kayıtlı oldukları sürüme bağlı kalır (FR-62).';
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER transfer_pricing_rule_guard BEFORE UPDATE OR DELETE ON transfer_pricing_rule
    FOR EACH ROW EXECUTE FUNCTION fn_tp_rule_guard();
CREATE TRIGGER transfer_pricing_rule_audit AFTER INSERT OR UPDATE OR DELETE ON transfer_pricing_rule
    FOR EACH ROW EXECUTE FUNCTION fn_audit_row('transfer_pricing_rule_id');

-- Yeni kural ya da yeni sürüm: aynı kod için açık sürüm varsa yeni sürümün başlangıcında kapatılır
CREATE FUNCTION fn_tp_rule_add(p_rule_code TEXT, p_provider BIGINT, p_recipient BIGINT, p_service TEXT, p_method TEXT,
                               p_rate NUMERIC, p_valid_from DATE, p_documentation TEXT, p_actor BIGINT) RETURNS BIGINT
LANGUAGE plpgsql SET search_path = magfi, public AS $$
DECLARE v_prev RECORD; v_id BIGINT;
BEGIN
    IF NOT fn_is_finance(p_actor) THEN
        RAISE EXCEPTION 'Transfer fiyatlandırma kuralı yetkisi yok' USING ERRCODE = '42501';
    END IF;
    PERFORM pg_advisory_xact_lock(hashtext('tp_rule:' || p_rule_code));
    SELECT * INTO v_prev FROM transfer_pricing_rule WHERE rule_code = p_rule_code ORDER BY version DESC LIMIT 1 FOR UPDATE;
    IF FOUND THEN
        IF (v_prev.provider_entity_id, v_prev.recipient_entity_id, v_prev.service_type) <> (p_provider, p_recipient, p_service) THEN
            RAISE EXCEPTION 'Kural kodu başka taraflara ait: %', p_rule_code USING ERRCODE = '22023';
        END IF;
        IF p_valid_from <= lower(v_prev.valid_period) THEN
            RAISE EXCEPTION 'Yeni sürüm % tarihinden sonra başlamalı', lower(v_prev.valid_period) USING ERRCODE = '22023';
        END IF;
        IF upper_inf(v_prev.valid_period) THEN
            UPDATE transfer_pricing_rule SET valid_period = daterange(lower(valid_period), p_valid_from)
             WHERE transfer_pricing_rule_id = v_prev.transfer_pricing_rule_id;
        END IF;
    END IF;
    INSERT INTO transfer_pricing_rule (rule_code, version, provider_entity_id, recipient_entity_id, service_type, method, rate,
                                       valid_period, documentation_ref, created_by)
    VALUES (p_rule_code, COALESCE(v_prev.version, 0) + 1, p_provider, p_recipient, p_service, p_method, p_rate,
            daterange(p_valid_from, NULL), p_documentation, p_actor)
    RETURNING transfer_pricing_rule_id INTO v_id;
    RETURN v_id;
END $$;

-- İşlem kaydında kural sürümü (FR-62). Yalnız şirketler arası işlemde dolu ve zorunlu.
ALTER TABLE financial_transaction ADD COLUMN transfer_pricing_rule_id BIGINT REFERENCES transfer_pricing_rule(transfer_pricing_rule_id);
ALTER TABLE financial_transaction ADD COLUMN intercompany_base NUMERIC(19,4) CHECK (intercompany_base > 0);
ALTER TABLE financial_transaction ADD CONSTRAINT ft_intercompany_rule CHECK (
    (transaction_type = 'INTERCOMPANY') = (transfer_pricing_rule_id IS NOT NULL AND intercompany_base IS NOT NULL));

-- Tüzel kişiliğin şirketler arası hesabı (karşı tarafa göre ayrı alt hesap)
CREATE FUNCTION fn_ic_account(p_entity BIGINT, p_type TEXT, p_currency CHAR(3), p_counterparty BIGINT DEFAULT NULL)
RETURNS BIGINT LANGUAGE plpgsql SET search_path = magfi, public AS $$
DECLARE v_id BIGINT; v_code TEXT := format('IC-%s-%s-%s%s', p_entity, p_type, p_currency,
                                           CASE WHEN p_counterparty IS NOT NULL THEN '-' || p_counterparty ELSE '' END);
BEGIN
    SELECT account_id INTO v_id FROM account WHERE account_code = v_code;
    IF v_id IS NULL THEN
        INSERT INTO account (account_code, account_type, normal_side, owner_legal_entity_id, currency_code)
        VALUES (v_code, p_type,
                CASE WHEN p_type IN ('CASH','INTERCOMPANY_RECEIVABLE','INTERCOMPANY_EXPENSE') THEN 'DEBIT' ELSE 'CREDIT' END,
                p_entity, p_currency)
        ON CONFLICT (account_code) DO NOTHING RETURNING account_id INTO v_id;
        IF v_id IS NULL THEN SELECT account_id INTO v_id FROM account WHERE account_code = v_code; END IF;
    END IF;
    RETURN v_id;
END $$;

CREATE FUNCTION fn_intercompany_post(p_key TEXT, p_provider BIGINT, p_recipient BIGINT, p_service TEXT, p_base NUMERIC,
                                     p_currency CHAR(3), p_date DATE, p_description TEXT, p_actor BIGINT) RETURNS BIGINT
LANGUAGE plpgsql SET search_path = magfi, public AS $$
DECLARE v_idem RECORD; r RECORD; v_amount NUMERIC; v_now TIMESTAMPTZ := now(); v_txn BIGINT; v_je BIGINT;
        v_desc TEXT; v_names TEXT;
BEGIN
    IF NOT fn_is_finance(p_actor) THEN
        RAISE EXCEPTION 'Şirketler arası işlem yetkisi yok' USING ERRCODE = '42501';
    END IF;
    SELECT * INTO v_idem FROM fn_idem_begin('INTERCOMPANY', p_key,
        encode(digest(concat_ws('|', p_provider, p_recipient, p_service, p_base, p_currency, p_date), 'sha256'), 'hex'));
    IF v_idem.key_id IS NULL THEN RETURN (v_idem.prev ->> 'transaction_id')::BIGINT; END IF;
    IF p_provider = p_recipient THEN
        RAISE EXCEPTION 'Şirketler arası işlemin iki tarafı farklı tüzel kişilik olmalı' USING ERRCODE = '22023';
    END IF;
    IF p_base IS NULL OR p_base <= 0 THEN RAISE EXCEPTION 'Tutar pozitif olmalı' USING ERRCODE = '22023'; END IF;
    IF (SELECT count(*) FROM legal_entity WHERE legal_entity_id IN (p_provider, p_recipient) AND is_active) <> 2 THEN
        RAISE EXCEPTION 'Tüzel kişilik bulunamadı veya aktif değil' USING ERRCODE = 'P0002';
    END IF;

    SELECT * INTO r FROM transfer_pricing_rule
     WHERE provider_entity_id = p_provider AND recipient_entity_id = p_recipient AND service_type = p_service
       AND valid_period @> p_date;
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Geçerli transfer fiyatlandırma kuralı yok: % → %, %, %', p_provider, p_recipient, p_service, p_date
              USING ERRCODE = 'MG055';
    END IF;
    v_amount := fn_round_money(p_base * (1 + r.rate), p_currency);
    SELECT string_agg(legal_name, ' → ' ORDER BY legal_entity_id = p_recipient) INTO v_names
      FROM legal_entity WHERE legal_entity_id IN (p_provider, p_recipient);
    v_desc := format('Şirketler arası %s: %s (%s v%s)', CASE p_service WHEN 'GROUP_SERVICE' THEN 'hizmet bedeli'
                     WHEN 'FX_CONVERSION' THEN 'kur dönüşümü bedeli' ELSE 'nakit transferi' END, v_names, r.rule_code, r.version)
              || COALESCE(' · ' || NULLIF(trim(p_description), ''), '');

    INSERT INTO financial_transaction (occurred_at, transaction_type, idempotency_key_id, tax_point_date, billing_entity_id,
        counterparty_entity_id, entity_rule_ref, amount, currency_code, transfer_pricing_rule_id, intercompany_base)
    VALUES (v_now, 'INTERCOMPANY', v_idem.key_id, p_date, p_provider, p_recipient, r.rule_code || ' v' || r.version,
            v_amount, p_currency, r.transfer_pricing_rule_id, p_base)
    RETURNING transaction_id INTO v_txn;

    -- veren tüzel kişilik
    INSERT INTO journal_entry (legal_entity_id, entry_date, entry_type, description, source_transaction_id, source_transaction_at, created_by)
    VALUES (p_provider, p_date, 'INTERCOMPANY', v_desc, v_txn, v_now, p_actor) RETURNING journal_entry_id INTO v_je;
    PERFORM fn_line(v_je, fn_ic_account(p_provider, 'INTERCOMPANY_RECEIVABLE', p_currency, p_recipient), p_currency, v_amount, 0, v_now);
    PERFORM fn_line(v_je, fn_ic_account(p_provider, CASE WHEN p_service = 'CASH_TRANSFER' THEN 'CASH' ELSE 'INTERCOMPANY_INCOME' END,
                                        p_currency), p_currency, 0, v_amount, v_now);
    -- alan tüzel kişilik
    INSERT INTO journal_entry (legal_entity_id, entry_date, entry_type, description, source_transaction_id, source_transaction_at, created_by)
    VALUES (p_recipient, p_date, 'INTERCOMPANY', v_desc, v_txn, v_now, p_actor) RETURNING journal_entry_id INTO v_je;
    PERFORM fn_line(v_je, fn_ic_account(p_recipient, CASE WHEN p_service = 'CASH_TRANSFER' THEN 'CASH' ELSE 'INTERCOMPANY_EXPENSE' END,
                                        p_currency), p_currency, v_amount, 0, v_now);
    PERFORM fn_line(v_je, fn_ic_account(p_recipient, 'INTERCOMPANY_PAYABLE', p_currency, p_provider), p_currency, 0, v_amount, v_now);

    UPDATE idempotency_key SET status = 'COMPLETED', response = jsonb_build_object('transaction_id', v_txn)
     WHERE idempotency_key_id = v_idem.key_id;
    RETURN v_txn;
END $$;

-- ---------------------------------------------------------------------
-- Raporlar
-- ---------------------------------------------------------------------
CREATE VIEW v_intercompany AS
SELECT f.transaction_id, f.occurred_at, f.tax_point_date AS transaction_date, f.status,
       p.legal_name AS provider_entity, c.legal_name AS counterparty_entity,
       r.service_type, r.method, r.rule_code, r.version AS rule_version, r.rate, r.valid_period AS rule_valid_period,
       r.documentation_ref, f.intercompany_base AS base_amount, f.amount, f.currency_code,
       (SELECT string_agg(je.journal_entry_id::text, ', ' ORDER BY je.journal_entry_id) FROM journal_entry je
         WHERE je.source_transaction_id = f.transaction_id AND je.source_transaction_at = f.occurred_at) AS journal_entries
  FROM financial_transaction f
  JOIN transfer_pricing_rule r USING (transfer_pricing_rule_id)
  JOIN legal_entity p ON p.legal_entity_id = f.billing_entity_id
  JOIN legal_entity c ON c.legal_entity_id = f.counterparty_entity_id
 WHERE f.transaction_type = 'INTERCOMPANY';

CREATE VIEW v_transfer_pricing_rules AS
SELECT r.transfer_pricing_rule_id, r.rule_code, r.version, p.legal_name AS provider_entity, c.legal_name AS recipient_entity,
       r.service_type, r.method, r.rate, lower(r.valid_period) AS valid_from, upper(r.valid_period) AS valid_until,
       r.documentation_ref,
       (SELECT count(*) FROM financial_transaction f WHERE f.transfer_pricing_rule_id = r.transfer_pricing_rule_id) AS transactions
  FROM transfer_pricing_rule r
  JOIN legal_entity p ON p.legal_entity_id = r.provider_entity_id
  JOIN legal_entity c ON c.legal_entity_id = r.recipient_entity_id;

GRANT SELECT ON transfer_pricing_rule, v_intercompany, v_transfer_pricing_rules TO magfi_app, magfi_auditor, magfi_reporting;
GRANT INSERT, UPDATE (valid_period) ON transfer_pricing_rule TO magfi_app;
GRANT EXECUTE ON FUNCTION fn_tp_rule_add(TEXT, BIGINT, BIGINT, TEXT, TEXT, NUMERIC, DATE, TEXT, BIGINT),
                          fn_ic_account(BIGINT, TEXT, CHAR, BIGINT),
                          fn_intercompany_post(TEXT, BIGINT, BIGINT, TEXT, NUMERIC, CHAR, DATE, TEXT, BIGINT) TO magfi_app;
