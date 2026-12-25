-- v3.0 §3.2: uygulama tablolara doğrudan yazmaz, yalnız veritabanı fonksiyonlarını çağırır. Uygulamada kalan tekil yazmalar buradadır.
SET search_path = magfi, public;

-- ---------- Oturum, dil, hata günlüğü ----------
CREATE FUNCTION fn_session_create(p_account BIGINT, p_identity BIGINT, p_token_hash TEXT, p_hours INT, p_ip INET) RETURNS VOID LANGUAGE sql SET search_path = magfi, public AS $$
    INSERT INTO auth_session (crm_account_id, auth_identity_id, token_hash, expires_at, client_ip) VALUES (p_account, p_identity, p_token_hash, now() + make_interval(hours => p_hours), p_ip);
$$;
CREATE FUNCTION fn_session_revoke(p_token_hash TEXT) RETURNS VOID LANGUAGE sql SET search_path = magfi, public AS $$
    UPDATE auth_session SET revoked_at = now() WHERE token_hash = p_token_hash;
$$;
CREATE FUNCTION fn_language_set(p_account BIGINT, p_language TEXT) RETURNS VOID LANGUAGE sql SET search_path = magfi, public AS $$
    UPDATE crm_account SET preferred_language = p_language WHERE crm_account_id = p_account AND preferred_language IS DISTINCT FROM p_language;
$$;

-- ---------- Bildirim ve outbox ----------
CREATE FUNCTION fn_notification_sent(p_notification BIGINT, p_provider TEXT) RETURNS VOID LANGUAGE sql SET search_path = magfi, public AS $$
    UPDATE notification SET attempts = attempts + 1, status = CASE WHEN p_provider IS NULL THEN status ELSE 'SENT' END,
           sent_at = CASE WHEN p_provider IS NULL THEN sent_at ELSE now() END, provider = COALESCE(p_provider, provider) WHERE notification_id = p_notification;
$$;
COMMENT ON FUNCTION fn_notification_sent(BIGINT, TEXT) IS 'p_provider NULL: gönderilemedi, yalnız deneme sayılır';
CREATE FUNCTION fn_outbox_defer(p_queue BIGINT, p_seconds INT) RETURNS VOID LANGUAGE sql SET search_path = magfi, public AS $$
    UPDATE external_compliance_queue SET next_attempt_at = now() + make_interval(secs => p_seconds) WHERE queue_id = p_queue;
$$;
CREATE FUNCTION fn_outbox_document(p_queue BIGINT, p_hash TEXT, p_prepared BOOLEAN) RETURNS VOID LANGUAGE sql SET search_path = magfi, public AS $$
    UPDATE external_compliance_queue SET document_hash = p_hash, prepared_at = CASE WHEN p_prepared THEN now() ELSE prepared_at END WHERE queue_id = p_queue;
$$;

-- ---------- Kampanya, vitrin ----------
CREATE FUNCTION fn_campaign_content_set(p_campaign BIGINT, p_text TEXT, p_url TEXT, p_actor BIGINT) RETURNS VOID LANGUAGE sql SET search_path = magfi, public AS $$
    UPDATE campaign SET ad_text = p_text, ad_url = p_url WHERE campaign_id = p_campaign AND advertiser_id = p_actor;
$$;
CREATE FUNCTION fn_campaign_status_set(p_campaign BIGINT, p_status TEXT, p_actor BIGINT) RETURNS VOID LANGUAGE sql SET search_path = magfi, public AS $$
    UPDATE campaign SET status = p_status WHERE campaign_id = p_campaign AND advertiser_id = p_actor AND status IN ('ACTIVE','PAUSED') AND p_status IN ('ACTIVE','PAUSED');
$$;
CREATE FUNCTION fn_storefront_save(p_community BIGINT, p_category TEXT, p_members INT, p_price NUMERIC, p_description TEXT, p_listed BOOLEAN, p_actor BIGINT) RETURNS VOID
LANGUAGE sql SET search_path = magfi, public AS $$
    UPDATE community SET category = p_category, member_count = p_members, price_per_post = p_price, description = p_description, is_listed = p_listed
     WHERE community_id = p_community AND owner_id = p_actor AND verification_status = 'VERIFIED';
