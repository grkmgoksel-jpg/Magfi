-- =====================================================================
-- 030 · Tüzel kişilik, kurallar, dönem, saklama, fatura serisi
--       (DR-03, DR-05, DR-06, DR-19, DR-25, DR-26)
-- Tüm kural tabloları geçerlilik aralığı (DATERANGE) ile versiyonlanır ve
-- aynı kapsamda çakışan aralıklar EXCLUDE kısıtıyla engellenir.
-- =====================================================================
SET search_path = magfi, public;

-- DR-03
CREATE TABLE legal_entity (
    legal_entity_id         BIGINT      GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    legal_name              TEXT        NOT NULL,
    tax_number              TEXT        NOT NULL,
    registration_country_id BIGINT      NOT NULL REFERENCES jurisdiction(jurisdiction_id),
    functional_currency     CHAR(3)     NOT NULL REFERENCES currency(currency_code),
    is_active               BOOLEAN     NOT NULL DEFAULT TRUE,
    CONSTRAINT legal_entity_tax_uq UNIQUE (registration_country_id, tax_number)
);

-- DR-03, FR-32, FR-33 (AS-11 parametreleri: filing_method, einvoice_required)
CREATE TABLE entity_jurisdiction_obligation (
    obligation_id           BIGINT      GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    legal_entity_id         BIGINT      NOT NULL REFERENCES legal_entity(legal_entity_id),
    jurisdiction_id         BIGINT      NOT NULL REFERENCES jurisdiction(jurisdiction_id),
    tax_regime              TEXT,       -- ör. BR: LUCRO_REAL / LUCRO_PRESUMIDO
    is_tax_agent            BOOLEAN     NOT NULL DEFAULT FALSE,
    is_withholding_agent    BOOLEAN     NOT NULL DEFAULT FALSE,
    needs_local_representative BOOLEAN  NOT NULL DEFAULT FALSE,
    einvoice_required       BOOLEAN     NOT NULL DEFAULT FALSE,
    einvoice_format         TEXT,       -- UBL-TR, NFS-e, RO_EFACTURA, ESF, FATOORA
    filing_method           TEXT        NOT NULL DEFAULT 'RETURN'
                                        CHECK (filing_method IN ('RETURN','PAYMENT_BASED','NONE')),
    registration_trigger    TEXT        NOT NULL DEFAULT 'NONE'
                                        CHECK (registration_trigger IN ('NONE','THRESHOLD','FIRST_B2C_PAYMENT')),
    registration_threshold  NUMERIC(19,4) CHECK (registration_threshold > 0),
    registration_deadline   INTERVAL,
    registration_status     TEXT        NOT NULL DEFAULT 'NOT_REQUIRED'
                                        CHECK (registration_status IN ('NOT_REQUIRED','NOT_REGISTERED','PENDING','REGISTERED')),
    registered_on           DATE,
    interest_policy         TEXT        NOT NULL DEFAULT 'NO_INTEREST'
                                        CHECK (interest_policy IN ('NO_INTEREST','STANDARD')),
    valid_period            DATERANGE   NOT NULL,
    CONSTRAINT obligation_threshold_needed
        CHECK (registration_trigger <> 'THRESHOLD' OR registration_threshold IS NOT NULL),
    CONSTRAINT obligation_einvoice_format
        CHECK (NOT einvoice_required OR einvoice_format IS NOT NULL),
    CONSTRAINT obligation_no_overlap EXCLUDE USING gist (
        legal_entity_id WITH =, jurisdiction_id WITH =, valid_period WITH &&)
);

