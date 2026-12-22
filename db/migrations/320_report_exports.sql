-- FR-64 "rapor hazır" bildirimi: finans raporu arka planda hazırlanır, saklanır; hazır olunca isteyene bildirim gider.
-- DR-01, DR-27: stopaj belgesindeki para birimi ISO 4217 tablosuna bağlanır.
SET search_path = magfi, public;

ALTER TABLE withholding_certificate
    ADD CONSTRAINT withholding_certificate_currency_fk FOREIGN KEY (currency_code) REFERENCES currency(currency_code);

CREATE TABLE report_export (
    report_export_id  BIGINT       GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    crm_account_id    BIGINT       NOT NULL REFERENCES crm_account(crm_account_id),
    report_code       TEXT         NOT NULL CHECK (report_code ~ '^[a-z]{2,20}$'),
    title             TEXT         NOT NULL,
    status            TEXT         NOT NULL DEFAULT 'QUEUED' CHECK (status IN ('QUEUED','READY','FAILED')),
    row_count         INT,
    content           BYTEA,
    error             TEXT,
    created_at        TIMESTAMPTZ  NOT NULL DEFAULT now(),
    ready_at          TIMESTAMPTZ,
    CHECK ((status = 'READY') = (content IS NOT NULL AND ready_at IS NOT NULL))
);
CREATE INDEX report_export_account_idx ON report_export (crm_account_id, created_at DESC);
GRANT SELECT, INSERT, UPDATE ON report_export TO magfi_app;
GRANT SELECT (report_export_id, crm_account_id, report_code, title, status, row_count, error, created_at, ready_at)
   ON report_export TO magfi_auditor;
