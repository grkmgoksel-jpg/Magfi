-- =====================================================================
-- 550 · Telegram bot anahtarı hata günlüğünde maskelenir (NFR-12, NFR-09)
--   Telegram hata dönünce istek adresi, içindeki bot anahtarıyla hata metnine giriyordu. Uygulama artık adressiz hata
--   üretir (app/telegram_api.py); maskeleme ikinci güvencedir. Eski satırlar da maskelenir. Anahtar bir kez günlüğe
--   düşmüşse BotFather'dan yenilenmelidir.
-- =====================================================================
SET search_path = magfi, public;

CREATE OR REPLACE FUNCTION fn_mask_sensitive(p TEXT) RETURNS TEXT LANGUAGE sql IMMUTABLE AS $$
    SELECT regexp_replace(regexp_replace(regexp_replace(regexp_replace(regexp_replace(p,
           '[0-9]{6,12}:[A-Za-z0-9_-]{30,}', '****:****', 'g'),                             -- Telegram bot anahtarı (rakam kuralından önce)
           '\m([A-Z]{2}[0-9]{2})[A-Z0-9]{8,26}([A-Z0-9]{4})\M', '\1****\2', 'g'),        -- IBAN
           '\m[0-9]{7,15}([0-9]{4})\M', '****\1', 'g'),                                   -- 11+ hane: kart, hesap, kimlik
           '\m([A-Za-z0-9])[A-Za-z0-9._%+-]*@([A-Za-z0-9.-]+\.[A-Za-z]{2,})', '\1***@\2', 'g'),   -- e-posta
           '\+[0-9][0-9 ]{8,16}([0-9]{2})\M', '+****\1', 'g')                              -- uluslararası telefon
$$;

UPDATE error_log SET message = regexp_replace(message, '/bot[^/\s]+/', '/bot****/', 'g') WHERE message ~ '/bot[^/\s]+/';
UPDATE external_service SET last_error = regexp_replace(last_error, '/bot[^/\s]+/', '/bot****/', 'g') WHERE last_error ~ '/bot[^/\s]+/';
UPDATE breaker_event SET error = regexp_replace(error, '/bot[^/\s]+/', '/bot****/', 'g') WHERE error ~ '/bot[^/\s]+/';
