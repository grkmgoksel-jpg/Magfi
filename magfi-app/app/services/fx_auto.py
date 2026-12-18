"""TCMB kurlarının otomatik çekilmesi.

TCMB iş günleri 15:30 civarında (İstanbul) günlük kur bültenini yayımlar. Kurlar `fn_fx_rate`'te
en fazla 72 saat geçerlidir; elle çekilmezse farklı para birimli yayın ödemeleri MG007 ile durur.

Arka plan çalışanı (`notify.worker`) her turda `maybe_fetch()` çağırır. Çekim yalnız şu durumda yapılır:
  · veritabanındaki en yeni TCMB bülteni, yayımlanmış olması beklenen bültenden eskiyse ve
  · son denemenin üzerinden RETRY_MINUTES geçtiyse (başarısızlıkta veya tatil gününde boşuna yüklenmesin).
Aynı tarihli bülten zaten yüklüyse hiçbir şey yazılmaz.
"""
import datetime as dt
import logging
import re
import time
from zoneinfo import ZoneInfo

from .. import db
from ..config import settings
from . import transfer

log = logging.getLogger("magfi.fx")
TZ = ZoneInfo("Europe/Istanbul")
PUBLISH_AFTER = dt.time(15, 45)   # TCMB 15:30'da yayımlar; 15 dk pay
RETRY_MINUTES = 60
STALE_WARN_HOURS = 12            # kurların geçerliliği bitmeden bu kadar saat önce uyar

_last_attempt = 0.0


def expected_bulletin_date(now: dt.datetime) -> dt.date:
    """Şu an itibarıyla yayımlanmış olması gereken en yeni bültenin tarihi (hafta sonu yok)."""
    local = now.astimezone(TZ)
    d = local.date()
    if d.weekday() >= 5 or local.time() < PUBLISH_AFTER:
        d -= dt.timedelta(days=1)
    while d.weekday() >= 5:
        d -= dt.timedelta(days=1)
    return d


def bulletin_date(xml_bytes: bytes) -> dt.date | None:
    m = re.search(rb'<Tarih_Date[^>]*\bTarih="(\d{2})\.(\d{2})\.(\d{4})"', xml_bytes)
    return dt.date(int(m[3]), int(m[2]), int(m[1])) if m else None


def latest_tcmb_date() -> dt.date | None:
    r = db.one("""SELECT max(r.valid_from) AS v FROM fx_rate r JOIN fx_provider p USING (fx_provider_id)
                   WHERE p.provider_code = 'TCMB'""")
    return r["v"].astimezone(TZ).date() if r and r["v"] else None


def fetch_and_import(actor=None) -> str:
    """TCMB'den çeker; bülten yeniyse içe aktarır. Sonucu açıklayan kısa metin döndürür.

    `actor` verilirse (Kurlar sayfasındaki buton) iş o kullanıcı adına, verilmezse otomatik olarak kaydedilir.
    """
    content = transfer.fetch_tcmb()
    d = bulletin_date(content)
    if d is None:
        raise ValueError("TCMB yanıtında bülten tarihi bulunamadı")
    have = latest_tcmb_date()
    if have and d <= have:
        return f"{d:%d.%m.%Y} bülteni zaten yüklü"
    job = transfer.import_tcmb(content, f"tcmb_{d:%Y%m%d}_{'elle' if actor else 'otomatik'}.xml", actor)
    j = db.one("SELECT ok_rows, error_rows FROM data_exchange_job WHERE data_exchange_job_id=%s", (job,))
    return f"{d:%d.%m.%Y} bülteni yüklendi: {j['ok_rows']} kur, {j['error_rows']} hatalı satır"


def maybe_fetch(now: dt.datetime | None = None):
    global _last_attempt
    if not settings.fx_auto_fetch:
        return
    if _last_attempt and time.monotonic() - _last_attempt < RETRY_MINUTES * 60:
        return
    now = now or dt.datetime.now(TZ)
    have = latest_tcmb_date()
    if have and have >= expected_bulletin_date(now):
        return
    _last_attempt = time.monotonic()
    try:
        log.info("otomatik TCMB kuru: %s", fetch_and_import())
    except Exception as e:  # noqa: BLE001
        log.warning("otomatik TCMB kuru çekilemedi: %s", e)
        db.log_error("MG007", "tcmb_auto_fetch", str(e), handling="ALERT")


def staleness():
    """Finans paneli için: en yeni kabul edilmiş TCMB kurunun yaşı ve süresinin dolmasına kalan saat."""
    r = db.one("""SELECT max(r.valid_from) AS v,
                         (SELECT COALESCE(min(a.max_rate_age), INTERVAL '72 hours') FROM fx_source_assignment a
                            JOIN jurisdiction j USING (jurisdiction_id)
                           WHERE j.iso_country_code='TR' AND a.purpose='TRANSACTION' AND a.valid_period @> current_date) AS max_age
                    FROM fx_rate r JOIN fx_provider p USING (fx_provider_id)
                   WHERE p.provider_code='TCMB' AND r.review_status='ACCEPTED'""")
    if not r or not r["v"]:
        return {"latest": None, "hours_left": 0, "warn": True}
    left = (r["v"] + r["max_age"] - dt.datetime.now(dt.timezone.utc)).total_seconds() / 3600
    return {"latest": r["v"], "hours_left": max(0, round(left)), "warn": left < STALE_WARN_HOURS}
