"""Ülke merkez bankalarının kurları (FR-15, FR-16): Brezilya (BCB PTAX), Romanya (BNR), Kazakistan (NBK). Anahtar gerekmez.

Kaynak ataması (fx_source_assignment) bu ülkelerde kendi merkez bankasını birinci sıraya koyar; kur burada çekilmezse
sıradaki kaynağa düşülür. Suudi riyali dolara sabittir ve SAMA'nın programla okunan bir yayını yoktur; Banxico anahtar
ister. O iki ülkede sıradaki kaynak (ECB, piyasa) kullanılır.
"""
import datetime as dt
import json
import logging
import time
import xml.etree.ElementTree as ET
from concurrent.futures import ThreadPoolExecutor
from decimal import Decimal
from zoneinfo import ZoneInfo

import httpx

from .. import db
from ..config import settings

log = logging.getLogger("magfi.fx")
EVERY_SECONDS = 15 * 60
_last = 0.0
BCB_CODES = ("USD", "EUR", "GBP")   # PTAX'ın yayımladığı ve platformda kullanılanlar


def _get(url, timeout=20, **params) -> bytes:
    r = httpx.get(url, params=params or None, timeout=timeout, follow_redirects=True)
    r.raise_for_status()
    return r.content


def parse_bcb(content: bytes, code: str) -> list[tuple]:
    """Yalnız günün kapanış bülteni resmî PTAX kurudur; ara bültenler alınmaz."""
    rows = [v for v in json.loads(content, parse_float=Decimal)["value"] if v["tipoBoletim"].startswith("Fechamento")]
    if not rows:
        return []
    v = max(rows, key=lambda x: x["dataHoraCotacao"])
    at = dt.datetime.fromisoformat(v["dataHoraCotacao"][:19]).replace(tzinfo=ZoneInfo("America/Sao_Paulo"))
    return [(code, "BRL", "BUY", Decimal(v["cotacaoCompra"]), at), (code, "BRL", "SELL", Decimal(v["cotacaoVenda"]), at)]


def fetch_bcb(codes, timeout=20) -> list[tuple]:
    today = dt.datetime.now(ZoneInfo("America/Sao_Paulo")).date()
    out = []
    for c in (c for c in BCB_CODES if c in codes):
        url = (f"{settings.bcb_url}/CotacaoMoedaPeriodo(moeda=@moeda,dataInicial=@dataInicial,dataFinalCotacao=@dataFinalCotacao)"
               f"?@moeda='{c}'&@dataInicial='{today - dt.timedelta(days=7):%m-%d-%Y}'&@dataFinalCotacao='{today:%m-%d-%Y}'&$format=json")
        out += parse_bcb(_get(url, timeout), c)
    return out


def parse_bnr(content: bytes) -> list[tuple]:
    cube = ET.fromstring(content).find(".//{*}Cube")
    at = dt.datetime.combine(dt.date.fromisoformat(cube.get("date")), dt.time(13, 0), ZoneInfo("Europe/Bucharest"))
    return [(r.get("currency"), "RON", "REFERENCE", Decimal(r.text) / int(r.get("multiplier", "1")), at) for r in cube]


def parse_nbk(content: bytes) -> list[tuple]:
    root = ET.fromstring(content)
    at = dt.datetime.combine(dt.datetime.strptime(root.findtext("date").strip(), "%d.%m.%Y").date(), dt.time(0, 0), ZoneInfo("Asia/Almaty"))
    return [(i.findtext("title").strip(), "KZT", "REFERENCE", Decimal(i.findtext("description").strip()) / int(i.findtext("quant").strip()), at)
            for i in root.findall("item")]


SOURCES = {   # sağlayıcı → (devre kesici, kendi para birimi, çekme)
    "BCB_PTAX": ("FX_BCB", "BRL", lambda codes, timeout: fetch_bcb(codes, timeout)),
    "BNR": ("FX_BNR", "RON", lambda codes, timeout: parse_bnr(_get(settings.bnr_url, timeout))),
    "NBK": ("FX_NBK", "KZT", lambda codes, timeout: parse_nbk(_get(settings.nbk_url, timeout, fdate=f"{dt.datetime.now(ZoneInfo('Asia/Almaty')):%d.%m.%Y}"))),
}


def store(cur, provider: str, rows: list[tuple], now=None) -> int:
    """Kurları yazar; önceki kurdan %5'ten fazla sapan kur incelemeye düşer (FR-53). Aynı bülten ikinci kez yazılmaz."""
    now, n = now or dt.datetime.now(dt.timezone.utc), 0
    active = {r["currency_code"] for r in cur.execute("SELECT currency_code FROM currency WHERE is_active").fetchall()}
    for base, quote, kind, rate, at in rows:
        if base not in active or quote not in active or base == quote or rate <= 0:
            continue
        at = min(at, now)   # NBK ertesi günün kurunu akşamdan yayımlar; ileri tarihli kur yazılmaz
        last = cur.execute("""SELECT r.rate FROM fx_rate r JOIN fx_provider p USING (fx_provider_id) WHERE p.provider_code = %s AND r.base_currency = %s
                                 AND r.quote_currency = %s AND r.rate_type = %s AND r.review_status = 'ACCEPTED' AND r.valid_from < %s
                               ORDER BY r.valid_from DESC LIMIT 1""", (provider, base, quote, kind, at)).fetchone()
        status = "MANUAL_REVIEW" if last and abs(rate / last["rate"] - 1) > Decimal("0.05") else "ACCEPTED"
        n += cur.execute("SELECT fn_fx_rate_store(%s::text, %s::char(3), %s::char(3), %s::numeric, %s::text, %s::timestamptz, FALSE, %s::text) AS n",
                         (provider, base, quote, round(rate, 10), kind, at, status)).fetchone()["n"]
    return n


def fetch_all(actor=None, timeout=20) -> dict:
    """{sağlayıcı: yazılan kur sayısı ya da None (alınamadı)}. Kaynaklar aynı anda çekilir; birinin hatası diğerlerini durdurmaz."""
    from .breaker import guard
    codes = {r["currency_code"] for r in db.query("SELECT currency_code FROM currency WHERE is_active")}

    def one(provider):
        service, _own, fetch = SOURCES[provider]
        try:
            with guard(service):
                rows = fetch(codes, timeout)
            with db.tx(actor) as cur:
                return store(cur, provider, rows)
        except Exception as e:  # noqa: BLE001
            log.warning("%s kuru alınamadı: %s", provider, e)
            db.log_error("MG007", "central_bank_fetch", f"{provider}: {e}", account=actor, handling="ALERT")
            return None

    providers = [p for p, (_service, own, _fetch) in SOURCES.items() if own in codes]
    with ThreadPoolExecutor(max_workers=len(SOURCES)) as pool:
        return dict(zip(providers, pool.map(one, providers)))


def maybe_fetch():
    """15 dakikada bir (fx_auto.maybe_fetch çağırır)."""
    global _last
    if _last and time.monotonic() - _last < EVERY_SECONDS:
        return
    _last = time.monotonic()
    log.info("merkez bankası kurları: %s", fetch_all())
