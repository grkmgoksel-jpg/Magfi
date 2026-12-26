"""TCMB kurlarının otomatik çekilmesi.

TCMB iş günleri 15:30'da (İstanbul) günlük kur bültenini yayımlar; hafta sonu ve resmî tatilde yayımlamaz. Kurlar
`fn_fx_rate`'te en fazla 72 saat geçerlidir; elle çekilmezse farklı para birimli yayın ödemeleri MG007 ile durur.

Arka plan çalışanı (`notify.worker`) her turda `maybe_fetch()` çağırır. Çekim yalnız şu durumda yapılır:
  · veritabanındaki en yeni TCMB bülteni, yayımlanmış olması beklenen bültenden eskiyse ve
  · son denemenin üzerinden CHECK_MINUTES geçtiyse (başarısızlıkta veya tatil gününde boşuna yüklenmesin).
Aynı tarihli bülten zaten yüklüyse hiçbir şey yazılmaz.

TCMB'nin yayımlamadığı aktif para birimleri (ör. BRL) için ECB referans kurları kullanılır
(Frankfurter API, anahtar gerekmez). TRY bacağı yine TCMB'dendir:
    X/TRY = TCMB EUR/TRY ÷ ECB EUR/X
Bu kurlar fx_rate'e ECB sağlayıcısıyla ve is_fallback=TRUE olarak yazılır (FR-17).

Piyasa kuru: Frankfurter API'den (ücretsiz, anahtarsız, hafta sonu da güncellenir) CHECK_MINUTES'ta bir çekilir. Kurlar sayfasında
TCMB ile karşılaştırılır; TCMB kurunun süresi dolarsa fn_fx_rate bunu yedek olarak kullanır (FR-17).

Kurlar sayfasındaki "Kurları şimdi güncelle" düğmesi beklemeden bütün kaynakları çeker (`refresh_all`).
"""
import datetime as dt
import logging
import re
import time
from concurrent.futures import ThreadPoolExecutor
from decimal import Decimal
from zoneinfo import ZoneInfo

import httpx

from .. import db
from ..config import settings
from . import fx_central, transfer

log = logging.getLogger("magfi.fx")
TZ = ZoneInfo("Europe/Istanbul")
PUBLISH_AFTER = dt.time(15, 31)   # TCMB 15:30'da yayımlar
CHECK_MINUTES = 15               # her kaynak en çok bu aralıkla yeniden sorulur
STALE_WARN_HOURS = 12            # kurların geçerliliği bitmeden bu kadar saat önce uyar

_last_attempt = 0.0
_last_ecb_check = 0.0
_last_market = 0.0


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


# Kurlar sayfasındaki düğme bir web isteği içinde çalışır: TCMB/ECB yanıt vermese bile en çok bu kadar saniye beklenir.
MANUAL_BUDGET = 12.0
MANUAL_TIMEOUT = 5  # düğmede piyasa kuru, ECB ve ülke merkez bankaları için istek başına süre
ECB_MIN_LEFT = 3.0  # bütçeden bu kadar az kaldıysa ECB tamamlayıcısı atlanır (otomatik çekim sonra tamamlar)


def fetch_and_import(actor=None, budget=None) -> str:
    """TCMB'den çeker; bülten yeniyse içe aktarır. Sonucu açıklayan kısa metin döndürür.

    `actor` verilirse (Kurlar sayfasındaki buton) iş o kullanıcı adına, verilmezse otomatik olarak kaydedilir.
    `budget` saniye verilirse ağ beklemeleri toplamda bu süreyi aşmaz.
    """
    import time
    deadline = time.monotonic() + budget if budget else None
    from .breaker import guard
    with guard("FX_TCMB"):   # NFR-10: TCMB yanıt vermiyorsa açık devrede beklenmez
        content = transfer.fetch_tcmb(attempts=2, pause=0.5, deadline=deadline) if deadline else transfer.fetch_tcmb()
    d = bulletin_date(content)
    if d is None:
        raise ValueError("TCMB yanıtında bülten tarihi bulunamadı")
    have = latest_tcmb_date()
    if have and d <= have:
        return f"{d:%d.%m.%Y} bülteni zaten yüklü"
    job = transfer.import_tcmb(content, f"tcmb_{d:%Y%m%d}_{'elle' if actor else 'otomatik'}.xml", actor)
    j = db.one("SELECT ok_rows, error_rows FROM data_exchange_job WHERE data_exchange_job_id=%s", (job,))
    msg = f"{d:%d.%m.%Y} bülteni yüklendi: {j['ok_rows']} kur, {j['error_rows']} hatalı satır"
    fetch = fetch_ecb
    if deadline:
        left = deadline - time.monotonic()
        if left < ECB_MIN_LEFT:
            return msg + "; ECB kurları bir sonraki otomatik çekimde tamamlanacak"
        fetch = lambda symbols: fetch_ecb(symbols, timeout=min(15, left))  # noqa: E731
    try:
        with db.tx(actor) as cur:
            ecb = import_ecb(cur, fetch)
        return msg + (f"; {ecb}" if ecb else "")
    except Exception as e:  # noqa: BLE001  TCMB yüklendi; ECB tamamlayıcısı başarısızsa onu ayrıca bildir
        db.log_error("MG007", "ecb_fetch", str(e), account=actor, handling="ALERT")
        return msg + "; ECB kurları alınamadı (hata günlüğüne bakın)"


