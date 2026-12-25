"""KDV numarası doğrulaması (app/services/vies.py) birim testi; VIES taklit edilir, ağ gerekmez.

Kullanım:  python tests/test_vies.py
"""
import contextlib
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

fake(json={"isValid": True, "userError": "VALID", "requestIdentifier": "WAPIAAAAY1", "requestDate": "2026-12-25T10:00:00Z"})
check("yanıt referansı döner", vies.verify("RO", "RO14399840") == ("VALID", "WAPIAAAAY1"))
fake(json={"isValid": True, "userError": "VALID", "requestIdentifier": "", "requestDate": "2026-12-25T10:00:00Z"})
check("sorgu numarası yoksa yanıt zamanı saklanır", vies.verify("RO", "RO14399840")[1] == "2026-12-25T10:00:00Z")

# --- Doğrulama kuyruğu: veritabanı taklit edilir ---
calls, failures = [], []


class Cur:
    def execute(self, sql, params=None):
        calls.append((sql, params))

    def fetchall(self):
        return [{"crm_account_id": 1, "country": "RO"}, {"crm_account_id": 2, "country": "RO"}]

    def fetchone(self):
        if calls[-1][1] == (1,):
            raise RuntimeError("okunamadı")
        return {"n": "14399840"}


@contextlib.contextmanager
def tx(*a, **k):
    yield Cur()


vies.db.tx, vies.db.log_error = tx, lambda *a, **k: failures.append(a)
vies.breaker.allow, vies.breaker.record = lambda s: True, lambda *a, **k: None
vies.log.disabled = True
out = vies.recheck_due()
recorded = [p for s, p in calls if "fn_tax_id_record" in s]
check("kuyruk: bir hesabın hatası sonrakini durdurmaz", out == {"VALID": 1} and len(failures) == 1, (out, failures))
check("kuyruk: sonuç yanıt referansıyla kaydedilir", recorded == [(2, "RO14399840", "VALID", "2026-12-25T10:00:00Z")], recorded)
urls.clear()
vies.breaker.allow = lambda s: False
check("devre açıkken servise gidilmez", vies.ask("RO", "RO14399840") == ("UNAVAILABLE", None) and not urls, urls)

print(f"\n{sum(results)}/{len(results)} kontrol geçti")
sys.exit(0 if all(results) else 1)
