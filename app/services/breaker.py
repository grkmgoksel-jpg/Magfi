"""Dış servis devre kesicisi (NFR-10). Durum ve kurallar veritabanındadır (fn_breaker_allow, fn_breaker_record).

Devre açıkken servis hiç çağrılmaz: uzun zaman aşımı beklenmez, canlı işlem (harcama, ödeme) dış servise takılmaz.
Veritabanına ulaşılamazsa kesici karar veremez; servis yine denenir (kesici kendi başına kesinti yaratmaz).
"""
import logging
from contextlib import contextmanager

from .. import db

log = logging.getLogger("magfi.breaker")


class Open(Exception):
    """Devre açık: servis şu an çağrılmıyor."""

    def __init__(self, service):
        super().__init__(f"{service} devre kesicisi açık; servis bekleme süresi dolunca yeniden denenecek")
        self.service = service


def allow(service: str) -> bool:
    try:
        return bool(db.one("SELECT fn_breaker_allow(%s) AS ok", (service,))["ok"])
    except Exception:  # noqa: BLE001
        log.warning("devre kesici okunamadı (%s); servis denenecek", service)
        return True


def record(service: str, ok: bool, error: str | None = None) -> None:
    try:
        state = db.one("SELECT fn_breaker_record(%s, %s, %s) AS s", (service, ok, (error or "")[:500] or None))["s"]
        if not ok and state == "OPEN":
            log.warning("devre açıldı: %s (%s)", service, error)
    except Exception:  # noqa: BLE001
        log.warning("devre kesici yazılamadı (%s)", service)


@contextmanager
def guard(service: str):
    """with guard("FX_ECB"): ...  — devre açıksa Open fırlatır; bloktaki hata servis hatası sayılır."""
    if not allow(service):
        raise Open(service)
    try:
        yield
    except Exception as e:
        record(service, False, f"{type(e).__name__}: {e}")
        raise
    record(service, True)
