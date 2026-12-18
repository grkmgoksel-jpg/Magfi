-- =====================================================================
-- 050 · Belge, fatura, stopaj belgesi, PSP mutabakatı, dış bildirim kuyruğu
--       (DR-16, DR-22, DR-25, DR-27, DR-28)
-- =====================================================================
SET search_path = magfi, public;

-- DR-25, FR-43, FR-48
CREATE TABLE invoice (
    invoice_id              BIGINT      GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    invoice_series_id       BIGINT      NOT NULL REFERENCES invoice_series(invoice_series_id),
    invoice_no              BIGINT      NOT NULL CHECK (invoice_no > 0),
    invoice_number          TEXT        NOT NULL,           -- önek + numara, ör. MGTR2026000012
    legal_entity_id         BIGINT      NOT NULL REFERENCES legal_entity(legal_entity_id),
    jurisdiction_id         BIGINT      NOT NULL REFERENCES jurisdiction(jurisdiction_id),
    counterparty_id         BIGINT      NOT NULL REFERENCES crm_account(crm_account_id),
    document_type           TEXT        NOT NULL CHECK (document_type IN ('INVOICE','SELF_BILLED','EXPENSE_VOUCHER')),
    direction               TEXT        NOT NULL CHECK (direction IN ('ISSUED_BY_MAGFI','ISSUED_BY_COUNTERPARTY','ISSUED_ON_BEHALF')),
    issue_date              DATE        NOT NULL,
    currency_code           CHAR(3)     NOT NULL REFERENCES currency(currency_code),
    net_amount              NUMERIC(19,4) NOT NULL CHECK (net_amount >= 0),
    tax_amount              NUMERIC(19,4) NOT NULL DEFAULT 0,
    gross_amount            NUMERIC(19,4) NOT NULL,
    status                  TEXT        NOT NULL DEFAULT 'ISSUED' CHECK (status IN ('ISSUED','CANCELLED')),
    residency_region        TEXT        NOT NULL CHECK (residency_region IN ('TR','BR','EU','KZ','SA')),  -- DR-22
    CONSTRAINT invoice_no_uq UNIQUE (invoice_series_id, invoice_no),
    CONSTRAINT invoice_gross CHECK (gross_amount = net_amount + tax_amount)
);

CREATE TABLE invoice_line (
    invoice_line_id         BIGINT      GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    invoice_id              BIGINT      NOT NULL REFERENCES invoice(invoice_id),
    line_no                 SMALLINT    NOT NULL CHECK (line_no > 0),
    transaction_id          BIGINT      NOT NULL,
    transaction_occurred_at TIMESTAMPTZ NOT NULL,
    description             TEXT        NOT NULL,
    net_amount              NUMERIC(19,4) NOT NULL,
    tax_amount              NUMERIC(19,4) NOT NULL DEFAULT 0,
    CONSTRAINT invoice_line_uq UNIQUE (invoice_id, line_no),
    CONSTRAINT invoice_line_txn_fk FOREIGN KEY (transaction_id, transaction_occurred_at)
        REFERENCES financial_transaction (transaction_id, occurred_at)
);

-- DR-25, FR-49
CREATE TABLE credit_note (
    credit_note_id          BIGINT      GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    invoice_series_id       BIGINT      NOT NULL REFERENCES invoice_series(invoice_series_id),
    credit_note_no          BIGINT      NOT NULL CHECK (credit_note_no > 0),
    credit_note_number      TEXT        NOT NULL,
    original_invoice_id     BIGINT      NOT NULL REFERENCES invoice(invoice_id),
    reason                  TEXT        NOT NULL CHECK (reason IN ('REFUND','CHARGEBACK','CANCELLATION','TAX_CORRECTION')),
    issue_date              DATE        NOT NULL,
    net_amount              NUMERIC(19,4) NOT NULL CHECK (net_amount > 0),
    tax_amount              NUMERIC(19,4) NOT NULL DEFAULT 0,
    journal_entry_id        BIGINT      NOT NULL REFERENCES journal_entry(journal_entry_id),
    status                  TEXT        NOT NULL DEFAULT 'ISSUED' CHECK (status IN ('ISSUED','CANCELLED')),
    CONSTRAINT credit_note_no_uq UNIQUE (invoice_series_id, credit_note_no)
);

