"""TCMB kurlarının otomatik çekilmesi.

TCMB iş günleri 15:30 civarında (İstanbul) günlük kur bültenini yayımlar. Kurlar `fn_fx_rate`'te
en fazla 72 saat geçerlidir; elle çekilmezse farklı para birimli yayın ödemeleri MG007 ile durur.

Arka plan çalışanı (`notify.worker`) her turda `maybe_fetch()` çağırır. Çekim yalnız şu durumda yapılır:
  · veritabanındaki en yeni TCMB bülteni, yayımlanmış olması beklenen bültenden eskiyse ve
  · son denemenin üzerinden RETRY_MINUTES geçtiyse (başarısızlıkta veya tatil gününde boşuna yüklenmesin).
Aynı tarihli bülten zaten yüklüyse hiçbir şey yazılmaz.

TCMB'nin yayımlamadığı aktif para birimleri (ör. BRL) için ECB referans kurları kullanılır
(Frankfurter API, anahtar gerekmez). TRY bacağı yine TCMB'dendir:
    X/TRY = TCMB EUR/TRY ÷ ECB EUR/X
Bu kurlar fx_rate'e ECB sağlayıcısıyla ve is_fallback=TRUE olarak yazılır (FR-17).
"""
import datetime as dt
import logging
import re
import time
from decimal import Decimal
from zoneinfo import ZoneInfo

import httpx

from .. import db
from ..config import settings
from . import transfer

log = logging.getLogger("magfi.fx")
TZ = ZoneInfo("Europe/Istanbul")
PUBLISH_AFTER = dt.time(15, 45)   # TCMB 15:30'da yayımlar; 15 dk pay
RETRY_MINUTES = 60
STALE_WARN_HOURS = 12            # kurların geçerliliği bitmeden bu kadar saat önce uyar

_last_attempt = 0.0
_last_ecb_check = 0.0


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
    msg = f"{d:%d.%m.%Y} bülteni yüklendi: {j['ok_rows']} kur, {j['error_rows']} hatalı satır"
    try:
        with db.tx(actor) as cur:
            ecb = import_ecb(cur)
        return msg + (f"; {ecb}" if ecb else "")
    except Exception as e:  # noqa: BLE001  TCMB yüklendi; ECB tamamlayıcısı başarısızsa onu ayrıca bildir
        db.log_error("MG007", "ecb_fetch", str(e), account=actor, handling="ALERT")
        return msg + "; ECB kurları alınamadı (hata günlüğüne bakın)"


# ---------------- ECB: TCMB'de olmayan para birimleri ----------------
ECB_PUBLISH_TZ = ZoneInfo("Europe/Berlin")


def fetch_ecb(symbols) -> dict:
    """ECB referans kurları (EUR tabanlı): {'date': 'YYYY-MM-DD', 'rates': {'BRL': 6.12, ...}}."""
    r = httpx.get(settings.ecb_url, params={"base": "EUR", "symbols": ",".join(sorted(symbols))}, timeout=15,
                  follow_redirects=True)
    r.raise_for_status()
    return r.json()


def _tcmb_eur_try(cur):
    """En yeni kabul edilmiş TCMB bülteninin zamanı ve EUR/TRY alış-satış kurları."""
    cur.execute("""SELECT r.valid_from, max(r.rate) FILTER (WHERE r.rate_type='BUY') AS buy,
                          max(r.rate) FILTER (WHERE r.rate_type='SELL') AS sell
                     FROM magfi.fx_rate r JOIN magfi.fx_provider p USING (fx_provider_id)
                    WHERE p.provider_code='TCMB' AND r.base_currency='EUR' AND r.quote_currency='TRY'
                      AND r.review_status='ACCEPTED'
                    GROUP BY r.valid_from ORDER BY r.valid_from DESC LIMIT 1""")
    return cur.fetchone()


def _missing_from_tcmb(cur, tcmb_at):
    """TCMB bülteninde kuru olmayan aktif para birimleri (TRY ve EUR hariç)."""
    cur.execute("""SELECT c.currency_code FROM magfi.currency c
                    WHERE c.is_active AND c.currency_code NOT IN ('TRY','EUR')
                      AND NOT EXISTS (SELECT 1 FROM magfi.fx_rate r JOIN magfi.fx_provider p USING (fx_provider_id)
                                       WHERE p.provider_code='TCMB' AND r.base_currency=c.currency_code
                                         AND r.quote_currency='TRY' AND r.valid_from=%s)
                    ORDER BY 1""", (tcmb_at,))
    return [r["currency_code"] for r in cur.fetchall()]


def ecb_due(cur) -> bool:
    """TCMB'de olmayan bir para birimi var ve ECB kuru en yeni TCMB bülteninden 1 günden eskiyse."""
    t = _tcmb_eur_try(cur)
    if not t:
        return False
    missing = _missing_from_tcmb(cur, t["valid_from"])
    if not missing:
        return False
    cur.execute("""SELECT min(last) AS oldest FROM (
                     SELECT max(r.valid_from) AS last FROM magfi.fx_rate r JOIN magfi.fx_provider p USING (fx_provider_id)
                      WHERE p.provider_code='ECB' AND r.quote_currency='TRY' AND r.base_currency = ANY(%s)
                      GROUP BY r.base_currency) x""", (missing,))
    oldest = cur.fetchone()["oldest"]
    cur.execute("SELECT count(DISTINCT r.base_currency) AS n FROM magfi.fx_rate r JOIN magfi.fx_provider p USING (fx_provider_id) "
                "WHERE p.provider_code='ECB' AND r.quote_currency='TRY' AND r.base_currency = ANY(%s)", (missing,))
    have_all = cur.fetchone()["n"] == len(missing)
    return not have_all or oldest < t["valid_from"] - dt.timedelta(days=1)