$$;

-- ---------- Kurallar: gerekçe ve denetim izi tablo tetikleyicilerindedir ----------
CREATE FUNCTION fn_alarm_threshold_set(p_metric TEXT, p_threshold NUMERIC, p_window INT, p_active BOOLEAN, p_actor BIGINT) RETURNS VOID LANGUAGE plpgsql SET search_path = magfi, public AS $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM crm_account WHERE crm_account_id = p_actor AND role = 'PLATFORM_ADMIN') THEN RAISE EXCEPTION 'Alarm eşiğini yalnız yönetici değiştirir' USING ERRCODE = '42501'; END IF;
    UPDATE alarm_threshold SET threshold = p_threshold, window_minutes = p_window, is_active = p_active WHERE metric_code = p_metric;
END $$;
CREATE FUNCTION fn_withholding_agent_set(p_obligation BIGINT, p_agent BOOLEAN, p_actor BIGINT) RETURNS VOID LANGUAGE plpgsql SET search_path = magfi, public AS $$
BEGIN
    IF NOT fn_is_finance(p_actor) THEN RAISE EXCEPTION 'Yükümlülüğü yalnız finans değiştirir' USING ERRCODE = '42501'; END IF;
    UPDATE entity_jurisdiction_obligation SET is_withholding_agent = p_agent WHERE obligation_id = p_obligation;
END $$;
CREATE FUNCTION fn_tax_rule_end(p_rule BIGINT, p_end DATE, p_actor BIGINT) RETURNS VOID LANGUAGE plpgsql SET search_path = magfi, public AS $$
BEGIN
    IF NOT fn_is_finance(p_actor) THEN RAISE EXCEPTION 'Vergi kuralını yalnız finans değiştirir' USING ERRCODE = '42501'; END IF;
    UPDATE tax_rule SET valid_period = daterange(lower(valid_period), p_end) WHERE tax_rule_id = p_rule;
END $$;
CREATE FUNCTION fn_commission_rule_end(p_rule BIGINT, p_end DATE, p_actor BIGINT) RETURNS VOID LANGUAGE plpgsql SET search_path = magfi, public AS $$
BEGIN
    IF NOT fn_is_finance(p_actor) THEN RAISE EXCEPTION 'Komisyon kuralını yalnız finans değiştirir' USING ERRCODE = '42501'; END IF;
    UPDATE commission_rule SET valid_period = daterange(lower(valid_period), p_end) WHERE commission_rule_id = p_rule;
END $$;
-- Vergi kuralının yeni sürümü; alanlar sütun adlarıyla gelir, sürüm numarası burada verilir
CREATE FUNCTION fn_tax_rule_add(p_code TEXT, p_fields JSONB, p_from DATE, p_to DATE, p_actor BIGINT) RETURNS INT LANGUAGE plpgsql SET search_path = magfi, public AS $$
DECLARE v INT; r tax_rule := jsonb_populate_record(NULL::tax_rule, p_fields);
BEGIN
    IF NOT fn_is_finance(p_actor) THEN RAISE EXCEPTION 'Vergi kuralını yalnız finans ekler' USING ERRCODE = '42501'; END IF;
    PERFORM pg_advisory_xact_lock(hashtext('tax_rule:' || p_code));
    SELECT COALESCE(max(version), 0) + 1 INTO v FROM tax_rule WHERE rule_code = p_code;
    INSERT INTO tax_rule (rule_code, version, jurisdiction_id, tax_type, tax_class, customer_status, rate, liable_party, reason_code, rounding_level,
                          place_of_supply_basis, borne_by_payer, base_method, threshold_amount, global_threshold_amount, global_threshold_currency,
                          tax_point_basis, entity_tax_regime, valid_period)
    VALUES (p_code, v, r.jurisdiction_id, r.tax_type, r.tax_class, r.customer_status, r.rate, r.liable_party, r.reason_code, r.rounding_level,
            r.place_of_supply_basis, r.borne_by_payer, r.base_method, r.threshold_amount, r.global_threshold_amount, r.global_threshold_currency,
            r.tax_point_basis, r.entity_tax_regime, daterange(p_from, p_to));
    RETURN v;
