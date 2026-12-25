"""Resmî yaptırım listeleri (FR-36): BM Güvenlik Konseyi, OFAC SDN ve AB konsolide listesi. Hepsi ücretsiz ve anahtarsızdır.

Listeler günde bir indirilir, adları sözcüklerine ayrılıp sanctions_entry tablosuna yazılır. İçerik değişmediyse tablo
yazılmaz, yalnız denetim zamanı güncellenir. İndirme (AB dosyası 35 MB) ayrı iş parçacığındadır; bildirimler beklemez.
Bir liste inemezse önceki sürümü kullanılmaya devam eder ve hata günlüğüne düşer.
"""
import csv
import hashlib
import io
import logging
import tempfile
import threading
import time
import xml.etree.ElementTree as ET

import httpx

from .. import db
from ..config import settings

log = logging.getLogger("magfi.sanctions")
SOURCES = ("EU", "OFAC", "UN")
MAX_AGE_HOURS = 24
RETRY_SECONDS = 1800
MIN_ENTRIES = {"UN": 300, "OFAC": 5000, "EU": 2000}   # yarım inen ya da biçimi değişen dosya eski listenin yerine geçmesin
_thread: threading.Thread | None = None
_last_try = 0.0
_changed = threading.Event()


def _download(url: str, timeout: float = 60):
    """Dosyayı geçici dosyaya akıtır (bellekte tutmadan); açık dosyayı döndürür."""
    f = tempfile.TemporaryFile()
    try:
        with httpx.stream("GET", url, timeout=httpx.Timeout(timeout, connect=10), follow_redirects=True) as r:
            r.raise_for_status()
            for chunk in r.iter_bytes(1 << 16):
                f.write(chunk)
        f.seek(0)
        return f
    except BaseException:
        f.close()
        raise


# ---------- Ayrıştırma: (kayıt no, ad, program, kuruluş mu) ----------
def parse_un(f):
    for _, el in ET.iterparse(f):
        if el.tag not in ("INDIVIDUAL", "ENTITY"):
            continue
        ref, program = el.findtext("REFERENCE_NUMBER", "").strip(), el.findtext("UN_LIST_TYPE", "").strip()
        entity = el.tag == "ENTITY"
        names = [" ".join(filter(None, ((el.findtext(t) or "").strip() for t in ("FIRST_NAME", "SECOND_NAME", "THIRD_NAME", "FOURTH_NAME"))))]
        names.append((el.findtext("NAME_ORIGINAL_SCRIPT") or "").strip())
        for a in el.findall(f"{el.tag}_ALIAS"):
            if (a.findtext("QUALITY") or "").strip().lower() != "low":   # BM'nin "zayıf" dediği takma adlar eşleşme üretmesin
                names.append((a.findtext("ALIAS_NAME") or "").strip())
        for n in names:
            if n:
                yield ref, n, program, entity
        el.clear()


def _rows(f, encoding, **kw):
    return csv.reader(io.TextIOWrapper(f, encoding=encoding, errors="replace", newline=""), **kw)


def parse_ofac(sdn, alt):
    kinds = {}
    for r in _rows(sdn, "utf-8"):
        if len(r) < 4 or not r[0].strip().isdigit():
            continue
        kind = r[2].strip().strip("-0 ") or "entity"
        if kind in ("vessel", "aircraft"):
            continue
        ref, program = r[0].strip(), r[3].strip()
        kinds[ref] = (program, kind != "individual")
        yield ref, r[1].strip(), program, kind != "individual"
    for r in _rows(alt, "utf-8"):
        if len(r) >= 4 and r[0].strip() in kinds:
            yield (r[0].strip(), r[3].strip(), *kinds[r[0].strip()])


def parse_eu(f):
    rows = _rows(f, "utf-8-sig", delimiter=";")
    at = {name: i for i, name in enumerate(next(rows))}
    ref, name, program, kind = (at[c] for c in ("Entity_EU_ReferenceNumber", "NameAlias_WholeName", "Entity_Regulation_Programme",
                                                "Entity_SubjectType"))
    logical = at["Entity_LogicalId"]
    for r in rows:
        if len(r) > name and r[name].strip():
            yield r[ref].strip() or r[logical].strip(), r[name].strip(), r[program].strip(), r[kind].strip() != "P"


