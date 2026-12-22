-- =====================================================================
-- 495 · Yevmiye kaydının kaynak işleme göre aranması için indeks (NFR-08, NFR-09)
--   Ters kayıt, düzeltme belgesi, ters ibraz, hakediş itirazı, şüpheli işlem (yükleme–çekim döngüsü) ve vergi
--   düzeltmesi yevmiye kaydını kaynak işlemden bulur (source_transaction_id, source_transaction_at). İndeks yokken bu
--   aramalar yevmiyenin tamamını tarıyordu: 1 milyon defter satırında çekim talebinin süresi hacimle doğrusal büyüdü
--   (tests/test_volume.py, 250 bin → 1 milyon: 4,2 kat). Kaynağı olmayan kayıtlar (elle düzeltme) indekse girmez.
-- =====================================================================
SET search_path = magfi, public;

CREATE INDEX journal_entry_source_ix ON journal_entry (source_transaction_id, source_transaction_at)
    WHERE source_transaction_id IS NOT NULL;
