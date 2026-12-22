-- =====================================================================
-- 445 · Şüpheli işlem kuralları ve STR verisi (FR-60, S17)
--   · TOPUP_WITHDRAWAL_CYCLE: kısa sürede yükleme–çekim döngüsü. İki yol aranır:
--       a) hesap kendi yüklediği parayı çeker,
--       b) reklamverenin yüklediği paranın neredeyse tamamı tek topluluk sahibine ödenir ve sahip bunu hemen çeker.
--     Bu sistemde yüklemeyi reklamveren, çekimi topluluk sahibi yaptığı için asıl yol (b)'dir.
--   · MULTI_ACCOUNT_WITHDRAWAL: tanımlı sürede çok sayıda farklı banka hesabına çekim.
--   · Kurallar çekim talebinde tetikleyiciyle çalışır, parametreleri fraud_rule tablosundadır. Kural yalnız işaretler: çekim
--     durdurulmaz (durdurma yaptırım eşleşmesindedir, 400). Uyarı yalnız uyum ekibine gider, hesap sahibine bildirilmez.
--   · STR yükü yapılandırıldı: vaka, kural, hesap ve ülke, işlemler, para birimi başına toplamlar, inceleme sonucu.
-- =====================================================================
SET search_path = magfi, public;

ALTER TABLE fraud_rule ALTER COLUMN min_countries DROP NOT NULL,
                       ADD COLUMN min_accounts INT          CHECK (min_accounts >= 2),
                       ADD COLUMN min_ratio    NUMERIC(9,6) CHECK (min_ratio > 0 AND min_ratio <= 1);
INSERT INTO fraud_rule (rule_code, description, window_minutes, min_accounts, min_ratio) VALUES
 ('TOPUP_WITHDRAWAL_CYCLE',   'Yüklenen paranın kısa sürede, doğrudan ya da tek bir topluluk sahibi üzerinden çekilmesi', 4320, NULL, 0.80),
 ('MULTI_ACCOUNT_WITHDRAWAL', 'Kısa sürede çok sayıda farklı banka hesabına çekim', 1440, 3, NULL);
-- Her kuralın kendi parametresi boş bırakılamaz
ALTER TABLE fraud_rule ADD CONSTRAINT fraud_rule_params CHECK (
    (rule_code <> 'IP_MULTI_COUNTRY_CARD'    OR min_countries IS NOT NULL) AND
    (rule_code <> 'MULTI_ACCOUNT_WITHDRAWAL' OR min_accounts  IS NOT NULL) AND
    (rule_code <> 'TOPUP_WITHDRAWAL_CYCLE'   OR min_ratio     IS NOT NULL));

INSERT INTO notification_template (template_code, description) VALUES
 ('AML_CYCLE_ALERT',         'Şüpheli işlem: yükleme–çekim döngüsü'),
 ('AML_MULTI_ACCOUNT_ALERT', 'Şüpheli işlem: çok sayıda banka hesabına çekim');

-- Açık vaka varsa ayrıntısını günceller, yoksa vaka açıp yönetici ve uyum ekibine bildirir. Yeni vaka açıldıysa TRUE.
CREATE FUNCTION fn_aml_case_open(p_rule TEXT, p_account BIGINT, p_details JSONB, p_template TEXT, p_params JSONB) RETURNS BOOLEAN
LANGUAGE plpgsql SET search_path = magfi, public AS $$
DECLARE v_case BIGINT; s RECORD;
BEGIN
    SELECT aml_case_id INTO v_case FROM aml_case
     WHERE crm_account_id = p_account AND rule_code = p_rule AND status IN ('OPEN','UNDER_REVIEW')
     ORDER BY aml_case_id DESC LIMIT 1 FOR UPDATE;
    IF FOUND THEN
        UPDATE aml_case SET details = p_details WHERE aml_case_id = v_case;
        RETURN FALSE;
    END IF;
    INSERT INTO aml_case (rule_code, crm_account_id, details) VALUES (p_rule, p_account, p_details) RETURNING aml_case_id INTO v_case;
    FOR s IN SELECT crm_account_id FROM crm_account WHERE role IN ('PLATFORM_ADMIN','COMPLIANCE') AND anonymized_at IS NULL LOOP
        PERFORM fn_notify(s.crm_account_id, p_template, p_params || jsonb_build_object('case', v_case, 'account', p_account), 'AML_CASE', v_case);
    END LOOP;
    RETURN TRUE;
END $$;

CREATE FUNCTION fn_aml_check_withdrawal(p_withdrawal BIGINT) RETURNS INT LANGUAGE plpgsql SET search_path = magfi, public AS $$
DECLARE w RECORD; r fraud_rule; v_since TIMESTAMPTZ; v_new INT := 0; v_ids BIGINT[]; v_n INT; v_out NUMERIC; v_own NUMERIC;
        v_net NUMERIC; v_topups BIGINT[]; v_payouts BIGINT[] := '{}'; v_advs BIGINT[] := '{}'; p RECORD; t RECORD;
