-- =====================================================================
-- Demo verisi: tüzel kişilik, kurallar, kullanıcılar ve örnek işlemler.
-- Vergi/komisyon oranları ÖRNEKTİR. Kurlar gerçektir: setup_db.py --demo önce TCMB'den çeker.
-- Çalıştırma: python scripts/setup_db.py --demo
-- =====================================================================
SET search_path = magfi, public;

-- Tüzel kişilik ve seri
INSERT INTO legal_entity (legal_name, tax_number, registration_country_id, functional_currency)
SELECT 'Magfi Teknoloji A.Ş.', '6080000000', jurisdiction_id, 'TRY' FROM jurisdiction WHERE iso_country_code = 'TR';
INSERT INTO invoice_series (legal_entity_id, jurisdiction_id, document_kind, prefix)
SELECT 1, jurisdiction_id, 'INVOICE', 'MGF' FROM jurisdiction WHERE iso_country_code = 'TR';
INSERT INTO entity_jurisdiction_obligation (legal_entity_id, jurisdiction_id, einvoice_required, einvoice_format, valid_period)
SELECT 1, jurisdiction_id, TRUE, 'UBL-TR', daterange('2024-01-01', NULL) FROM jurisdiction WHERE iso_country_code = 'TR';

-- Kurallar (FR-06, FR-22, FR-57)
INSERT INTO tax_rule (rule_code, version, jurisdiction_id, tax_type, tax_class, customer_status, rate, base_method, liable_party, valid_period)
SELECT 'TR-KDV', 1, jurisdiction_id, 'VAT', 'LINE', 'ANY', 0.20, 'NET', 'MAGFI', daterange('2023-07-10', NULL)
  FROM jurisdiction WHERE iso_country_code = 'TR';
INSERT INTO tax_rule (rule_code, version, jurisdiction_id, tax_type, tax_class, customer_status, rate, base_method, liable_party, valid_period)
SELECT 'TR-DHV', 1, jurisdiction_id, 'DST', 'PERIODIC', 'ANY', 0.075, 'PERIOD_REVENUE', 'MAGFI', daterange('2020-03-01', NULL)
  FROM jurisdiction WHERE iso_country_code = 'TR';
INSERT INTO commission_rule (segment, applies_to, rate, valid_period) VALUES
 ('STANDARD', 'COMMUNITY_OWNER', 0.15, daterange('2025-01-01', NULL)),
 ('PREMIUM',  'COMMUNITY_OWNER', 0.10, daterange('2025-01-01', NULL));
INSERT INTO limit_fee_rule (currency_code, operation_type, min_amount, max_amount, fee_rate, fee_min, valid_period) VALUES
 ('USD','TOPUP', 10, 50000, 0.02, 0.50, daterange('2025-01-01', NULL)),
 ('EUR','TOPUP', 10, 50000, 0.02, 0.50, daterange('2025-01-01', NULL)),
 ('TRY','TOPUP', 100, 2000000, 0.02, 10, daterange('2025-01-01', NULL)),
 ('USD','WITHDRAWAL', 10, 20000, 0, 0, daterange('2025-01-01', NULL)),
 ('TRY','WITHDRAWAL', 100, 1000000, 0, 0, daterange('2025-01-01', NULL)),
 ('RON','WITHDRAWAL', 50, 100000, 0, 0, daterange('2025-01-01', NULL));

