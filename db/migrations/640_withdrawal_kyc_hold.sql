-- FR-35: eşiği aşan çekim talebi reddedilmez; tutar bloke edilir ve çekim Onay Bekliyor durumunda KYC'yi bekler.
-- Kimlik ve ikametgâh belgeleri onaylanınca sahibine bildirilir ve çekim devam eder. Belge onaylanmadan çekim işlenemez (MG037).
SET search_path = magfi, public;

ALTER TABLE withdrawal ADD COLUMN kyc_required BOOLEAN NOT NULL DEFAULT FALSE;
COMMENT ON COLUMN withdrawal.kyc_required IS 'FR-35: talep anında KYC eşiği aşılmıştı; hesap VERIFIED olmadan çekim işlenemez';

-- Çekimi durduran neden: yaptırım (MATCH / UNAVAILABLE), KYC ya da NULL
CREATE FUNCTION fn_withdrawal_block(p_withdrawal BIGINT) RETURNS TEXT
LANGUAGE sql STABLE SET search_path = magfi, public AS $$
    SELECT COALESCE(fn_sanctions_blocked(p_withdrawal),
        (SELECT 'KYC' FROM withdrawal x JOIN wallet w USING (wallet_id) JOIN crm_account a USING (crm_account_id)
          WHERE x.withdrawal_id = p_withdrawal AND x.kyc_required AND a.kyc_status <> 'VERIFIED'));
$$;

DO $$
DECLARE d TEXT; o TEXT;
BEGIN
    d := pg_get_functiondef('fn_withdrawal_request(text,text,bigint,numeric,text,bigint)'::regprocedure);
    -- Eşik denetimi, çekim kaydı oluşup tutar bloke edildikten sonra sonuca bağlanır
    o := '    IF fn_kyc_required(p_wallet, p_amount) THEN   -- FR-35
        RAISE EXCEPTION ''KYC gerekli: hesap %'', p_actor USING ERRCODE = ''MG037'';
    END IF;
';
    IF position(o IN d) = 0 THEN RAISE EXCEPTION 'fn_withdrawal_request: KYC bloğu bulunamadı'; END IF;
    d := replace(d, o, '    v_kyc := fn_kyc_required(p_wallet, p_amount);   -- FR-35
');
    o := 'v_ent BIGINT := fn_default_entity(); v_acc TEXT';
    IF position(o IN d) = 0 THEN RAISE EXCEPTION 'fn_withdrawal_request: bildirim bloğu bulunamadı'; END IF;
    d := replace(d, o, 'v_ent BIGINT := fn_default_entity(); v_kyc BOOLEAN; v_acc TEXT');
    o := '    UPDATE idempotency_key SET status = ''COMPLETED'', response = jsonb_build_object(''withdrawal_id'', v_id)';
    IF position(o IN d) = 0 THEN RAISE EXCEPTION 'fn_withdrawal_request: bitiş bloğu bulunamadı'; END IF;
    d := replace(d, o, '    IF v_kyc THEN   -- FR-35: tutar bloke, çekim belge onayını bekler
        UPDATE withdrawal SET kyc_required = TRUE WHERE withdrawal_id = v_id;
        PERFORM fn_transition_state(''WITHDRAWAL'', v_id, ''PENDING_APPROVAL'', p_actor, ''KYC eşiği aşıldı; kimlik ve ikametgâh belgesi bekleniyor'');
        PERFORM fn_notify(p_actor, ''WITHDRAWAL_KYC'', jsonb_build_object(''withdrawal'', v_id, ''amount'', p_amount, ''currency'', v_w.currency_code),
                          ''WITHDRAWAL'', v_id);
    END IF;
' || o);
    EXECUTE d;

    -- Yaptırım vakası kapanınca KYC bekleyen çekim için "devam edebilirsiniz" denmez
    d := pg_get_functiondef('fn_sanctions_case_closed()'::regprocedure);
    o := 'fn_sanctions_blocked(w.withdrawal_id) IS NULL';
    IF position(o IN d) = 0 THEN RAISE EXCEPTION 'fn_sanctions_case_closed: koşul bulunamadı'; END IF;
    EXECUTE replace(d, o, 'fn_withdrawal_block(w.withdrawal_id) IS NULL');
END $$;

-- Hangi yoldan gelinirse gelinsin KYC bekleyen çekim işleme alınamaz (yaptırım denetimiyle aynı yerde)
CREATE FUNCTION fn_withdrawal_kyc_guard() RETURNS trigger LANGUAGE plpgsql SET search_path = magfi, public AS $$
BEGIN
    IF fn_withdrawal_block(NEW.withdrawal_id) = 'KYC' THEN
        RAISE EXCEPTION 'KYC gerekli: çekim #%', NEW.withdrawal_id USING ERRCODE = 'MG037';
    END IF;
    RETURN NEW;
END $$;
CREATE TRIGGER withdrawal_kyc_guard BEFORE UPDATE OF status ON withdrawal
    FOR EACH ROW WHEN (NEW.kyc_required AND NEW.status = 'PROCESSING' AND OLD.status <> 'PROCESSING')
    EXECUTE FUNCTION fn_withdrawal_kyc_guard();

-- Hesap doğrulanınca bekleyen çekimler serbest kalır: sahibine bildirilir
CREATE FUNCTION fn_kyc_verified_release() RETURNS trigger LANGUAGE plpgsql SET search_path = magfi, public AS $$
DECLARE x RECORD;
BEGIN
    FOR x IN SELECT w.withdrawal_id, w.amount, w.currency_code FROM withdrawal w JOIN wallet wl USING (wallet_id)
              WHERE wl.crm_account_id = NEW.crm_account_id AND w.status = 'PENDING_APPROVAL' AND w.kyc_required
                AND fn_withdrawal_block(w.withdrawal_id) IS NULL ORDER BY 1 LOOP
        PERFORM fn_notify(NEW.crm_account_id, 'WITHDRAWAL_RELEASED',
                          jsonb_build_object('withdrawal', x.withdrawal_id, 'amount', x.amount, 'currency', x.currency_code),
                          'WITHDRAWAL', x.withdrawal_id);
    END LOOP;
    RETURN NULL;
END $$;
CREATE TRIGGER crm_account_kyc_release AFTER UPDATE OF kyc_status ON crm_account
    FOR EACH ROW WHEN (NEW.kyc_status = 'VERIFIED' AND OLD.kyc_status <> 'VERIFIED') EXECUTE FUNCTION fn_kyc_verified_release();

INSERT INTO notification_template (template_code, description)
VALUES ('WITHDRAWAL_KYC', 'Çekim KYC belgelerini bekliyor');

REVOKE ALL ON FUNCTION fn_withdrawal_block(BIGINT) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION fn_withdrawal_block(BIGINT) TO magfi_app;
