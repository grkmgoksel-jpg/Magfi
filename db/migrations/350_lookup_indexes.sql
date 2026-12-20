-- =====================================================================
-- 350 · Hesaba göre süzülen listelere indeks
--   Reklamverenin kampanyaları, sahibin toplulukları, kullanıcının faturaları ve bildirimleri kendi hesabına göre
--   süzülür; indeks yokken her sayfa açılışı bütün tabloyu tarıyordu.
-- =====================================================================
SET search_path = magfi, public;

CREATE INDEX campaign_advertiser_ix  ON campaign (advertiser_id);
CREATE INDEX community_owner_ix      ON community (owner_id);
CREATE INDEX invoice_counterparty_ix ON invoice (counterparty_id);
CREATE INDEX invoice_line_txn_ix     ON invoice_line (transaction_id);
CREATE INDEX topup_wallet_ix         ON topup (wallet_id);
CREATE INDEX notification_account_ix ON notification (crm_account_id, notification_id DESC);