BEGIN
    SELECT x.withdrawal_id, x.wallet_id, x.currency_code, wl.crm_account_id, wl.available_account_id, wl.held_account_id INTO w
      FROM withdrawal x JOIN wallet wl USING (wallet_id) WHERE x.withdrawal_id = p_withdrawal;
    IF NOT FOUND THEN RAISE EXCEPTION 'Çekim bulunamadı' USING ERRCODE = 'P0002'; END IF;

    -- Kısa sürede çok sayıda hesaba çekim (hesabın bütün cüzdanları birlikte)
    SELECT * INTO r FROM fraud_rule WHERE rule_code = 'MULTI_ACCOUNT_WITHDRAWAL' AND is_active;
    IF FOUND THEN
        SELECT count(DISTINCT x.bank_account_hash), array_agg(x.withdrawal_id ORDER BY x.withdrawal_id) INTO v_n, v_ids
          FROM withdrawal x JOIN wallet wl USING (wallet_id)
         WHERE wl.crm_account_id = w.crm_account_id AND x.status NOT IN ('FAILED','CANCELLED')
           AND x.created_at > now() - make_interval(mins => r.window_minutes);
        IF v_n >= r.min_accounts THEN
            v_new := v_new + fn_aml_case_open(r.rule_code, w.crm_account_id,
                jsonb_build_object('window_minutes', r.window_minutes, 'min_accounts', r.min_accounts, 'accounts', v_n, 'withdrawals', to_jsonb(v_ids)),
                'AML_MULTI_ACCOUNT_ALERT', jsonb_build_object('count', v_n))::INT;
        END IF;
    END IF;

    -- Yükleme–çekim döngüsü (çekimin yapıldığı cüzdan)
    SELECT * INTO r FROM fraud_rule WHERE rule_code = 'TOPUP_WITHDRAWAL_CYCLE' AND is_active;
    IF NOT FOUND THEN RETURN v_new; END IF;
    v_since := now() - make_interval(mins => r.window_minutes);
    SELECT sum(x.amount), array_agg(x.withdrawal_id ORDER BY x.withdrawal_id) INTO v_out, v_ids FROM withdrawal x
     WHERE x.wallet_id = w.wallet_id AND x.status NOT IN ('FAILED','CANCELLED') AND x.created_at > v_since;
    -- a) kendi yüklemesi (cüzdana geçen net tutar)
    SELECT COALESCE(sum(tp.amount - tp.fee_amount), 0), COALESCE(array_agg(tp.topup_id ORDER BY tp.topup_id), '{}') INTO v_own, v_topups
      FROM financial_transaction f JOIN topup tp USING (topup_id)
     WHERE f.transaction_type = 'TOPUP' AND f.occurred_at > v_since AND tp.wallet_id = w.wallet_id AND tp.status <> 'REFUNDED_FULL';
    -- b) reklamveren bazında: yükleme ile bu sahibe ödeme birbirini min_ratio oranında karşılıyorsa para buradan geçmiştir
    FOR p IN SELECT f.advertiser_id, f.currency_code, sum(f.amount) AS gross, max(f.occurred_at) AS last_at, array_agg(f.transaction_id) AS ids
               FROM financial_transaction f
              WHERE f.transaction_type = 'PAYOUT' AND f.community_owner_id = w.crm_account_id AND f.occurred_at > v_since
                AND NOT EXISTS (SELECT 1 FROM journal_entry je JOIN journal_entry rv ON rv.reverses_entry_id = je.journal_entry_id
                                 WHERE je.source_transaction_id = f.transaction_id AND je.source_transaction_at = f.occurred_at)
              GROUP BY 1, 2 LOOP
        SELECT sum(f.amount) AS amount, array_agg(tp.topup_id ORDER BY tp.topup_id) AS ids INTO t
          FROM financial_transaction f JOIN topup tp USING (topup_id)
         WHERE f.transaction_type = 'TOPUP' AND f.advertiser_id = p.advertiser_id AND f.currency_code = p.currency_code
           AND f.occurred_at > v_since AND f.occurred_at <= p.last_at AND tp.status <> 'REFUNDED_FULL';
        CONTINUE WHEN t.amount IS NULL OR least(t.amount, p.gross) < r.min_ratio * greatest(t.amount, p.gross);
        v_topups := v_topups || t.ids; v_payouts := v_payouts || p.ids; v_advs := v_advs || p.advertiser_id;
    END LOOP;
    -- ödemelerden bu cüzdana geçen net tutar (komisyon ve vergi düşülmüş)
    SELECT COALESCE(sum(l.credit), 0) INTO v_net FROM journal_entry je JOIN ledger_line l USING (journal_entry_id)
     WHERE je.source_transaction_id = ANY (v_payouts) AND je.entry_type = 'PAYOUT' AND l.account_id IN (w.available_account_id, w.held_account_id);
    IF v_own + v_net > 0 AND v_out >= r.min_ratio * (v_own + v_net) THEN
        v_new := v_new + fn_aml_case_open(r.rule_code, w.crm_account_id,
            jsonb_build_object('window_minutes', r.window_minutes, 'min_ratio', r.min_ratio, 'currency', w.currency_code, 'inflow', v_own + v_net,
                               'withdrawn', v_out, 'topups', to_jsonb(v_topups), 'payouts', to_jsonb(v_payouts), 'withdrawals', to_jsonb(v_ids),
                               'counterparties', to_jsonb(v_advs)),
            'AML_CYCLE_ALERT', jsonb_build_object('withdrawn', v_out, 'inflow', v_own + v_net, 'currency', w.currency_code))::INT;
    END IF;
    RETURN v_new;
