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
INSERT INTO entity_jurisdiction_obligation (legal_entity_id, jurisdiction_id, einvoice_required, einvoice_format, is_withholding_agent,
                                            registration_status, valid_period)
SELECT 1, jurisdiction_id, TRUE, 'UBL-TR', TRUE, 'REGISTERED', daterange('2024-01-01', NULL) FROM jurisdiction WHERE iso_country_code = 'TR';
-- Diğer ülkelerin vergi oranları migration 170 ve 210'da. Stopajı Magfi yalnız TR ve SA'da keser (FR-19, örnek).
INSERT INTO entity_jurisdiction_obligation (legal_entity_id, jurisdiction_id, is_withholding_agent, registration_status, valid_period)
SELECT 1, jurisdiction_id, iso_country_code = 'SA', 'REGISTERED', daterange('2025-01-01', NULL) FROM jurisdiction
 WHERE level = 'COUNTRY' AND iso_country_code IN ('BR','RO','KZ','SA','MX');
-- Kazakistan ve Suudi Arabistan'da yabancı sağlayıcı ilk B2C ödemesiyle kayıt olur (FR-32; 690); demoda Magfi iki ülkede de kayıtlıdır.
UPDATE entity_jurisdiction_obligation e
   SET registered_on = lower(e.valid_period), registration_trigger = 'FIRST_B2C_PAYMENT',
       registration_deadline = CASE j.iso_country_code WHEN 'KZ' THEN INTERVAL '1 month' ELSE INTERVAL '0 days' END,
       registration_effective_basis = CASE j.iso_country_code WHEN 'KZ' THEN 'REGISTRATION_DATE' ELSE 'TRIGGER_DATE' END
  FROM jurisdiction j WHERE j.jurisdiction_id = e.jurisdiction_id AND j.iso_country_code IN ('KZ','SA');

-- Kurallar (FR-06, FR-22, FR-57)
INSERT INTO tax_rule (rule_code, version, jurisdiction_id, tax_type, tax_class, customer_status, rate, base_method, liable_party, valid_period)
SELECT 'TR-KDV', 1, jurisdiction_id, 'VAT', 'LINE', 'ANY', 0.20, 'NET', 'MAGFI', daterange('2023-07-10', NULL)
  FROM jurisdiction WHERE iso_country_code = 'TR';
INSERT INTO tax_rule (rule_code, version, jurisdiction_id, tax_type, tax_class, customer_status, rate, base_method, liable_party, threshold_amount, global_threshold_amount, global_threshold_currency, valid_period, place_of_supply_basis)
SELECT 'TR-DHV', v.version, jurisdiction_id, 'DST', 'PERIODIC', 'ANY', v.rate, 'PERIOD_REVENUE', 'MAGFI', 20000000, 750000000, 'EUR', v.period, 'IMPRESSION_COUNTRY'
  FROM jurisdiction, (VALUES (1, 0.075, daterange('2020-03-01', '2026-01-01')),
                             (2, 0.05,  daterange('2026-01-01', '2027-01-01')),
                             (3, 0.025, daterange('2027-01-01', NULL))) AS v(version, rate, period)
 WHERE iso_country_code = 'TR';
-- Kurumlar vergisi (FR-25): işlem satırına yansımaz, tüzel kişiliğin yılbaşından biriken kazancından hesaplanır
INSERT INTO tax_rule (rule_code, version, jurisdiction_id, tax_type, tax_class, customer_status, rate, base_method, liable_party, valid_period, place_of_supply_basis)
SELECT 'TR-KV', 1, jurisdiction_id, 'CIT', 'PERIODIC', 'ANY', 0.25, 'PERIOD_PROFIT', 'MAGFI', daterange('2024-01-01', NULL), 'ENTITY_COUNTRY'
  FROM jurisdiction WHERE iso_country_code = 'TR' AND level = 'COUNTRY';