END $$;

-- ---------- Rapor hazırlama ----------
CREATE FUNCTION fn_report_export_start(p_account BIGINT, p_code TEXT, p_title TEXT) RETURNS BIGINT LANGUAGE sql SET search_path = magfi, public AS $$
    INSERT INTO report_export (crm_account_id, report_code, title) VALUES (p_account, p_code, p_title) RETURNING report_export_id;
$$;
CREATE FUNCTION fn_report_export_finish(p_export BIGINT, p_content BYTEA, p_rows INT, p_error TEXT) RETURNS VOID LANGUAGE sql SET search_path = magfi, public AS $$
    UPDATE report_export SET status = CASE WHEN p_error IS NULL THEN 'READY' ELSE 'FAILED' END, content = COALESCE(p_content, content), row_count = COALESCE(p_rows, row_count),
           ready_at = CASE WHEN p_error IS NULL THEN now() ELSE ready_at END, error = p_error WHERE report_export_id = p_export;
$$;

-- ---------- İçe ve dışa aktarım ----------
CREATE FUNCTION fn_exchange_start(p_direction TEXT, p_type TEXT, p_format TEXT, p_name TEXT, p_hash TEXT, p_actor BIGINT) RETURNS BIGINT LANGUAGE sql SET search_path = magfi, public AS $$
    INSERT INTO data_exchange_job (direction, job_type, file_format, file_name, file_hash, requested_by, status, started_at)
    VALUES (p_direction, p_type, p_format, p_name, p_hash, p_actor, 'RUNNING', now()) RETURNING data_exchange_job_id;
$$;
CREATE FUNCTION fn_exchange_error(p_job BIGINT, p_row INT, p_field TEXT, p_value TEXT, p_sqlstate TEXT, p_message TEXT) RETURNS VOID LANGUAGE sql SET search_path = magfi, public AS $$
    INSERT INTO data_exchange_error (data_exchange_job_id, row_no, field_name, raw_value, sqlstate, message) VALUES (p_job, p_row, p_field, p_value, p_sqlstate, p_message);
$$;
CREATE FUNCTION fn_exchange_finish(p_job BIGINT, p_ok INT, p_errors INT) RETURNS VOID LANGUAGE sql SET search_path = magfi, public AS $$
    UPDATE data_exchange_job SET total_rows = p_ok + p_errors, ok_rows = p_ok, error_rows = p_errors, finished_at = now(),
           status = CASE WHEN p_errors = 0 THEN 'COMPLETED' ELSE 'COMPLETED_WITH_ERRORS' END WHERE data_exchange_job_id = p_job;
$$;
CREATE FUNCTION fn_psp_statement_open(p_code TEXT, p_name TEXT, p_hash TEXT, p_currency TEXT, p_job BIGINT) RETURNS BIGINT LANGUAGE sql SET search_path = magfi, public AS $$
    INSERT INTO psp_statement (psp_code, file_name, file_hash, statement_date, currency_code, data_exchange_job_id)
    VALUES (p_code, p_name, p_hash, current_date, COALESCE((SELECT currency_code FROM currency WHERE currency_code = p_currency), 'USD'), p_job) RETURNING psp_statement_id;
$$;

