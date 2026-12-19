"""KDV numarası doğrulaması: AB'nin VIES servisi (FR-28). Anahtar gerektirmez.

Sonuç VALID / INVALID / UNAVAILABLE'dır. Servis ya da üye ülke yanıt vermezse UNAVAILABLE döner; bu durumda
ters yükümlülük uygulanmaz, standart KDV kesilir.
"""
import re

import httpx

URL = "https://ec.europa.eu/taxation_customs/vies/rest-api/ms/{country}/vat/{number}"


def normalize(country: str, number: str):
    """'ro 143-99840' → 'RO14399840'; biçim bozuksa None."""
    n = re.sub(r"[\s.\-]", "", number).upper().removeprefix(country)
    return country + n if re.fullmatch(r"[A-Z0-9]{2,12}", n) else None


def check(country: str, number: str) -> str:
    """number, normalize() çıktısıdır."""
    try:
        r = httpx.get(URL.format(country=country, number=number.removeprefix(country)), timeout=10)
        r.raise_for_status()
        state = r.json().get("userError")
    except (httpx.HTTPError, ValueError, AttributeError):
        return "UNAVAILABLE"
    return {"VALID": "VALID", "INVALID": "INVALID"}.get(state, "UNAVAILABLE")
