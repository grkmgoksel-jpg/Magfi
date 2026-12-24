"""Telegram ile giriş birden çok süreçte (FR-63, NFR-09).

Docker kurulumu iki işçi süreciyle açılır ve bot yalnız lider süreçte çalışır (guard.run_as_leader). Giriş sayfasını
hangi süreç üretirse üretsin, onayı lider alsa bile giriş tamamlanmalıdır.

Test aynı veritabanına bağlı iki ayrı sunucu süreci başlatır; yük dağıtımının şansına kalmamak için ikisi ayrı
porttadır. Telegram taklit edilir: gerçek bot anahtarı ve internet gerekmez. Veritabanı kurulu olmalı, aynı
veritabanını kullanan başka bir sunucu çalışmamalıdır (lider o olur, onay bu teste ulaşmaz).
Kullanım:  python tests/test_telegram_workers.py
"""
import http.server
import json
import os
import pathlib
import re
import secrets
import socket
import subprocess
import sys
import tempfile
import threading
import time

ROOT = pathlib.Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT))

if __name__ != "__main__":
    # Sunucu süreçleri bu dosyayı uygulama modülü olarak yükler: tek fark, bot sahte Telegram'a bağlanır.
    from app import notify, telegram_bot
    telegram_bot.API = os.environ["SAHTE_TELEGRAM"] + "/bot{token}/{method}"
    notify.worker = lambda stop: None   # bildirim işçisi gerçek Telegram adresine istek atmasın
    from app.main import app  # noqa: F401


class FakeTelegram(http.server.BaseHTTPRequestHandler):
    updates, replies, polled = [], [], threading.Event()

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers.get("Content-Length", 0))) or "{}")
        result = True
        if self.path.endswith("/getUpdates"):
            self.polled.set()
            offset = body.get("offset") or 0
            result = [u for u in list(self.updates) if u["update_id"] >= offset]
            if not result:
                time.sleep(0.2)
        elif self.path.endswith("/sendMessage"):
            self.replies.append(body["text"])
        data = json.dumps({"ok": True, "result": result}).encode()
        self.send_response(200)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def log_message(self, *args):
        pass


def wait_for(cond, seconds):
    end = time.monotonic() + seconds
    while time.monotonic() < end:
        value = cond()
        if value:
            return value
        time.sleep(0.1)
    return None


def free_port():
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


