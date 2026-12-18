-- =====================================================================
-- 070 · YENİ entegrasyon tabloları (v3.0)
--   DR-32  notification, one_time_code       (FR-64, FR-65)
--   DR-33  data_exchange_job, data_exchange_error (FR-66, FR-67)
--   DR-34  error_code, error_log             (NFR-14)
--   (DR-31 auth_identity, auth_session ve DR-32 contact_point → 020)
-- =====================================================================
SET search_path = magfi, public;

-- DR-34: SQLSTATE → kullanıcı mesajı eşlemesi (PostgreSQL kodları + proje kodları MGxxx)
CREATE TABLE error_code (
    sqlstate                CHAR(5)     PRIMARY KEY CHECK (sqlstate ~ '^[0-9A-Z]{5}$'),
    name                    TEXT        NOT NULL UNIQUE,
    category                TEXT        NOT NULL CHECK (category IN
                                         ('BUSINESS','INTEGRITY','CONCURRENCY','SECURITY','VALIDATION','EXTERNAL')),
    http_status             SMALLINT    NOT NULL CHECK (http_status BETWEEN 400 AND 599),
    is_retryable            BOOLEAN     NOT NULL DEFAULT FALSE,
    message_tr              TEXT        NOT NULL,
    message_en              TEXT        NOT NULL
);

-- DR-34: VTYS hata günlüğü (kişisel veri yazılmaz; yalnızca takma adlı kimlik)
CREATE TABLE error_log (
    error_log_id            BIGINT      GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    occurred_at             TIMESTAMPTZ NOT NULL DEFAULT now(),
    sqlstate                CHAR(5)     NOT NULL,           -- bilinmeyen kodlar da kaydedilir, FK yok
    routine                 TEXT        NOT NULL,
    message                 TEXT        NOT NULL,
    detail                  TEXT,
    context                 TEXT,
    crm_account_id          BIGINT      REFERENCES crm_account(crm_account_id),
    request_ref             TEXT,       -- idempotency key / istek kimliği
    handling                TEXT        NOT NULL DEFAULT 'USER_MESSAGE'
                                        CHECK (handling IN ('USER_MESSAGE','RETRIED','ALERT'))
);
CREATE INDEX error_log_time_ix ON error_log (occurred_at DESC);
CREATE INDEX error_log_state_ix ON error_log (sqlstate, occurred_at DESC);

-- DR-32, FR-64: bildirim outbox'ı (e-posta / SMS / Telegram)
CREATE TABLE notification (
    notification_id         BIGINT      GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    crm_account_id          BIGINT      NOT NULL REFERENCES crm_account(crm_account_id),
    contact_point_id        BIGINT      NOT NULL REFERENCES contact_point(contact_point_id),
    channel                 TEXT        NOT NULL CHECK (channel IN ('EMAIL','SMS','TELEGRAM')),
    template_code           TEXT        NOT NULL CHECK (template_code IN (
                                'OTP_WITHDRAWAL','OTP_CONTACT_VERIFY','WITHDRAWAL_STATUS','CHARGEBACK_NOTICE',
                                'WHT_CERT_OVERDUE','RESIDENCY_EXPIRING','REGISTRATION_DEADLINE',
                                'PERIOD_CLOSE_REMINDER','EXPORT_READY')),
    template_params         JSONB       NOT NULL DEFAULT '{}'::jsonb,   -- kişisel veri içermez
    related_type            TEXT,
    related_id              BIGINT,
    status                  TEXT        NOT NULL DEFAULT 'QUEUED'
                                        CHECK (status IN ('QUEUED','SENT','DELIVERED','FAILED','MANUAL_REVIEW')),
    attempts                SMALLINT    NOT NULL DEFAULT 0 CHECK (attempts >= 0),
    provider                TEXT,       -- SMTP, SMS_FAKE, SMS_<sağlayıcı>
    provider_message_id     TEXT,
    created_at              TIMESTAMPTZ NOT NULL DEFAULT now(),
    sent_at                 TIMESTAMPTZ,
    CONSTRAINT notification_sent CHECK (status NOT IN ('SENT','DELIVERED') OR sent_at IS NOT NULL)
);
CREATE INDEX notification_queue_ix ON notification (created_at) WHERE status = 'QUEUED';

