-- FR-64 "dönem kapanışı" bildirimi: (1) ay sonuna üç gün kala ve dönem bittiği halde hâlâ açıksa finans ekibine
-- kapanış hatırlatması (dönem başına bir kez), (2) dönem kapatılınca finans ve yönetim hesaplarına bilgi.
SET search_path = magfi, public;

ALTER TABLE notification DROP CONSTRAINT notification_template_code_check;
ALTER TABLE notification ADD CONSTRAINT notification_template_code_check CHECK (template_code IN (
    'OTP_WITHDRAWAL','OTP_CONTACT_VERIFY','WITHDRAWAL_STATUS','CHARGEBACK_NOTICE','WHT_CERT_OVERDUE',
    'RESIDENCY_EXPIRING','REGISTRATION_DEADLINE','PERIOD_CLOSE_REMINDER','EXPORT_READY',
    'TOPUP_CONFIRMED','CAMPAIGN_FUNDED','PAYOUT_RECEIVED','TELEGRAM_LINKED','WELCOME',
    'OFFER_RECEIVED','OFFER_ACCEPTED','OFFER_REJECTED','OFFER_CANCELLED','OFFER_PUBLISHED',
    'COMMUNITY_APPROVED','COMMUNITY_REJECTED','REFUND_COMPLETED',
    'CHARGEBACK_HOLD','CHARGEBACK_RELEASED','CHARGEBACK_COLLECTED','CHARGEBACK_WON','CHARGEBACK_LOST',
    'KYC_APPROVED','KYC_REJECTED','FRAUD_ALERT','WHT_CERT_READY','PERIOD_CLOSED'));

CREATE INDEX notification_related_idx ON notification (related_type, related_id, template_code);

-- Kapanış son günü: dönemi izleyen ayın 5'i
CREATE FUNCTION fn_period_close_deadline(p_period DATERANGE) RETURNS DATE LANGUAGE sql IMMUTABLE AS $$
    SELECT (upper(p_period) + 4)::DATE
$$;

-- Hatırlatma: bitişine 3 gün kalan ya da bitmiş açık dönemler için her finans hesabına bir kez.
-- İçerik: kapanış son günü, cüzdan-defter farkı, eşleşmemiş PSP ekstre satırı, bekleyen stopaj belgesi sayısı.
CREATE FUNCTION fn_period_close_reminders() RETURNS INT LANGUAGE plpgsql SET search_path = magfi, public AS $$
DECLARE v_p RECORD; v_u RECORD; v_n INT := 0; v_params JSONB;
BEGIN
    FOR v_p IN SELECT * FROM accounting_period
                WHERE status = 'OPEN' AND period_type = 'ACCOUNTING' AND current_date >= upper(period) - 3
                ORDER BY lower(period)
    LOOP
        v_params := jsonb_build_object(
            'period', to_char(lower(v_p.period), 'MM.YYYY'),
            'deadline', to_char(fn_period_close_deadline(v_p.period), 'DD.MM.YYYY'),
            'recon', (SELECT count(*) FROM v_recon_wallet_ledger),
            'psp', (SELECT count(*) FROM psp_statement_line WHERE match_status NOT IN ('MATCHED','RESOLVED')),
            'wht', (SELECT count(*) FROM withholding_certificate
                     WHERE status IN ('EXPECTED','OVERDUE') AND period_month = lower(v_p.period)));
        FOR v_u IN SELECT c.crm_account_id FROM crm_account c WHERE c.role = 'FINANCE'
                      AND NOT EXISTS (SELECT 1 FROM notification n WHERE n.crm_account_id = c.crm_account_id
                                        AND n.template_code = 'PERIOD_CLOSE_REMINDER'
                                        AND n.related_type = 'ACCOUNTING_PERIOD' AND n.related_id = v_p.accounting_period_id)
        LOOP
            IF fn_notify(v_u.crm_account_id, 'PERIOD_CLOSE_REMINDER', v_params, 'ACCOUNTING_PERIOD', v_p.accounting_period_id)
               IS NOT NULL THEN
                v_n := v_n + 1;
            END IF;
        END LOOP;
    END LOOP;
    RETURN v_n;
END $$;
GRANT EXECUTE ON FUNCTION fn_period_close_reminders() TO magfi_app;

-- Dönem kapatılınca finans ve yönetim hesaplarına bilgi (kapatan dahil; e-posta iz bırakır)
CREATE FUNCTION fn_period_closed_notice(p_period BIGINT, p_actor BIGINT) RETURNS INT
LANGUAGE plpgsql SET search_path = magfi, public AS $$
DECLARE v_p RECORD; v_u RECORD; v_n INT := 0; v_params JSONB;
BEGIN
    SELECT p.*, c.display_name AS closer INTO v_p FROM accounting_period p
      LEFT JOIN crm_account c ON c.crm_account_id = p.closed_by WHERE p.accounting_period_id = p_period;
    IF NOT FOUND OR v_p.status <> 'CLOSED' THEN RAISE EXCEPTION 'Kapalı dönem bulunamadı: %', p_period USING ERRCODE = 'P0002'; END IF;
    v_params := jsonb_build_object('period', to_char(lower(v_p.period), 'MM.YYYY'), 'by', coalesce(v_p.closer, ''),
                                   'entries', (SELECT count(*) FROM journal_entry je WHERE je.legal_entity_id = v_p.legal_entity_id
                                                 AND v_p.period @> je.entry_date));
    FOR v_u IN SELECT crm_account_id FROM crm_account WHERE role IN ('FINANCE','PLATFORM_ADMIN') LOOP
        IF fn_notify(v_u.crm_account_id, 'PERIOD_CLOSED', v_params, 'ACCOUNTING_PERIOD', p_period) IS NOT NULL THEN
            v_n := v_n + 1;
        END IF;
    END LOOP;
    RETURN v_n;
END $$;
GRANT EXECUTE ON FUNCTION fn_period_closed_notice(BIGINT, BIGINT) TO magfi_app;
