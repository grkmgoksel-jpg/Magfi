"""Yaptırım taraması (app/services/sanctions.py) birim testi; sağlayıcı taklit edilir, ağ ve veritabanı gerekmez.

Kullanım:  python tests/test_sanctions.py
"""
import json
import pathlib
import sys

import httpx

for _s in (sys.stdout, sys.stderr):
    if hasattr(_s, "reconfigure"):
        _s.reconfigure(encoding="utf-8", errors="replace")

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent.parent))
from app.config import settings  # noqa: E402
from app.services import sanctions  # noqa: E402

results = []


def check(name, cond, info=""):
    results.append(bool(cond))
    print(f"  {'OK  ' if cond else 'HATA'}  {name}" + (f"  [{info}]" if info and not cond else ""))


# ---------- Test modu (SANCTIONS_URL yok): yerleşik test listesi ----------
settings.sanctions_source, settings.sanctions_url = "test", ""
check("ad sadeleşir: büyük/küçük harf, Türkçe harf ve noktalama farkı yok",
      sanctions.tokens("TEST  Yaptırım-KİŞİSİ.") == sanctions.tokens("test yaptirim kisisi") == {"test", "yaptirim", "kisisi"})
r = sanctions.check("Test Yaptırım Kişisi", "TR")
check("listedeki kişi eşleşir", r["result"] == "MATCH" and r["matches"][0]["ref"] == "TEST-SDN-0001", r)
check("sonuçta liste sürümü var", r["list"]["provider"] == "TEST" and r["list"]["version"] == sanctions.TEST_LIST["version"])
check("ikinci ad eklenmiş olsa da eşleşir", sanctions.check("Test Ali Yaptirim Kisisi", None)["result"] == "MATCH")
check("tek ortak kelime eşleşme sayılmaz", sanctions.check("Ayşe Test", "TR")["result"] == "CLEAR")
check("temiz kişi", sanctions.check("Ayşe Yılmaz", "TR") == {"result": "CLEAR", "list": sanctions.current_list(), "matches": []})

# liste güncellenir: yeni sürüm ve yeni kişi (S17)
old = json.loads(json.dumps(sanctions.TEST_LIST))
sanctions.TEST_LIST["version"] = "TEST-2027-01"
sanctions.TEST_LIST["entries"].append({"ref": "TEST-SDN-0003", "name": "Ayşe Yılmaz", "country": "TR", "program": "TEST"})
check("yeni sürüm görülür", sanctions.current_list()["version"] == "TEST-2027-01" and sanctions.current_list()["entries"] == 3)
check("güncellenen listede mevcut kullanıcı eşleşir", sanctions.check("Ayşe Yılmaz", "TR")["result"] == "MATCH")
check("ülkesi farklı olan eşleşmez", sanctions.check("Ayşe Yılmaz", "RO")["result"] == "CLEAR")
sanctions.TEST_LIST.clear()
sanctions.TEST_LIST.update(old)

# ---------- Gerçek sağlayıcı modu: HTTP taklit edilir ----------
settings.sanctions_url = "https://yaptirim.example/api"
settings.sanctions_api_key = "test-anahtar"
calls = []


def fake(status=200, payload=None, error=False):
    def respond(method, url, **kw):
        calls.append((method, url, kw))
        if error:
            raise httpx.ConnectTimeout("zaman aşımı")
        return httpx.Response(status, request=httpx.Request(method, url), json=payload)
    sanctions.httpx.get = lambda url, **kw: respond("GET", url, **kw)
    sanctions.httpx.post = lambda url, **kw: respond("POST", url, **kw)


fake(payload={"version": "OFAC-2026-12-20", "matches": [{"ref": "SDN-123", "name": "X Y", "score": 0.97, "program": "SDGT"}]})
r = sanctions.check("X Y", "TR")
check("sağlayıcı eşleşmesi okunur", r["result"] == "MATCH" and r["matches"][0]["ref"] == "SDN-123"
      and r["list"]["version"] == "OFAC-2026-12-20", r)
check("istek doğru uca, ad ve ülkeyle, anahtarla gider",
      calls[-1][1].endswith("/screen") and calls[-1][2]["json"] == {"name": "X Y", "country": "TR"}
      and calls[-1][2]["headers"]["Authorization"] == "Bearer test-anahtar")
fake(payload={"version": "OFAC-2026-12-20", "matches": []})
check("eşleşme yok → CLEAR", sanctions.check("Z", "TR")["result"] == "CLEAR")
for name, kw in (("sunucu hatası", {"status": 503}), ("bağlantı hatası", {"error": True}), ("bozuk yanıt", {"payload": {"x": 1}})):
    fake(**kw)
    r = sanctions.check("Z", "TR")
    check(f"{name} → UNAVAILABLE (temiz sayılmaz)", r["result"] == "UNAVAILABLE" and r["list"] is None, r)
fake(error=True)
check("sürüm sorulamazsa None (yeniden tarama beklemeye geçer)", sanctions.current_list() is None)
fake(payload={"version": "OFAC-2026-12-21", "published_at": "2026-12-21T06:00:00Z", "entries": 15000})
check("sürüm okunur", sanctions.current_list() == {"provider": "API", "version": "OFAC-2026-12-21",
                                                   "published_at": "2026-12-21T06:00:00Z", "entries": 15000})

print(f"\n{sum(results)}/{len(results)} kontrol geçti")
sys.exit(0 if all(results) else 1)
