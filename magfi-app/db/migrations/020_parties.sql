-- =====================================================================
-- 020 · Taraflar, CRM, kimlik ve iletişim  (DR-14, DR-22, DR-27, DR-30, DR-31, DR-32)
-- Kişisel veri içeren sütunlar *_enc (pgcrypto ile şifreli) veya *_hash olarak tutulur.
-- Finansal tablolar kişiye yalnızca crm_account_id (takma adlı kimlik) ile bağlanır (DR-22).
-- =====================================================================
SET search_path = magfi, public;

-- DR-14, FR-34. Personel rolleri de bu tabloda (maker-checker için FK hedefi).
CREATE TABLE crm_account (
    crm_account_id          BIGINT      GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    public_ref              UUID        NOT NULL UNIQUE DEFAULT gen_random_uuid(),  -- takma adlı dış kimlik
    role                    TEXT        NOT NULL CHECK (role IN ('ADVERTISER','COMMUNITY_OWNER',
                                         'PLATFORM_ADMIN','FINANCE','COMPLIANCE','AUDITOR')),
    party_type              TEXT        NOT NULL CHECK (party_type IN ('INDIVIDUAL','COMPANY')),
    b2b_status              TEXT        NOT NULL CHECK (b2b_status IN ('B2B','B2C')),
    country_id              BIGINT      NOT NULL REFERENCES jurisdiction(jurisdiction_id),
    tax_residence_country_id BIGINT     REFERENCES jurisdiction(jurisdiction_id),
    segment                 TEXT        NOT NULL DEFAULT 'STANDARD',   -- güncel değer; tarihçe segment_history
    kyc_status              TEXT        NOT NULL DEFAULT 'NONE'
                                        CHECK (kyc_status IN ('NONE','PENDING','VERIFIED','REJECTED')),
    risk_score              NUMERIC(5,2) CHECK (risk_score BETWEEN 0 AND 100),
    residency_region        TEXT        NOT NULL CHECK (residency_region IN ('TR','BR','EU','KZ','SA')),
    full_name_enc           BYTEA,       -- kişisel veri, şifreli
    tax_number_enc          BYTEA,       -- NFR-07
    data_key_ref            TEXT,        -- crypto-shredding için anahtar referansı (anahtar KMS'te)
    created_at              TIMESTAMPTZ NOT NULL DEFAULT now(),
    anonymized_at           TIMESTAMPTZ  -- FR-46
);

-- DR-14, FR-29
CREATE TABLE tax_id_validation_history (
    tax_id_validation_id    BIGINT      GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    crm_account_id          BIGINT      NOT NULL REFERENCES crm_account(crm_account_id),
    service                 TEXT        NOT NULL,           -- VIES, GIB, ...
    result                  TEXT        NOT NULL CHECK (result IN ('VALID','INVALID','UNAVAILABLE')),
    checked_at              TIMESTAMPTZ NOT NULL DEFAULT now(),
    valid_until             TIMESTAMPTZ,
    response_ref            TEXT
);
CREATE INDEX tax_id_validation_account_ix ON tax_id_validation_history (crm_account_id, checked_at DESC);

-- DR-14, FR-35
CREATE TABLE kyc_status_history (
    kyc_status_history_id   BIGINT      GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    crm_account_id          BIGINT      NOT NULL REFERENCES crm_account(crm_account_id),
    old_status              TEXT,
    new_status              TEXT        NOT NULL CHECK (new_status IN ('NONE','PENDING','VERIFIED','REJECTED')),
    changed_at              TIMESTAMPTZ NOT NULL DEFAULT now(),
    changed_by              BIGINT      REFERENCES crm_account(crm_account_id),
    reason                  TEXT,
    document_ref            TEXT
);

-- DR-14, FR-06, FR-34
CREATE TABLE segment_history (
    segment_history_id      BIGINT      GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    crm_account_id          BIGINT      NOT NULL REFERENCES crm_account(crm_account_id),
    segment                 TEXT        NOT NULL,
    valid_period            DATERANGE   NOT NULL,
    changed_by              BIGINT      REFERENCES crm_account(crm_account_id),
    CONSTRAINT segment_history_no_overlap EXCLUDE USING gist (crm_account_id WITH =, valid_period WITH &&)
);

-- DR-27, FR-51
CREATE TABLE residency_certificate (
    residency_certificate_id BIGINT     GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    crm_account_id          BIGINT      NOT NULL REFERENCES crm_account(crm_account_id),
    country_id              BIGINT      NOT NULL REFERENCES jurisdiction(jurisdiction_id),
    valid_period            DATERANGE   NOT NULL,
    received_on             DATE        NOT NULL,
    document_ref            TEXT        NOT NULL,
    CONSTRAINT residency_certificate_no_overlap EXCLUDE USING gist (
        crm_account_id WITH =, country_id WITH =, valid_period WITH &&)
);

-- DR-30, FR-61
CREATE TABLE consent_record (
    consent_record_id       BIGINT      GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    crm_account_id          BIGINT      NOT NULL REFERENCES crm_account(crm_account_id),
    consent_type            TEXT        NOT NULL CHECK (consent_type IN
                                         ('PRIVACY_NOTICE','MARKETING','CROSS_BORDER_TRANSFER','SMS','EMAIL')),
    text_version            TEXT        NOT NULL,
    accepted_at             TIMESTAMPTZ NOT NULL DEFAULT now(),
    withdrawn_at            TIMESTAMPTZ,
    channel                 TEXT        NOT NULL DEFAULT 'WEB',
    CONSTRAINT consent_withdraw_after_accept CHECK (withdrawn_at IS NULL OR withdrawn_at >= accepted_at)
);

-- YENİ · DR-31, FR-63: sosyal giriş (Telegram Login) kimlikleri
CREATE TABLE auth_identity (
    auth_identity_id        BIGINT      GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    crm_account_id          BIGINT      NOT NULL REFERENCES crm_account(crm_account_id),
    provider                TEXT        NOT NULL CHECK (provider IN ('TELEGRAM','EMAIL_OTP')),
    provider_user_id        TEXT        NOT NULL,           -- Telegram user id
    provider_username       TEXT,
    linked_at               TIMESTAMPTZ NOT NULL DEFAULT now(),
    last_login_at           TIMESTAMPTZ,
    is_active               BOOLEAN     NOT NULL DEFAULT TRUE,
    CONSTRAINT auth_identity_provider_uq UNIQUE (provider, provider_user_id),
    CONSTRAINT auth_identity_one_per_provider UNIQUE (crm_account_id, provider)
);

-- YENİ · DR-31, FR-63: oturumlar (yalnızca token özeti saklanır)
CREATE TABLE auth_session (
    auth_session_id         UUID        PRIMARY KEY DEFAULT gen_random_uuid(),
    crm_account_id          BIGINT      NOT NULL REFERENCES crm_account(crm_account_id),
    auth_identity_id        BIGINT      NOT NULL REFERENCES auth_identity(auth_identity_id),
    token_hash              CHAR(64)    NOT NULL UNIQUE,    -- SHA-256 hex
    created_at              TIMESTAMPTZ NOT NULL DEFAULT now(),
    expires_at              TIMESTAMPTZ NOT NULL,
    revoked_at              TIMESTAMPTZ,
    client_ip               INET,
    CONSTRAINT auth_session_expiry CHECK (expires_at > created_at)
);
CREATE INDEX auth_session_account_ix ON auth_session (crm_account_id) WHERE revoked_at IS NULL;

-- YENİ · DR-32, FR-64: e-posta / GSM / Telegram iletişim noktaları
CREATE TABLE contact_point (
    contact_point_id        BIGINT      GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    crm_account_id          BIGINT      NOT NULL REFERENCES crm_account(crm_account_id),
    channel                 TEXT        NOT NULL CHECK (channel IN ('EMAIL','SMS','TELEGRAM')),
    address_enc             BYTEA       NOT NULL,           -- e-posta / GSM, şifreli
    address_hash            CHAR(64)    NOT NULL,           -- tekrar kontrolü için SHA-256
    is_verified             BOOLEAN     NOT NULL DEFAULT FALSE,
    verified_at             TIMESTAMPTZ,
    is_primary              BOOLEAN     NOT NULL DEFAULT FALSE,
    CONSTRAINT contact_point_uq UNIQUE (crm_account_id, channel, address_hash),
    CONSTRAINT contact_point_verified CHECK (is_verified = (verified_at IS NOT NULL))
);
CREATE UNIQUE INDEX contact_point_one_primary_ix ON contact_point (crm_account_id, channel) WHERE is_primary;
