-- =====================================================================
-- 490 · DAC7 satıcı verisinin tamamlanması (FR-42)
--   · Topluluk sahibine şifreli tam adres, doğum tarihi (bireysel) ve ticaret sicil numarası (tüzel) alanları (NFR-07).
--     Sahip kendisi ya da yönetici/uyum girer (fn_seller_details_set, MG063); değişiklik denetim izine yazılır.
--   · IBAN: satıcının en son tamamlanan çekiminin şifreli banka hesabı (fn_seller_iban).
--   · fn_dac7_sellers bu alanları ve eksiksizlik bilgisini (details_complete) döndürür; gönderim yükü (fn_dac7_enqueue)
--     satırı olduğu gibi aldığı için yüke de girer.
--   · Veri sahibi hakları: erişim dökümünde yer alır (fn_dsr_export), anonimleştirmede silinir (tetikleyici).
-- =====================================================================
SET search_path = magfi, public;

INSERT INTO error_code (sqlstate, name, category, http_status, is_retryable, message_tr, message_en) VALUES
 ('MG063','SELLER_DETAILS_INVALID','BUSINESS',422,FALSE,
  'Satıcı bilgisi geçersiz: tam adres en az 10 karakter; bireysel satıcıda 18 yaşını doldurmuş doğum tarihi, şirkette sicil numarası gerekir.',
  'Invalid seller details: the full address needs at least 10 characters; an individual seller needs a birth date (18 or older), a company a registration number.')
ON CONFLICT (sqlstate) DO NOTHING;

ALTER TABLE crm_account ADD COLUMN address_enc BYTEA, ADD COLUMN birth_date_enc BYTEA, ADD COLUMN registration_no_enc BYTEA;

CREATE FUNCTION fn_seller_details_set(p_account BIGINT, p_address TEXT, p_birth DATE, p_registration_no TEXT, p_actor BIGINT)
RETURNS VOID LANGUAGE plpgsql SET search_path = magfi, public AS $$
DECLARE v_c RECORD; v_addr TEXT := NULLIF(btrim(p_address), ''); v_reg TEXT := NULLIF(btrim(p_registration_no), '');
BEGIN
    SELECT * INTO v_c FROM crm_account WHERE crm_account_id = p_account FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'Hesap bulunamadı' USING ERRCODE = 'P0002'; END IF;
    IF p_actor <> p_account AND NOT EXISTS (SELECT 1 FROM crm_account WHERE crm_account_id = p_actor AND role IN ('PLATFORM_ADMIN','COMPLIANCE')) THEN
        RAISE EXCEPTION 'Satıcı bilgisini yalnız hesap sahibi ya da uyum ekibi girer' USING ERRCODE = '42501';
    END IF;
    IF v_c.role <> 'COMMUNITY_OWNER' OR v_c.anonymized_at IS NOT NULL OR v_addr IS NULL OR length(v_addr) < 10 OR length(v_addr) > 300
       OR (v_c.party_type = 'INDIVIDUAL' AND (p_birth IS NULL OR p_birth < DATE '1900-01-01' OR p_birth > (current_date - INTERVAL '18 years')::DATE))
       OR (v_c.party_type = 'COMPANY' AND (v_reg IS NULL OR length(v_reg) < 3 OR length(v_reg) > 40)) THEN
        RAISE EXCEPTION 'Satıcı bilgisi geçersiz' USING ERRCODE = 'MG063';
    END IF;
    UPDATE crm_account
       SET address_enc = pgp_sym_encrypt(v_addr, fn_data_key()),
           birth_date_enc = CASE WHEN v_c.party_type = 'INDIVIDUAL' THEN pgp_sym_encrypt(p_birth::TEXT, fn_data_key()) END,
           registration_no_enc = CASE WHEN v_c.party_type = 'COMPANY' THEN pgp_sym_encrypt(v_reg, fn_data_key()) END
     WHERE crm_account_id = p_account;
END $$;

