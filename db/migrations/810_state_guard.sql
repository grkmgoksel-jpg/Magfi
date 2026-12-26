-- =====================================================================
-- 810 · FR-08, DR-20: durum kuralı ve durum tarihçesi tablonun kendisinde
--   720 uygulama rolünün doğrudan yazmasını kapattı; yönetici bağlantısıyla (psql, bakım betiği) FAILED → CONFIRMED hâlâ yapılabiliyor,
--   tarihçeye satır yazılmıyordu. Artık yükleme ve çekimin durumu hangi yoldan değişirse değişsin tanımsız geçiş reddedilir (MG003)
--   ve tanımlı her geçiş zamanı ve aktörüyle state_history'ye yazılır.
-- =====================================================================
SET search_path = magfi, public;

CREATE FUNCTION fn_state_guard() RETURNS trigger LANGUAGE plpgsql SET search_path = magfi, public AS $$
DECLARE v_type TEXT := TG_ARGV[0]; v_id BIGINT := (to_jsonb(NEW) ->> TG_ARGV[1])::BIGINT;
        v_via BOOLEAN := COALESCE(current_setting('magfi.transition', true), '') = 'on';
BEGIN
    IF NOT EXISTS (SELECT 1 FROM state_transition_rule WHERE entity_type = v_type AND from_state = OLD.status AND to_state = NEW.status) THEN
        RAISE EXCEPTION 'Geçersiz durum geçişi: % % → %', v_type, OLD.status, NEW.status USING ERRCODE = 'MG003';
    END IF;
    INSERT INTO state_history (entity_type, entity_id, from_state, to_state, actor_id, reason)
    VALUES (v_type, v_id, OLD.status, NEW.status,
            NULLIF(current_setting(CASE WHEN v_via THEN 'magfi.transition_actor' ELSE 'magfi.actor_id' END, true), '')::BIGINT,
            CASE WHEN v_via THEN NULLIF(current_setting('magfi.transition_reason', true), '')
                 ELSE 'Doğrudan değişiklik, veritabanı kullanıcısı: ' || session_user END);
    RETURN NEW;
END $$;
CREATE TRIGGER topup_state_guard BEFORE UPDATE OF status ON topup
    FOR EACH ROW WHEN (OLD.status IS DISTINCT FROM NEW.status) EXECUTE FUNCTION fn_state_guard('TOPUP', 'topup_id');
CREATE TRIGGER withdrawal_state_guard BEFORE UPDATE OF status ON withdrawal
    FOR EACH ROW WHEN (OLD.status IS DISTINCT FROM NEW.status) EXECUTE FUNCTION fn_state_guard('WITHDRAWAL', 'withdrawal_id');

CREATE OR REPLACE FUNCTION fn_transition_state(p_entity_type TEXT, p_entity_id BIGINT, p_to_state TEXT, p_actor BIGINT, p_reason TEXT DEFAULT NULL) RETURNS VOID
LANGUAGE plpgsql SECURITY DEFINER SET search_path = magfi, public, pg_temp AS $$
DECLARE v_from TEXT;
BEGIN
    IF p_entity_type = 'TOPUP' THEN
        SELECT status INTO v_from FROM topup WHERE topup_id = p_entity_id FOR UPDATE;
    ELSIF p_entity_type = 'WITHDRAWAL' THEN
        SELECT status INTO v_from FROM withdrawal WHERE withdrawal_id = p_entity_id FOR UPDATE;
    ELSE
        RAISE EXCEPTION 'Bilinmeyen varlık türü: %', p_entity_type USING ERRCODE = '22023';
    END IF;
    IF NOT FOUND THEN
        RAISE EXCEPTION '% bulunamadı: %', p_entity_type, p_entity_id USING ERRCODE = 'P0002';
    END IF;
    IF v_from = p_to_state THEN   -- aynı duruma geçiş de tanımsızdır; tetikleyici durum değişmeyince çalışmaz
        RAISE EXCEPTION 'Geçersiz durum geçişi: % % → %', p_entity_type, v_from, p_to_state USING ERRCODE = 'MG003';
    END IF;
    -- Kuralı fn_state_guard denetler, tarihçeyi de o yazar
    PERFORM set_config('magfi.transition', 'on', true), set_config('magfi.transition_actor', COALESCE(p_actor::TEXT, ''), true),
            set_config('magfi.transition_reason', COALESCE(p_reason, ''), true);
    IF p_entity_type = 'TOPUP' THEN
        UPDATE topup SET status = p_to_state, updated_at = now() WHERE topup_id = p_entity_id;
    ELSE
        UPDATE withdrawal SET status = p_to_state, updated_at = now() WHERE withdrawal_id = p_entity_id;
    END IF;
    PERFORM set_config('magfi.transition', '', true);
END $$;
