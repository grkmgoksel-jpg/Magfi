-- =====================================================================
-- 120 · TCMB'nin yayımladığı tüm para birimleri + ECB yedek kaynağı
--
-- TCMB günlük bülteninde 21 para birimi var; sistemde yalnız 8'i tanımlı olduğu için
-- geri kalan 13'ü her içe aktarımda "tanımsız para birimi" (MGI02) olarak reddediliyordu.
-- TCMB'nin yayımlamadığı para birimleri (ör. BRL) için ECB referans kurları
-- (Frankfurter, anahtarsız) kullanılır; bkz. app/services/fx_auto.py.
-- =====================================================================
SET search_path = magfi, public;

INSERT INTO currency (currency_code, numeric_code, name, minor_unit) VALUES
 ('AUD','036','Australian Dollar',2), ('DKK','208','Danish Krone',2),   ('SEK','752','Swedish Krona',2),
 ('CAD','124','Canadian Dollar',2),   ('KWD','414','Kuwaiti Dinar',3),  ('NOK','578','Norwegian Krone',2),
 ('RUB','643','Russian Ruble',2),     ('CNY','156','Yuan Renminbi',2),  ('PKR','586','Pakistan Rupee',2),
 ('QAR','634','Qatari Rial',2),       ('KRW','410','Won',0),            ('AZN','944','Azerbaijan Manat',2),
 ('AED','784','UAE Dirham',2)
ON CONFLICT (currency_code) DO NOTHING;

UPDATE fx_provider
   SET name = 'European Central Bank (yedek, TCMB''de olmayan para birimleri)',
       endpoint_url = 'https://api.frankfurter.dev/v1/latest'
 WHERE provider_code = 'ECB';