-- Yasal saklama süreleri: 5 ülke (TR, BR, RO, KZ, SA) için vergi/ticari (FINANCIAL, FINANCIAL_STATEMENT),
-- e-Fatura (INVOICE) ve KYC/AML (KYC, AML) kayıtları (FR-44, DR-19).
-- Not: retention_policy üzerinde UNIQUE yerine EXCLUDE USING gist (retention_no_overlap)
-- bulunduğundan, çakışma koruması WHERE NOT EXISTS ile idempotent sağlanır.
INSERT INTO retention_policy (jurisdiction_id, record_type, retention_years, start_rule, legal_basis, valid_period)
SELECT j.jurisdiction_id, v.record_type, v.retention_years, v.start_rule, v.legal_basis, v.valid_period
  FROM (VALUES
    -- Türkiye (TR): VUK/TTK (10 yıl ticari / 5 yıl vergi), e-Fatura (10 yıl), MASAK KYC/AML (8 yıl)
    ('TR', 'FINANCIAL',           10, 'NEXT_CALENDAR_YEAR', 'TTK md. 82 (10 yıl) / VUK md. 253 (5 yıl)', daterange('2025-01-01', NULL)),
    ('TR', 'FINANCIAL_STATEMENT', 10, 'NEXT_CALENDAR_YEAR', 'TTK md. 82 Mali Tablolar (10 yıl)',          daterange('2025-01-01', NULL)),
    ('TR', 'INVOICE',             10, 'NEXT_CALENDAR_YEAR', 'GİB e-Fatura / TTK md. 82 (10 yıl)',         daterange('2025-01-01', NULL)),
    ('TR', 'KYC',                  8, 'EVENT_DATE',         'MASAK 5549 sayılı Kanun md. 8 (8 yıl)',      daterange('2025-01-01', NULL)),
    ('TR', 'AML',                  8, 'EVENT_DATE',         'MASAK 5549 sayılı Kanun md. 8 (8 yıl)',      daterange('2025-01-01', NULL)),
    -- Brezilya (BR): CTN (5 yıl), NFS-e (5 yıl), COAF KYC/AML (5 yıl)
    ('BR', 'FINANCIAL',            5, 'NEXT_CALENDAR_YEAR', 'CTN Art. 173-174 (5 yıl)',                   daterange('2025-01-01', NULL)),
    ('BR', 'FINANCIAL_STATEMENT',  5, 'NEXT_CALENDAR_YEAR', 'Código Civil / CTN Mali Tablolar (5 yıl)',   daterange('2025-01-01', NULL)),
    ('BR', 'INVOICE',              5, 'NEXT_CALENDAR_YEAR', 'NFS-e / CTN e-Fatura Arşivi (5 yıl)',        daterange('2025-01-01', NULL)),
    ('BR', 'KYC',                  5, 'EVENT_DATE',         'COAF / Lei 9.613/1998 (5 yıl)',              daterange('2025-01-01', NULL)),
    ('BR', 'AML',                  5, 'EVENT_DATE',         'COAF / Lei 9.613/1998 (5 yıl)',              daterange('2025-01-01', NULL)),
    -- Romanya (RO): Mali Kanun (5 yıl, takip eden yıl 1 Temmuz), Mali Tablo (10 yıl), RO e-Factura (5 yıl), AMLD (5 yıl)
    ('RO', 'FINANCIAL',            5, 'NEXT_FY_JULY_1',     'Codul de procedură fiscală & Legea 82/1991 (5 yıl)',  daterange('2025-01-01', NULL)),
    ('RO', 'FINANCIAL_STATEMENT', 10, 'NEXT_FY_JULY_1',     'Legea contabilității 82/1991 Mali Tablolar (10 yıl)', daterange('2025-01-01', NULL)),
    ('RO', 'INVOICE',              5, 'NEXT_FY_JULY_1',     'RO e-Factura / OUG 120/2021 (5 yıl)',                 daterange('2025-01-01', NULL)),
    ('RO', 'KYC',                  5, 'EVENT_DATE',         'Legea 129/2019 AMLD KYC (5 yıl)',                     daterange('2025-01-01', NULL)),
    ('RO', 'AML',                  5, 'EVENT_DATE',         'Legea 129/2019 AMLD AML (5 yıl)',                     daterange('2025-01-01', NULL)),
    -- Kazakistan (KZ): Vergi Kanunu (5 yıl), ESF e-Fatura (5 yıl), AML 191-IV (5 yıl)
    ('KZ', 'FINANCIAL',            5, 'PERIOD_END',         'Kazakistan Vergi Kanunu md. 48 (5 yıl)',     daterange('2025-01-01', NULL)),
    ('KZ', 'FINANCIAL_STATEMENT',  5, 'PERIOD_END',         'Kazakistan Muhasebe Kanunu (5 yıl)',         daterange('2025-01-01', NULL)),
    ('KZ', 'INVOICE',              5, 'PERIOD_END',         'Kazakistan ESF e-Fatura Arşivi (5 yıl)',     daterange('2025-01-01', NULL)),
    ('KZ', 'KYC',                  5, 'EVENT_DATE',         'Kazakistan AML/CFT Kanunu 191-IV (5 yıl)',   daterange('2025-01-01', NULL)),
    ('KZ', 'AML',                  5, 'EVENT_DATE',         'Kazakistan AML/CFT Kanunu 191-IV (5 yıl)',   daterange('2025-01-01', NULL)),
    -- Suudi Arabistan (SA): ZATCA (6 yıl), Ticaret Defterleri (10 yıl), SAMA KYC/AML (10 yıl)
    ('SA', 'FINANCIAL',            6, 'PERIOD_END',         'ZATCA VAT Implementing Regs Art. 66 (6 yıl)', daterange('2025-01-01', NULL)),
    ('SA', 'FINANCIAL_STATEMENT', 10, 'PERIOD_END',         'Suudi Ticaret Defterleri Kanunu (10 yıl)',    daterange('2025-01-01', NULL)),
    ('SA', 'INVOICE',              6, 'PERIOD_END',         'ZATCA FATOORA e-Fatura Arşivi (6 yıl)',       daterange('2025-01-01', NULL)),
    ('SA', 'KYC',                 10, 'EVENT_DATE',         'SAMA Anti-Money Laundering Law (10 yıl)',     daterange('2025-01-01', NULL)),
    ('SA', 'AML',                 10, 'EVENT_DATE',         'SAMA Anti-Money Laundering Law (10 yıl)',     daterange('2025-01-01', NULL))
  ) AS v(iso_country_code, record_type, retention_years, start_rule, legal_basis, valid_period)
  JOIN jurisdiction j ON j.iso_country_code = v.iso_country_code AND j.level = 'COUNTRY'
 WHERE NOT EXISTS (
    SELECT 1 FROM retention_policy rp
     WHERE rp.jurisdiction_id = j.jurisdiction_id
       AND rp.record_type     = v.record_type
       AND rp.valid_period && v.valid_period
 );

