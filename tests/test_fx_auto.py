"""TCMB kurlarının otomatik çekilmesi (services/fx_auto.py) için birim testi.

Veritabanı ve TCMB taklit edilir; ağ veya sunucu gerekmez.
Kullanım:  python tests/test_fx_auto.py
"""
import contextlib
import datetime as dt
import pathlib
import sys

# Windows konsolu/borusu varsayılan olarak cp1252/cp1254 kullanır; '→' gibi karakterler çökme yaratmasın.
for _s in (sys.stdout, sys.stderr):
    if hasattr(_s, "reconfigure"):
        _s.reconfigure(encoding="utf-8", errors="replace")

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent.parent))
from app.services import fx_auto  # noqa: E402

TZ = fx_auto.TZ
results = []


def check(name, cond, info=""):
    results.append(bool(cond))
    print(("  OK  " if cond else "  HATA") + f"  {name}" + ("" if cond else f"  [{info}]"))


def at(y, m, d, hh, mm):
    return dt.datetime(y, m, d, hh, mm, tzinfo=TZ)


# --- Beklenen bülten tarihi (18.12.2026 Cuma) ---
e = fx_auto.expected_bulletin_date
check("Cuma 10:00 → Perşembe bülteni", e(at(2026, 12, 18, 10, 0)) == dt.date(2026, 12, 17), e(at(2026, 12, 18, 10, 0)))
check("Cuma 16:00 → Cuma bülteni", e(at(2026, 12, 18, 16, 0)) == dt.date(2026, 12, 18))
check("TCMB 15:30'da yayımlar: 15:31'den itibaren bugünün bülteni beklenir",
      e(at(2026, 12, 18, 15, 30)) == dt.date(2026, 12, 17) and e(at(2026, 12, 18, 15, 31)) == dt.date(2026, 12, 18))
check("Cumartesi → Cuma bülteni", e(at(2026, 12, 19, 12, 0)) == dt.date(2026, 12, 18))
check("Pazar → Cuma bülteni", e(at(2026, 12, 20, 20, 0)) == dt.date(2026, 12, 18))
check("Pazartesi 09:00 → Cuma bülteni", e(at(2026, 12, 21, 9, 0)) == dt.date(2026, 12, 18))
check("UTC saati İstanbul'a çevrilir (13:00 UTC = 16:00 TR)",
      e(dt.datetime(2026, 12, 18, 13, 0, tzinfo=dt.timezone.utc)) == dt.date(2026, 12, 18))

# --- Piyasa kuru (Frankfurter API) ---
class Cur:
    """İlk execute okuma, sonrakiler INSERT."""
    def __init__(self, rows):
        self.rows, self.writes = rows, []

    def execute(self, sql, params=None):
        if "fn_fx_rate_store" in sql:
            self.writes.append(params)

    def fetchall(self):
        return self.rows


D, NOW = fx_auto.Decimal, at(2026, 12, 19, 18, 0)


def row(code, official=None, last=None, last_at=None):
    return {"code": code, "official": official and D(official), "last": last and D(last), "last_at": last_at}


def api(**rates):
    return lambda symbols: [{"date": "2026-12-19", "base": "USD", "quote": k, "rate": v} for k, v in rates.items()]


cur = Cur([row("KZT", "0.11"), row("USD", "51.2")])
n = fx_auto.import_market(cur, api(TRY=51.5, KZT=500), NOW)
check("piyasa kuru X/TRY'ye çevrilir", n == 2 and [w[:2] for w in cur.writes] == [("KZT", D("0.103")), ("USD", D("51.5"))], cur.writes)
check("%5'ten fazla sapan piyasa kuru incelemeye düşer", [w[3] for w in cur.writes] == ["MANUAL_REVIEW", "ACCEPTED"], cur.writes)
cur = Cur([row("USD", "51.2", "51.5", at(2026, 12, 19, 17, 0))])
check("değişmeyen kur yeniden yazılmaz", fx_auto.import_market(cur, api(TRY=51.5), NOW) == 0)
check("değişmeyen kur 6 saat sonra tazelenir", fx_auto.import_market(cur, api(TRY=51.5), at(2026, 12, 19, 23, 30)) == 1)
try:
    fx_auto.import_market(cur, api(TRY=51.5), at(2026, 12, 29, 18, 0))
    check("kaynağın eski verisi kullanılmaz", False)
