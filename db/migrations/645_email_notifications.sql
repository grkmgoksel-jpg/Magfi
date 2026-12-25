-- FR-64: çekim kodu, çekim durumu, ters ibraz, eksik stopaj belgesi, dönem kapanışı ve hazır rapor bildirimleri,
-- Telegram bağlı olsa da e-posta olarak yazılır. Hangi olayın e-posta istediği veridir.
SET search_path = magfi, public;

ALTER TABLE notification_template ADD COLUMN email_required BOOLEAN NOT NULL DEFAULT FALSE;
COMMENT ON COLUMN notification_template.email_required IS 'FR-64: doğrulanmış e-postası olan alıcıya tercih edilen kanala ek olarak e-posta da yazılır';
UPDATE notification_template SET email_required = TRUE WHERE template_code IN
    ('OTP_WITHDRAWAL','WITHDRAWAL_STATUS','WITHDRAWAL_FAILED','WITHDRAWAL_HELD','WITHDRAWAL_KYC','WITHDRAWAL_RELEASED',
     'CHARGEBACK_NOTICE','WHT_CERT_OVERDUE','WHT_CERT_MISSING','PERIOD_CLOSE_REMINDER','EXPORT_READY');

-- Tercih edilen kanalın bildirimi döner; e-posta kopyası aynı ilişkiyle ayrı satırdır ve kendi deneme sayacını tutar
CREATE OR REPLACE FUNCTION fn_notify(p_account BIGINT, p_template TEXT, p_params JSONB, p_rel_type TEXT, p_rel_id BIGINT) RETURNS BIGINT
LANGUAGE plpgsql SET search_path = magfi, public AS $$
DECLARE v_cp RECORD; v_id BIGINT;
BEGIN
    SELECT contact_point_id, channel INTO v_cp FROM contact_point
     WHERE crm_account_id = p_account AND is_verified
     ORDER BY (channel = 'TELEGRAM') DESC, is_primary DESC LIMIT 1;
    IF NOT FOUND THEN RETURN NULL; END IF;
    INSERT INTO notification (crm_account_id, contact_point_id, channel, template_code, template_params, related_type, related_id)
    VALUES (p_account, v_cp.contact_point_id, v_cp.channel, p_template, COALESCE(p_params, '{}'::jsonb), p_rel_type, p_rel_id)
    RETURNING notification_id INTO v_id;
    IF v_cp.channel <> 'EMAIL' AND (SELECT email_required FROM notification_template WHERE template_code = p_template) THEN
        INSERT INTO notification (crm_account_id, contact_point_id, channel, template_code, template_params, related_type, related_id)
        SELECT p_account, contact_point_id, channel, p_template, COALESCE(p_params, '{}'::jsonb), p_rel_type, p_rel_id
          FROM contact_point WHERE crm_account_id = p_account AND is_verified AND channel = 'EMAIL' ORDER BY is_primary DESC LIMIT 1;
    END IF;
    RETURN v_id;
END $$;

-- Doğrulama kodunun metni veritabanına yazılmaz; uygulama aynı istekte bu satırların hepsine gönderir (send_direct)
DO $$
DECLARE d TEXT; o TEXT := '    INSERT INTO one_time_code (crm_account_id';
BEGIN
    d := pg_get_functiondef('fn_issue_otp(bigint,text,text,bigint,bigint,interval)'::regprocedure);
    IF position(o IN d) = 0 THEN RAISE EXCEPTION 'fn_issue_otp: kod satırı bulunamadı'; END IF;
    EXECUTE replace(d, o, '    IF p_purpose = ''WITHDRAWAL_2FA'' AND v_cp.channel <> ''EMAIL'' THEN   -- FR-64: çekim kodu e-postayla da gider
        INSERT INTO notification (crm_account_id, contact_point_id, channel, template_code, related_type, related_id)
        SELECT p_account, contact_point_id, channel, ''OTP_WITHDRAWAL'', p_related_type, p_related_id
          FROM contact_point WHERE crm_account_id = p_account AND is_verified AND channel = ''EMAIL'' ORDER BY is_primary DESC LIMIT 1;
    END IF;
' || o);
END $$;
