"""Performans ayarlarının birim testleri (sunucu ve veritabanı gerekmez).

Kullanım:  python tests/test_perf.py

Denetlenenler:
- Statik dosyalar sürüm damgalı adreslerle verilir ve buna göre önbelleğe alınır; sayfa ve CSS gzip ile sıkıştırılır.
- Kullanıcısız veritabanı okumaları her transaction başında ayar sorgusu atmaz; anahtarlar bağlantı başına bir kez yazılır.
- Hata mesajları önbellekten gelir; veritabanına ulaşılamadığında genel mesaj önbelleğe yazılmaz.
- "TCMB'den şimdi çek" düğmesi TCMB/ECB yanıt vermese bile ayrılan sürenin dışına çıkmaz.
"""
import gzip
import pathlib
import sys
import time

for _s in (sys.stdout, sys.stderr):
    if hasattr(_s, "reconfigure"):
        _s.reconfigure(encoding="utf-8", errors="replace")

ROOT = pathlib.Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT))
import httpx  # noqa: E402
from fastapi.testclient import TestClient  # noqa: E402

from app import db, web  # noqa: E402
from app.main import app  # noqa: E402
from app.services import fx_auto, transfer  # noqa: E402

results = []


def check(name, cond, info=""):
    results.append(bool(cond))
    print(f"  {'OK  ' if cond else 'HATA'}  {name}" + (f"  [{info}]" if info and not cond else ""))


# ---------- Statik dosyalar: sürüm damgası, önbellek, sıkıştırma ----------
client = TestClient(app)  # bağlam yöneticisi yok: lifespan (veritabanı havuzu) çalışmaz
url = web.static("style.css")
check("statik adres içerik özetiyle sürümlenir", url.startswith("/static/style.css?v=") and len(url.split("v=")[1]) == 10, url)
check("aynı dosya için aynı sürüm döner", web.static("style.css") == url)
check("olmayan dosya sürümsüz kalır (sayfa kırılmaz)", web.static("yok/boyle-bir-dosya.css") == "/static/yok/boyle-bir-dosya.css")

tmp = web.STATIC_DIR / "_perf_test.css"
try:
    tmp.write_text("a{}", encoding="utf-8")
    v1 = web.static("_perf_test.css")
    web._STATIC_VERSIONS.pop("_perf_test.css")
    tmp.write_text("b{}", encoding="utf-8")
    check("dosya değişince adres de değişir (eski önbellek kullanılmaz)", web.static("_perf_test.css") != v1)
finally:
    web._STATIC_VERSIONS.pop("_perf_test.css", None)
    tmp.unlink(missing_ok=True)

r = client.get(url)
check("sürümlü dosya bir yıl önbellekte tutulur", r.status_code == 200 and
      r.headers.get("cache-control") == "public, max-age=31536000, immutable", r.headers.get("cache-control"))
r = client.get("/static/vendor/bootstrap-icons.min.css")
check("vendor dosyaları (yazı tipleri dahil) bir hafta önbellekte", r.headers.get("cache-control") == "public, max-age=604800",
      r.headers.get("cache-control"))
r = client.get("/static/style.css")
check("sürümsüz dosya her seferinde doğrulanır", r.headers.get("cache-control") == "no-cache", r.headers.get("cache-control"))
etag = r.headers.get("etag")
r = client.get("/static/style.css", headers={"If-None-Match": etag})
check("değişmemiş dosya 304 ile gövdesiz döner", r.status_code == 304 and not r.content, r.status_code)

raw = (web.STATIC_DIR / "vendor/bootstrap.min.css").read_bytes()
with client.stream("GET", web.static("vendor/bootstrap.min.css"), headers={"Accept-Encoding": "gzip"}) as r:
    wire = b"".join(r.iter_raw())  # ağdan geçen (sıkıştırılmış) bayt
check("CSS gzip ile sıkıştırılır", r.headers.get("content-encoding") == "gzip", r.headers.get("content-encoding"))
check("sıkıştırılmış Bootstrap CSS aslının 1/4'ünden küçük ve bozulmadan açılır",
      len(wire) < len(raw) / 4 and gzip.decompress(wire) == raw, f"{len(wire)} / {len(raw)} bayt")
r = client.get("/static/vendor/bootstrap.min.css", headers={"Accept-Encoding": "identity"})
check("gzip istemeyen istemciye sıkıştırmasız gider", r.headers.get("content-encoding") is None and len(r.content) == len(raw))

real_query = db.query
db.query = lambda sql, params=None, actor=None: [{"name": "Türkiye"}]  # giriş sayfasının ülke listesi
try:
    page = client.get("/giris", headers={"Accept-Encoding": "gzip"})
finally:
    db.query = real_query
check("giriş sayfası sıkıştırılır", page.status_code == 200 and page.headers.get("content-encoding") == "gzip",
      (page.status_code, page.headers.get("content-encoding")))
check("sayfadaki logo sürümlü adresle gelir", web.static("logo.svg") in page.text)
base = (ROOT / "app/templates/base.html").read_text(encoding="utf-8")
check("şablonda sürümsüz /static/ bağlantısı kalmadı", '"/static/' not in base and "'/static/" not in base)

# ---------- Veritabanı: gereksiz gidiş-dönüş yok ----------
class Cur:
    def __init__(self):
        self.sql = []

    def execute(self, sql, params=None):
        self.sql.append((sql, params))