-- Satıcının en son tamamlanan çekiminin banka hesabı (IBAN)
CREATE FUNCTION fn_seller_iban(p_account BIGINT) RETURNS TEXT LANGUAGE sql STABLE SET search_path = magfi, public AS $$
    SELECT pgp_sym_decrypt(w.bank_account_enc, fn_data_key())
      FROM withdrawal w JOIN wallet wl USING (wallet_id)
     WHERE wl.crm_account_id = p_account AND w.status = 'COMPLETED'
     ORDER BY w.withdrawal_id DESC LIMIT 1
$$;

-- Anonimleştirmede yeni kişisel alanlar da geri döndürülemez biçimde kapatılır (390 fn_dsr_anonymize)
CREATE FUNCTION fn_seller_details_shred() RETURNS TRIGGER LANGUAGE plpgsql AS $$
BEGIN
    NEW.address_enc := NULL; NEW.birth_date_enc := NULL; NEW.registration_no_enc := NULL;
    RETURN NEW;
END $$;
CREATE TRIGGER crm_account_seller_details_shred BEFORE UPDATE OF anonymized_at ON crm_account
    FOR EACH ROW WHEN (NEW.anonymized_at IS NOT NULL AND OLD.anonymized_at IS NULL) EXECUTE FUNCTION fn_seller_details_shred();

-- 430'daki tanım + adres, doğum tarihi, sicil no, IBAN ve eksiksizlik (dönüş sütunları değiştiği için yeniden kurulur)
DROP FUNCTION fn_dac7_sellers(INT);
CREATE FUNCTION fn_dac7_sellers(p_year INT)
RETURNS TABLE (crm_account_id BIGINT, seller_name TEXT, party_type TEXT, tax_number TEXT, address_country CHAR(2),
               tax_residence CHAR(2), currency_code CHAR(3),
               q1_consideration NUMERIC, q2_consideration NUMERIC, q3_consideration NUMERIC, q4_consideration NUMERIC,
               q1_activities BIGINT, q2_activities BIGINT, q3_activities BIGINT, q4_activities BIGINT,
               total_consideration NUMERIC, total_activities BIGINT, fees NUMERIC, taxes_withheld NUMERIC,
               consideration_eur NUMERIC, reportable BOOLEAN,
               address TEXT, birth_date DATE, registration_no TEXT, iban TEXT, details_complete BOOLEAN)
