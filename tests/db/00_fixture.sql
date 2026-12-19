-- Test fikstürü: sabit, deterministik veriler (NFR-11)
SET search_path = magfi, public;
SET magfi.audit_key = 'dev-only-audit-key';

INSERT INTO legal_entity (legal_name, tax_number, registration_country_id, functional_currency)
SELECT 'Magfi Teknoloji A.Ş. (test)', '1111111111', jurisdiction_id, 'TRY' FROM jurisdiction WHERE iso_country_code='TR';

INSERT INTO crm_account (role, party_type, b2b_status, country_id, residency_region) -- id 1..3
SELECT r, 'INDIVIDUAL', 'B2C', jurisdiction_id, 'TR'
  FROM jurisdiction, unnest(ARRAY['PLATFORM_ADMIN','FINANCE','ADVERTISER','COMMUNITY_OWNER']) WITH ORDINALITY u(r, o)
 WHERE iso_country_code='TR' ORDER BY o;

INSERT INTO account (account_code, account_type, normal_side, owner_legal_entity_id, owner_crm_account_id, currency_code) VALUES
 ('100.USD.CASH',      'CASH',              'DEBIT',  1, NULL, 'USD'),
 ('320.3.USD.AVL',     'WALLET_AVAILABLE',  'CREDIT', 1, 3, 'USD'),
 ('320.3.USD.HLD',     'WALLET_HELD',       'CREDIT', 1, 3, 'USD'),
 ('136.3.USD.RCV',     'WALLET_RECEIVABLE', 'DEBIT',  1, 3, 'USD'),
 ('329.C1.USD.ESC',    'ESCROW',            'CREDIT', 1, NULL, 'USD'),
 ('649.USD.PROMO',     'PROMOTION_EXPENSE', 'DEBIT',  1, NULL, 'USD');

INSERT INTO wallet (crm_account_id, currency_code, available_account_id, held_account_id, receivable_account_id, residency_region)
VALUES (3, 'USD', 2, 3, 4, 'TR');

INSERT INTO campaign (advertiser_id, title, budget_amount, currency_code, status, starts_at)
VALUES (3, 'Test kampanyası', 1000, 'USD', 'ACTIVE', now());
INSERT INTO escrow_account (campaign_id, account_id, currency_code) VALUES (1, 5, 'USD');

-- 100,00 USD yükleme: kasa (B) / cüzdan (A)
BEGIN;
INSERT INTO idempotency_key (source_system, idem_key, status) VALUES ('PSP', 'topup-1', 'COMPLETED');
INSERT INTO topup (wallet_id, amount, currency_code, payment_method, status, idempotency_key_id)
VALUES (1, 100, 'USD', 'CARD', 'CONFIRMED', 1);
INSERT INTO financial_transaction (occurred_at, transaction_type, idempotency_key_id, advertiser_id, topup_id, amount, currency_code)
VALUES ('2026-12-04 10:00+03', 'TOPUP', 1, 3, 1, 100, 'USD');
INSERT INTO journal_entry (legal_entity_id, entry_date, entry_type, source_transaction_id, source_transaction_at)
VALUES (1, '2026-12-04', 'TOPUP', 1, '2026-12-04 10:00+03');
INSERT INTO ledger_line (posted_at, journal_entry_id, line_no, account_id, currency_code, debit, credit) VALUES
 ('2026-12-04 10:00+03', 1, 1, 1, 'USD', 100, 0),
 ('2026-12-04 10:00+03', 1, 2, 2, 'USD', 0, 100);
UPDATE wallet SET available_balance = 100 WHERE wallet_id = 1;
COMMIT;

-- Dönemler: Eylül 2026 kapalı, Ekim+ açık (S21)
INSERT INTO accounting_period (legal_entity_id, period_type, period, status, closed_by, closed_at) VALUES
 (1, 'ACCOUNTING', daterange('2026-09-01','2026-10-01'), 'CLOSED', 2, '2026-10-05'),
 (1, 'ACCOUNTING', daterange('2026-10-01','2026-11-01'), 'OPEN', NULL, NULL),
 (1, 'ACCOUNTING', daterange('2026-11-01','2027-01-01'), 'OPEN', NULL, NULL);

-- DHV kuralı (S10)
INSERT INTO tax_rule (rule_code, version, jurisdiction_id, tax_type, tax_class, rate, base_method, liable_party, valid_period)
SELECT 'TR-DST', 1, jurisdiction_id, 'DST', 'PERIODIC', 0.075, 'PERIOD_REVENUE', 'MAGFI', daterange('2020-03-01','2026-01-01')
  FROM jurisdiction WHERE iso_country_code='TR';

INSERT INTO invoice_series (legal_entity_id, jurisdiction_id, document_kind, prefix)
SELECT 1, jurisdiction_id, 'INVOICE', 'MGTR2026' FROM jurisdiction WHERE iso_country_code='TR';

INSERT INTO contact_point (crm_account_id, channel, address_enc, address_hash, is_verified, verified_at, is_primary)
VALUES (4, 'EMAIL', pgp_sym_encrypt('topluluk4@magfi.local','dev'), encode(digest('topluluk4@magfi.local','sha256'),'hex'), TRUE, now(), TRUE);
