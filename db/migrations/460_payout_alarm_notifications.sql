-- =====================================================================
-- 460 · Hakediş ve alarm bildirimleri (FR-54, NFR-13; şablonlar 405'teki tabloya)
--   · Bekleme süresi dolan ya da erken serbest bırakılan hakediş için topluluk sahibine PAYOUT_RELEASED
--   · İtirazla geri alınan tutar için topluluk sahibine PAYOUT_DISPUTED (gerekçe koduyla)
--   · Yeni açılan eşik alarmı için yöneticilere ALARM_RAISED (açık devre kesici de bir ölçüttür: NFR-10)
--   Bildirimler tetikleyiciyle kuyruğa yazılır: işlemle aynı işlemde (commit olmazsa bildirim de olmaz), gönderimi işçi yapar.
-- =====================================================================
SET search_path = magfi, public;

INSERT INTO notification_template (template_code, description) VALUES
 ('PAYOUT_RELEASED', 'Bekleme süresi dolan hakediş kullanılabilir bakiyeye geçti'),
 ('PAYOUT_DISPUTED', 'Bekleyen hakedişin bir kısmı itirazla geri alındı'),
 ('ALARM_RAISED',    'Eşik alarmı açıldı (yöneticiye)');

CREATE FUNCTION fn_payout_hold_notify() RETURNS TRIGGER LANGUAGE plpgsql SET search_path = magfi, public AS $$
DECLARE v_cm TEXT;
BEGIN
    IF OLD.status = 'HELD' AND NEW.status = 'RELEASED' AND OLD.remaining > 0 THEN
        SELECT title INTO v_cm FROM community WHERE community_id = NEW.community_id;
        PERFORM fn_notify(NEW.crm_account_id, 'PAYOUT_RELEASED',
            jsonb_build_object('amount', OLD.remaining, 'currency', NEW.currency_code, 'community', v_cm),
            'PAYOUT_HOLD', NEW.payout_hold_id);
    END IF;
    RETURN NULL;
END $$;
CREATE TRIGGER payout_hold_notify AFTER UPDATE OF status ON payout_hold
    FOR EACH ROW EXECUTE FUNCTION fn_payout_hold_notify();

CREATE FUNCTION fn_payout_dispute_notify() RETURNS TRIGGER LANGUAGE plpgsql SET search_path = magfi, public AS $$
DECLARE h RECORD; v_cm TEXT;
BEGIN
    SELECT * INTO h FROM payout_hold WHERE payout_hold_id = NEW.payout_hold_id;
    SELECT title INTO v_cm FROM community WHERE community_id = h.community_id;
    PERFORM fn_notify(h.crm_account_id, 'PAYOUT_DISPUTED',
        jsonb_build_object('amount', NEW.amount, 'currency', h.currency_code, 'community', v_cm, 'reason', NEW.reason_code),
        'PAYOUT_HOLD', NEW.payout_hold_id);
    RETURN NULL;
END $$;
CREATE TRIGGER payout_dispute_notify AFTER INSERT ON payout_dispute
    FOR EACH ROW EXECUTE FUNCTION fn_payout_dispute_notify();

CREATE FUNCTION fn_alarm_notify() RETURNS TRIGGER LANGUAGE plpgsql SET search_path = magfi, public AS $$
DECLARE s RECORD;
BEGIN
    FOR s IN SELECT crm_account_id FROM crm_account WHERE role = 'PLATFORM_ADMIN' LOOP
        PERFORM fn_notify(s.crm_account_id, 'ALARM_RAISED',
            jsonb_build_object('metric', NEW.metric_code, 'value', trim_scale(NEW.raised_value)::TEXT, 'threshold', trim_scale(NEW.threshold)::TEXT),
            'ALARM', NEW.alarm_id);
    END LOOP;
    RETURN NULL;
END $$;
CREATE TRIGGER alarm_notify AFTER INSERT ON alarm FOR EACH ROW EXECUTE FUNCTION fn_alarm_notify();
