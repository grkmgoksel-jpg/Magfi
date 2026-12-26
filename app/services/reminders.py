"""Takvime bağlı hatırlatmalar (FR-64): eksik stopaj belgesi, dönem kapanışı, mukimlik belgesi bitişi, geciken vergi kaydı; saklama süresi
dolan kişisel verilerin kapatılması (FR-46); yeni dönemlerin (FR-47) ve aylık bölümlerin (DR-17) açılması.

Bildirim işçisi (yalnız lider süreç) her turda çağırır; işin kendisi saatte bir çalışır. Asıl kararlar
veritabanı fonksiyonlarındadır; her bildirim bir kez gönderilir (tekrar çalıştırmak güvenlidir).
"""
import logging
import time

from .. import db

log = logging.getLogger("magfi.reminders")
EVERY_SECONDS = 3600
_last_run = 0.0


def run_now() -> dict:
    """Hatırlatmaları hemen çalıştırır; kaç grup için bildirim üretildiğini döner."""
    out = {}
    with db.tx(heavy=db.JOB) as cur:
        cur.execute("SELECT fn_wht_mark_overdue() AS n")
        out["wht_overdue"] = cur.fetchone()["n"]
        cur.execute("SELECT fn_period_close_reminders() AS n")
        out["period_close"] = cur.fetchone()["n"]
        cur.execute("SELECT fn_payout_release_due() AS n")   # FR-54: bekleme süresi dolan hakedişler
        out["payout_released"] = cur.fetchone()["n"]
        cur.execute("SELECT fn_residency_reminders() AS n")   # FR-51: süresi dolmak üzere olan mukimlik belgesi
        out["residency_expiring"] = cur.fetchone()["n"]
        cur.execute("SELECT fn_budget_short_reminders() AS n")   # FR-22: sonradan eklenen vergi açık teklifleri bütçenin üstüne çıkardıysa
        out["budget_short"] = cur.fetchone()["n"]
        cur.execute("SELECT fn_registration_escalate() AS n")   # FR-32, S4: son kayıt tarihi geçtiyse uyum sorumlusuna
        out["registration_overdue"] = cur.fetchone()["n"]
    with db.tx(heavy=db.JOB) as cur:   # FR-46: saklama süresi dolan kişisel veriler kapatılır
        cur.execute("SELECT fn_retention_expire() AS n")
        out["retention_expired"] = cur.fetchone()["n"]
    with db.tx(heavy=db.JOB) as cur:   # FR-47: bu ayın ve gelecek ayın muhasebe ve vergi dönemleri
        out["period_opened"] = cur.execute("SELECT fn_periods_ensure() AS n").fetchone()["n"]
    with db.tx(heavy=db.JOB) as cur:   # DR-17: aylık bölümler bir yıl ileriye kadar hazır tutulur
        out["partitions"] = cur.execute("SELECT fn_create_partitions() AS n").fetchone()["n"]
    with db.tx(heavy=db.JOB) as cur:   # FR-34: müşteri risk puanları kurallardan yeniden hesaplanır
        out["risk_changed"] = cur.execute("SELECT fn_risk_refresh() AS n").fetchone()["n"]
    with db.tx(heavy=db.JOB) as cur:   # NFR-13: 30 günden eski süre ölçümleri silinir
        cur.execute("SELECT fn_operation_prune()")
    with db.tx(heavy=db.JOB) as cur:   # DR-18: rapor özetleri saatte bir, okuyanı bekletmeden yenilenir
        cur.execute("SELECT fn_refresh_report_views() AS n")
        cur.fetchone()
    return out


def maybe_run():
    global _last_run
    if _last_run and time.monotonic() - _last_run < EVERY_SECONDS:
        return
    _last_run = time.monotonic()
    try:
        result = run_now()
        if any(result.values()):
            log.info("hatırlatmalar: %s", result)
    except Exception:  # noqa: BLE001 — hatırlatma hatası bildirim işçisini durdurmasın
        log.exception("hatırlatma çalıştırılamadı")
