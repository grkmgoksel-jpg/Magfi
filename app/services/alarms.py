"""Eşik alarmları (NFR-13): outbox birikimi, bildirim gecikmesi, hata oranı, kur sağlayıcı kesintisi, mutabakat
sapması ve kritik işlemlerin p95 süresi.

Bildirim işçisi (yalnız lider süreç) her turda çağırır; ölçüm beş dakikada bir yapılır. Ölçütler, eşikler ve alarmın
açılıp kapanması veritabanındadır (fn_alarm_check); burada yalnız çağrı ve sunucu günlüğüne uyarı vardır.
"""
import logging
import time

from .. import db

log = logging.getLogger("magfi.alarms")
EVERY_SECONDS = 300
_last_run = 0.0


def check_now() -> int:
    """Eşikleri hemen ölçer; yeni açılan alarm sayısını döner."""
    with db.tx(heavy=db.JOB) as cur:
        cur.execute("SELECT fn_alarm_check() AS n")
        new = cur.fetchone()["n"]
        if new:
            cur.execute("SELECT metric_code, last_value, threshold FROM v_alarm_status WHERE alarm_id IS NOT NULL")
            for a in cur.fetchall():
                log.warning("ALARM %s: %s > %s", a["metric_code"], a["last_value"], a["threshold"])
    return new


def maybe_check():
    global _last_run
    if _last_run and time.monotonic() - _last_run < EVERY_SECONDS:
        return
    _last_run = time.monotonic()
    db.flush_samples()
    check_now()