def import_ecb(cur, fetch=fetch_ecb) -> str:
    """TCMB'de olmayan aktif para birimleri için X/TRY = TCMB EUR/TRY ÷ ECB EUR/X yazar.

    `cur` sözlük satır döndüren bir imleç olmalı (uygulama havuzu veya setup_db). Aynı kur ikinci kez yazılmaz.
    Geçerlilik zamanı iki kaynaktan eski olanıdır; böylece 72 saatlik yaş sınırı ihtiyatlı işler.
    """
    t = _tcmb_eur_try(cur)
    if not t or not t["buy"] or not t["sell"]:
        return ""
    missing = _missing_from_tcmb(cur, t["valid_from"])
    if not missing:
        return ""
    data = fetch(missing)
    ecb_date = dt.date.fromisoformat(data["date"])
    ecb_at = dt.datetime.combine(ecb_date, dt.time(16, 0), ECB_PUBLISH_TZ)
    valid_from = min(t["valid_from"], ecb_at)
    cur.execute("SELECT fx_provider_id FROM magfi.fx_provider WHERE provider_code='ECB'")
    provider = cur.fetchone()["fx_provider_id"]
    cur.execute("""SELECT COALESCE(min(a.max_deviation_pct), 0.05) AS dev FROM magfi.fx_source_assignment a
                     JOIN magfi.jurisdiction j USING (jurisdiction_id)
                    WHERE j.iso_country_code='TR' AND a.valid_period @> current_date""")
    max_dev = cur.fetchone()["dev"]
    done, review = [], []
    for code in missing:
        eur_x = data["rates"].get(code)
        if not eur_x:
            continue
        eur_x = Decimal(str(eur_x))
        buy, sell = round(t["buy"] / eur_x, 10), round(t["sell"] / eur_x, 10)
        cur.execute("""SELECT r.rate FROM magfi.fx_rate r WHERE r.fx_provider_id=%s AND r.base_currency=%s
                          AND r.quote_currency='TRY' AND r.rate_type='BUY' AND r.review_status='ACCEPTED'
                        ORDER BY r.valid_from DESC LIMIT 1""", (provider, code))
        last = cur.fetchone()
        status = "MANUAL_REVIEW" if last and abs(buy / last["rate"] - 1) > max_dev else "ACCEPTED"
        cur.execute("""INSERT INTO magfi.fx_rate (base_currency, quote_currency, rate, rate_type, fx_provider_id,
                                                  valid_from, is_fallback, review_status)
                       VALUES (%s,'TRY',%s,'BUY',%s,%s,TRUE,%s), (%s,'TRY',%s,'SELL',%s,%s,TRUE,%s)
                       ON CONFLICT (fx_provider_id, base_currency, quote_currency, rate_type, valid_from) DO NOTHING""",
                    (code, buy, provider, valid_from, status, code, sell, provider, valid_from, status))
        (review if status == "MANUAL_REVIEW" else done).append(code)
    skipped = [c for c in missing if c not in data["rates"]]
    parts = []
    if done:
        parts.append(f"ECB'den {', '.join(done)}")
    if review:
        parts.append(f"manuel incelemede: {', '.join(review)}")
    if skipped:
        parts.append(f"hiçbir kaynakta yok: {', '.join(skipped)}")
    return "; ".join(parts)


def _ecb_tick():
    """ECB kuru gerekiyorsa çeker; gerekmiyorsa None."""
    with db.tx() as cur:
        return import_ecb(cur) if ecb_due(cur) else None


def maybe_fetch(now: dt.datetime | None = None):
    global _last_attempt
    if not settings.fx_auto_fetch:
        return
    if _last_attempt and time.monotonic() - _last_attempt < RETRY_MINUTES * 60:
        return
    now = now or dt.datetime.now(TZ)
    have = latest_tcmb_date()
    if have and have >= expected_bulletin_date(now):
        # TCMB güncel; TCMB'de olmayan para birimlerinin ECB kuru eksik veya eskiyse yalnız onu tamamla
        # (en fazla saatte bir kontrol; TCMB kontrolünü geciktirmesin diye ayrı sayaç)
        global _last_ecb_check
        if _last_ecb_check and time.monotonic() - _last_ecb_check < RETRY_MINUTES * 60:
            return
        _last_ecb_check = time.monotonic()
        try:
            result = _ecb_tick()
            if result:
                log.info("otomatik ECB kuru: %s", result)
        except Exception as e:  # noqa: BLE001
            log.warning("otomatik ECB kuru çekilemedi: %s", e)
            db.log_error("MG007", "ecb_auto_fetch", str(e), handling="ALERT")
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