cur = Cur()
db._set_session(cur, None)
check("kullanıcısız okuma ayar sorgusu atmaz", cur.sql == [], cur.sql)
db._set_session(cur, 42)
check("kullanıcı adına işlemde yalnız actor_id yazılır", len(cur.sql) == 1 and "actor_id" in cur.sql[0][0]
      and "data_key" not in cur.sql[0][0] and cur.sql[0][1] == ("42",), cur.sql)


class Conn:
    def __init__(self):
        self.sql, self.committed = [], False

    def execute(self, sql, params=None):
        self.sql.append((sql, params))

    def commit(self):
        self.committed = True


conn = Conn()
db._configure(conn)
check("bağlantı açılınca anahtarlar oturum boyunca yazılır ve işlem kapatılır",
      len(conn.sql) == 1 and "audit_key" in conn.sql[0][0] and "data_key" in conn.sql[0][0]
      and "false" in conn.sql[0][0] and conn.committed, conn.sql)
check("havuz bu ayarlayıcıyı kullanır", db.pool._configure is db._configure)

calls = []
real_one = db.one
try:
    db._MESSAGES.clear()
    db.one = lambda sql, params=None, actor=None: calls.append(params) or {"message_tr": "Yetersiz bakiye."}
    m1, m2 = db.user_message("MG001"), db.user_message("MG001")
    check("hata mesajı bir kez okunur, sonra önbellekten gelir", m1 == m2 == "Yetersiz bakiye." and len(calls) == 1, calls)

    def down(*a, **k):
        raise OSError("veritabanı yok")
    db.one = down
    check("veritabanı yokken genel mesaj döner", db.user_message("MG999") == db.UNEXPECTED)
    db.one = lambda sql, params=None, actor=None: {"message_tr": "Gerçek mesaj."}
    check("genel mesaj önbelleğe yazılmaz; veritabanı gelince gerçek mesaj okunur", db.user_message("MG999") == "Gerçek mesaj.")
finally:
    db.one = real_one
    db._MESSAGES.clear()

# ---------- TCMB düğmesi: süre bütçesi ----------
slept, timeouts = [], []


class DeadClient:
    """TCMB'ye hiç ulaşılamıyormuş gibi: her istekte verilen bekleme süresi kadar 'bekleyip' zaman aşımı verir."""

    def __init__(self, transport=None, timeout=None):
        timeouts.append(timeout)
        self.t = timeout

    def __enter__(self):
        return self

    def __exit__(self, *a):
        return False

    def get(self, url):
        fake_clock[0] += self.t.read
        raise httpx.ConnectTimeout("ulaşılamadı")


fake_clock = [1000.0]
real_client, real_sleep, real_mono = transfer.httpx.Client, time.sleep, time.monotonic
try:
    transfer.httpx.Client = DeadClient
    time.sleep = lambda s: slept.append(s) or fake_clock.__setitem__(0, fake_clock[0] + s)
    time.monotonic = lambda: fake_clock[0]
    start = fake_clock[0]
    try:
        transfer.fetch_tcmb(attempts=3, timeout=15, pause=2, deadline=start + 12)
        ok = False
    except httpx.TransportError:
        ok = True
    used = fake_clock[0] - start
    check("TCMB yanıt vermese bile bütçe (12 sn) aşılmaz", ok and used <= 12, f"{used:.1f} sn, {timeouts}")
    check("her denemenin bekleme süresi kalan süreye göre kısalır", all(t.read <= 12 for t in timeouts), timeouts)

    timeouts.clear(); slept.clear(); fake_clock[0] = 1000.0
    try:
        transfer.fetch_tcmb(attempts=3, timeout=15, pause=2)
    except httpx.TransportError:
        pass
    check("otomatik çekimde (bütçesiz) eski davranış: 3 deneme, 15 sn", len(timeouts) == 3 and timeouts[0].read == 15
          and slept == [2, 4], (timeouts, slept))

    # Bülten hemen gelir ama bütçenin neredeyse tamamı harcanmışsa ECB atlanır ve kullanıcıya söylenir.
    real = (transfer.fetch_tcmb, fx_auto.bulletin_date, fx_auto.latest_tcmb_date, transfer.import_tcmb, db.one, fx_auto.fetch_ecb)
    import datetime as dt
    ecb_called = []
    try:
        transfer.fetch_tcmb = lambda **k: fake_clock.__setitem__(0, k["deadline"] - 1) or b"<xml/>"
        fx_auto.bulletin_date = lambda c: dt.date(2026, 12, 19)
        fx_auto.latest_tcmb_date = lambda: dt.date(2026, 12, 18)
        transfer.import_tcmb = lambda content, name, actor: 7
        db.one = lambda sql, params=None, actor=None: {"ok_rows": 22, "error_rows": 0}
        fx_auto.fetch_ecb = lambda *a, **k: ecb_called.append(1)
        msg = fx_auto.fetch_and_import(5, budget=fx_auto.MANUAL_BUDGET)
        check("süre azaldıysa ECB atlanır, TCMB sonucu yine bildirilir",
              "bülteni yüklendi" in msg and "bir sonraki otomatik çekimde" in msg and not ecb_called, msg)
    finally:
        (transfer.fetch_tcmb, fx_auto.bulletin_date, fx_auto.latest_tcmb_date, transfer.import_tcmb, db.one,
         fx_auto.fetch_ecb) = real
finally:
    transfer.httpx.Client, time.sleep, time.monotonic = real_client, real_sleep, real_mono

print(f"\n{sum(results)}/{len(results)} kontrol geçti")
sys.exit(0 if all(results) else 1)