except ValueError:
    check("kaynağın eski verisi kullanılmaz", True)

# --- Bülten tarihinin okunması ---
check("XML'den tarih okunur", fx_auto.bulletin_date(b'<Tarih_Date Tarih="17.12.2026" Date="12/17/2026">') == dt.date(2026, 12, 17))
check("tarihsiz yanıt → None", fx_auto.bulletin_date(b"<html>bakim</html>") is None)

calls, errors, ecb_calls = [], [], []
fx_auto.db.log_error = lambda *a, **k: errors.append(a)

# --- "Kurları şimdi güncelle" düğmesi: bekleme süresine bakmadan bütün kaynaklar doğrudan çekilir ---
real = fx_auto.update_market, fx_auto.fx_central.fetch_all, fx_auto.fetch_and_import, fx_auto.import_ecb, fx_auto.db.tx
asked = []


def source(name, result=None, error=None):
    def fetch(*args, **kwargs):
        asked.append(name)
        if error:
            raise error
        return result
    return fetch


def press(market=None, central=None, tcmb="18.12.2026 bülteni zaten yüklü", tcmb_error=None, ecb_error=None):
    asked.clear()
    errors.clear()
    fx_auto.update_market = source("PIYASA", 0, market)
    fx_auto.fx_central.fetch_all = source("MERKEZ", central or {"BCB_PTAX": 0, "BNR": 0, "NBK": 0})
    fx_auto.fetch_and_import = source("TCMB", tcmb, tcmb_error)
    fx_auto.import_ecb = source("ECB", "", ecb_error)
    return fx_auto.refresh_all(5)


fx_auto.db.tx = lambda actor=None: contextlib.nullcontext(None)
fx_auto._last_attempt = fx_auto._last_market = fx_auto._last_ecb_check = fx_auto.time.monotonic()   # hepsi az önce soruldu
check("düğme bütün kaynakları yeniden sorar (TCMB, ECB, piyasa, merkez bankaları)",
      press() == ("18.12.2026 bülteni zaten yüklü", []) and sorted(asked) == ["ECB", "MERKEZ", "PIYASA", "TCMB"], asked)
check("yeni bültende ECB onunla birlikte gelir, ikinci kez sorulmaz",
      press(tcmb="21.12.2026 bülteni yüklendi: 21 kur, 0 hatalı satır")[1] == [] and "ECB" not in asked, asked)
check("ulaşılamayan kaynaklar adıyla bildirilir, diğerleri yine çekilir",
      press(market=ConnectionError("yok"), central={"BCB_PTAX": 3, "BNR": None, "NBK": 0}, ecb_error=ConnectionError("yok"))[1] == ["FRANKFURTER", "BNR", "ECB"]
      and [a[1] for a in errors] == ["market_fetch", "ecb_fetch"], errors)
try:
    press(tcmb_error=ConnectionError("TCMB yok"))
    check("TCMB'ye ulaşılamazsa hata bildirilir, diğer kaynaklar yine çekilir", False)
except ConnectionError:
    check("TCMB'ye ulaşılamazsa hata bildirilir, diğer kaynaklar yine çekilir", {"MERKEZ", "PIYASA"} <= set(asked), asked)
fx_auto.update_market, fx_auto.fx_central.fetch_all, fx_auto.fetch_and_import, fx_auto.import_ecb, fx_auto.db.tx = real
fx_auto._last_attempt = fx_auto._last_market = fx_auto._last_ecb_check = 0.0

