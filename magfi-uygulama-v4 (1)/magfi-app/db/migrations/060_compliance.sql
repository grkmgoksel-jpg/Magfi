-- =====================================================================
-- 060 · Uyum, gizlilik, denetim izi  (DR-15, DR-19, DR-29, DR-30)
-- =====================================================================
SET search_path = magfi, public;

-- DR-29, FR-60
CREATE TABLE aml_case (
    aml_case_id             BIGINT      GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    rule_code               TEXT        NOT NULL,
    crm_account_id          BIGINT      NOT NULL REFERENCES crm_account(crm_account_id),
    transaction_id          BIGINT,
    transaction_occurred_at TIMESTAMPTZ,
    status                  TEXT        NOT NULL DEFAULT 'OPEN'
                                        CHECK (status IN ('OPEN','UNDER_REVIEW','CLOSED_NO_ACTION','REPORTED')),
    review_result           TEXT,
    reviewed_by             BIGINT      REFERENCES crm_account(crm_account_id),
    str_queue_id            BIGINT      REFERENCES external_compliance_queue(queue_id),
    opened_at               TIMESTAMPTZ NOT NULL DEFAULT now(),
    CONSTRAINT aml_case_txn_fk FOREIGN KEY (transaction_id, transaction_occurred_at)
        REFERENCES financial_transaction (transaction_id, occurred_at),
    CONSTRAINT aml_reported_has_str CHECK (status <> 'REPORTED' OR str_queue_id IS NOT NULL)
);

-- DR-30, FR-61
CREATE TABLE data_subject_request (
    data_subject_request_id BIGINT      GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    crm_account_id          BIGINT      NOT NULL REFERENCES crm_account(crm_account_id),
    request_type            TEXT        NOT NULL CHECK (request_type IN
                                         ('ACCESS','RECTIFICATION','PORTABILITY','ERASURE','OBJECTION')),
    legal_basis             TEXT        NOT NULL CHECK (legal_basis IN ('GDPR','KVKK','LGPD','PDPL','KZ_94V')),
    received_at             TIMESTAMPTZ NOT NULL DEFAULT now(),
    due_at                  TIMESTAMPTZ NOT NULL,
    status                  TEXT        NOT NULL DEFAULT 'RECEIVED' CHECK (status IN
                                         ('RECEIVED','IN_PROGRESS','COMPLETED','PARTIALLY_COMPLETED','REJECTED')),
    retention_reason        TEXT,       -- FR-46: finansal kayıtlar neden silinmedi
    completed_at            TIMESTAMPTZ,
    CONSTRAINT dsr_due CHECK (due_at > received_at)
);

CREATE TABLE data_breach_incident (
    data_breach_incident_id BIGINT      GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    detected_at             TIMESTAMPTZ NOT NULL,
    description             TEXT        NOT NULL,
    jurisdiction_id         BIGINT      NOT NULL REFERENCES jurisdiction(jurisdiction_id),
    notification_deadline   TIMESTAMPTZ NOT NULL,
    notified_at             TIMESTAMPTZ,
    status                  TEXT        NOT NULL DEFAULT 'OPEN' CHECK (status IN ('OPEN','NOTIFIED','CLOSED')),
    CONSTRAINT breach_deadline CHECK (notification_deadline > detected_at)
);

-- DR-15, NFR-05: yalnızca INSERT (bkz. 080 tetikleyicisi ve 095 yetkileri)
CREATE TABLE audit_log (
    audit_log_id            BIGINT      GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    table_name              TEXT        NOT NULL,
    record_id               TEXT        NOT NULL,
    action                  TEXT        NOT NULL CHECK (action IN ('INSERT','UPDATE','DELETE','APPROVE','CLOSE','REOPEN')),
    old_value_enc           BYTEA,
    new_value_enc           BYTEA,
    key_ref                 TEXT        NOT NULL DEFAULT 'audit-default',  -- crypto-shredding anahtar referansı
    changed_by              BIGINT      REFERENCES crm_account(crm_account_id),
    changed_at              TIMESTAMPTZ NOT NULL DEFAULT now(),
    reason                  TEXT
);
CREATE INDEX audit_log_record_ix ON audit_log (table_name, record_id, changed_at);