LANGUAGE sql STABLE SET search_path = magfi, public AS $$
    WITH sellers AS (
        SELECT c.crm_account_id, c.party_type, c.display_name, c.full_name_enc, c.address_enc, c.birth_date_enc, c.registration_no_enc,
               jc.iso_country_code AS address_country, jt.iso_country_code AS tax_residence
          FROM crm_account c
          JOIN jurisdiction jc ON jc.jurisdiction_id = c.country_id
          JOIN jurisdiction jt ON jt.jurisdiction_id = COALESCE(c.tax_residence_country_id, c.country_id)
         WHERE c.role = 'COMMUNITY_OWNER' AND jt.residency_region = 'EU'
    ), activity AS (
        SELECT f.community_owner_id AS crm_account_id, f.currency_code, extract(quarter FROM f.tax_point_date)::INT AS q,
               f.amount - COALESCE(i.commission, 0) - f.withholding_amount AS consideration,
               COALESCE(i.commission, 0) AS fee, f.withholding_amount AS withheld
          FROM financial_transaction f
          LEFT JOIN LATERAL (SELECT sum(il.net_amount + il.tax_amount) AS commission
                               FROM invoice_line il JOIN invoice inv USING (invoice_id)
                              WHERE il.transaction_id = f.transaction_id AND il.transaction_occurred_at = f.occurred_at
                                AND inv.document_type = 'INVOICE') i ON TRUE
         WHERE f.transaction_type = 'PAYOUT' AND f.status = 'POSTED'
           AND f.tax_point_date >= make_date(p_year, 1, 1) AND f.tax_point_date < make_date(p_year + 1, 1, 1)
    ), totals AS (
        SELECT a.crm_account_id, a.currency_code,
               COALESCE(sum(a.consideration) FILTER (WHERE q = 1), 0) AS q1c, COALESCE(sum(a.consideration) FILTER (WHERE q = 2), 0) AS q2c,
               COALESCE(sum(a.consideration) FILTER (WHERE q = 3), 0) AS q3c, COALESCE(sum(a.consideration) FILTER (WHERE q = 4), 0) AS q4c,
               count(*) FILTER (WHERE q = 1) AS q1n, count(*) FILTER (WHERE q = 2) AS q2n,
               count(*) FILTER (WHERE q = 3) AS q3n, count(*) FILTER (WHERE q = 4) AS q4n,
               sum(a.consideration) AS total, count(*) AS n, sum(a.fee) AS fees, sum(a.withheld) AS withheld
          FROM activity a GROUP BY a.crm_account_id, a.currency_code
    )
    SELECT s.crm_account_id,
           COALESCE(pgp_sym_decrypt(s.full_name_enc, fn_data_key()), s.display_name),
           s.party_type, fn_tax_number(s.crm_account_id), s.address_country, s.tax_residence, t.currency_code,
           t.q1c, t.q2c, t.q3c, t.q4c, t.q1n, t.q2n, t.q3n, t.q4n, t.total, t.n, t.fees, t.withheld,
           e.eur,
           -- alt sınır satıcının tüm para birimlerindeki toplamına göre değerlendirilir
           fn_dac7_reportable(sum(t.n) OVER w, CASE WHEN bool_and(e.eur IS NOT NULL) OVER w THEN sum(e.eur) OVER w END),
           d.address, d.birth_date, d.registration_no, d.iban,
           d.address IS NOT NULL AND d.iban IS NOT NULL
             AND CASE s.party_type WHEN 'INDIVIDUAL' THEN d.birth_date IS NOT NULL ELSE d.registration_no IS NOT NULL END
      FROM sellers s
      JOIN totals t USING (crm_account_id)
      CROSS JOIN LATERAL (SELECT fn_to_eur(t.total, t.currency_code, make_date(p_year + 1, 1, 1)::timestamptz) AS eur) e
      CROSS JOIN LATERAL (SELECT pgp_sym_decrypt(s.address_enc, fn_data_key()) AS address,
                                 pgp_sym_decrypt(s.birth_date_enc, fn_data_key())::DATE AS birth_date,
                                 pgp_sym_decrypt(s.registration_no_enc, fn_data_key()) AS registration_no,
                                 fn_seller_iban(s.crm_account_id) AS iban) d
     WHERE fn_dac7_in_scope(p_year)
    WINDOW w AS (PARTITION BY s.crm_account_id)
     ORDER BY s.address_country, s.crm_account_id, t.currency_code;
$$;

-- 390'daki tanım + yeni alanlar
CREATE OR REPLACE FUNCTION fn_dsr_export(p_account BIGINT) RETURNS JSONB LANGUAGE sql STABLE SET search_path = magfi, public AS $$
    SELECT jsonb_build_object(
        'generated_at', now(),
        'account', (SELECT jsonb_build_object('public_ref', public_ref, 'role', role, 'display_name', display_name,
                        'country', (SELECT iso_country_code FROM jurisdiction WHERE jurisdiction_id = country_id),
                        'party_type', party_type, 'b2b_status', b2b_status, 'segment', segment, 'kyc_status', kyc_status,
                        'preferred_language', preferred_language, 'created_at', created_at,
                        'full_name', CASE WHEN full_name_enc IS NOT NULL THEN pgp_sym_decrypt(full_name_enc, fn_data_key()) END,
                        'tax_number', CASE WHEN tax_number_enc IS NOT NULL THEN pgp_sym_decrypt(tax_number_enc, fn_data_key()) END,
                        'address', CASE WHEN address_enc IS NOT NULL THEN pgp_sym_decrypt(address_enc, fn_data_key()) END,
                        'birth_date', CASE WHEN birth_date_enc IS NOT NULL THEN pgp_sym_decrypt(birth_date_enc, fn_data_key()) END,
                        'registration_no', CASE WHEN registration_no_enc IS NOT NULL THEN pgp_sym_decrypt(registration_no_enc, fn_data_key()) END)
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
                        'uploaded_at', uploaded_at, 'status', status)) FROM kyc_document WHERE crm_account_id = p_account), '[]'))
$$;

GRANT EXECUTE ON FUNCTION fn_seller_details_set(BIGINT, TEXT, DATE, TEXT, BIGINT), fn_seller_iban(BIGINT), fn_dac7_sellers(INT) TO magfi_app;