-- Reklamveren faturası (S2, S3, S5, AS-6 varsayımı): bu ülkelerin reklamverenine harcamanın tamamı faturalanır. Türkiye'ye kural
-- eklenmedi; Türkiye'deki reklamverende Magfi aracıdır ve yalnız komisyon için topluluk sahibine fatura kesilir.
-- Romanya'da %21 oranı 01.08.2025'te başladı (Legea 141/2025).
-- NOT (rapora eklenecek, kuralı henüz girilmedi): Brezilya'da 01.03.2027'de PIS ve COFINS kalkar; yerine CBS %10,4 ve IBS %0,1 gelir
-- (LC 214/2025 m. 344, 347; Resolução do Senado 61/2026: referans oran %10,5). Tarih STF'nin 21.12.2026 kararına dayanır, Genel Kurul
-- onayı beklenir (ADI 8.053, 8.071). CBS ve IBS fiyatın üstüne eklenir, matrahlarına ISS girmez (m. 12); base_method'un bugünkü
-- değerleri bunu karşılamaz. O tarihte BR-SATIS-PIS, BR-SATIS-COFINS ve 210'daki BR-PIS, BR-COFINS kapatılmalıdır.
INSERT INTO tax_rule (rule_code, version, jurisdiction_id, tax_type, tax_class, customer_status, rate, base_method, liable_party, reason_code, valid_period, place_of_supply_basis)
SELECT v.code, 1, j.jurisdiction_id, v.type, v.class, v.status, v.rate, v.base, v.liable, v.reason, daterange(v.since::date, NULL), 'ADVERTISER_COUNTRY'
  FROM (VALUES ('BR-SATIS-ISS',    'BR', 'ISS',    'LINE',     'ANY', 0.03,   'INCLUDING_ISS', 'MAGFI',    'STANDARD', '2025-01-01'),
               ('BR-SATIS-PIS',    'BR', 'PIS',    'EMBEDDED', 'ANY', 0.0165, 'INCLUDING_ISS', 'MAGFI',    'STANDARD', '2025-01-01'),
               ('BR-SATIS-COFINS', 'BR', 'COFINS', 'EMBEDDED', 'ANY', 0.076,  'INCLUDING_ISS', 'MAGFI',    'STANDARD', '2025-01-01'),
               ('RO-SATIS-TVA',    'RO', 'VAT',    'LINE',     'ANY', 0.21,   'NET',           'MAGFI',    'STANDARD', '2025-08-01'),
               ('RO-SATIS-TVA-RC', 'RO', 'VAT',    'LINE',     'B2B', 0,      'NET',           'CUSTOMER', 'REVERSE_CHARGE', '2025-01-01'),
               ('SA-SATIS-WHT',    'SA', 'WHT',    'LINE',     'B2B', 0.05,   'NET',           'CUSTOMER', 'STANDARD', '2025-01-01'),
               ('SA-SATIS-VAT-RC', 'SA', 'VAT',    'LINE',     'B2B', 0,      'NET',           'CUSTOMER', 'REVERSE_CHARGE', '2025-01-01'))
       AS v(code, iso, type, class, status, rate, base, liable, reason, since)
  JOIN jurisdiction j ON j.iso_country_code = v.iso AND j.level = 'COUNTRY';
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

-- FR-55 ödeme sağlayıcısının ücret tarifesi (örnek): kart işlem ücreti ve ters ibraz ücreti, Magfi'nin gideri
INSERT INTO psp_fee_rule (fee_type, currency_code, rate, fixed_amount, valid_period) VALUES
 ('TRANSACTION','USD', 0.029, 0.30, daterange('2025-01-01', NULL)),
 ('TRANSACTION','EUR', 0.025, 0.25, daterange('2025-01-01', NULL)),
 ('TRANSACTION','TRY', 0.0199, 0,   daterange('2025-01-01', NULL)),
 ('CHARGEBACK', 'USD', 0, 15,       daterange('2025-01-01', NULL)),
 ('CHARGEBACK', 'EUR', 0, 15,       daterange('2025-01-01', NULL)),
 ('CHARGEBACK', 'TRY', 0, 450,      daterange('2025-01-01', NULL));

-- Yasal saklama süreleri (FR-44, DR-19) artık 370_data_subject_requests.sql'de: anonimleştirme ve silme koruması
-- bu kurallara dayandığı için demo verisi olmayan kurulumda da bulunmaları gerekir.

-- Kurlar burada yazılmaz: scripts/setup_db.py --demo bu dosyayı çalıştırmadan önce TCMB'den gerçek kurları çeker.