-- Kurlar burada yazılmaz: scripts/setup_db.py --demo bu dosyayı çalıştırmadan önce TCMB'den gerçek kurları çeker.

-- Kullanıcılar (şifre: demo1234)
SELECT fn_register_user('PLATFORM_ADMIN', 'admin', 'demo1234', 'Platform Yöneticisi', 'TR', 'B2C', 'admin@magfi.local');
SELECT fn_register_user('FINANCE', 'finans', 'demo1234', 'Finans Ekibi', 'TR', 'B2C', 'finans@magfi.local');
SELECT fn_register_user('AUDITOR', 'denetci', 'demo1234', 'Bağımsız Denetçi', 'TR', 'B2C', 'denetci@magfi.local');
SELECT fn_register_user('ADVERTISER', 'reklamveren', 'demo1234', 'Kuzey Kahve A.Ş.', 'TR', 'B2B', 'pazarlama@kuzeykahve.local');
SELECT fn_register_user('COMMUNITY_OWNER', 'topluluk', 'demo1234', 'Teknoloji Haberleri TR', 'TR', 'B2C', 'editor@teknohaber.local');
SELECT fn_register_user('COMMUNITY_OWNER', 'bucharest', 'demo1234', 'Bucharest Tech Daily', 'RO', 'B2C', 'admin@bucharesttech.local');

INSERT INTO community (owner_id, telegram_chat_id, title, country_id, currency_code)
SELECT c.crm_account_id, v.chat, v.title, j.jurisdiction_id, j.reporting_currency
  FROM (VALUES ('topluluk', -1001100000001, 'Teknoloji Haberleri'), ('topluluk', -1001100000002, 'Kripto Gündem'),
               ('bucharest', -1001100000003, 'Bucharest Tech')) AS v(u, chat, title)
  JOIN auth_identity a ON a.provider = 'PASSWORD' AND a.provider_user_id = v.u
  JOIN crm_account c ON c.crm_account_id = a.crm_account_id
  JOIN jurisdiction j ON j.jurisdiction_id = c.country_id;

