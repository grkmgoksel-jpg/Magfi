"""Yük koruması birim testleri (sunucu gerekmez; liderlik testi veritabanı varsa çalışır).

Kullanım:  python tests/test_guard.py
"""
import asyncio
import pathlib
import sys
import threading
import time

for _s in (sys.stdout, sys.stderr):
    if hasattr(_s, "reconfigure"):
        _s.reconfigure(encoding="utf-8", errors="replace")

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent.parent))
from app import guard  # noqa: E402
from app.config import settings  # noqa: E402

results = []


def check(name, cond, info=""):
    results.append(bool(cond))
    print(f"  {'OK  ' if cond else 'HATA'}  {name}" + (f"  [{info}]" if info and not cond else ""))


async def slow_app(scope, receive, send):
    await asyncio.sleep(0.3)
    await send({"type": "http.response.start", "status": 200, "headers": []})
    await send({"type": "http.response.body", "body": b"ok"})


async def call(app, path="/reklamveren", method="GET", ip="1.2.3.4"):
    out = {}

    async def send(msg):
        if msg["type"] == "http.response.start":
            out["status"] = msg["status"]
            out["headers"] = dict(msg["headers"])
        else:
            out["body"] = out.get("body", b"") + msg.get("body", b"")

    await app({"type": "http", "path": path, "method": method, "client": (ip, 1)}, None, send)
    return out


async def limiter_tests():
    app = guard.InflightLimiter(slow_app, limit=2, wait=0.1)
    res = await asyncio.gather(*(call(app) for _ in range(5)))
    codes = sorted(r["status"] for r in res)
    check("sınırın üstündeki istekler 503 alır (2 işlenir, 3 geri çevrilir)", codes == [200, 200, 503, 503, 503], codes)
    busy = next(r for r in res if r["status"] == 503)
    check("503 yanıtında Retry-After var", busy["headers"].get(b"retry-after") == b"3")
    check("503 sayfası Türkçe ve açıklayıcı", "çok yoğunuz".encode() in busy["body"].lower())
    res = await asyncio.gather(*(call(app, "/static/style.css") for _ in range(5)))
    check("statik dosyalar sınıra takılmaz", all(r["status"] == 200 for r in res))
    res = await asyncio.gather(*(call(app, "/saglik") for _ in range(5)))
    check("sağlık kontrolü sınıra takılmaz", all(r["status"] == 200 for r in res))
    r = await call(app)
    check("yük kalkınca hemen normal yanıt", r["status"] == 200)

    fast = guard.InflightLimiter(slow_app, limit=100, wait=1)
    n = settings.login_per_minute
    codes = [(await call(fast, "/giris", "POST", ip="9.9.9.9"))["status"] for _ in range(n + 2)]
    check(f"aynı IP'den dakikada {n} girişten fazlası 429", codes[:n] == [200] * n and codes[n:] == [429, 429], codes[-3:])
    r = await call(fast, "/giris", "POST", ip="8.8.8.8")
    check("başka IP etkilenmez", r["status"] == 200)


def leader_test():
    try:
        import psycopg
        psycopg.connect(settings.app_dsn, connect_timeout=2).close()
    except Exception:  # noqa: BLE001
        print("  ATLANDI  liderlik testi (veritabanı yok)")
        return
    started, stop = [], threading.Event()
    threads = [threading.Thread(target=guard.run_as_leader, args=(stop, lambda js, i=i: started.append(i)), daemon=True)
               for i in range(3)]
    # Çalışan bir sunucu varsa kilit onda olabilir; o durumda üç adayın hiçbiri lider olmamalı.
    import psycopg
    with psycopg.connect(settings.app_dsn, autocommit=True) as c:
        free = c.execute("SELECT pg_try_advisory_lock(%s)", (guard.LEADER_LOCK,)).fetchone()[0]
        if free:
            c.execute("SELECT pg_advisory_unlock(%s)", (guard.LEADER_LOCK,))
    for t in threads:
        t.start()
    time.sleep(3)
    stop.set()
    expected = 1 if free else 0
    check(f"üç süreç adayından yalnız {expected} tanesi lider olur", len(started) == expected, started)


asyncio.run(limiter_tests())
leader_test()
print(f"\n{sum(results)}/{len(results)} kontrol geçti")
sys.exit(0 if all(results) else 1)
