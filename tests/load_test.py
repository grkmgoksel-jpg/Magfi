"""Yük testi: çok sayıda eşzamanlı kullanıcı panelleri gezerken sunucu ayakta kalıyor mu?

Kullanım:  python tests/load_test.py [--users 200] [--seconds 20] [--url http://localhost:8000]

Her sanal kullanıcı demo hesaplarından birinin oturumuyla (reklamveren, topluluk, finans) özet, işlemler,
kampanya ve kur sayfalarını art arda açar; reklamverenler ayrıca ödeme önizlemesi (veritabanı fonksiyonu)
ister. Sonunda durum kodlarına göre dağılım, gecikme yüzdelikleri ve saniyedeki istek sayısı yazılır.

Başarı ölçütü: hiç 5xx / bağlantı hatası yok; yoğunlukta sunucu 503 + Retry-After ile "meşgul" diyebilir
(bu bir çökme değil, kontrollü geri çevirmedir) ama asla 500 vermez ve yük kalkınca hemen normale döner.
"""
import argparse
import asyncio
import collections
import random
import sys
import time

import httpx

for _s in (sys.stdout, sys.stderr):
    if hasattr(_s, "reconfigure"):
        _s.reconfigure(encoding="utf-8", errors="replace")

PAGES = {
    "reklamveren": ["/reklamveren", "/reklamveren/islemler", "/reklamveren/kampanyalar", "/reklamveren/kampanyalar/1",
                    "/reklamveren/islemler?tur=PAYOUT"],
    "topluluk": ["/topluluk", "/topluluk/faturalar", "/topluluk/cekim"],
    "finans": ["/finans", "/finans/kurlar", "/finans/mutabakat"],
}


async def login(base, user):
    async with httpx.AsyncClient(base_url=base, follow_redirects=False) as c:
        data = {"username": user, "password": "demo1234"}
        r = await c.post("/giris", data=data)
        if r.status_code == 429:   # az önce koşan başka test IP başına giriş sınırını doldurmuş olabilir; sunucunun istediği kadar beklenir
            wait = int(r.headers.get("retry-after", 60)) + 1
            print(f"giriş sınırı dolu, {wait} sn bekleniyor")
            await asyncio.sleep(wait)
            r = await c.post("/giris", data=data)
        if r.status_code != 303 or "magfi_session" not in "".join(r.headers.get_list("set-cookie")):
            sys.exit(f"{user} giriş yapamadı: {r.status_code}")
        return dict(c.cookies)


async def vuser(client, cookies, role, deadline, stats, seed):
    rnd = random.Random(seed)   # NFR-11: her kullanıcının sayfa sırası her çalıştırmada aynıdır
    pages = PAGES[role]
    while time.perf_counter() < deadline:
        t = time.perf_counter()
        try:
            if role == "reklamveren" and rnd.random() < 0.15:
                r = await client.post("/reklamveren/kampanyalar/1/onizleme", cookies=cookies,
                                      data={"community_id": "1", "amount": str(rnd.randint(10, 300))})
            else:
                r = await client.get(rnd.choice(pages), cookies=cookies)
            key = r.status_code
        except httpx.HTTPError as e:
            key = type(e).__name__
        stats["lat"].append(time.perf_counter() - t)
        stats["codes"][key] += 1
        await asyncio.sleep(rnd.uniform(0.05, 0.3))  # insan değil ama makine gibi de değil: kısa düşünme süresi


async def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--users", type=int, default=200)
    ap.add_argument("--seconds", type=int, default=20)
    ap.add_argument("--url", default="http://localhost:8000")
    a = ap.parse_args()

    sessions = {role: await login(a.url, role) for role in PAGES}
    stats = {"lat": [], "codes": collections.Counter()}
    # keepalive_expiry < sunucunun keep-alive süresi (uvicorn 5 sn): sunucunun kapattığı bağlantı yeniden kullanılmasın
    limits = httpx.Limits(max_connections=a.users, max_keepalive_connections=a.users, keepalive_expiry=2)
    async with httpx.AsyncClient(base_url=a.url, timeout=60, limits=limits, follow_redirects=False) as client:
        deadline = time.perf_counter() + a.seconds
        roles = list(PAGES)
        t0 = time.perf_counter()
        await asyncio.gather(*(vuser(client, sessions[roles[i % 3]], roles[i % 3], deadline, stats, i) for i in range(a.users)))
        took = time.perf_counter() - t0
        # Yük kalktıktan sonra sunucu hemen normal yanıt veriyor mu?
        after = await client.get("/reklamveren", cookies=sessions["reklamveren"])

    lat = sorted(stats["lat"]) or [0]
    n = len(stats["lat"])
    pct = lambda p: lat[min(len(lat) - 1, int(len(lat) * p))] * 1000  # noqa: E731
    print(f"{a.users} eşzamanlı kullanıcı, {took:.0f} sn, {n} istek, {n / took:.0f} istek/sn")
    print("durum kodları:", dict(stats["codes"]))
    print(f"gecikme  p50 {pct(.5):.0f} ms · p95 {pct(.95):.0f} ms · p99 {pct(.99):.0f} ms · en yavaş {lat[-1] * 1000:.0f} ms")
    crashes = sum(v for k, v in stats["codes"].items() if not isinstance(k, int) or k >= 500 and k != 503)
    print(f"yük sonrası ilk istek: {after.status_code}")
    print("SONUÇ:", "ÇÖKME YOK" if crashes == 0 and after.status_code == 200 else f"{crashes} HATALI YANIT")
    sys.exit(0 if crashes == 0 and after.status_code == 200 else 1)


asyncio.run(main())
