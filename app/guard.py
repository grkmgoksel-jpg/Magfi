"""Yük altında dayanıklılık: çok kullanıcı geldiğinde sunucu çökmesin, kontrollü yavaşlasın.

1. InflightLimiter: aynı anda işlenen istek sayısını sınırlar (MAX_INFLIGHT). Fazlası en fazla QUEUE_WAIT saniye
   sırada bekler; yer açılmazsa 503 + Retry-After ile "çok yoğunuz" sayfası döner. Böylece kuyruk sonsuz büyüyüp
   herkesi 20+ saniye bekletmez, bağlantılar reddedilmez; yük kalkınca sistem hemen normale döner.
2. Giriş denemesi sınırı: IP başına dakikada LOGIN_PER_MINUTE (şifre karşılaştırması pahalı bir işlemdir).
3. Liderlik: birden çok işçi süreci (uvicorn --workers) çalışırken arka plan işleri (bildirim, e-Fatura, kur,
   Telegram) yalnız bir süreçte çalışır. Lider, PostgreSQL danışma kilidini (pg_try_advisory_lock) tutan süreçtir;
   süreç kapanır ya da bağlantısı koparsa kilit kendiliğinden düşer ve başka bir süreç devralır.
"""
import asyncio
import collections
import logging
import threading
import time

import psycopg

from .config import settings

log = logging.getLogger("magfi.guard")

BUSY_HTML = """<!doctype html><html lang="tr"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width, initial-scale=1">
<meta http-equiv="refresh" content="{retry}"><title>Çok yoğunuz · Magfi</title>
<style>body{{font-family:system-ui,"Segoe UI",sans-serif;background:#F5F7FB;color:#0F172A;display:grid;place-items:center;min-height:100vh;margin:0}}
.box{{max-width:420px;padding:32px;background:#fff;border:1px solid #E5E7EB;border-radius:16px;text-align:center}}
@media (prefers-color-scheme:dark){{body{{background:#0B1120;color:#E2E8F0}}.box{{background:#111827;border-color:#1F2937}}}}</style></head>
<body><div class="box"><h2>Şu an çok yoğunuz</h2><p>İsteğiniz güvenle geri çevrildi; hiçbir işlem yarım kalmadı.
Sayfa {retry} saniye içinde kendiliğinden yenilenecek.</p></div></body></html>"""


async def _send_busy(send, retry=3, status=503):
    body = BUSY_HTML.format(retry=retry).encode("utf-8")
    await send({"type": "http.response.start", "status": status,
                "headers": [(b"content-type", b"text/html; charset=utf-8"), (b"retry-after", str(retry).encode()),
                            (b"content-length", str(len(body)).encode()), (b"cache-control", b"no-store")]})
    await send({"type": "http.response.body", "body": body})


class InflightLimiter:
    """Saf ASGI ara katmanı. Statik dosyalar ve sağlık kontrolü sınırın dışındadır (ucuzdur, hep yanıt vermeli)."""

    def __init__(self, app, limit=None, wait=None):
        self.app = app
        self.limit = limit or settings.max_inflight
        self.wait = settings.queue_wait if wait is None else wait
        self._sem = None  # olay döngüsü başladıktan sonra oluşturulur
        self.rejected = 0
        self._logins = collections.defaultdict(collections.deque)

    def _login_allowed(self, ip):
        q, now = self._logins[ip], time.monotonic()
        while q and now - q[0] > 60:
            q.popleft()
        if len(q) >= settings.login_per_minute:
            return False
        q.append(now)
        if len(self._logins) > 10000:  # bellek sınırı: eski IP'leri unut
            self._logins = collections.defaultdict(collections.deque, {ip: q})
        return True

    async def __call__(self, scope, receive, send):
        path = scope.get("path", "")
        if scope["type"] != "http" or path.startswith("/static") or path == "/saglik":
            return await self.app(scope, receive, send)
        if path == "/giris" and scope.get("method") == "POST":
            ip = (scope.get("client") or ("?",))[0]
            if not self._login_allowed(ip):
                return await _send_busy(send, retry=60, status=429)
        if self._sem is None:
            self._sem = asyncio.Semaphore(self.limit)
        try:
            await asyncio.wait_for(self._sem.acquire(), timeout=self.wait)
        except asyncio.TimeoutError:
            self.rejected += 1
            if self.rejected % 100 == 1:
                log.warning("yoğunluk: istek geri çevrildi (toplam %s, sınır %s)", self.rejected, self.limit)
            return await _send_busy(send)
        try:
            await self.app(scope, receive, send)
        finally:
            self._sem.release()


# ---------- Liderlik: arka plan işleri tek süreçte ----------
LEADER_LOCK = 0x6D61676669  # "magfi"


def run_as_leader(stop: threading.Event, start_jobs):
    """Danışma kilidini almaya çalışır; alınca start_jobs(job_stop) çağrılır. Kilit bağlantısı koparsa işler durur
    ve kilit yeniden aranır. Tek süreçte çalışan kurulumda ilk denemede lider olunur."""
    while not stop.is_set():
        job_stop = threading.Event()
        try:
            with psycopg.connect(settings.app_dsn, autocommit=True) as conn:
                got = conn.execute("SELECT pg_try_advisory_lock(%s)", (LEADER_LOCK,)).fetchone()[0]
                if not got:
                    stop.wait(15)
                    continue
                log.info("bu süreç lider: arka plan işleri burada çalışıyor")
                start_jobs(job_stop)
                while not stop.wait(10):
                    conn.execute("SELECT 1")  # bağlantı canlı mı? kopmuşsa istisna → liderlik bırakılır
        except Exception:  # noqa: BLE001
            log.exception("liderlik bağlantısı koptu; yeniden denenecek")
        finally:
            job_stop.set()
        stop.wait(5)
