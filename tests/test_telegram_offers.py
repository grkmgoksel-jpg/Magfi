"""Telegram botunun teklif işleri: düğmeler, takip bağlantılı gönderiler (sunucu ve veritabanı gerekmez).

Kullanım:  python tests/test_telegram_offers.py

Gerçek veritabanıyla uçtan uca akış duman testindedir (bot simülasyonu); burada Telegram ve veritabanı taklit edilir.
"""
import logging
import pathlib
import sys

for _s in (sys.stdout, sys.stderr):
    if hasattr(_s, "reconfigure"):
        _s.reconfigure(encoding="utf-8", errors="replace")

ROOT = pathlib.Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT))
import httpx  # noqa: E402
from app import db, main, notify, telegram_api, telegram_bot  # noqa: E402
from app.config import settings  # noqa: E402

results = []


def check(name, cond, info=""):
    results.append(bool(cond))
    print(f"  {'OK  ' if cond else 'HATA'}  {name}" + (f"  [{info}]" if info and not cond else ""))


TOKEN, TOKEN2 = "a1b2c3d4e5f6a7b8c9", "0123456789abcdef01"

# ---------- Takip kodlarını bulma ----------
msg = {"text": f"Kış indirimi https://magfi.example/r/{TOKEN} hemen", "caption": None,
       "entities": [{"type": "text_link", "url": f"https://magfi.example/r/{TOKEN2}"}]}
check("metindeki ve gizli bağlantıdaki takip kodları bulunur", telegram_bot.tracking_tokens(msg) == {TOKEN, TOKEN2})
check("fotoğraf açıklamasındaki (caption) kod bulunur",
      telegram_bot.tracking_tokens({"caption": f"bak /r/{TOKEN}"}) == {TOKEN})
check("kısa, uzun veya büyük harfli kod sayılmaz",
      telegram_bot.tracking_tokens({"text": "/r/abc /r/" + "A" * 18 + " /r/" + "a" * 19}) == set())

# ---------- Gönderi işleme ----------
calls = []
real_run, real_one, real_call = db.run, db.one, telegram_bot._call


class Cur:
    def __init__(self, result):
        self.result, self.sql = result, None

    def execute(self, sql, params=None):
        calls.append((sql, params))
        return self

    def fetchone(self):
        return {"o": self.result, "ok": True}


def fake_run(result):
    return lambda routine, fn, actor=None, request_ref=None, **k: fn(Cur(result))