-- ---------- Dış kaynaklar ----------
CREATE FUNCTION fn_fx_rate_store(p_provider TEXT, p_base CHAR(3), p_quote CHAR(3), p_rate NUMERIC, p_type TEXT, p_at TIMESTAMPTZ, p_fallback BOOLEAN, p_status TEXT) RETURNS INT
LANGUAGE plpgsql SET search_path = magfi, public AS $$
DECLARE n INT;
BEGIN
    INSERT INTO fx_rate (base_currency, quote_currency, rate, rate_type, fx_provider_id, valid_from, is_fallback, review_status)
    SELECT p_base, p_quote, p_rate, p_type, fx_provider_id, p_at, p_fallback, p_status FROM fx_provider WHERE provider_code = p_provider ON CONFLICT DO NOTHING;
    GET DIAGNOSTICS n = ROW_COUNT;
    RETURN n;
END $$;
CREATE FUNCTION fn_tax_id_check_done(p_account BIGINT, p_retry BOOLEAN) RETURNS VOID LANGUAGE plpgsql SET search_path = magfi, public AS $$
BEGIN
    IF p_retry THEN
        UPDATE tax_id_check_queue SET attempts = attempts + 1, next_attempt_at = now() + fn_retry_delay('VIES', attempts + 1) WHERE crm_account_id = p_account;
    ELSE DELETE FROM tax_id_check_queue WHERE crm_account_id = p_account; END IF;
END $$;
-- Yaptırım listesinin yeni içeriği tek işlemde eskisinin yerine geçer; içerik aynıysa yalnız denetim zamanı yazılır. Dizilerin i. öğeleri aynı kayıttır.
CREATE FUNCTION fn_sanctions_store(p_source TEXT, p_hash TEXT, p_count INT, p_refs TEXT[], p_names TEXT[], p_programs TEXT[], p_entities BOOLEAN[], p_tokens TEXT[]) RETURNS BOOLEAN
LANGUAGE plpgsql SET search_path = magfi, public AS $$
BEGIN
    PERFORM 1 FROM sanctions_source WHERE source_code = p_source FOR UPDATE;
    IF EXISTS (SELECT 1 FROM sanctions_source WHERE source_code = p_source AND content_hash = p_hash) THEN
        UPDATE sanctions_source SET checked_at = now() WHERE source_code = p_source;
        RETURN FALSE;
    END IF;
    DELETE FROM sanctions_entry WHERE source_code = p_source;
    INSERT INTO sanctions_source (source_code, content_hash, entry_count) VALUES (p_source, p_hash, p_count)
    ON CONFLICT (source_code) DO UPDATE SET content_hash = EXCLUDED.content_hash, entry_count = EXCLUDED.entry_count, checked_at = now(), changed_at = now();
    INSERT INTO sanctions_entry (source_code, entry_ref, entry_name, program, is_entity, name_tokens)
    SELECT p_source, u.ref, u.name, u.program, u.entity, string_to_array(u.tokens, ' ') FROM unnest(p_refs, p_names, p_programs, p_entities, p_tokens) AS u(ref, name, program, entity, tokens);
    RETURN TRUE;
END $$;

DO $$
DECLARE f REGPROCEDURE;
BEGIN
    FOR f IN SELECT p.oid::REGPROCEDURE FROM pg_proc p WHERE p.pronamespace = 'magfi'::REGNAMESPACE AND p.proname = ANY (ARRAY[
        'fn_session_create','fn_session_revoke','fn_language_set','fn_notification_sent','fn_outbox_defer','fn_outbox_document','fn_campaign_content_set','fn_campaign_status_set',
        'fn_storefront_save','fn_alarm_threshold_set','fn_withholding_agent_set','fn_tax_rule_end','fn_commission_rule_end','fn_tax_rule_add','fn_report_export_start',
        'fn_report_export_finish','fn_exchange_start','fn_exchange_error','fn_exchange_finish','fn_psp_statement_open','fn_fx_rate_store','fn_tax_id_check_done','fn_sanctions_store']) LOOP
        EXECUTE format('REVOKE ALL ON FUNCTION %s FROM PUBLIC', f);
        EXECUTE format('GRANT EXECUTE ON FUNCTION %s TO magfi_app', f);
    END LOOP;
END $$;