# --- Ne zaman çekilir? (veritabanı ve ağ taklit) ---
fx_auto.fx_central.maybe_fetch = lambda: None   # merkez bankaları tests/test_live.py içinde
fx_auto.fetch_and_import = lambda: calls.append(1) or "ok"
fx_auto._ecb_tick = lambda: ecb_calls.append(1)
fx_auto.settings.fx_auto_fetch = True
market_calls = []
fx_auto.update_market = lambda actor=None: market_calls.append(1) or 0


def run(have, now):
    fx_auto._last_attempt = fx_auto._last_ecb_check = 0.0
    fx_auto.latest_tcmb_date = lambda: have
    calls.clear()
    fx_auto.maybe_fetch(now)
    return len(calls)


check("güncel bülten varsa çekmez", run(dt.date(2026, 12, 18), at(2026, 12, 18, 16, 0)) == 0)
check("bugünkü bülten eksikse (16:00) çeker", run(dt.date(2026, 12, 17), at(2026, 12, 18, 16, 0)) == 1)
check("15:30'dan önce dünkü yeterli", run(dt.date(2026, 12, 17), at(2026, 12, 18, 15, 0)) == 0)
check("hiç kur yoksa çeker", run(None, at(2026, 12, 19, 12, 0)) == 1)

ecb_calls.clear()
run(dt.date(2026, 12, 18), at(2026, 12, 18, 16, 0))
fx_auto.maybe_fetch(at(2026, 12, 18, 16, 1))
check("TCMB güncelken ECB tamamlayıcısı kontrol edilir, bekleme süresi içinde bir kez", len(ecb_calls) == 1, len(ecb_calls))
ecb_calls.clear()
run(dt.date(2026, 12, 17), at(2026, 12, 18, 16, 0))
check("TCMB eskiyse ECB ayrıca çağrılmaz (TCMB çekimi içinde yapılır)", len(ecb_calls) == 0, len(ecb_calls))

fx_auto._last_attempt = fx_auto._last_ecb_check = 0.0
fx_auto.latest_tcmb_date = lambda: dt.date(2026, 12, 17)
calls.clear()
fx_auto.maybe_fetch(at(2026, 12, 18, 16, 0))
fx_auto.maybe_fetch(at(2026, 12, 18, 16, 1))
check("tekrar deneme bekleme süresi içinde yeniden çekmez", len(calls) == 1, len(calls))


check("piyasa kuru bekleme süresi içinde bir kez çekilir", len(market_calls) == 1, len(market_calls))
fx_auto._last_attempt -= 16 * 60
fx_auto._last_market -= 16 * 60
fx_auto.maybe_fetch(at(2026, 12, 18, 16, 16))
check("15 dakika sonra TCMB ve piyasa kuru yeniden sorulur", len(calls) == 2 and len(market_calls) == 2, (len(calls), len(market_calls)))


def boom():
    raise ConnectionError("TCMB yanıt vermedi")


fx_auto.fetch_and_import = boom
fx_auto._last_attempt = 0.0
errors.clear()
fx_auto.maybe_fetch(at(2026, 12, 18, 16, 0))
check("hata günlüğe ALERT olarak yazılır, çalışan çökmez", errors and errors[0][0] == "MG007", errors)

def market_boom(actor=None):
    raise ConnectionError("API yanıt vermedi")


fx_auto.update_market, fx_auto.fetch_and_import = market_boom, lambda: calls.append(1) or "ok"
fx_auto._last_market = 0.0
check("piyasa API'si çökerse TCMB çekimi sürer", run(dt.date(2026, 12, 17), at(2026, 12, 18, 16, 0)) == 1)
fx_auto.settings.fx_auto_fetch = False
fx_auto.fetch_and_import = lambda: calls.append(1) or "ok"
check("FX_AUTO_FETCH=0 iken hiç çekmez", run(None, at(2026, 12, 18, 16, 0)) == 0)

print(f"\n{sum(results)}/{len(results)} kontrol geçti")
sys.exit(0 if all(results) else 1)