def main():
    for s in (sys.stdout, sys.stderr):   # Windows konsolu cp1254 olabilir
        if hasattr(s, "reconfigure"):
            s.reconfigure(encoding="utf-8", errors="replace")
    import httpx

    from app import db

    results = []

    def check(name, cond, info=""):
        results.append(bool(cond))
        print(f"  {'OK  ' if cond else 'HATA'}  {name}" + (f"  [{info}]" if info and not cond else ""))

    fake = http.server.ThreadingHTTPServer(("127.0.0.1", 0), FakeTelegram)
    threading.Thread(target=fake.serve_forever, daemon=True).start()

    # Telegram'a bağlı bir hesap (bağlama adımının kendisi başka testlerde)
    db.pool.open()
    tg_id, name = str(secrets.randbelow(10**9) + 10**9), "tg_" + secrets.token_hex(5)

    def linked_account(cur):
        acc = cur.execute("SELECT fn_register_user('ADVERTISER', %s, 'demo1234', 'Telegram giriş testi', 'TR', 'B2B', NULL) AS id",
                          (name,)).fetchone()["id"]
        cur.execute("INSERT INTO auth_identity (crm_account_id, provider, provider_user_id) VALUES (%s, 'TELEGRAM', %s)", (acc, tg_id))
    db.run("test_setup", linked_account)

    def press_start(token, user_id):
        """Kullanıcı bottaki Başlat düğmesine basar; botun yanıtını döndürür."""
        before = len(FakeTelegram.replies)
        FakeTelegram.updates.append({"update_id": len(FakeTelegram.updates) + 1, "message": {
            "message_id": 1, "text": f"/start login_{token}", "from": {"id": int(user_id)},
            "chat": {"id": int(user_id), "type": "private"}}})
        wait_for(lambda: len(FakeTelegram.replies) > before, 10)
        return FakeTelegram.replies[-1] if len(FakeTelegram.replies) > before else "(yanıt yok)"

    env = {**os.environ, "SAHTE_TELEGRAM": f"http://127.0.0.1:{fake.server_port}", "TELEGRAM_BOT_TOKEN": "1:sahte",
           "TELEGRAM_BOT_USERNAME": "sahte_bot", "FX_AUTO_FETCH": "0", "PYTHONIOENCODING": "utf-8"}
    ports, procs = [free_port(), free_port()], []
    logs = tempfile.TemporaryFile()
    try:
        for port in ports:
            procs.append(subprocess.Popen([sys.executable, "-m", "uvicorn", "test_telegram_workers:app", "--app-dir", "tests",
                                           "--port", str(port)], cwd=ROOT, env=env, stdout=logs, stderr=logs))

        def up(port):
            try:
                return httpx.get(f"http://127.0.0.1:{port}/saglik", timeout=2).status_code == 200
            except httpx.HTTPError:
                return False
        check("iki sunucu süreci açıldı", all(wait_for(lambda p=p: up(p), 40) for p in ports))
        check("bot tek bir lider süreçte çalışıyor", FakeTelegram.polled.wait(20), "başka bir sunucu lider olabilir")

        def login_page(client):
            page = client.get("/giris/telegram").text
            return re.search(r"start=login_([\w-]+)", page)[1]

        for i, port in enumerate(ports, 1):
            with httpx.Client(base_url=f"http://127.0.0.1:{port}", timeout=10) as c:
                tok = login_page(c)
                r = c.get(f"/giris/telegram/durum/{tok}")
                check(f"süreç {i}: onaydan önce giriş yapılmaz", "bekleniyor" in r.text and not r.cookies, r.text)
                answer = press_start(tok, tg_id)
                r = c.get(f"/giris/telegram/durum/{tok}")
                check(f"süreç {i}: Telegram onayından sonra giriş tamamlanır",
                      r.headers.get("HX-Redirect") == "/reklamveren" and c.get("/reklamveren").status_code == 200,
                      f"bot: {answer} | sayfa: {r.text}")
                r = httpx.get(f"http://127.0.0.1:{port}/giris/telegram/durum/{tok}")
                check(f"süreç {i}: aynı anahtar ikinci kez giriş yaptırmaz", "HX-Redirect" not in r.headers and not r.cookies)

        # Yük dağıtımı: sayfa bir süreçten, durum sorgusu diğerinden gelebilir
        a, b = (f"http://127.0.0.1:{p}" for p in ports)
        with httpx.Client(base_url=a, timeout=10) as c:
            tok = login_page(c)
        press_start(tok, tg_id)
        r = httpx.get(f"{b}/giris/telegram/durum/{tok}")
        check("sayfa bir süreçten, durum sorgusu diğerinden gelince de giriş tamamlanır", "HX-Redirect" in r.headers, r.text)

        with httpx.Client(base_url=b, timeout=10) as c:
            tok = login_page(c)
            answer = press_start(tok, "999")
            r = c.get(f"/giris/telegram/durum/{tok}")
            check("bağlı olmayan Telegram hesabı giriş yaptırmaz", "bağlı değil" in answer and "HX-Redirect" not in r.headers, answer)
    finally:
        for p in procs:
            p.terminate()
        for p in procs:
            p.wait(15)
        fake.shutdown()
        db.pool.close()
    if not all(results):
        logs.seek(0)
        print(logs.read().decode("utf-8", errors="replace")[-3000:])
    print(f"\n{sum(results)}/{len(results)} kontrol geçti")
    sys.exit(0 if all(results) else 1)


if __name__ == "__main__":
    main()
