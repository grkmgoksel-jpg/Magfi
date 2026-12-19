"""KDV numarası doğrulaması (app/services/vies.py) birim testi; VIES taklit edilir, ağ gerekmez.

Kullanım:  python tests/test_vies.py
"""
import pathlib
import sys

import httpx

for _s in (sys.stdout, sys.stderr):
    if hasattr(_s, "reconfigure"):
        _s.reconfigure(encoding="utf-8", errors="replace")

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent.parent))
from app.services import vies  # noqa: E402

results, urls = [], []


def check(name, cond, info=""):
    results.append(bool(cond))
    print(f"  {'OK  ' if cond else 'HATA'}  {name}" + (f"  [{info}]" if info and not cond else ""))


def fake(status=200, **kw):
    def get(url, timeout=None):
        urls.append(url)
        if status is None:
            raise httpx.ConnectTimeout("zaman aşımı")
        return httpx.Response(status, request=httpx.Request("GET", url), **kw)
    vies.httpx.get = get


check("numara sadeleşir, ülke öneki bir kez yazılır",
      vies.normalize("RO", "ro 143-99840") == vies.normalize("RO", "14399840") == "RO14399840")
check("bozuk numara ve yol karakteri reddedilir", not vies.normalize("RO", "1") and not vies.normalize("RO", "../../x?y=1"))
fake(json={"isValid": True, "userError": "VALID"})
check("geçerli numara", vies.check("RO", "RO14399840") == "VALID")
check("istek doğru adrese gider", urls[-1].endswith("/ms/RO/vat/14399840"), urls[-1])
fake(json={"isValid": False, "userError": "INVALID"})
check("geçersiz numara", vies.check("RO", "RO1234") == "INVALID")
fake(json={"isValid": False, "userError": "MS_UNAVAILABLE"})
check("üye ülke yanıt vermezse geçersiz sayılmaz", vies.check("RO", "RO1234") == "UNAVAILABLE")
for name, kw in (("sunucu hatası", {"status": 500}), ("bağlantı hatası", {"status": None}), ("JSON olmayan yanıt", {"text": "<html>"})):
    fake(**kw)
    check(f"{name} → UNAVAILABLE", vies.check("RO", "RO1234") == "UNAVAILABLE")

print(f"\n{sum(results)}/{len(results)} kontrol geçti")
sys.exit(0 if all(results) else 1)
