"""KDV numarası doğrulaması: AB'nin VIES servisi (FR-29). Anahtar gerektirmez.

Sonuç VALID / INVALID / UNAVAILABLE'dır. Servis ya da üye ülke yanıt vermezse UNAVAILABLE döner; bu durumda
ters yükümlülük uygulanmaz, standart KDV kesilir ve numara kuyruğa girer; kuyruğu arka plan işçisi yeniden sorar.
"""
import logging
import re
import time

import httpx

from .. import db
from . import breaker

log = logging.getLogger("magfi.vies")

URL = "https://ec.europa.eu/taxation_customs/vies/rest-api/ms/{country}/vat/{number}"


def normalize(country: str, number: str):
    """'ro 143-99840' → 'RO14399840'; biçim bozuksa None."""
    n = re.sub(r"[\s.\-]", "", number).upper().removeprefix(country)
    return country + n if re.fullmatch(r"[A-Z0-9]{2,12}", n) else None


def verify(country: str, number: str) -> tuple[str, str | None]:
    """(sonuç, yanıt referansı). number, normalize() çıktısıdır. Referans VIES'in sorgu numarasıdır; vermezse yanıt zamanı."""
    try:
        r = httpx.get(URL.format(country=country, number=number.removeprefix(country)), timeout=10)
        r.raise_for_status()
        data = r.json()
        state = data.get("userError")
    except (httpx.HTTPError, ValueError, AttributeError):
        return "UNAVAILABLE", None
    if state not in ("VALID", "INVALID"):
        return "UNAVAILABLE", None
    return state, str(data.get("requestIdentifier") or data.get("requestDate") or "")[:100] or None


def check(country: str, number: str) -> str:
    return verify(country, number)[0]


def ask(country: str, number: str) -> tuple[str, str | None]:
    """verify(), devre kesiciyle: devre açıksa servis beklenmez (NFR-10)."""
    if not breaker.allow("VIES"):
        return "UNAVAILABLE", None
    result, ref = verify(country, number)
    breaker.record("VIES", result != "UNAVAILABLE", None if result != "UNAVAILABLE" else "VIES yanıt vermedi")
    return result, ref


# ---------- Doğrulama kuyruğu (FR-29, S3) ----------
EVERY_SECONDS = 60
_last_run = 0.0


def recheck_due() -> dict:
    """Sırası gelen numaraları yeniden sorar. Sonuç "geçerli" gelirse arada kesilen KDV'yi fn_tax_id_record düzeltir."""
    out = {}
    with db.tx() as cur:
        cur.execute("SELECT * FROM fn_tax_id_due()")
        due = cur.fetchall()
    for r in due:
        try:
            with db.tx() as cur:
                cur.execute("SELECT fn_tax_number(%s) AS n", (r["crm_account_id"],))
                number = normalize(r["country"], cur.fetchone()["n"] or "")
            if not number:
                with db.tx() as cur:   # biçimi bozuk numara sorulamaz; kuyrukta dönüp durmasın
                    cur.execute("DELETE FROM tax_id_check_queue WHERE crm_account_id = %s", (r["crm_account_id"],))
                continue
            result, ref = ask(r["country"], number)
            with db.tx() as cur:
                cur.execute("SELECT fn_tax_number(%s) AS n", (r["crm_account_id"],))
                if normalize(r["country"], cur.fetchone()["n"] or "") != number:
                    continue   # yanıt beklenirken numara değişmiş; eski numaranın sonucu yazılmaz
                cur.execute("SELECT fn_tax_id_record(%s, %s, 'VIES', %s, %s)", (r["crm_account_id"], number, result, ref))
            out[result] = out.get(result, 0) + 1
        except Exception as e:  # noqa: BLE001 — bir hesabın hatası kuyruğun kalanını durdurmasın
            log.exception("KDV numarası yeniden doğrulanamadı: hesap %s", r["crm_account_id"])
            db.log_error("MGX01", "vat_id_recheck", str(e), account=r["crm_account_id"], handling="RETRIED")
            with db.tx() as cur:
                cur.execute("UPDATE tax_id_check_queue SET attempts = attempts + 1, next_attempt_at = now() + fn_retry_delay('VIES', attempts + 1) "
                            "WHERE crm_account_id = %s", (r["crm_account_id"],))
    return out


def maybe_recheck():
    global _last_run
    if _last_run and time.monotonic() - _last_run < EVERY_SECONDS:
        return
    _last_run = time.monotonic()
    result = recheck_due()
    if result:
        log.info("KDV numarası doğrulama kuyruğu: %s", result)
