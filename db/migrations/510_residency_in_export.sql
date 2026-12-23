-- =====================================================================
-- 510 · Mukimlik belgeleri kişisel veri dökümüne girer (FR-45, FR-51, DR-27, DR-30 düzeltmesi)
--   420 mukimlik belgesini ve tarihçesini ekledi, ama fn_dsr_export bu tabloları taramıyordu: kişi erişim /
--   taşınabilirlik başvurusu yaptığında hakkında tutulan mukimlik kaydını göremiyordu. Belge, kişinin hangi ülkede
--   vergi mukimi sayıldığını ve hangi anlaşma oranının uygulandığını belirler; kişisel veridir.
--
--   Tanım 490'daki sürümün üzerine kurulur (adres, doğum tarihi, sicil no oradan gelir) ve 500'ün sonundaki
--   yeniden yazımı korur: kişisel sütunlar fn_pii üzerinden okunur, yani bölge düğümü varsa değer düğümden gelir.
--   Bu iki şey atlanırsa döküm sessizce eksilir; 99_9_dac7_seller_details ve 99_6_5 testleri ikisini de denetler.
--
--   Anonimleştirme: belge silinmez. Bir vergi hesabının dayanağıdır, finansal kayıtla aynı saklama süresine tabidir;
--   ayrıca kendisi ad veya adres taşımaz, yalnız ülke, tarih ve belge referansı tutar. Hesap anonimleştiğinde kayıt
--   takma adlı hesaba bağlı kalır ve 390'daki saklama notu bunu söyler.
-- =====================================================================
SET search_path = magfi, public;

CREATE OR REPLACE FUNCTION fn_dsr_export(p_account BIGINT) RETURNS JSONB LANGUAGE sql STABLE SET search_path = magfi, public AS $$
    SELECT jsonb_build_object(
        'generated_at', now(),
        'account', (SELECT jsonb_build_object('public_ref', public_ref, 'role', role, 'display_name', display_name,
                        'country', (SELECT iso_country_code FROM jurisdiction WHERE jurisdiction_id = country_id),
                        'party_type', party_type, 'b2b_status', b2b_status, 'segment', segment, 'kyc_status', kyc_status,
                        'preferred_language', preferred_language, 'created_at', created_at,
                        'full_name', CASE WHEN full_name_enc IS NOT NULL THEN pgp_sym_decrypt(fn_pii(full_name_enc), fn_data_key()) END,
                        'tax_number', CASE WHEN tax_number_enc IS NOT NULL THEN pgp_sym_decrypt(fn_pii(tax_number_enc), fn_data_key()) END,
                        'address', CASE WHEN address_enc IS NOT NULL THEN pgp_sym_decrypt(fn_pii(address_enc), fn_data_key()) END,
                        'birth_date', CASE WHEN birth_date_enc IS NOT NULL THEN pgp_sym_decrypt(fn_pii(birth_date_enc), fn_data_key()) END,
                        'registration_no', CASE WHEN registration_no_enc IS NOT NULL THEN pgp_sym_decrypt(fn_pii(registration_no_enc), fn_data_key()) END)
                      FROM crm_account WHERE crm_account_id = p_account),
        'contacts', COALESCE((SELECT jsonb_agg(jsonb_build_object('channel', channel, 'address', fn_contact_address(contact_point_id),
                        'verified', is_verified) ORDER BY contact_point_id) FROM contact_point WHERE crm_account_id = p_account), '[]'),
        'logins', COALESCE((SELECT jsonb_agg(jsonb_build_object('provider', provider, 'username', provider_username,
                        'linked_at', linked_at, 'last_login_at', last_login_at)) FROM auth_identity WHERE crm_account_id = p_account), '[]'),
        'consents', COALESCE((SELECT jsonb_agg(jsonb_build_object('type', consent_type, 'version', text_version,
                        'accepted_at', accepted_at, 'withdrawn_at', withdrawn_at)) FROM consent_record WHERE crm_account_id = p_account), '[]'),
        'wallets', COALESCE((SELECT jsonb_agg(jsonb_build_object('currency', currency_code, 'available', available_balance,
                        'held', held_balance)) FROM wallet WHERE crm_account_id = p_account), '[]'),
        'transactions', COALESCE((SELECT jsonb_agg(jsonb_build_object('at', occurred_at, 'type', transaction_type,
                        'amount', amount, 'currency', currency_code) ORDER BY occurred_at)
                        FROM financial_transaction WHERE advertiser_id = p_account OR community_owner_id = p_account), '[]'),
        'invoices', COALESCE((SELECT jsonb_agg(jsonb_build_object('number', invoice_number, 'date', issue_date,
                        'gross', gross_amount, 'currency', currency_code) ORDER BY issue_date)
                        FROM invoice WHERE counterparty_id = p_account), '[]'),
        'kyc_documents', COALESCE((SELECT jsonb_agg(jsonb_build_object('type', doc_type, 'file_name', file_name,
                        'uploaded_at', uploaded_at, 'status', status)) FROM kyc_document WHERE crm_account_id = p_account), '[]'),
        -- FR-51: beyan edilen mukimlik belgeleri (420); kişinin hangi ülkede vergi mukimi sayıldığını belirler
        'residency_certificates', COALESCE((SELECT jsonb_agg(jsonb_build_object(
                        'country', (SELECT iso_country_code FROM jurisdiction WHERE jurisdiction_id = c.country_id),
                        'valid_from', lower(c.valid_period), 'valid_until', upper(c.valid_period) - 1,
                        'received_on', c.received_on, 'document_ref', c.document_ref, 'warn_days', c.warn_days)
                        ORDER BY lower(c.valid_period))
                        FROM residency_certificate c WHERE c.crm_account_id = p_account), '[]'),
        -- Belge geçmişe dönük değiştirilmişse kişi bunu da görebilmelidir (değiştirilemez tarihçe)
        'residency_certificate_history', COALESCE((SELECT jsonb_agg(jsonb_build_object(
                        'changed_at', h.changed_at,
                        'country', (SELECT iso_country_code FROM jurisdiction WHERE jurisdiction_id = h.country_id),
                        'valid_from', lower(h.valid_period), 'valid_until', upper(h.valid_period) - 1,
                        'received_on', h.received_on, 'document_ref', h.document_ref)
                        ORDER BY h.changed_at)
                        FROM residency_certificate_history h WHERE h.crm_account_id = p_account), '[]'))
$$;
