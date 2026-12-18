"""TCMB kurlarının otomatik çekilmesi (services/fx_auto.py) için birim testi.

Veritabanı ve TCMB taklit edilir; ağ veya sunucu gerekmez.
Kullanım:  python tests/test_fx_auto.py
"""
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
check("Cumartesi → Cuma bülteni", e(at(2026, 12, 19, 12, 0)) == dt.date(2026, 12, 18))
check("Pazar → Cuma bülteni", e(at(2026, 12, 20, 20, 0)) == dt.date(2026, 12, 18))
check("Pazartesi 09:00 → Cuma bülteni", e(at(2026, 12, 21, 9, 0)) == dt.date(2026, 12, 18))
check("UTC saati İstanbul'a çevrilir (13:00 UTC = 16:00 TR)",
      e(dt.datetime(2026, 12, 18, 13, 0, tzinfo=dt.timezone.utc)) == dt.date(2026, 12, 18))

# --- Bülten tarihinin okunması ---
check("XML'den tarih okunur", fx_auto.bulletin_date(b'<Tarih_Date Tarih="17.12.2026" Date="12/17/2026">') == dt.date(2026, 12, 17))
check("tarihsiz yanıt → None", fx_auto.bulletin_date(b"<html>bakim</html>") is None)

# --- Ne zaman çekilir? (veritabanı ve ağ taklit) ---
calls, errors, ecb_calls = [], [], []
fx_auto.db.log_error = lambda *a, **k: errors.append(a)
fx_auto.fetch_and_import = lambda: calls.append(1) or "ok"
fx_auto._ecb_tick = lambda: ecb_calls.append(1)
fx_auto.settings.fx_auto_fetch = True


def run(have, now):
    fx_auto._last_attempt = fx_auto._last_ecb_check = 0.0
    fx_auto.latest_tcmb_date = lambda: have
    calls.clear()
    fx_auto.maybe_fetch(now)
    return len(calls)


check("güncel bülten varsa çekmez", run(dt.date(2026, 12, 18), at(2026, 12, 18, 16, 0)) == 0)
check("bugünkü bülten eksikse (16:00) çeker", run(dt.date(2026, 12, 17), at(2026, 12, 18, 16, 0)) == 1)
check("15:45'ten önce dünkü yeterli", run(dt.date(2026, 12, 17), at(2026, 12, 18, 15, 0)) == 0)
check("hiç kur yoksa çeker", run(None, at(2026, 12, 19, 12, 0)) == 1)

ecb_calls.clear()
run(dt.date(2026, 12, 18), at(2026, 12, 18, 16, 0))
fx_auto.maybe_fetch(at(2026, 12, 18, 16, 1))
check("TCMB güncelken ECB tamamlayıcısı kontrol edilir, saatte en fazla bir kez", len(ecb_calls) == 1, len(ecb_calls))
ecb_calls.clear()
run(dt.date(2026, 12, 17), at(2026, 12, 18, 16, 0))
check("TCMB eskiyse ECB ayrıca çağrılmaz (TCMB çekimi içinde yapılır)", len(ecb_calls) == 0, len(ecb_calls))

fx_auto._last_attempt = fx_auto._last_ecb_check = 0.0
fx_auto.latest_tcmb_date = lambda: dt.date(2026, 12, 17)
calls.clear()
fx_auto.maybe_fetch(at(2026, 12, 18, 16, 0))
fx_auto.maybe_fetch(at(2026, 12, 18, 16, 1))
check("tekrar deneme bekleme süresi içinde yeniden çekmez", len(calls) == 1, len(calls))


def boom():
    raise ConnectionError("TCMB yanıt vermedi")


fx_auto.fetch_and_import = boom
fx_auto._last_attempt = 0.0
errors.clear()
fx_auto.maybe_fetch(at(2026, 12, 18, 16, 0))
check("hata günlüğe ALERT olarak yazılır, çalışan çökmez", errors and errors[0][0] == "MG007", errors)

fx_auto.settings.fx_auto_fetch = False
fx_auto.fetch_and_import = lambda: calls.append(1) or "ok"
check("FX_AUTO_FETCH=0 iken hiç çekmez", run(None, at(2026, 12, 18, 16, 0)) == 0)

print(f"\n{sum(results)}/{len(results)} kontrol geçti")
sys.exit(0 if all(results) else 1)