-- Kullanıcılar (şifre: demo1234)
SELECT fn_register_user('PLATFORM_ADMIN', 'admin', 'demo1234', 'Platform Yöneticisi', 'TR', 'B2C', 'admin@magfi.local');
SELECT fn_register_user('FINANCE', 'finans', 'demo1234', 'Finans Ekibi', 'TR', 'B2C', 'finans@magfi.local');
SELECT fn_register_user('COMPLIANCE', 'uyum', 'demo1234', 'Uyum Ekibi', 'TR', 'B2C', 'uyum@magfi.local');
SELECT fn_register_user('AUDITOR', 'denetci', 'demo1234', 'Bağımsız Denetçi', 'TR', 'B2C', 'denetci@magfi.local');
SELECT fn_register_user('ADVERTISER', 'reklamveren', 'demo1234', 'Kuzey Kahve A.Ş.', 'TR', 'B2B', 'pazarlama@kuzeykahve.local');
SELECT fn_register_user('COMMUNITY_OWNER', 'topluluk', 'demo1234', 'Teknoloji Haberleri TR', 'TR', 'B2C', 'editor@teknohaber.local');
SELECT fn_register_user('COMMUNITY_OWNER', 'bucharest', 'demo1234', 'Bucharest Tech Daily', 'RO', 'B2C', 'admin@bucharesttech.local');
SELECT fn_register_user('COMMUNITY_OWNER', 'mexico', 'demo1234', 'Foro Tech México', 'MX', 'B2C', 'admin@forotech.local');

INSERT INTO community (owner_id, external_id, title, country_id, currency_code)
SELECT c.crm_account_id, v.chat::text, v.title, j.jurisdiction_id, j.reporting_currency
  FROM (VALUES ('topluluk', -1001100000001, 'Teknoloji Haberleri'), ('topluluk', -1001100000002, 'Kripto Gündem'),
               ('bucharest', -1001100000003, 'Bucharest Tech')) AS v(u, chat, title)
  JOIN auth_identity a ON a.provider = 'PASSWORD' AND a.provider_user_id = v.u
  JOIN crm_account c ON c.crm_account_id = a.crm_account_id
  JOIN jurisdiction j ON j.jurisdiction_id = c.country_id;

-- WhatsApp kanalları: biri kodla doğrulanmış, biri yöneticinin onayını bekliyor (bağlantılar örnektir).
DO $$ DECLARE own BIGINT; fin BIGINT; BEGIN
  SELECT crm_account_id INTO own FROM auth_identity WHERE provider_user_id = 'mexico';
  SELECT crm_account_id INTO fin FROM auth_identity WHERE provider_user_id = 'finans';
  PERFORM fn_community_review(fn_community_add('WHATSAPP', 'https://whatsapp.com/channel/0029VaDEMOforotech', 'Foro Tech México', own), TRUE, NULL, fin);
  PERFORM fn_community_add('WHATSAPP', 'https://whatsapp.com/channel/0029VaDEMOcocina01', 'Cocina Mexicana', own);
END $$;

-- Vitrin: reklamverenler bu topluluklara kampanya sayfasından teklif gönderebilir.
UPDATE community SET is_listed = TRUE, category = v.cat, member_count = v.members, price_per_post = v.price, description = v.descr
  FROM (VALUES ('Teknoloji Haberleri', 'Teknoloji', 48200, 2500, 'Günlük teknoloji haberleri ve ürün incelemeleri.'),
               ('Kripto Gündem',       'Kripto ve finans', 21500, 1800, 'Piyasa özetleri ve kripto gündemi.'),
               ('Bucharest Tech',      'Teknoloji', 12900, 300, 'Romanya teknoloji topluluğu (RO/EN).'),
               ('Foro Tech México',    'Teknoloji', 17400, 1200, 'Meksika teknoloji haberleri (ES).'))
       AS v(title, cat, members, price, descr)
 WHERE community.title = v.title;

-- Dönemler: geçen ay kapalı, bu ay ve sonraki ay açık (FR-47)
INSERT INTO accounting_period (legal_entity_id, period_type, period, status, closed_by, closed_at)
SELECT 1, 'ACCOUNTING', daterange((date_trunc('month', current_date) - INTERVAL '1 month')::date, date_trunc('month', current_date)::date),
       'CLOSED', (SELECT crm_account_id FROM crm_account WHERE role = 'FINANCE' LIMIT 1), now();
INSERT INTO accounting_period (legal_entity_id, period_type, period)
SELECT 1, 'ACCOUNTING', daterange(m::date, (m + INTERVAL '1 month')::date)
  FROM generate_series(date_trunc('month', current_date), date_trunc('month', current_date) + INTERVAL '2 months', INTERVAL '1 month') m;

SELECT fn_periods_ensure(2);   -- vergi dönemleri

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
  PERFORM fn_campaign_targets_set(c, ARRAY(SELECT jurisdiction_id FROM jurisdiction WHERE level = 'COUNTRY' AND iso_country_code IN ('TR','RO')), adv);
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
SELECT fn_refresh_report_views();   -- DR-06: vergi, komisyon ve kur rapor özetleri