END $$;

CREATE FUNCTION fn_withdrawal_aml_check() RETURNS trigger LANGUAGE plpgsql SET search_path = magfi, public AS $$
BEGIN
    PERFORM fn_aml_check_withdrawal(NEW.withdrawal_id);
    RETURN NULL;
END $$;
CREATE TRIGGER withdrawal_aml_check AFTER INSERT ON withdrawal FOR EACH ROW EXECUTE FUNCTION fn_withdrawal_aml_check();

-- STR için gerekli veriler. İşlem numaraları vakanın details alanından gelir; tutar ve durum kayıttan okunur.
-- Kimlik ve banka hesabı açık yazılır: yük kuyrukta şifreli saklanır (payload_enc).
CREATE FUNCTION fn_aml_str_payload(p_case BIGINT, p_result TEXT, p_actor BIGINT) RETURNS JSONB
LANGUAGE sql STABLE SET search_path = magfi, public AS $$
    WITH c AS (SELECT * FROM aml_case WHERE aml_case_id = p_case),
    ids AS (SELECT k.kind, x.id::BIGINT AS id
              FROM c CROSS JOIN (VALUES ('topups','TOPUP'), ('payouts','PAYOUT'), ('withdrawals','WITHDRAWAL'), ('held_withdrawals','WITHDRAWAL')) k(field, kind)
              CROSS JOIN LATERAL jsonb_array_elements_text(COALESCE(c.details -> k.field, '[]'::jsonb)) x(id)
             GROUP BY 1, 2),
    tx AS (
        SELECT i.kind, i.id, t.created_at AS at, t.amount, t.currency_code, t.status, w.crm_account_id AS account,
               jsonb_build_object('payment_method', t.payment_method, 'psp_reference', t.psp_reference, 'card_country', t.card_country, 'ip', host(t.client_ip)) AS extra
          FROM ids i JOIN topup t ON t.topup_id = i.id JOIN wallet w USING (wallet_id) WHERE i.kind = 'TOPUP'
        UNION ALL
        SELECT i.kind, i.id, x.created_at, x.amount, x.currency_code, x.status, w.crm_account_id,
               jsonb_build_object('bank_account', pgp_sym_decrypt(x.bank_account_enc, fn_data_key()), 'target_currency', x.target_currency, 'target_amount', x.target_amount)
          FROM ids i JOIN withdrawal x ON x.withdrawal_id = i.id JOIN wallet w USING (wallet_id) WHERE i.kind = 'WITHDRAWAL'
        UNION ALL
        SELECT i.kind, i.id, f.occurred_at, f.amount, f.currency_code, 'POSTED', f.advertiser_id,
               jsonb_build_object('to_account', f.community_owner_id, 'campaign', f.campaign_id)
          FROM ids i JOIN financial_transaction f ON f.transaction_id = i.id AND f.transaction_type = 'PAYOUT' WHERE i.kind = 'PAYOUT'
    )
    SELECT jsonb_build_object(
        'format', 'MAGFI-STR-1',
        'country', j.iso_country_code,
        'case', jsonb_build_object('id', c.aml_case_id, 'opened_at', c.opened_at, 'ip', host(c.client_ip)),
        'rule', jsonb_build_object('code', c.rule_code, 'description', COALESCE(r.description, CASE c.rule_code WHEN 'SANCTIONS_MATCH' THEN 'Yaptırım listesi eşleşmesi' END)),
        'account', jsonb_build_object('id', a.crm_account_id, 'role', a.role, 'party_type', a.party_type, 'country', j.iso_country_code,
            'name', COALESCE(CASE WHEN length(a.full_name_enc) > 0 THEN pgp_sym_decrypt(a.full_name_enc, fn_data_key()) END, a.display_name),
            'tax_number', CASE WHEN length(a.tax_number_enc) > 0 THEN pgp_sym_decrypt(a.tax_number_enc, fn_data_key()) END, 'kyc_status', a.kyc_status),
        'transactions', COALESCE((SELECT jsonb_agg(jsonb_build_object('type', tx.kind, 'id', tx.id, 'at', tx.at, 'amount', tx.amount, 'currency', tx.currency_code,
                                      'status', tx.status, 'account', tx.account) || jsonb_strip_nulls(tx.extra) ORDER BY tx.at, tx.kind, tx.id) FROM tx), '[]'::jsonb),
        'totals', COALESCE((SELECT jsonb_agg(to_jsonb(s) ORDER BY s.type, s.currency)
                              FROM (SELECT kind AS type, currency_code AS currency, count(*) AS count, sum(amount) AS amount FROM tx GROUP BY 1, 2) s), '[]'::jsonb),
        'evidence', c.details,
        'review', jsonb_build_object('result', p_result, 'reviewed_by', p_actor, 'reviewed_at', now()))
      FROM c JOIN crm_account a USING (crm_account_id) JOIN jurisdiction j ON j.jurisdiction_id = a.country_id
      LEFT JOIN fraud_rule r ON r.rule_code = c.rule_code