try:
    db.run = fake_run(7)
    telegram_bot.handle_post({"chat": {"id": -1001100000001, "type": "channel", "username": "teknohaber"},
                              "message_id": 42, "text": f"/r/{TOKEN}"})
    check("kanal gönderisi sohbet kimliği, kullanıcı adı ve mesaj no ile veritabanına sorulur",
          calls and "fn_offer_seen_post" in calls[0][0] and calls[0][1] == (TOKEN, "-1001100000001", "teknohaber", 42), calls)

    calls.clear()
    sent = []
    telegram_bot._call = lambda method, **p: sent.append((method, p)) or {"result": {}}
    telegram_bot.handle({"chat": {"id": -100555, "type": "supergroup"}, "from": {"id": 9}, "message_id": 3,
                         "text": f"merhaba /r/{TOKEN}"})
    check("grupta takip bağlantısı işlenir ama bot sohbete yanıt yazmaz", len(calls) == 1 and not sent, (calls, sent))
    calls.clear()
    telegram_bot.handle({"chat": {"id": -100555, "type": "supergroup"}, "from": {"id": 9}, "message_id": 4, "text": "selam"})
    check("gruptaki sıradan mesaja hiç yanıt verilmez", not calls and not sent)

    def boom(*a, **k):
        raise db.AppError("MG029", "Gönderi bağlantısı bu topluluğa ait değil")
    db.run = boom
    telegram_bot.handle_post({"chat": {"id": -1, "type": "channel"}, "message_id": 1, "text": f"/r/{TOKEN}"})
    check("doğrulanamayan gönderi botu durdurmaz", True)

    # ---------- Düğmeler ----------
    db.one = lambda sql, params=None, actor=None: {"id": 3, "lang": "en"}
    db.run = fake_run(None)
    calls.clear(); sent.clear()
    telegram_bot.handle_callback({"id": "cb1", "from": {"id": 99}, "data": "offer:15:1",
                                  "message": {"chat": {"id": 99}, "message_id": 8}})
    check("Kabul et düğmesi teklifi bağlı hesabın adına karara bağlar",
          calls and "fn_offer_decide" in calls[0][0] and calls[0][1] == (15, True, 3), calls)
    methods = [m for m, _ in sent]
    check("karardan sonra düğmeler kaldırılır ve kullanıcının dilinde yanıt verilir",
          methods == ["editMessageReplyMarkup", "answerCallbackQuery"] and sent[1][1]["text"] == "✅ Offer accepted.", sent)

    calls.clear(); sent.clear()
    telegram_bot.handle_callback({"id": "cb2", "from": {"id": 99}, "data": "offer:15:0", "message": {}})
    check("Reddet düğmesi accept=false gönderir", calls[0][1] == (15, False, 3), calls)

    db.run = boom
    sent.clear()
    telegram_bot.handle_callback({"id": "cb3", "from": {"id": 99}, "data": "offer:15:1", "message": {"chat": {"id": 1}, "message_id": 2}})
    check("karar verilemezse (ör. başkasının teklifi) uyarı gösterilir, düğmeler yerinde kalır",
          [m for m, _ in sent] == ["answerCallbackQuery"] and sent[0][1]["text"].startswith("❌") and sent[0][1]["show_alert"], sent)

    db.one = lambda sql, params=None, actor=None: None
    sent.clear(); calls.clear()
    telegram_bot.handle_callback({"id": "cb4", "from": {"id": 5}, "data": "offer:15:1"})
    check("bağlı olmayan Telegram hesabı karar veremez", not calls and "bağlı değil" in sent[0][1]["text"], sent)
    sent.clear()
    telegram_bot.handle_callback({"id": "cb5", "from": {"id": 5}, "data": "offer:x;DROP"})
    check("bozuk düğme verisi veritabanına gitmez", not calls and sent[0][0] == "answerCallbackQuery")

    # ---------- Giriş onayı düğmesi teklif düğmesiyle karışmaz ----------
    db.one = lambda sql, params=None, actor=None: {"id": 3, "lang": "en"}
    calls.clear(); sent.clear()

    class LoginCur(Cur):
        def fetchone(self):
            return {"s": "REJECTED"}
    db.run = lambda routine, fn, actor=None, request_ref=None, **k: fn(LoginCur(None))
    key = "ab" * 16
    telegram_bot.handle_callback({"id": "cb6", "from": {"id": 99}, "data": f"login:{key}:0",
                                  "message": {"chat": {"id": 99}, "message_id": 8}})
    check("giriş düğmesi teklif kararı vermez, kararı basanın Telegram kimliğiyle sorar",
          len(calls) == 1 and "fn_telegram_login_reject" in calls[0][0] and calls[0][1] == (key, "99"), calls)
    check("giriş kararından sonra düğmeler kalkar, yanıt kullanıcının dilinde",
          [m for m, _ in sent] == ["editMessageReplyMarkup", "answerCallbackQuery"] and sent[1][1]["text"] == "Sign-in rejected.", sent)
    check("cihaz adı yalnız tanınan adlardan oluşur", telegram_bot.client_label("Onayla'ya basın") is None
          and telegram_bot.client_label("Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) Version/18.0 Safari/604.1") == "Safari · iPhone"
          and telegram_bot.client_label("Mozilla/5.0 (Windows NT 10.0) Chrome/130.0 Safari/537.36 Edg/130.0") == "Edge · Windows")

    def crash(m):
        raise RuntimeError("beklenmedik")
    real_handle = telegram_bot.handle
    telegram_bot.handle = crash
    try:
        telegram_bot.dispatch({"message": {"chat": {"id": 1, "type": "private"}}})
        check("bir güncellemenin hatası bot döngüsünü düşürmez", True)
    finally:
        telegram_bot.handle = real_handle
