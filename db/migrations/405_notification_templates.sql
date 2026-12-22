-- =====================================================================
-- 405 · Bildirim şablonları tabloda (FR-64, DR-32)
--   · notification.template_code önceden CHECK listesiyle sınırlıydı; her yeni şablon listenin tamamını yeniden
--     yazıyordu ve aynı anda eklenen iki şablondan biri kaybolabiliyordu. Liste artık notification_template tablosunda.
--   · Yeni şablon: kendi migration'ınızda yalnız
--       INSERT INTO notification_template (template_code, description) VALUES ('KOD', 'açıklama');
--     Metni app/notify.py içindeki TEMPLATES sözlüğüne ve çeviri kataloglarına ekleyin.
-- =====================================================================
SET search_path = magfi, public;

CREATE TABLE notification_template (
    template_code   TEXT PRIMARY KEY CHECK (template_code ~ '^[A-Z][A-Z0-9_]*$'),
    description     TEXT NOT NULL CHECK (btrim(description) <> '')
);

-- 400'deki son CHECK listesinin tamamı (39 kod)
INSERT INTO notification_template (template_code, description) VALUES
 ('OTP_WITHDRAWAL',        'Çekim doğrulama kodu'),
 ('OTP_CONTACT_VERIFY',    'İletişim adresi doğrulama kodu'),
 ('WITHDRAWAL_STATUS',     'Çekim talebi tamamlandı'),
 ('CHARGEBACK_NOTICE',     'Reklamverenin kart ödemesine ters ibraz geldi'),
 ('WHT_CERT_OVERDUE',      'Stopaj belgesi süresinde düzenlenmedi'),
 ('RESIDENCY_EXPIRING',    'Mukimlik belgesinin süresi doluyor'),
 ('REGISTRATION_DEADLINE', 'Vergi kaydı için son tarih yaklaşıyor'),
 ('PERIOD_CLOSE_REMINDER', 'Dönem kapanışı yaklaşıyor'),
 ('EXPORT_READY',          'Rapor dosyası hazır'),
 ('TOPUP_CONFIRMED',       'Bakiye yüklendi'),
 ('CAMPAIGN_FUNDED',       'Kampanyaya bütçe ayrıldı'),
 ('PAYOUT_RECEIVED',       'Yayın ödemesi cüzdana eklendi'),
 ('TELEGRAM_LINKED',       'Telegram hesabı bağlandı'),
 ('WELCOME',               'Hoş geldiniz mesajı'),
 ('OFFER_RECEIVED',        'Topluluğa yeni reklam teklifi geldi'),
 ('OFFER_ACCEPTED',        'Teklif kabul edildi'),
 ('OFFER_REJECTED',        'Teklif reddedildi'),
 ('OFFER_CANCELLED',       'Teklif reklamveren tarafından geri çekildi'),
 ('OFFER_PUBLISHED',       'Reklam yayınlandı'),
 ('COMMUNITY_APPROVED',    'Topluluk doğrulandı'),
 ('COMMUNITY_REJECTED',    'Topluluk başvurusu reddedildi'),
 ('REFUND_COMPLETED',      'İade yapıldı'),
 ('CHARGEBACK_HOLD',       'Ters ibraz nedeniyle kazanç bloke edildi'),
 ('CHARGEBACK_RELEASED',   'Bloke edilen kazanç serbest bırakıldı'),
 ('CHARGEBACK_COLLECTED',  'Bloke edilen kazanç geri alındı'),
 ('CHARGEBACK_WON',        'Ters ibraz itirazı kazanıldı'),
 ('CHARGEBACK_LOST',       'Ters ibraz itirazı kaybedildi'),
 ('KYC_APPROVED',          'Kimlik belgeleri onaylandı'),
 ('KYC_REJECTED',          'Kimlik belgeleri reddedildi'),
 ('FRAUD_ALERT',           'Şüpheli işlem uyarısı'),
 ('WHT_CERT_READY',        'Stopaj belgesi hazır'),
 ('PERIOD_CLOSED',         'Dönem kapatıldı'),
 ('DSR_COMPLETED',         'Kişisel veri başvurusu tamamlandı'),
 ('DSR_REJECTED',          'Kişisel veri başvurusu reddedildi'),
 ('DSR_APPROVED',          'Kişisel veri başvurusu onaylandı'),
 ('BREACH_OPENED',         'Kişisel veri ihlali kaydı açıldı'),
 ('SANCTIONS_MATCH',       'Yaptırım listesi eşleşmesi'),
 ('WITHDRAWAL_HELD',       'Çekim uyum incelemesine alındı'),
 ('WITHDRAWAL_RELEASED',   'Uyum incelemesi bitti, çekime devam edilebilir');

ALTER TABLE notification DROP CONSTRAINT notification_template_code_check;
ALTER TABLE notification ADD CONSTRAINT notification_template_code_fkey
    FOREIGN KEY (template_code) REFERENCES notification_template (template_code);

-- Şablon listesi yalnız migration ile değişir; uygulama rolü yazamaz
GRANT SELECT ON notification_template TO magfi_app, magfi_auditor, magfi_reporting;