$$;

-- 290'daki tanım; REPORT dalında serbest JSON yerine fn_aml_str_payload
CREATE OR REPLACE FUNCTION fn_aml_case_review(p_case BIGINT, p_action TEXT, p_note TEXT, p_actor BIGINT)
RETURNS VOID LANGUAGE plpgsql SET search_path = magfi, public AS $$
DECLARE v_c RECORD; v_q BIGINT; v_payload TEXT;
BEGIN
    IF NOT EXISTS (SELECT 1 FROM crm_account WHERE crm_account_id = p_actor AND role IN ('PLATFORM_ADMIN','COMPLIANCE')) THEN
        RAISE EXCEPTION 'Şüpheli işlem vakalarını yalnız yönetici veya uyum ekibi inceler' USING ERRCODE = '42501';
    END IF;
    SELECT a.*, c.residency_region INTO v_c FROM aml_case a JOIN crm_account c USING (crm_account_id)
     WHERE a.aml_case_id = p_case FOR UPDATE OF a;
    IF NOT FOUND THEN RAISE EXCEPTION 'Vaka bulunamadı' USING ERRCODE = 'P0002'; END IF;
    IF v_c.status NOT IN ('OPEN','UNDER_REVIEW') OR (p_action = 'REVIEW' AND v_c.status <> 'OPEN') THEN
        RAISE EXCEPTION 'Vaka % durumunda: %', v_c.status, p_action USING ERRCODE = 'MG040';
    END IF;
    IF p_action IN ('CLOSE','REPORT') AND length(trim(coalesce(p_note, ''))) < 3 THEN
        RAISE EXCEPTION 'Karar gerekçesi zorunlu' USING ERRCODE = '23514';
    END IF;
    IF p_action = 'REVIEW' THEN
        UPDATE aml_case SET status = 'UNDER_REVIEW', reviewed_by = p_actor WHERE aml_case_id = p_case;
    ELSIF p_action = 'CLOSE' THEN
        UPDATE aml_case SET status = 'CLOSED_NO_ACTION', reviewed_by = p_actor, reviewed_at = now(), review_result = trim(p_note)
         WHERE aml_case_id = p_case;
    ELSIF p_action = 'REPORT' THEN
        v_payload := fn_aml_str_payload(p_case, trim(p_note), p_actor)::TEXT;
        INSERT INTO external_compliance_queue (target_system, reference_type, reference_id, payload_hash, payload_enc, residency_region)
        VALUES ('STR', 'AML_CASE', p_case, encode(digest(v_payload, 'sha256'), 'hex'), pgp_sym_encrypt(v_payload, fn_data_key()),
                v_c.residency_region)
        RETURNING queue_id INTO v_q;
        UPDATE aml_case SET status = 'REPORTED', str_queue_id = v_q, reviewed_by = p_actor, reviewed_at = now(),
               review_result = trim(p_note) WHERE aml_case_id = p_case;
    ELSE
        RAISE EXCEPTION 'Geçersiz işlem: %', p_action USING ERRCODE = '22023';
    END IF;
END $$;

GRANT EXECUTE ON FUNCTION fn_aml_case_open(TEXT, BIGINT, JSONB, TEXT, JSONB), fn_aml_check_withdrawal(BIGINT),
                          fn_aml_str_payload(BIGINT, TEXT, BIGINT) TO magfi_app;