-- DR-27, FR-50
CREATE TABLE withholding_certificate (
    withholding_certificate_id BIGINT   GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    tax_line_id             BIGINT      NOT NULL,
    tax_line_occurred_at    TIMESTAMPTZ NOT NULL,
    legal_entity_id         BIGINT      NOT NULL REFERENCES legal_entity(legal_entity_id),
    expected_by             DATE        NOT NULL,
    status                  TEXT        NOT NULL DEFAULT 'EXPECTED' CHECK (status IN ('EXPECTED','RECEIVED','OVERDUE')),
    received_on             DATE,
    document_ref            TEXT,
    offset_period_id        BIGINT      REFERENCES accounting_period(accounting_period_id),
    residency_region        TEXT        NOT NULL CHECK (residency_region IN ('TR','BR','EU','KZ','SA')),
    CONSTRAINT wht_cert_tax_line_fk FOREIGN KEY (tax_line_id, tax_line_occurred_at)
        REFERENCES tax_line (tax_line_id, transaction_occurred_at),
    CONSTRAINT wht_cert_received CHECK ((status = 'RECEIVED') = (received_on IS NOT NULL AND document_ref IS NOT NULL))
);

-- DR-28, FR-56
CREATE TABLE psp_statement (
    psp_statement_id        BIGINT      GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    psp_code                TEXT        NOT NULL,
    file_name               TEXT        NOT NULL,
    file_hash               CHAR(64)    NOT NULL UNIQUE,    -- aynı dosya iki kez alınamaz
    statement_date          DATE        NOT NULL,
    currency_code           CHAR(3)     NOT NULL REFERENCES currency(currency_code),
    imported_at             TIMESTAMPTZ NOT NULL DEFAULT now(),
    data_exchange_job_id    BIGINT      -- FK 070'te eklenir (DR-33)
);

CREATE TABLE psp_statement_line (
    psp_statement_line_id   BIGINT      GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    psp_statement_id        BIGINT      NOT NULL REFERENCES psp_statement(psp_statement_id),
    line_no                 INTEGER     NOT NULL CHECK (line_no > 0),
    psp_reference           TEXT        NOT NULL,
    amount                  NUMERIC(19,4) NOT NULL,
    currency_code           CHAR(3)     NOT NULL REFERENCES currency(currency_code),
    value_date              DATE        NOT NULL,
    matched_ledger_line_id  BIGINT,
    matched_posted_at       TIMESTAMPTZ,
    match_status            TEXT        NOT NULL DEFAULT 'UNMATCHED' CHECK (match_status IN
                                ('UNMATCHED','MATCHED','AMOUNT_MISMATCH','MISSING_IN_LEDGER','DUPLICATE','RESOLVED')),
    resolution_entry_id     BIGINT      REFERENCES journal_entry(journal_entry_id),
    CONSTRAINT psp_line_uq UNIQUE (psp_statement_id, line_no),
    CONSTRAINT psp_line_ledger_fk FOREIGN KEY (matched_ledger_line_id, matched_posted_at)
        REFERENCES ledger_line (ledger_line_id, posted_at)
);

-- DR-16, FR-41: outbox
CREATE TABLE external_compliance_queue (
    queue_id                BIGINT      GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    target_system           TEXT        NOT NULL,           -- GIB_EFATURA, NFSE, RO_EFACTURA, SAFT, KZ_ESF, ZATCA, STR, DAC7
    reference_type          TEXT        NOT NULL,           -- INVOICE, CREDIT_NOTE, AML_CASE, ...
    reference_id            BIGINT      NOT NULL,
    payload_hash            CHAR(64)    NOT NULL,
    payload_enc             BYTEA,
    residency_region        TEXT        NOT NULL CHECK (residency_region IN ('TR','BR','EU','KZ','SA')),
    status                  TEXT        NOT NULL DEFAULT 'PENDING'
                                        CHECK (status IN ('PENDING','SENT','ACCEPTED','REJECTED','MANUAL_REVIEW')),
    attempts                SMALLINT    NOT NULL DEFAULT 0 CHECK (attempts >= 0),
    max_attempts            SMALLINT    NOT NULL DEFAULT 5 CHECK (max_attempts > 0),
    next_attempt_at         TIMESTAMPTZ NOT NULL DEFAULT now(),
    external_ref            TEXT,
    created_at              TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at              TIMESTAMPTZ NOT NULL DEFAULT now(),
    CONSTRAINT ecq_attempts CHECK (attempts <= max_attempts),
    CONSTRAINT ecq_accepted_ref CHECK (status <> 'ACCEPTED' OR external_ref IS NOT NULL)
);
CREATE INDEX ecq_pending_ix ON external_compliance_queue (next_attempt_at) WHERE status IN ('PENDING','SENT');