# ---------------- ECB: TCMB'de olmayan para birimleri ----------------
ECB_PUBLISH_TZ = ZoneInfo("Europe/Berlin")


def fetch_ecb(symbols, timeout=15) -> dict:
    """ECB referans kurları (EUR tabanlı): {'date': 'YYYY-MM-DD', 'rates': {'BRL': 6.12, ...}}."""
    from .breaker import guard
    with guard("FX_ECB"):
        r = httpx.get(settings.ecb_url, params={"base": "EUR", "symbols": ",".join(sorted(symbols))}, timeout=timeout,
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
        for kind, rate in (("BUY", buy), ("SELL", sell)):
            cur.execute("SELECT magfi.fn_fx_rate_store('ECB', %s::char(3), 'TRY', %s::numeric, %s::text, %s::timestamptz, TRUE, %s::text)", (code, rate, kind, valid_from, status))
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


# ---------------- Piyasa kuru (karşılaştırma + yedek kaynak) ----------------
def fetch_market(symbols, timeout=15) -> list:
    """[{'date': 'YYYY-MM-DD', 'base': 'USD', 'quote': 'TRY', 'rate': 51.36}, ...]"""
    from .breaker import guard
    with guard("FX_MARKET"):
        r = httpx.get(settings.fx_api_url, params={"base": "USD", "quotes": ",".join(symbols)}, timeout=timeout,
                      follow_redirects=True)
        r.raise_for_status()
        return r.json()


def import_market(cur, fetch=fetch_market, now=None) -> int:
    """Aktif para birimlerinin X/TRY piyasa kurunu REFERENCE türüyle yazar; yazılan satır sayısını döndürür.

    Değişmeyen kur en çok 6 saatte bir yeniden yazılır. Son TCMB/ECB kurundan %5'ten fazla sapan kur incelemeye düşer (FR-53).
    """
    now = now or dt.datetime.now(TZ)
    cur.execute("""SELECT c.currency_code AS code,
                          (SELECT r.rate FROM magfi.fx_rate r WHERE r.base_currency=c.currency_code AND r.quote_currency='TRY'
                              AND r.rate_type='BUY' AND r.review_status='ACCEPTED' ORDER BY r.valid_from DESC LIMIT 1) AS official,
                          m.rate AS last, m.valid_from AS last_at
                     FROM magfi.currency c LEFT JOIN LATERAL (
                          SELECT r.rate, r.valid_from FROM magfi.fx_rate r JOIN magfi.fx_provider p USING (fx_provider_id)
                           WHERE p.provider_code='FRANKFURTER' AND r.base_currency=c.currency_code AND r.quote_currency='TRY'
                           ORDER BY r.valid_from DESC LIMIT 1) m ON TRUE
                    WHERE c.is_active AND c.currency_code <> 'TRY' ORDER BY 1""")
    rows = cur.fetchall()
    data = fetch(["TRY"] + [r["code"] for r in rows if r["code"] != "USD"])
    oldest = now.date() - dt.timedelta(days=4)   # kaynağın kendisi eski kalmışsa kullanma
    usd = {x["quote"]: Decimal(str(x["rate"])) for x in data if x["rate"] and dt.date.fromisoformat(x["date"]) >= oldest}
    usd["USD"] = Decimal(1)
    if "TRY" not in usd:
        raise ValueError("piyasa kuru yanıtında güncel TRY kuru yok")
    n = 0
    for r in rows:
        if r["code"] not in usd:
            continue
        rate = round(usd["TRY"] / usd[r["code"]], 10)
        if r["last"] == rate and now - r["last_at"] < dt.timedelta(hours=6):
            continue
        status = "MANUAL_REVIEW" if r["official"] and abs(rate / r["official"] - 1) > Decimal("0.05") else "ACCEPTED"
        cur.execute("SELECT magfi.fn_fx_rate_store('FRANKFURTER', %s::char(3), 'TRY', %s::numeric, 'REFERENCE', %s::timestamptz, TRUE, %s::text)",
                    (r["code"], rate, now, status))
        n += 1
    return n


def update_market(actor=None) -> int:
    with db.tx(actor) as cur:
        # Düğmeye basan kullanıcı sayfada bekler; arka plandaki çekim daha sabırlıdır.
        return import_market(cur, (lambda s: fetch_market(s, timeout=MANUAL_TIMEOUT)) if actor else fetch_market)


def refresh_all(actor) -> tuple[str, list[str]]:
    """Kurlar sayfasındaki düğme: bütün kaynaklar aynı anda, doğrudan kendi API'lerinden çekilir; kayıtlı dosya kullanılmaz.

    (TCMB sonucu, ulaşılamayan kaynaklar) döndürür. TCMB'ye ulaşılamazsa hatası fırlatılır, diğer kaynaklar yine yazılır.
    """
    with ThreadPoolExecutor(max_workers=3) as pool:
        market = pool.submit(update_market, actor)
        central = pool.submit(fx_central.fetch_all, actor, MANUAL_TIMEOUT)
        tcmb = pool.submit(fetch_and_import, actor, MANUAL_BUDGET)
    failed = []
    if market.exception():
        db.log_error("MG007", "market_fetch", str(market.exception()), account=actor, handling="ALERT")
        failed.append("FRANKFURTER")
    failed += [provider for provider, n in central.result().items() if n is None]
    result = tcmb.result()
    if "zaten" in result:   # bülten yeniyse ECB kurları onunla birlikte alındı; değilse burada tazelenir
        try:
            with db.tx(actor) as cur:
                import_ecb(cur, lambda symbols: fetch_ecb(symbols, timeout=MANUAL_TIMEOUT))
        except Exception as e:  # noqa: BLE001
            db.log_error("MG007", "ecb_fetch", str(e), account=actor, handling="ALERT")
            failed.append("ECB")
    return result, failed


FEEDS = {"TCMB": "FX_TCMB", "ECB": "FX_ECB", "FRANKFURTER": "FX_MARKET", "BCB_PTAX": "FX_BCB", "BNR": "FX_BNR", "NBK": "FX_NBK"}


def feeds() -> list[dict]:
    """Kurlar sayfası için her kaynağın son kuru, API'ye en son ulaşılan an ve son denemenin sonucu."""
    return db.query("""SELECT f.provider_code, s.last_success_at, COALESCE(s.last_failure_at > COALESCE(s.last_success_at, '-infinity'), FALSE) AS failed,
                              (SELECT max(r.valid_from) FROM fx_rate r JOIN fx_provider p USING (fx_provider_id)
                                WHERE p.provider_code = f.provider_code AND r.review_status = 'ACCEPTED') AS valid_from
                         FROM unnest(%s::text[], %s::text[]) WITH ORDINALITY AS f(provider_code, service_code, n)
                         LEFT JOIN external_service s USING (service_code) ORDER BY f.n""", (list(FEEDS), list(FEEDS.values())))


def _market_tick():
    """CHECK_MINUTES'ta bir; hatası TCMB çekimini etkilemez."""
    global _last_market
    if _last_market and time.monotonic() - _last_market < CHECK_MINUTES * 60:
        return
    _last_market = time.monotonic()
    try:
        log.info("piyasa kuru: %s satır", update_market())
    except Exception as e:  # noqa: BLE001
        log.warning("piyasa kuru çekilemedi: %s", e)
        db.log_error("MG007", "market_fetch", str(e), handling="ALERT")


def _ecb_tick():
    """ECB kuru gerekiyorsa çeker; gerekmiyorsa None."""
    with db.tx() as cur:
        return import_ecb(cur) if ecb_due(cur) else None


def maybe_fetch(now: dt.datetime | None = None):
    global _last_attempt
    if not settings.fx_auto_fetch:
        return
    _market_tick()
    fx_central.maybe_fetch()
    if _last_attempt and time.monotonic() - _last_attempt < CHECK_MINUTES * 60:
        return
    now = now or dt.datetime.now(TZ)
    have = latest_tcmb_date()
    if have and have >= expected_bulletin_date(now):
        # TCMB güncel; TCMB'de olmayan para birimlerinin ECB kuru eksik veya eskiyse yalnız onu tamamla
        # (CHECK_MINUTES'ta bir kontrol; TCMB kontrolünü geciktirmesin diye ayrı sayaç)
        global _last_ecb_check
        if _last_ecb_check and time.monotonic() - _last_ecb_check < CHECK_MINUTES * 60:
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
    m = db.one("""SELECT max(r.valid_from) AS v, max(r.valid_from) > now() - INTERVAL '24 hours' AS fresh
                    FROM fx_rate r JOIN fx_provider p USING (fx_provider_id)
                   WHERE p.provider_code='FRANKFURTER' AND r.review_status='ACCEPTED'""")
    market = {"market_at": m["v"], "backup": bool(m["fresh"])}
    if not r or not r["v"]:
        return {"latest": None, "hours_left": 0, "warn": True, **market}
    left = (r["v"] + r["max_age"] - dt.datetime.now(dt.timezone.utc)).total_seconds() / 3600
    return {"latest": r["v"], "hours_left": max(0, round(left)), "warn": left < STALE_WARN_HOURS, **market}
