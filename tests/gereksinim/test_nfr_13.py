"""NFR-13 [S] Gözlemlenebilirlik ve alarm

Gecikme, hata oranı, outbox birikmesi, kur kesintisi ve mutabakat sapması ölçülür, eşikte alarm üretilir; günlük kişisel veriyi maskeler ve denetim izinden ayrıdır.

Kullanım:  python tests/gereksinim/test_nfr_13.py
"""
from ortak import gap, IBAN, main, test


def metric(db, code, window=0):
    return db.val("SELECT fn_metric_value(%s, %s)", code, window)


@test("hata oranı, outbox, kur yaşı, bildirim gecikmesi, mutabakat ve açık devre ölçülür")
def _(db):
    codes = {r["metric_code"]: r["window_minutes"] for r in db.rows("SELECT * FROM alarm_threshold WHERE is_active")}
    assert {"ERROR_RATE", "OUTBOX_PENDING", "FX_RATE_AGE", "NOTIFY_LAG", "RECON_ROWS", "BREAKER_OPEN"} <= set(codes), codes
    assert all(metric(db, c, w) is not None for c, w in codes.items())


@test("eşik aşılınca tek alarm açılır, düzelince kapanır")
def _(db):
    db.run("UPDATE alarm_threshold SET is_active = (metric_code = 'OUTBOX_PENDING'), threshold = 2 WHERE metric_code IS NOT NULL")
    db.run("INSERT INTO external_compliance_queue (target_system, reference_type, reference_id, payload_hash, residency_region, created_at) "
           "SELECT 'NFSE', 'TEST', g, repeat('a', 64), 'BR', now() - interval '1 hour' FROM generate_series(1, 3) g")
    assert [db.val("SELECT fn_alarm_check()") for _i in range(2)] == [1, 0]
    is_open = "SELECT count(*) FROM alarm WHERE metric_code = 'OUTBOX_PENDING' AND resolved_at IS NULL"
    assert db.val(is_open) == 1
    db.run("UPDATE external_compliance_queue SET status = 'SENT' WHERE status = 'PENDING'")
    db.run("SELECT fn_alarm_check()")
    assert db.val(is_open) == 0


@test("hata günlüğü IBAN, kimlik no ve e-postayı maskeler, denetim izine karışmaz")
def _(db):
    before = db.val("SELECT count(*) FROM audit_log")
    i = db.val("SELECT fn_log_error('XX000', 'test', %s, NULL, NULL, NULL, NULL, 'USER_MESSAGE')", f"hesap {IBAN} kimlik 12345678901 posta ayse.kaya@ornek.com")
    m = db.val("SELECT message FROM error_log WHERE error_log_id = %s", i)
    assert IBAN not in m and "12345678901" not in m and "ayse.kaya" not in m, m
    assert db.val("SELECT count(*) FROM audit_log") == before


@gap("kritik işlemlerin (yükleme, harcama, çekim) süresi ölçülmüyor, gecikme alarmı yok")
def _(db):
    codes = [r["metric_code"] for r in db.rows("SELECT metric_code FROM alarm_threshold")]
    assert any(w in c for c in codes for w in ("LATENCY", "DURATION", "P95")), codes


@gap("mutabakat alarmı outbox ve PSP farklarını saymıyor")
def _(db):
    db.run("INSERT INTO external_compliance_queue (target_system, reference_type, reference_id, payload_hash, residency_region, status) "
           "VALUES ('NFSE', 'TEST', 1, repeat('a', 64), 'BR', 'MANUAL_REVIEW')")
    assert db.val("SELECT count(*) FROM v_recon_outbox") >= 1 and metric(db, "RECON_ROWS") >= 1, "v_recon_outbox dolu, ölçüt 0"


if __name__ == "__main__":
    main("NFR-13")
