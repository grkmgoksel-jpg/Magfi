-- =====================================================================
-- 010 · Referans ve kur tabloları  (DR-01, DR-02, DR-04)
-- =====================================================================
SET search_path = magfi, public;

-- DR-01: ISO 4217
CREATE TABLE currency (
    currency_code   CHAR(3)     PRIMARY KEY CHECK (currency_code ~ '^[A-Z]{3}$'),
    numeric_code    CHAR(3)     UNIQUE CHECK (numeric_code ~ '^[0-9]{3}$'),
    name            TEXT        NOT NULL,
    minor_unit      SMALLINT    NOT NULL CHECK (minor_unit BETWEEN 0 AND 4),
    is_active       BOOLEAN     NOT NULL DEFAULT TRUE
);

-- DR-01, DR-02: ülke (ISO 3166-1 alpha-2) ve alt yargı alanları tek tabloda
CREATE TABLE jurisdiction (
    jurisdiction_id         BIGINT      GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    parent_jurisdiction_id  BIGINT      REFERENCES jurisdiction(jurisdiction_id),
    level                   TEXT        NOT NULL CHECK (level IN ('COUNTRY','STATE','MUNICIPALITY')),
    iso_country_code        CHAR(2)     NOT NULL CHECK (iso_country_code ~ '^[A-Z]{2}$'),
    subdivision_code        TEXT,
    name                    TEXT        NOT NULL,
    reporting_currency      CHAR(3)     NOT NULL REFERENCES currency(currency_code),
    time_zone               TEXT        NOT NULL,           -- IANA adı, ör. Europe/Istanbul
    is_active               BOOLEAN     NOT NULL DEFAULT TRUE,
    CONSTRAINT jurisdiction_country_has_no_parent
        CHECK ((level = 'COUNTRY') = (parent_jurisdiction_id IS NULL)),
    CONSTRAINT jurisdiction_subdivision_required
        CHECK ((level = 'COUNTRY') = (subdivision_code IS NULL)),
    CONSTRAINT jurisdiction_uq UNIQUE NULLS NOT DISTINCT (iso_country_code, level, subdivision_code)
);

-- DR-04
CREATE TABLE fx_provider (
    fx_provider_id  BIGINT      GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    provider_code   TEXT        NOT NULL UNIQUE,            -- TCMB, BCB_PTAX, BNR, NBK, SAMA, ...
    name            TEXT        NOT NULL,
    provider_type   TEXT        NOT NULL CHECK (provider_type IN ('CENTRAL_BANK','COMMERCIAL','INTERNAL')),
    endpoint_url    TEXT,
    is_active       BOOLEAN     NOT NULL DEFAULT TRUE
);

-- DR-04, FR-16, FR-17: yargı alanı + amaç için sağlayıcı ve öncelik sırası
CREATE TABLE fx_source_assignment (
    fx_source_assignment_id BIGINT      GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    jurisdiction_id         BIGINT      NOT NULL REFERENCES jurisdiction(jurisdiction_id),
    purpose                 TEXT        NOT NULL CHECK (purpose IN ('TRANSACTION','PERIOD_END','TAX_REPORTING')),
    fx_provider_id          BIGINT      NOT NULL REFERENCES fx_provider(fx_provider_id),
    priority                SMALLINT    NOT NULL CHECK (priority > 0),
    max_rate_age            INTERVAL    NOT NULL DEFAULT INTERVAL '72 hours',   -- FR-17 azami kur yaşı
    max_deviation_pct       NUMERIC(9,6) NOT NULL DEFAULT 0.050000
                                         CHECK (max_deviation_pct > 0 AND max_deviation_pct <= 1), -- FR-53
    valid_period            DATERANGE   NOT NULL,
    CONSTRAINT fx_source_assignment_no_overlap EXCLUDE USING gist (
        jurisdiction_id WITH =, purpose WITH =, priority WITH =, valid_period WITH &&)
);

-- DR-04, FR-15
CREATE TABLE fx_rate (
    fx_rate_id      BIGINT          GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    base_currency   CHAR(3)         NOT NULL REFERENCES currency(currency_code),
    quote_currency  CHAR(3)         NOT NULL REFERENCES currency(currency_code),
    rate            NUMERIC(20,10)  NOT NULL CHECK (rate > 0),
    rate_type       TEXT            NOT NULL CHECK (rate_type IN ('BUY','SELL','REFERENCE','CLOSING')),
    fx_provider_id  BIGINT          NOT NULL REFERENCES fx_provider(fx_provider_id),
    valid_from      TIMESTAMPTZ     NOT NULL,
    fetched_at      TIMESTAMPTZ     NOT NULL DEFAULT now(),
    is_fallback     BOOLEAN         NOT NULL DEFAULT FALSE,   -- FR-17
    review_status   TEXT            NOT NULL DEFAULT 'ACCEPTED'
                                    CHECK (review_status IN ('ACCEPTED','MANUAL_REVIEW','REJECTED')), -- FR-53
    CONSTRAINT fx_rate_distinct_pair CHECK (base_currency <> quote_currency),
    CONSTRAINT fx_rate_uq UNIQUE (fx_provider_id, base_currency, quote_currency, rate_type, valid_from)
);
CREATE INDEX fx_rate_lookup_ix ON fx_rate (base_currency, quote_currency, rate_type, valid_from DESC)
    WHERE review_status = 'ACCEPTED';
