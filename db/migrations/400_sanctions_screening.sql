-- =====================================================================
-- 400 · Yaptırım taraması (FR-36, S17; sonuç aml_case'e DR-29, STR verisi FR-60)
--   · Tarama dış servistedir (app/services/sanctions.py; test modunda taklit). Uygulama sonucu
--     fn_sanctions_record ile yazar; ne olacağına (vaka, çekimin bekletilmesi) veritabanı karar verir.
--   · Kayıt ve çekim anında taranır. Eşleşmede açık çekimler Onay Bekliyor'a alınır, uyum vakası açılır.
--   · Liste sürümü değişince her müşteri hesabı yeni sürümle yeniden taranır (fn_sanctions_rescreen_targets).
--   · Açık ya da bildirilmiş yaptırım vakası olan hesabın çekimi işlenemez (tetikleyici, MG046).
-- =====================================================================
SET search_path = magfi, public;

INSERT INTO error_code (sqlstate, name, category, http_status, is_retryable, message_tr, message_en) VALUES
 ('MG046','SANCTIONS_HOLD','SECURITY',409,FALSE,
  'Çekim yaptırım taraması nedeniyle uyum incelemesinde; inceleme bitince devam edebilirsiniz.',
  'The withdrawal is under compliance review because of sanctions screening; you can continue once the review is complete.');

ALTER TABLE notification DROP CONSTRAINT notification_template_code_check;
ALTER TABLE notification ADD CONSTRAINT notification_template_code_check CHECK (template_code IN (
    'OTP_WITHDRAWAL','OTP_CONTACT_VERIFY','WITHDRAWAL_STATUS','CHARGEBACK_NOTICE','WHT_CERT_OVERDUE',
    'RESIDENCY_EXPIRING','REGISTRATION_DEADLINE','PERIOD_CLOSE_REMINDER','EXPORT_READY',
    'TOPUP_CONFIRMED','CAMPAIGN_FUNDED','PAYOUT_RECEIVED','TELEGRAM_LINKED','WELCOME',
    'OFFER_RECEIVED','OFFER_ACCEPTED','OFFER_REJECTED','OFFER_CANCELLED','OFFER_PUBLISHED',
    'COMMUNITY_APPROVED','COMMUNITY_REJECTED','REFUND_COMPLETED',
    'CHARGEBACK_HOLD','CHARGEBACK_RELEASED','CHARGEBACK_COLLECTED','CHARGEBACK_WON','CHARGEBACK_LOST',
    'KYC_APPROVED','KYC_REJECTED','FRAUD_ALERT','WHT_CERT_READY','PERIOD_CLOSED',
    'DSR_COMPLETED','DSR_REJECTED','DSR_APPROVED','BREACH_OPENED',
    'SANCTIONS_MATCH','WITHDRAWAL_HELD','WITHDRAWAL_RELEASED'));

-- Sağlayıcının yayımladığı liste sürümleri: yeni sürüm görülünce yeniden tarama başlar
CREATE TABLE sanctions_list_version (
    list_version_id  BIGINT      GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    provider         TEXT        NOT NULL,
    version          TEXT        NOT NULL,
    published_at     TIMESTAMPTZ,
    entry_count      INT         CHECK (entry_count >= 0),
    seen_at          TIMESTAMPTZ NOT NULL DEFAULT now(),
    rescreened_at    TIMESTAMPTZ,
    rescreened_count INT,
    UNIQUE (provider, version)
);

-- Her tarama bir satır; değiştirilemez (denetim kanıtı)
CREATE TABLE sanctions_screening (
    screening_id     BIGINT      GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    crm_account_id   BIGINT      NOT NULL REFERENCES crm_account(crm_account_id),
    trigger_event    TEXT        NOT NULL CHECK (trigger_event IN ('REGISTRATION','WITHDRAWAL','LIST_UPDATE','MANUAL')),
    list_version_id  BIGINT      REFERENCES sanctions_list_version(list_version_id),
    result           TEXT        NOT NULL CHECK (result IN ('CLEAR','MATCH','UNAVAILABLE')),
    matches          JSONB       NOT NULL DEFAULT '[]'::jsonb,
    withdrawal_id    BIGINT      REFERENCES withdrawal(withdrawal_id),
    aml_case_id      BIGINT      REFERENCES aml_case(aml_case_id),
    screened_by      BIGINT      REFERENCES crm_account(crm_account_id),
    screened_at      TIMESTAMPTZ NOT NULL DEFAULT now(),
    CONSTRAINT screening_version CHECK (result = 'UNAVAILABLE' OR list_version_id IS NOT NULL),
    CONSTRAINT screening_match CHECK ((result = 'MATCH') = (jsonb_array_length(matches) > 0)),
    CONSTRAINT screening_case CHECK (result <> 'MATCH' OR aml_case_id IS NOT NULL)
);
CREATE INDEX sanctions_screening_acc_ix ON sanctions_screening (crm_account_id, screened_at DESC);
CREATE INDEX sanctions_screening_wd_ix ON sanctions_screening (withdrawal_id, screened_at DESC) WHERE withdrawal_id IS NOT NULL;
CREATE TRIGGER sanctions_screening_append_only BEFORE UPDATE OR DELETE ON sanctions_screening
    FOR EACH ROW EXECUTE FUNCTION fn_append_only();

-- Taranacak kimlik: kayıtlı ad (şifreli) yoksa görünen ad; ülke kodu
CREATE FUNCTION fn_sanctions_subject(p_account BIGINT)
RETURNS TABLE (crm_account_id BIGINT, full_name TEXT, country CHAR(2))
LANGUAGE sql STABLE SET search_path = magfi, public AS $$
    SELECT a.crm_account_id,
           COALESCE(CASE WHEN a.full_name_enc IS NOT NULL AND length(a.full_name_enc) > 0
                         THEN pgp_sym_decrypt(a.full_name_enc, fn_data_key()) END, a.display_name),
           j.iso_country_code
      FROM crm_account a JOIN jurisdiction j ON j.jurisdiction_id = a.country_id
     WHERE a.crm_account_id = p_account AND a.anonymized_at IS NULL;
$$;

-- Sağlayıcının güncel sürümünü kaydeder; ilk kez görülüyorsa is_new = TRUE
CREATE FUNCTION fn_sanctions_list_seen(p_provider TEXT, p_version TEXT, p_published TIMESTAMPTZ, p_entries INT,
                                       OUT list_version_id BIGINT, OUT is_new BOOLEAN)
LANGUAGE plpgsql SET search_path = magfi, public AS $$
BEGIN
    INSERT INTO sanctions_list_version (provider, version, published_at, entry_count)
    VALUES (p_provider, p_version, p_published, p_entries)
    ON CONFLICT (provider, version) DO NOTHING
    RETURNING sanctions_list_version.list_version_id INTO list_version_id;
    is_new := list_version_id IS NOT NULL;
    IF NOT is_new THEN
        SELECT v.list_version_id INTO list_version_id FROM sanctions_list_version v
         WHERE v.provider = p_provider AND v.version = p_version;
    END IF;
END $$;

-- Hesabın çekimini durduran yaptırım durumu: açık/incelenen/bildirilmiş vaka, ya da bu çekimin
-- son taraması yapılamadıysa (servis yanıt vermedi)
CREATE FUNCTION fn_sanctions_blocked(p_withdrawal BIGINT) RETURNS TEXT
LANGUAGE sql STABLE SET search_path = magfi, public AS $$
    SELECT CASE
        WHEN EXISTS (SELECT 1 FROM aml_case a WHERE a.crm_account_id = w.crm_account_id AND a.rule_code = 'SANCTIONS_MATCH'
                        AND a.status IN ('OPEN','UNDER_REVIEW','REPORTED')) THEN 'MATCH'
        WHEN (SELECT s.result FROM sanctions_screening s WHERE s.withdrawal_id = p_withdrawal
               ORDER BY s.screened_at DESC, s.screening_id DESC LIMIT 1) = 'UNAVAILABLE' THEN 'UNAVAILABLE'
    END
      FROM (SELECT x.withdrawal_id, wl.crm_account_id FROM withdrawal x JOIN wallet wl USING (wallet_id)
             WHERE x.withdrawal_id = p_withdrawal) w;
$$;

CREATE FUNCTION fn_withdrawal_sanctions_guard() RETURNS trigger LANGUAGE plpgsql SET search_path = magfi, public AS $$
DECLARE v_block TEXT := fn_sanctions_blocked(NEW.withdrawal_id);
BEGIN
    IF v_block IS NOT NULL THEN
        RAISE EXCEPTION 'Çekim #% yaptırım taraması nedeniyle bekletiliyor (%)', NEW.withdrawal_id, v_block
              USING ERRCODE = 'MG046';
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER withdrawal_sanctions_guard BEFORE UPDATE OF status ON withdrawal
    FOR EACH ROW WHEN (NEW.status = 'PROCESSING' AND OLD.status IS DISTINCT FROM 'PROCESSING')
    EXECUTE FUNCTION fn_withdrawal_sanctions_guard();

-- Tarama sonucunu yazar ve sonucunu uygular (S17):
--   MATCH       → yaptırım vakası (yoksa) açılır, eşleşme ve liste sürümü vakaya yazılır (STR verisi, FR-60),
--                 hesabın Talep edildi durumundaki çekimleri Onay Bekliyor'a alınır, uyum ekibine bildirim gider
--   UNAVAILABLE → yalnız bu taramaya bağlı çekim Onay Bekliyor'a alınır (servis dönünce yeniden taranır)
CREATE FUNCTION fn_sanctions_record(p_account BIGINT, p_trigger TEXT, p_list_version BIGINT, p_result TEXT,
                                    p_matches JSONB, p_withdrawal BIGINT, p_actor BIGINT)
RETURNS TEXT LANGUAGE plpgsql SET search_path = magfi, public AS $$
DECLARE v_case BIGINT; v_ver RECORD; v_w RECORD; v_held INT := 0; s RECORD;
BEGIN
    IF p_result NOT IN ('CLEAR','MATCH','UNAVAILABLE') THEN
        RAISE EXCEPTION 'Geçersiz tarama sonucu: %', p_result USING ERRCODE = '22023';
    END IF;
    IF p_withdrawal IS NOT NULL AND NOT EXISTS (SELECT 1 FROM withdrawal x JOIN wallet w USING (wallet_id)
                                                 WHERE x.withdrawal_id = p_withdrawal AND w.crm_account_id = p_account) THEN
        RAISE EXCEPTION 'Çekim bu hesaba ait değil' USING ERRCODE = 'MG018';
    END IF;
    SELECT * INTO v_ver FROM sanctions_list_version WHERE list_version_id = p_list_version;
    IF p_result = 'MATCH' THEN
        SELECT aml_case_id INTO v_case FROM aml_case
         WHERE crm_account_id = p_account AND rule_code = 'SANCTIONS_MATCH' AND status IN ('OPEN','UNDER_REVIEW')
         ORDER BY aml_case_id DESC LIMIT 1 FOR UPDATE;
        IF FOUND THEN
            UPDATE aml_case SET details = details || jsonb_build_object('matches', p_matches, 'list', v_ver.provider || ' ' || v_ver.version,
                                                                         'last_trigger', p_trigger, 'last_screened_at', now())
             WHERE aml_case_id = v_case;
        ELSE
            INSERT INTO aml_case (rule_code, crm_account_id, details)
            VALUES ('SANCTIONS_MATCH', p_account,
                    jsonb_build_object('matches', p_matches, 'list', v_ver.provider || ' ' || v_ver.version,
                                       'trigger', p_trigger, 'last_trigger', p_trigger, 'last_screened_at', now()))
            RETURNING aml_case_id INTO v_case;
            FOR s IN SELECT crm_account_id FROM crm_account WHERE role IN ('PLATFORM_ADMIN','COMPLIANCE') AND anonymized_at IS NULL LOOP
                PERFORM fn_notify(s.crm_account_id, 'SANCTIONS_MATCH',
                                  jsonb_build_object('case', v_case, 'list', v_ver.provider || ' ' || v_ver.version), 'AML_CASE', v_case);
            END LOOP;
        END IF;
    END IF;
    INSERT INTO sanctions_screening (crm_account_id, trigger_event, list_version_id, result, matches, withdrawal_id, aml_case_id, screened_by)
    VALUES (p_account, p_trigger, p_list_version, p_result, COALESCE(p_matches, '[]'::jsonb), p_withdrawal, v_case, p_actor);

    FOR v_w IN
        SELECT x.withdrawal_id, x.amount, x.currency_code FROM withdrawal x JOIN wallet w USING (wallet_id)
         WHERE w.crm_account_id = p_account AND x.status = 'REQUESTED'
           AND (p_result = 'MATCH' OR (p_result = 'UNAVAILABLE' AND x.withdrawal_id = p_withdrawal))
         FOR UPDATE OF x
    LOOP
        PERFORM fn_transition_state('WITHDRAWAL', v_w.withdrawal_id, 'PENDING_APPROVAL', p_actor,
                                    CASE WHEN p_result = 'MATCH' THEN format('Yaptırım listesi eşleşmesi, vaka #%s', v_case)
                                         ELSE 'Yaptırım taraması yapılamadı; servis dönünce yeniden taranacak' END);
        PERFORM fn_notify(p_account, 'WITHDRAWAL_HELD',
                          jsonb_build_object('withdrawal', v_w.withdrawal_id, 'amount', v_w.amount, 'currency', v_w.currency_code),
                          'WITHDRAWAL', v_w.withdrawal_id);
        v_held := v_held + 1;
    END LOOP;
    IF v_case IS NOT NULL AND v_held > 0 THEN
        UPDATE aml_case SET details = details || jsonb_build_object('held_withdrawals',
                   COALESCE(details -> 'held_withdrawals', '[]'::jsonb) ||
                   (SELECT jsonb_agg(x.withdrawal_id) FROM withdrawal x JOIN wallet w USING (wallet_id)
                     WHERE w.crm_account_id = p_account AND x.status = 'PENDING_APPROVAL'))
         WHERE aml_case_id = v_case;
    END IF;
    RETURN p_result;
END $$;

-- Liste güncellemesinde yeniden taranacaklar: bu sürümle henüz taranmamış her müşteri hesabı ve
-- son taraması yapılamamış bekleyen çekimler
CREATE FUNCTION fn_sanctions_rescreen_targets(p_list_version BIGINT, p_limit INT DEFAULT 500)
RETURNS TABLE (crm_account_id BIGINT, withdrawal_id BIGINT)
LANGUAGE sql STABLE SET search_path = magfi, public AS $$
    SELECT a.crm_account_id, NULL::BIGINT
      FROM crm_account a
     WHERE a.role IN ('ADVERTISER','COMMUNITY_OWNER') AND a.anonymized_at IS NULL
       AND NOT EXISTS (SELECT 1 FROM sanctions_screening s WHERE s.crm_account_id = a.crm_account_id
                          AND s.list_version_id = p_list_version AND s.withdrawal_id IS NULL)
    UNION ALL
    SELECT w.crm_account_id, x.withdrawal_id
      FROM withdrawal x JOIN wallet w USING (wallet_id)
     WHERE x.status = 'PENDING_APPROVAL' AND fn_sanctions_blocked(x.withdrawal_id) = 'UNAVAILABLE'
     ORDER BY 1
     LIMIT p_limit;
$$;

CREATE FUNCTION fn_sanctions_rescreen_done(p_list_version BIGINT, p_count INT) RETURNS VOID
LANGUAGE sql SET search_path = magfi, public AS $$
    UPDATE sanctions_list_version SET rescreened_at = now(), rescreened_count = COALESCE(rescreened_count, 0) + p_count
     WHERE list_version_id = p_list_version;
$$;

-- Yaptırım vakası "sorun yok" diye kapanınca bekleyen çekimler serbest kalır: sahibine bildirilir
CREATE FUNCTION fn_sanctions_case_closed() RETURNS trigger LANGUAGE plpgsql SET search_path = magfi, public AS $$
DECLARE x RECORD;
BEGIN
    FOR x IN SELECT w.withdrawal_id, w.amount, w.currency_code FROM withdrawal w JOIN wallet wl USING (wallet_id)
              WHERE wl.crm_account_id = NEW.crm_account_id AND w.status = 'PENDING_APPROVAL'
                AND fn_sanctions_blocked(w.withdrawal_id) IS NULL LOOP
        PERFORM fn_notify(NEW.crm_account_id, 'WITHDRAWAL_RELEASED',
                          jsonb_build_object('withdrawal', x.withdrawal_id, 'amount', x.amount, 'currency', x.currency_code),
                          'WITHDRAWAL', x.withdrawal_id);
    END LOOP;
    RETURN NULL;
END $$;
CREATE TRIGGER aml_case_sanctions_closed AFTER UPDATE OF status ON aml_case
    FOR EACH ROW WHEN (NEW.rule_code = 'SANCTIONS_MATCH' AND NEW.status = 'CLOSED_NO_ACTION' AND OLD.status <> 'CLOSED_NO_ACTION')
    EXECUTE FUNCTION fn_sanctions_case_closed();

-- Hesap başına son tarama (yönetim ekranı ve denetçi)
CREATE VIEW v_sanctions_status AS
SELECT DISTINCT ON (s.crm_account_id) s.crm_account_id, a.display_name, a.role, s.result, s.trigger_event, s.screened_at,
       v.provider, v.version, s.aml_case_id
  FROM sanctions_screening s
  JOIN crm_account a ON a.crm_account_id = s.crm_account_id
  LEFT JOIN sanctions_list_version v ON v.list_version_id = s.list_version_id
 ORDER BY s.crm_account_id, s.screened_at DESC, s.screening_id DESC;

GRANT SELECT ON sanctions_list_version, sanctions_screening, v_sanctions_status TO magfi_app, magfi_auditor;
GRANT INSERT ON sanctions_screening TO magfi_app;
GRANT INSERT, UPDATE (rescreened_at, rescreened_count) ON sanctions_list_version TO magfi_app;
GRANT EXECUTE ON FUNCTION fn_sanctions_subject(BIGINT), fn_sanctions_list_seen(TEXT, TEXT, TIMESTAMPTZ, INT),
                          fn_sanctions_blocked(BIGINT), fn_sanctions_record(BIGINT, TEXT, BIGINT, TEXT, JSONB, BIGINT, BIGINT),
                          fn_sanctions_rescreen_targets(BIGINT, INT), fn_sanctions_rescreen_done(BIGINT, INT) TO magfi_app;