-- Vitrin: reklamverenler bu topluluklara kampanya sayfasından teklif gönderebilir.
UPDATE community SET is_listed = TRUE, category = v.cat, member_count = v.members, price_per_post = v.price, description = v.descr
  FROM (VALUES ('Teknoloji Haberleri', 'Teknoloji', 48200, 2500, 'Günlük teknoloji haberleri ve ürün incelemeleri.'),
               ('Kripto Gündem',       'Kripto ve finans', 21500, 1800, 'Piyasa özetleri ve kripto gündemi.'),
               ('Bucharest Tech',      'Teknoloji', 12900, 300, 'Romanya teknoloji topluluğu (RO/EN).'))
       AS v(title, cat, members, price, descr)
 WHERE community.title = v.title;

-- Dönemler: geçen ay kapalı, bu ay ve sonraki ay açık (FR-47)
INSERT INTO accounting_period (legal_entity_id, period_type, period, status, closed_by, closed_at)
SELECT 1, 'ACCOUNTING', daterange((date_trunc('month', current_date) - INTERVAL '1 month')::date, date_trunc('month', current_date)::date),
       'CLOSED', (SELECT crm_account_id FROM crm_account WHERE role = 'FINANCE' LIMIT 1), now();
INSERT INTO accounting_period (legal_entity_id, period_type, period)
SELECT 1, 'ACCOUNTING', daterange(m::date, (m + INTERVAL '1 month')::date)
  FROM generate_series(date_trunc('month', current_date), date_trunc('month', current_date) + INTERVAL '2 months', INTERVAL '1 month') m;

-- Örnek işlemler: yükleme → kampanya → iki yayın ödemesi (TRY ve RON'a kur dönüşümüyle) → çekim (2FA ile)
DO $$
DECLARE adv BIGINT; own BIGINT; own2 BIGINT; w_usd BIGINT; t BIGINT; c BIGINT; cm1 BIGINT; cm3 BIGINT; w_try BIGINT; wd BIGINT; code TEXT; cp BIGINT;
BEGIN
  SELECT crm_account_id INTO adv FROM auth_identity WHERE provider_user_id = 'reklamveren';
  SELECT crm_account_id INTO own FROM auth_identity WHERE provider_user_id = 'topluluk';
  SELECT wallet_id INTO w_usd FROM wallet WHERE crm_account_id = adv AND currency_code = 'USD';
  PERFORM set_config('magfi.actor_id', adv::text, true);
  t := fn_topup_create('SEED', 'topup-1', w_usd, 5000, 'CARD', adv);
  PERFORM fn_topup_confirm(t, 'PSP-SEED-0001', adv);
  c := fn_campaign_create(adv, 'Kış Kampanyası 2026', 'USD', 3000, now(), now() + INTERVAL '30 days');
  PERFORM fn_campaign_fund('SEED', 'fund-1', c, 2000, adv);
  SELECT community_id INTO cm1 FROM community WHERE title = 'Teknoloji Haberleri';
  SELECT community_id INTO cm3 FROM community WHERE title = 'Bucharest Tech';
  PERFORM fn_campaign_payout('SEED', 'payout-1', c, cm1, 300, adv);
  PERFORM fn_campaign_payout('SEED', 'payout-2', c, cm3, 150, adv);
  SELECT wallet_id INTO w_try FROM wallet WHERE crm_account_id = own AND currency_code = 'TRY';
  wd := fn_withdrawal_request('SEED', 'wd-1', w_try, 2500, 'TR33 0006 1005 1978 6457 8413 26', own);
  SELECT contact_point_id INTO cp FROM contact_point WHERE crm_account_id = own AND is_verified LIMIT 1;
  code := fn_issue_otp(own, 'WITHDRAWAL_2FA', 'WITHDRAWAL', wd, cp);
  PERFORM fn_verify_otp(own, 'WITHDRAWAL_2FA', 'WITHDRAWAL', wd, code);
  PERFORM fn_withdrawal_complete(wd, own);
  UPDATE notification SET status = 'SENT', sent_at = now(), provider = 'SEED' WHERE status = 'QUEUED';
END $$;
REFRESH MATERIALIZED VIEW mv_tax_totals_monthly;