-- DR-05, FR-22, FR-23, FR-24, FR-59
CREATE TABLE tax_rule (
    tax_rule_id             BIGINT      GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    rule_code               TEXT        NOT NULL,           -- ör. TR-DST, BR-PIS
    version                 INTEGER     NOT NULL CHECK (version > 0),
    jurisdiction_id         BIGINT      NOT NULL REFERENCES jurisdiction(jurisdiction_id),
    tax_type                TEXT        NOT NULL,           -- veri olarak (FR-31): VAT, WHT, ISS, PIS, ...
    tax_class               TEXT        NOT NULL CHECK (tax_class IN ('LINE','EMBEDDED','PERIODIC')),
    customer_status         TEXT        NOT NULL DEFAULT 'ANY' CHECK (customer_status IN ('B2B','B2C','ANY')),
    service_type            TEXT        NOT NULL DEFAULT 'ADVERTISING',
    entity_tax_regime       TEXT        NOT NULL DEFAULT 'ANY',
    place_of_supply_basis   TEXT        NOT NULL DEFAULT 'ADVERTISER_COUNTRY'
                                        CHECK (place_of_supply_basis IN
                                        ('ADVERTISER_COUNTRY','COMMUNITY_COUNTRY','IMPRESSION_COUNTRY','ENTITY_COUNTRY')),
    rate                    NUMERIC(9,6) NOT NULL CHECK (rate BETWEEN 0 AND 1),
    base_method             TEXT        NOT NULL DEFAULT 'NET'
                                        CHECK (base_method IN ('NET','GROSS_UP','INCLUDING_ISS','EXCLUDING_ISS','PERIOD_REVENUE')),
    liable_party            TEXT        NOT NULL CHECK (liable_party IN ('MAGFI','CUSTOMER','NONE')),
    reason_code             TEXT        NOT NULL DEFAULT 'STANDARD'
                                        CHECK (reason_code IN ('STANDARD','REVERSE_CHARGE','EXPORT_EXEMPT','OUT_OF_SCOPE','DTT_REDUCED')),
    rounding_level          TEXT        NOT NULL DEFAULT 'LINE' CHECK (rounding_level IN ('LINE','INVOICE')),
    tax_point_basis         TEXT        NOT NULL DEFAULT 'PAYMENT' CHECK (tax_point_basis IN ('PAYMENT','SERVICE','INVOICE')),
    threshold_amount        NUMERIC(19,4),                  -- FR-25 mükellefiyet eşiği
    valid_period            DATERANGE   NOT NULL,
    created_at              TIMESTAMPTZ NOT NULL DEFAULT now(),
    CONSTRAINT tax_rule_code_version_uq UNIQUE (rule_code, version),
    CONSTRAINT tax_rule_no_overlap EXCLUDE USING gist (
        jurisdiction_id WITH =, tax_type WITH =, customer_status WITH =, service_type WITH =,
        entity_tax_regime WITH =, valid_period WITH &&)
);

-- DR-06, FR-06 (AS-10: applies_to)
CREATE TABLE commission_rule (
    commission_rule_id      BIGINT      GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    jurisdiction_id         BIGINT      REFERENCES jurisdiction(jurisdiction_id),   -- NULL = tüm ülkeler
    segment                 TEXT        NOT NULL,
    applies_to              TEXT        NOT NULL CHECK (applies_to IN ('ADVERTISER','COMMUNITY_OWNER')),
    volume_range            NUMRANGE    NOT NULL DEFAULT numrange(0, NULL),
    rate                    NUMERIC(9,6) NOT NULL CHECK (rate BETWEEN 0 AND 1),
    valid_period            DATERANGE   NOT NULL,
    CONSTRAINT commission_rule_no_overlap EXCLUDE USING gist (
        (COALESCE(jurisdiction_id, 0)) WITH =, segment WITH =, applies_to WITH =,
        volume_range WITH &&, valid_period WITH &&)
);

