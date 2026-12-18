-- =====================================================================
-- 095 · Veritabanı rolleri ve yetkiler  (NFR-04, NFR-07, FR-45, DR-15)
-- Uygulama rolü append-only tablolarda UPDATE/DELETE yetkisine sahip değildir.
-- Uygulama içi aktör rolleri (reklamveren, finans, denetçi …) crm_account.role'dedir;
-- VTYS rolleri bağlantı düzeyindedir.
-- =====================================================================
SET search_path = magfi, public;

DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'magfi_app')       THEN CREATE ROLE magfi_app NOLOGIN; END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'magfi_reporting') THEN CREATE ROLE magfi_reporting NOLOGIN; END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'magfi_auditor')   THEN CREATE ROLE magfi_auditor NOLOGIN; END IF;
END $$;

REVOKE ALL ON SCHEMA magfi FROM PUBLIC;
GRANT USAGE ON SCHEMA magfi TO magfi_app, magfi_reporting, magfi_auditor;

-- Denetçi ve raporlama: salt okunur
GRANT SELECT ON ALL TABLES IN SCHEMA magfi TO magfi_auditor, magfi_reporting;

-- Uygulama: okuma + ekleme her yerde, silme hiçbir yerde
GRANT SELECT, INSERT ON ALL TABLES IN SCHEMA magfi TO magfi_app;
GRANT EXECUTE ON ALL FUNCTIONS IN SCHEMA magfi TO magfi_app;

-- Durumu değişen işletim tabloları: UPDATE serbest
GRANT UPDATE ON wallet, escrow_account, campaign, community, topup, withdrawal, idempotency_key,
                invoice_series, external_compliance_queue, notification, one_time_code,
                data_exchange_job, crm_account, contact_point, auth_identity, auth_session,
                data_subject_request, data_breach_incident, aml_case, withholding_certificate,
                residency_certificate, consent_record, entity_jurisdiction_obligation, accounting_period
   TO magfi_app;

-- Saklama kapsamındaki belgeler: yalnızca durum sütunu (FR-43 iptal işareti, FR-45)
GRANT UPDATE (status) ON financial_transaction, invoice, credit_note TO magfi_app;
GRANT UPDATE (match_status, matched_ledger_line_id, matched_posted_at, resolution_entry_id)
   ON psp_statement_line TO magfi_app;

-- Append-only: journal_entry, ledger_line, tax_line, fx_ledger, audit_log, state_history
-- → UPDATE / DELETE / TRUNCATE yetkisi verilmez (ayrıca 080 tetikleyicileri).

-- Kural tabloları yalnızca yönetim arayüzü üzerinden, geçerlilik aralığı kapatılarak güncellenir
GRANT UPDATE (valid_period) ON tax_rule, commission_rule, limit_fee_rule, retention_policy,
                               fx_source_assignment TO magfi_app;
