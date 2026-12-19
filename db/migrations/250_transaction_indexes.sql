-- =====================================================================
-- 250 · Ekranların filtrelediği sütunlara indeks
--   financial_transaction yalnız (transaction_id, occurred_at) birincil anahtarıyla aranabiliyordu; reklamveren
--   özeti, kampanya detayı ve topluluk paneli ise reklamvere, kampanyaya, topluluğa ve sahibine göre süzüyor.
--   Veri büyüdükçe bu sorgular her ay bölümünü baştan sona tarardı. İndeksler bölümlü tabloya bir kez tanımlanır,
--   PostgreSQL her bölüme (ve sonradan açılacak bölümlere) kendiliğinden ekler. Sonda occurred_at olduğundan
--   "en son işlemler" sıralaması da indeksten okunur.
-- =====================================================================
SET search_path = magfi, public;

CREATE INDEX financial_transaction_advertiser_ix ON financial_transaction (advertiser_id, occurred_at);
CREATE INDEX financial_transaction_campaign_ix   ON financial_transaction (campaign_id, occurred_at);
CREATE INDEX financial_transaction_owner_ix      ON financial_transaction (community_owner_id, occurred_at);
CREATE INDEX financial_transaction_community_ix  ON financial_transaction (community_id, occurred_at);