def load(source: str) -> list[tuple]:
    if source == "UN":
        with _download(settings.sanctions_un_url) as f:
            rows = list(parse_un(f))
    elif source == "OFAC":
        with _download(settings.sanctions_ofac_url + "/SDN.CSV") as a, _download(settings.sanctions_ofac_url + "/ALT.CSV") as b:
            rows = list(parse_ofac(a, b))
    else:
        with _download(settings.sanctions_eu_url) as f:
            rows = list(parse_eu(f))
    return sorted(set(rows))


def store(source: str, rows: list[tuple]) -> bool:
    """Girdileri yazar; içerik değiştiyse True."""
    from .sanctions import tokens
    refs = len({r[0] for r in rows})
    if refs < MIN_ENTRIES[source]:
        raise ValueError(f"{source} listesi beklenenden kısa: {refs} kayıt; önceki sürüm korunuyor")
    digest = hashlib.sha256(repr(rows).encode()).hexdigest()
    with db.tx() as cur:
        old = cur.execute("SELECT content_hash FROM sanctions_source WHERE source_code = %s FOR UPDATE", (source,)).fetchone()
        if old and old["content_hash"] == digest:
            cur.execute("UPDATE sanctions_source SET checked_at = now() WHERE source_code = %s", (source,))
            return False
        cur.execute("SET LOCAL statement_timeout = '120s'")
        cur.execute("DELETE FROM sanctions_entry WHERE source_code = %s", (source,))
        cur.execute("""INSERT INTO sanctions_source (source_code, content_hash, entry_count) VALUES (%s, %s, %s)
                       ON CONFLICT (source_code) DO UPDATE SET content_hash = EXCLUDED.content_hash, entry_count = EXCLUDED.entry_count,
                           checked_at = now(), changed_at = now()""", (source, digest, refs))
        with cur.copy("COPY sanctions_entry (source_code, entry_ref, entry_name, program, is_entity, name_tokens) FROM STDIN") as cp:
            for ref, name, program, entity in rows:
                t = sorted(tokens(name))
                if t:
                    cp.write_row((source, ref, name, program or None, entity, t))
    return True


def refresh(max_age_hours: float = MAX_AGE_HOURS) -> dict:
    """Eskiyen listeleri indirir. {'UN': 'changed' | 'same' | 'fresh' | 'error', …}"""
    from .breaker import guard
    fresh = {r["source_code"] for r in db.query(
        "SELECT source_code FROM sanctions_source WHERE checked_at > now() - make_interval(secs => %s)", (max_age_hours * 3600,))}
    out = {}
    for s in SOURCES:
        if s in fresh:
            out[s] = "fresh"
            continue
        try:
            with guard(f"LIST_{s}"):
                rows = load(s)
            out[s] = "changed" if store(s, rows) else "same"
        except Exception as e:  # noqa: BLE001 — bir liste inmese de diğerleri güncellenir
            out[s] = "error"
            log.warning("yaptırım listesi alınamadı (%s): %s", s, e)
            db.log_error("MGX01", "sanctions_list", f"{s}: {e}", request_ref=s, handling="RETRIED")
    if "changed" in out.values():
        _changed.set()
    if set(out.values()) != {"fresh"}:
        log.info("yaptırım listeleri: %s", out)
    return out


def refresh_in_background() -> bool:
    """İşçi her turda çağırır; yarım saatte bir yaşı denetler. Yeni liste indiyse bir kez True döner."""
    global _thread, _last_try
    if not (_thread and _thread.is_alive()) and (not _last_try or time.monotonic() - _last_try > RETRY_SECONDS):
        _last_try = time.monotonic()
        _thread = threading.Thread(target=refresh, daemon=True, name="sanctions-lists")
        _thread.start()
    if _changed.is_set():
        _changed.clear()
        return True
    return False
