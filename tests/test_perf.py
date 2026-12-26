"""Performans ayarlarının birim testleri (sunucu ve veritabanı gerekmez).

Kullanım:  python tests/test_perf.py

Denetlenenler:
- Statik dosyalar sürüm damgalı adreslerle verilir ve buna göre önbelleğe alınır; sayfa ve CSS gzip ile sıkıştırılır.
- Kullanıcısız veritabanı okumaları her transaction başında ayar sorgusu atmaz; anahtarlar bağlantı başına bir kez yazılır.
- Hata mesajları önbellekten gelir; veritabanına ulaşılamadığında genel mesaj önbelleğe yazılmaz.
- Kullanıcısız okumalar autocommit çalışır (BEGIN/COMMIT yok); özet sayfası mutabakatı 30 sn önbellekte tutar.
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
cur = Cur()
db._set_session(cur, 42, "Resmî Gazete 32000", serializable=True)
check("yazma işlemi tabloyu baştan sona taramaz; ayar, kullanıcı ve gerekçe tek sorguda gider (NFR-03)",
      len(cur.sql) == 1 and all(f"'{k}'" in cur.sql[0][0] for k in ("enable_seqscan", "jit", "magfi.actor_id", "magfi.reason"))
      and cur.sql[0][1] == ("off", "off", "42", "Resmî Gazete 32000"), cur.sql)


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
      "audit_key" in conn.sql[0][0] and "data_key" in conn.sql[0][0] and "false" in conn.sql[0][0] and conn.committed, conn.sql)
check("anahtarlar ve plan kipi tek sorguda yazılır (ek gidiş-dönüş yok)",
      "plan_cache_mode" in conn.sql[0][0] and "force_generic_plan" in conn.sql[0][1], conn.sql[0])
check("havuz bu ayarlayıcıyı kullanır", db.pool._configure is db._configure)
check("sorgular ilk çalıştırmada hazırlanır, bağlantı başına yeterince hazır sorgu tutulur",
      conn.prepare_threshold == 0 and conn.prepared_max >= 200, (getattr(conn, "prepare_threshold", None), getattr(conn, "prepared_max", None)))
warm = [q for q, _ in conn.sql if q.startswith("EXPLAIN")]
check("bölümlü üç tablo bağlantı açılırken ısıtılır, veri okunmadan (EXPLAIN)",
      sorted(db.WARM_TABLES) == ["financial_transaction", "ledger_line", "tax_line"] and len(warm) == 3, warm)
# ctid gibi sistem sütunuyla ısıtma istatistikleri yüklemiyor (ölçüldü: ilk sorgu yine ~50 ms); gerçek sütun gerekir.
check("ısıtma gerçek, indeksli sütunla yapılır (ctid değil)",
      all("ctid" not in q and f"{c} = 0" in q for q, c in zip(warm, db.WARM_TABLES.values())), warm)
mig = (ROOT / "db/migrations/250_transaction_indexes.sql").read_text(encoding="utf-8")
check("ekranların süzdüğü sütunlarda indeks var (reklamveren, kampanya, sahip, topluluk)",
      all(f"financial_transaction ({c}, occurred_at)" in mig for c in ("advertiser_id", "campaign_id", "community_owner_id", "community_id")))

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

# ---------- Kullanıcısız okuma: autocommit, BEGIN/COMMIT yok ----------
class FakeCursor:
    description = [("x",)]

    def fetchall(self):
        return [{"x": 1}]


class FakeConn:
    def __init__(self):
        self.autocommit, self.seen = False, []

    def execute(self, sql, params=None):
        self.seen.append(self.autocommit)  # sorgu çalışırken autocommit açık mıydı?
        return FakeCursor()


class FakePoolConn:
    def __init__(self, conn):
        self.conn = conn

    def __enter__(self):
        held.append(1)
        return self.conn

    def __exit__(self, *a):
        held.pop()
        return False


held, conns, tx_calls = [], [], []
real_conn, real_tx = db.pool.connection, db.tx
try:
    db.pool.connection = lambda *a, **k: conns.append(FakeConn()) or FakePoolConn(conns[-1])

    class _Tx:
        def __enter__(self):
            tx_calls.append(1)
            return type("C", (), {"execute": lambda *a: None, "description": None, "fetchall": lambda *a: []})()

        def __exit__(self, *a):
            return False
    db.tx = lambda actor=None, serializable=False: _Tx()

    rows = db.query("SELECT 1")
    check("kullanıcısız okuma autocommit çalışır (BEGIN/COMMIT gidiş-dönüşü yok)", conns[0].seen == [True] and not tx_calls
          and rows == [{"x": 1}], (conns[0].seen, tx_calls))
    check("bağlantı havuza autocommit kapalı döner", conns[0].autocommit is False)
    check("bağlantı yalnız sorgu süresince tutulur", held == [])
    db.query("UPDATE x SET y=1", actor=7)
    check("kullanıcı adına sorgu transaction'da çalışır (denetim izi için kullanıcı yazılır)", tx_calls == [1] and len(conns) == 1)

    class Boom(FakeConn):
        def execute(self, sql, params=None):
            raise RuntimeError("sorgu hatası")
    db.pool.connection = lambda *a, **k: conns.append(Boom()) or FakePoolConn(conns[-1])
    try:
        db.query("SELECT bozuk")
    except RuntimeError:
        pass
    check("sorgu hata verse de bağlantı autocommit kapalı geri verilir", conns[-1].autocommit is False and held == [])
finally:
    db.pool.connection, db.tx = real_conn, real_tx

# ---------- Özet sayfasında mutabakat sayımı önbellekte ----------
from app.routes import finance  # noqa: E402
calls = []
real_live = finance._recon_live
try:
    finance._RECON_CACHE.update(at=0.0, value=None)
    finance._recon_live = lambda: calls.append(1) or {"wallet": 0}
    finance._recon_counts(cached=True); finance._recon_counts(cached=True)
    check("özet sayfası mutabakatı 30 sn içinde yeniden hesaplamaz", len(calls) == 1, calls)
    finance._recon_counts()
    check("mutabakat sayfası her zaman canlı hesaplar", len(calls) == 2, calls)
    finance._RECON_CACHE["at"] -= finance.RECON_CACHE_SECONDS + 1
    finance._recon_counts(cached=True)
    check("30 saniye sonra özet de yeniden hesaplanır", len(calls) == 3, calls)
finally:
    finance._recon_live = real_live
    finance._RECON_CACHE.update(at=0.0, value=None)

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