-- DR-06, FR-57
CREATE TABLE limit_fee_rule (
    limit_fee_rule_id       BIGINT      GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    jurisdiction_id         BIGINT      REFERENCES jurisdiction(jurisdiction_id),
    segment                 TEXT        NOT NULL DEFAULT 'STANDARD',
    currency_code           CHAR(3)     NOT NULL REFERENCES currency(currency_code),
    operation_type          TEXT        NOT NULL CHECK (operation_type IN ('TOPUP','WITHDRAWAL','REFUND')),
    min_amount              NUMERIC(19,4) NOT NULL DEFAULT 0 CHECK (min_amount >= 0),
    max_amount              NUMERIC(19,4),
    daily_limit             NUMERIC(19,4),
    monthly_limit           NUMERIC(19,4),
    fee_rate                NUMERIC(9,6) NOT NULL DEFAULT 0 CHECK (fee_rate BETWEEN 0 AND 1),
    fee_min                 NUMERIC(19,4) NOT NULL DEFAULT 0 CHECK (fee_min >= 0),
    valid_period            DATERANGE   NOT NULL,
    CONSTRAINT limit_fee_min_max CHECK (max_amount IS NULL OR max_amount >= min_amount),
    CONSTRAINT limit_fee_no_overlap EXCLUDE USING gist (
        (COALESCE(jurisdiction_id, 0)) WITH =, segment WITH =, currency_code WITH =,
        operation_type WITH =, valid_period WITH &&)
);

-- DR-19, FR-44
CREATE TABLE retention_policy (
    retention_policy_id     BIGINT      GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    jurisdiction_id         BIGINT      NOT NULL REFERENCES jurisdiction(jurisdiction_id),
    record_type             TEXT        NOT NULL CHECK (record_type IN
                                         ('FINANCIAL','INVOICE','FINANCIAL_STATEMENT','KYC','AML','AUDIT','PERSONAL','NOTIFICATION')),
    retention_years         SMALLINT    NOT NULL CHECK (retention_years > 0),
    start_rule              TEXT        NOT NULL CHECK (start_rule IN
                                         ('NEXT_CALENDAR_YEAR','NEXT_FY_JULY_1','PERIOD_END','EVENT_DATE')),
    legal_basis             TEXT        NOT NULL,
    valid_period            DATERANGE   NOT NULL,
    CONSTRAINT retention_no_overlap EXCLUDE USING gist (
        jurisdiction_id WITH =, record_type WITH =, valid_period WITH &&)
);

-- DR-26, FR-47
CREATE TABLE accounting_period (
    accounting_period_id    BIGINT      GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    legal_entity_id         BIGINT      NOT NULL REFERENCES legal_entity(legal_entity_id),
    period_type             TEXT        NOT NULL CHECK (period_type IN ('ACCOUNTING','TAX')),
    period                  DATERANGE   NOT NULL,
    status                  TEXT        NOT NULL DEFAULT 'OPEN' CHECK (status IN ('OPEN','CLOSED')),
    closed_by               BIGINT      REFERENCES crm_account(crm_account_id),
    closed_at               TIMESTAMPTZ,
    reopen_reason           TEXT,
    CONSTRAINT period_closed_fields CHECK (status = 'OPEN' OR (closed_by IS NOT NULL AND closed_at IS NOT NULL)),
    CONSTRAINT period_no_overlap EXCLUDE USING gist (
        legal_entity_id WITH =, period_type WITH =, period WITH &&)
);

-- DR-25, FR-43: SEQUENCE yerine kilitli sayaç satırı
CREATE TABLE invoice_series (
    invoice_series_id       BIGINT      GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    legal_entity_id         BIGINT      NOT NULL REFERENCES legal_entity(legal_entity_id),
    jurisdiction_id         BIGINT      NOT NULL REFERENCES jurisdiction(jurisdiction_id),
    document_kind           TEXT        NOT NULL CHECK (document_kind IN ('INVOICE','CREDIT_NOTE','SELF_BILLED')),
    prefix                  TEXT        NOT NULL,
    last_number             BIGINT      NOT NULL DEFAULT 0 CHECK (last_number >= 0),
    CONSTRAINT invoice_series_uq UNIQUE (legal_entity_id, jurisdiction_id, document_kind, prefix)
);