finally:
    db.run, db.one, telegram_bot._call = real_run, real_one, real_call

# ---------- Bildirimde düğmeler ----------
b = notify.offer_buttons("OFFER_RECEIVED", "AD_OFFER", 15, "es")
check("yeni teklif bildirimi Kabul/Reddet düğmeleriyle, alıcının dilinde",
      b and [x["callback_data"] for x in b[0]] == ["offer:15:1", "offer:15:0"] and b[0][0]["text"] == "✅ Aceptar", b)
check("diğer bildirimlerde düğme yok", notify.offer_buttons("PAYOUT_RECEIVED", "AD_OFFER", 15, "tr") is None
      and notify.offer_buttons("OFFER_RECEIVED", None, None, "tr") is None)

posted = []
real_post, real_token = telegram_api.httpx.post, settings.telegram_bot_token


class Resp:
    def raise_for_status(self):
        pass


try:
    settings.telegram_bot_token = "test:token"
    telegram_api.httpx.post = lambda url, json=None, timeout=None: posted.append(json) or Resp()
    notify.send("TELEGRAM", "12345", "Yeni teklif", buttons=b)
    check("Telegram mesajı düğmeleri reply_markup olarak taşır", posted and posted[0]["reply_markup"] == {"inline_keyboard": b}, posted)
    notify.send("TELEGRAM", "12345", "Bilgi")
    check("düğmesiz mesajda reply_markup yok", "reply_markup" not in posted[1])
finally:
    telegram_api.httpx.post, settings.telegram_bot_token = real_post, real_token

# ---------- Bot anahtarı ne hata metnine ne sunucu günlüğüne geçer ----------
SECRET = "123456789:AAHdqTcvCH1vGWJxfSeofSAs0K5PALDsaw_x"
seen, records = [], []


class Grab(logging.Handler):
    def emit(self, record):
        records.append(self.format(record))


def answer(request):
    seen.append(str(request.url))
    return httpx.Response(403 if "sendMessage" in str(request.url) else 200, json={"ok": True, "result": []})


grab = Grab()
logging.getLogger().addHandler(grab)
errors = []
try:
    settings.telegram_bot_token = SECRET
    fake = httpx.Client(transport=httpx.MockTransport(answer))
    telegram_api.httpx.post = fake.post
    telegram_bot._call("getUpdates")
    for call in (lambda: notify.send("TELEGRAM", "1", "x"), lambda: telegram_bot._call("sendMessage", chat_id=1)):
        try:
            call()
        except httpx.HTTPStatusError as e:
            errors.append(str(e))
            logging.getLogger("magfi.test").exception("gönderilemedi")
finally:
    logging.getLogger().removeHandler(grab)
    telegram_api.httpx.post, settings.telegram_bot_token = real_post, real_token
check("istek gerçekten bot anahtarıyla gitti", len(seen) == 3 and all(SECRET in u for u in seen), len(seen))
check("Telegram hatası durum kodunu söyler, bot anahtarını içermez",
      len(errors) == 2 and all("403" in e and SECRET not in e for e in errors), errors)
check("sunucu günlüğünde (istek satırı ve hata izi) bot anahtarı yok",
      len(records) >= 2 and not any(SECRET in r for r in records), len(records))

# ---------- Tıklama sayımı: insan mı bot mu ----------
humans = ["Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) Safari/604.1",
          "Mozilla/5.0 (Windows NT 10.0; Win64; x64) Chrome/130.0 Safari/537.36"]
bots = ["TelegramBot (like TwitterBot)", "WhatsApp/2.24", "facebookexternalhit/1.1", "Slackbot-LinkExpanding 1.0",
        "curl/8.5", "python-httpx/0.28", "Googlebot/2.1"]
check("tarayıcı tıklaması sayılır", not any(main._NOT_HUMAN.search(u) for u in humans))
check("bağlantı önizleme botları ve betikler sayılmaz", all(main._NOT_HUMAN.search(u) for u in bots),
      [u for u in bots if not main._NOT_HUMAN.search(u)])

print(f"\n{sum(results)}/{len(results)} kontrol geçti")
sys.exit(0 if all(results) else 1)
