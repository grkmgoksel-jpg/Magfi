"""Çerezlerin Secure ayarı (COOKIE_SECURE, PUBLIC_URL) için birim testi.

HTTPS kurulumda oturum, dil ve flash çerezleri Secure olmalı; http://localhost:8000'de Secure olmamalı, yoksa giriş
yapılamaz. Gerçek rotalar çağrılır, veritabanı taklit edilir. Ağ ve veritabanı gerekmez.
Kullanım:  python tests/test_cookies.py
"""
import pathlib
import sys

for _s in (sys.stdout, sys.stderr):   # Windows konsolu cp1254 olabilir
    if hasattr(_s, "reconfigure"):
        _s.reconfigure(encoding="utf-8", errors="replace")

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent.parent))
from fastapi.testclient import TestClient  # noqa: E402

from app import auth, db  # noqa: E402
from app.config import cookie_secure, settings  # noqa: E402
from app.main import app  # noqa: E402

results = []


def check(name, cond, info=""):
    results.append(bool(cond))
    print(f"  {'OK  ' if cond else 'HATA'}  {name}" + (f"  [{info}]" if info and not cond else ""))


# ---------- Ayarın değeri ----------
check("verilmezse PUBLIC_URL belirler", cookie_secure("", "https://magfi.example") and not cookie_secure("", "http://localhost:8000"))
check("COOKIE_SECURE PUBLIC_URL'yi ezer", cookie_secure("1", "http://localhost:8000") and not cookie_secure("0", "https://magfi.example"))
try:
    cookie_secure("true", "https://magfi.example")
    check("1/0 dışındaki değer sessizce yok sayılmaz", False)
except ValueError:
    check("1/0 dışındaki değer sessizce yok sayılmaz", True)

# ---------- Rotalar ----------
real = db.run, db.one, db.query, db.log_error, auth.verify_telegram_login


def fake_run(routine, fn, *a, **k):
    return ({"status": "APPROVED", "account_id": 7}, "anahtar") if routine == "telegram_login" and bot else \
        "anahtar" if routine == "telegram_login" else (7, "anahtar")


def fake_one(sql, params=None, actor=None):
    if "auth_session" in sql:
        return None
    return {"role": "ADVERTISER", "code": "en", "crm_account_id": 7, "auth_identity_id": 1}


def cookies(resp):
    """Yanıttaki çerezler: ad → küçük harfli öznitelikler."""
    out = {}
    for line in resp.headers.get_list("set-cookie"):
        first, *attrs = line.split(";")
        out[first.split("=", 1)[0]] = [x.strip().lower() for x in attrs]
    return out


bot = False
try:
    db.run, db.one, db.query, db.log_error = fake_run, fake_one, lambda *a, **k: [], lambda *a, **k: None
    for scheme, secure in (("http", False), ("https", True)):
        settings.cookie_secure = secure
        c = TestClient(app, base_url=f"{scheme}://testserver", follow_redirects=False)
        found = {}
        found["şifreyle giriş"] = cookies(c.post("/giris", data={"username": "a", "password": "b"}))
        check(f"{scheme}: tarayıcı oturum çerezini geri gönderir", c.cookies.get(auth.COOKIE) == "anahtar", dict(c.cookies))
        found["çıkış"] = cookies(c.post("/cikis"))
        check(f"{scheme}: çıkışta oturum çerezi silinir", auth.COOKIE not in c.cookies, dict(c.cookies))
        auth.verify_telegram_login = lambda data: True
        found["Telegram Login Widget"] = cookies(TestClient(app, follow_redirects=False).get("/auth/telegram?id=1"))
        bot = True
        found["bot ile giriş"] = cookies(TestClient(app, follow_redirects=False).get("/giris/telegram/durum/abc"))
        bot = False
        for where, name in (("şifreyle giriş", auth.COOKIE), ("Telegram Login Widget", auth.COOKIE), ("bot ile giriş", auth.COOKIE),
                            ("çıkış", auth.COOKIE), ("şifreyle giriş", "lang")):
            attrs = found[where].get(name)
            check(f"{scheme}: {where}, {name} çerezi {'Secure' if secure else 'Secure değil'}, HttpOnly ve SameSite=Lax",
                  attrs and ("secure" in attrs) == secure and "httponly" in attrs and "samesite=lax" in attrs, found[where])
        c = TestClient(app, base_url=f"{scheme}://testserver", follow_redirects=False)
        auth.verify_telegram_login = lambda data: False
        written = cookies(c.get("/auth/telegram?id=1")).get("flash")
        deleted = cookies(c.get("/giris")).get("flash")
        lang = cookies(c.get("/dil/en")).get("lang")
        check(f"{scheme}: flash (yazma ve silme) ve dil seçimi çerezleri aynı ayarı kullanır",
              all(x and ("secure" in x) == secure and "httponly" in x and "samesite=lax" in x for x in (written, deleted, lang)),
              (written, deleted, lang))
finally:
    db.run, db.one, db.query, db.log_error, auth.verify_telegram_login = real

src = "".join(f.read_text(encoding="utf-8") for f in (pathlib.Path(__file__).resolve().parent.parent / "app").rglob("*.py")
              if f.name != "auth.py")
check("çerezler yalnız auth.py'deki yardımcılarla yazılır", "resp.set_cookie(" not in src and "resp.delete_cookie(" not in src)

print(f"\n{sum(results)}/{len(results)} kontrol geçti")
sys.exit(0 if all(results) else 1)
