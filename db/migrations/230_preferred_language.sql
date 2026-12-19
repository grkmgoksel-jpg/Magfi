-- 230 · Kullanıcının seçtiği arayüz dili hesapta saklanır
--   Arayüzde dil seçilince (çerez) hesaba da yazılır. Arka planda giden bildirimler (e-posta, Telegram) bu dille,
--   seçilmemişse kullanıcının ülkesinin varsayılan diliyle (jurisdiction.default_language) gönderilir.
--   Başka bir cihazdan girişte de seçilen dil geçerli olur.
SET search_path = magfi, public;

ALTER TABLE crm_account ADD COLUMN preferred_language TEXT
    CHECK (preferred_language ~ '^[a-z]{2}$');   -- ISO 639-1; NULL = seçilmedi

COMMENT ON COLUMN crm_account.preferred_language IS
    'Kullanıcının seçtiği arayüz dili; NULL ise ülkenin varsayılan dili kullanılır';
