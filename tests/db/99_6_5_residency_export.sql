-- FR-45, FR-51, DR-27, DR-30, S23
-- Mukimlik belgesi kişisel veri dökümünde görünür (migration 510). 00_fixture sonrası çalışır; her şey geri alınır.
SET search_path = magfi, public;
SET magfi.audit_key = 'dev-only-audit-key';
SET magfi.data_key = 'dev';
\set ON_ERROR_STOP 1

BEGIN;
DO $$
DECLARE v_own BIGINT; v_ro BIGINT; v_id BIGINT; v_doc JSONB; v_cert JSONB;
        v_today DATE := fn_entity_today(fn_default_entity());
BEGIN
  SELECT crm_account_id INTO v_own FROM crm_account WHERE role = 'COMMUNITY_OWNER' ORDER BY crm_account_id LIMIT 1;
  SELECT jurisdiction_id INTO v_ro FROM jurisdiction WHERE level = 'COUNTRY' AND iso_country_code = 'RO';

  -- Dökümde anahtar her zaman var: belge yokken boş dizi (eksik alan değil)
  v_doc := fn_dsr_export(v_own);
  ASSERT v_doc ? 'residency_certificates' AND v_doc ? 'residency_certificate_history',
         'döküm mukimlik anahtarlarını taşır';

  v_id := fn_residency_save(v_own, NULL, v_ro, v_today - 10, v_today + 300, v_today - 5, 'MUK-TEST-1', v_own);
  v_doc := fn_dsr_export(v_own);
  SELECT c INTO v_cert FROM jsonb_array_elements(v_doc -> 'residency_certificates') c
   WHERE c ->> 'document_ref' = 'MUK-TEST-1';
  ASSERT v_cert IS NOT NULL, 'belge dökümde yok';
  ASSERT v_cert ->> 'country' = 'RO' AND (v_cert ->> 'valid_from')::DATE = v_today - 10
     AND (v_cert ->> 'valid_until')::DATE = v_today + 300 AND (v_cert ->> 'received_on')::DATE = v_today - 5
     AND (v_cert ->> 'warn_days')::INT = 30,
         'belgenin ülkesi, geçerliliği, alındığı tarih ve uyarı süresi dökümde';
  RAISE NOTICE 'PASS 510-a S23 mukimlik belgesi kişisel veri dökümünde ülke ve tarihleriyle görünür';

  -- Geçmişe dönük değişiklik de dökümde: kişi hakkında ne tutulduğunu tam görür (değiştirilemez tarihçe)
  PERFORM fn_residency_save(v_own, v_id, v_ro, v_today - 10, v_today + 300, v_today - 5, 'MUK-TEST-2', v_own);
  v_doc := fn_dsr_export(v_own);
  ASSERT (SELECT count(*) FROM jsonb_array_elements(v_doc -> 'residency_certificate_history') h
           WHERE h ->> 'document_ref' IN ('MUK-TEST-1', 'MUK-TEST-2')) = 2, 'iki tarihçe satırı';
  ASSERT (SELECT count(*) FROM jsonb_array_elements(v_doc -> 'residency_certificates') c
           WHERE c ->> 'document_ref' = 'MUK-TEST-2') = 1, 'güncel belge referansı';
  RAISE NOTICE 'PASS 510-b belgenin değişiklik tarihçesi de dökümde yer alır';

  -- Döküm başkasının belgesini sızdırmaz
  ASSERT NOT EXISTS (SELECT 1 FROM jsonb_array_elements(fn_dsr_export(
            (SELECT crm_account_id FROM crm_account WHERE role = 'ADVERTISER' ORDER BY crm_account_id LIMIT 1))
            -> 'residency_certificates') c WHERE c ->> 'document_ref' LIKE 'MUK-TEST-%'),
         'başka hesabın dökümünde bu belge görünmemeli';
  RAISE NOTICE 'PASS 510-c döküm yalnız başvuran hesabın belgelerini verir';

  -- 510 kendinden önceki iki katmanı korumalı: 490'ın alanları ve 500'ün fn_pii yeniden yazımı.
  -- (İlk yazımda 390'ın gövdesi temel alınmış, 490'ın adres/doğum tarihi/sicil no alanları düşmüştü.)
  ASSERT v_doc -> 'account' ?& ARRAY['address', 'birth_date', 'registration_no'],
         '490 ile gelen alanlar dökümde durmalı';
  ASSERT (SELECT bool_and(pg_get_functiondef('fn_dsr_export(bigint)'::regprocedure) LIKE '%fn_pii(' || c || ')%')
            FROM unnest(ARRAY['full_name_enc', 'tax_number_enc', 'address_enc', 'birth_date_enc',
                              'registration_no_enc']) c),
         'döküm kişisel sütunları fn_pii üzerinden okur (500 yeniden yazımı korundu)';
  RAISE NOTICE 'PASS 510-d döküm 490 alanlarını ve bölge düğümü okumasını korur';
END $$;
ROLLBACK;