-- DR-32, FR-65 (FR-37'nin 2FA kodu): kodun kendisi değil, bcrypt özeti saklanır
CREATE TABLE one_time_code (
    one_time_code_id        BIGINT      GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    crm_account_id          BIGINT      NOT NULL REFERENCES crm_account(crm_account_id),
    purpose                 TEXT        NOT NULL CHECK (purpose IN ('WITHDRAWAL_2FA','CONTACT_VERIFY','LOGIN')),
    related_type            TEXT,
    related_id              BIGINT,
    code_hash               TEXT        NOT NULL,
    notification_id         BIGINT      REFERENCES notification(notification_id),
    created_at              TIMESTAMPTZ NOT NULL DEFAULT now(),
    expires_at              TIMESTAMPTZ NOT NULL,
    attempts                SMALLINT    NOT NULL DEFAULT 0,
    max_attempts            SMALLINT    NOT NULL DEFAULT 5 CHECK (max_attempts > 0),
    consumed_at             TIMESTAMPTZ,
    CONSTRAINT otp_expiry CHECK (expires_at > created_at),
    CONSTRAINT otp_attempts CHECK (attempts BETWEEN 0 AND max_attempts)
);
CREATE UNIQUE INDEX otp_one_active_ix ON one_time_code (crm_account_id, purpose, related_type, related_id)
    WHERE consumed_at IS NULL;

-- DR-33, FR-66, FR-67: içe/dışa aktarım işleri
CREATE TABLE data_exchange_job (
    data_exchange_job_id    BIGINT      GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    direction               TEXT        NOT NULL CHECK (direction IN ('IMPORT','EXPORT')),
    job_type                TEXT        NOT NULL CHECK (job_type IN (
                                'PSP_STATEMENT','FX_RATES_TCMB','REPORT_XLSX','EINVOICE_UBL_TR',
                                'EINVOICE_NFSE','EINVOICE_RO','DSR_EXPORT')),
    file_format             TEXT        NOT NULL CHECK (file_format IN ('XLSX','CSV','XML')),
    file_name               TEXT        NOT NULL,
    file_hash               CHAR(64),
    requested_by            BIGINT      REFERENCES crm_account(crm_account_id),
    status                  TEXT        NOT NULL DEFAULT 'QUEUED' CHECK (status IN
                                         ('QUEUED','RUNNING','COMPLETED','COMPLETED_WITH_ERRORS','FAILED')),
    total_rows              INTEGER     NOT NULL DEFAULT 0 CHECK (total_rows >= 0),
    ok_rows                 INTEGER     NOT NULL DEFAULT 0 CHECK (ok_rows >= 0),
    error_rows              INTEGER     NOT NULL DEFAULT 0 CHECK (error_rows >= 0),
    started_at              TIMESTAMPTZ,
    finished_at             TIMESTAMPTZ,
    CONSTRAINT dej_row_counts CHECK (ok_rows + error_rows <= total_rows),
    CONSTRAINT dej_import_hash CHECK (direction <> 'IMPORT' OR file_hash IS NOT NULL),
    CONSTRAINT dej_finish CHECK (finished_at IS NULL OR (started_at IS NOT NULL AND finished_at >= started_at))
);
CREATE UNIQUE INDEX dej_import_once_ix ON data_exchange_job (job_type, file_hash)
    WHERE direction = 'IMPORT' AND status <> 'FAILED';

-- DR-33: hatalı satır raporu
CREATE TABLE data_exchange_error (
    data_exchange_error_id  BIGINT      GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    data_exchange_job_id    BIGINT      NOT NULL REFERENCES data_exchange_job(data_exchange_job_id),
    row_no                  INTEGER     NOT NULL CHECK (row_no > 0),
    field_name              TEXT,
    raw_value               TEXT,
    sqlstate                CHAR(5)     NOT NULL REFERENCES error_code(sqlstate),
    message                 TEXT        NOT NULL
);
CREATE INDEX dee_job_ix ON data_exchange_error (data_exchange_job_id, row_no);

ALTER TABLE psp_statement
    ADD CONSTRAINT psp_statement_job_fk FOREIGN KEY (data_exchange_job_id)
    REFERENCES data_exchange_job(data_exchange_job_id);
