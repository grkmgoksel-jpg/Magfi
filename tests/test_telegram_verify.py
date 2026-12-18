"""Topluluk sahipliği doğrulaması (telegram_bot.verify_chat_admin) için birim testi.

Telegram API'si taklit edilir; bot, ağ veya veritabanı gerekmez.
Kullanım:  python tests/test_telegram_verify.py
"""
import pathlib
import sys

import httpx

# Windows konsolu/borusu varsayılan olarak cp1252/cp1254 kullanır; '→' gibi karakterler çökme yaratmasın.
for _s in (sys.stdout, sys.stderr):
    if hasattr(_s, "reconfigure"):
        _s.reconfigure(encoding="utf-8", errors="replace")

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent.parent))
from app import telegram_bot as tb  # noqa: E402

CHAT = {"id": -100123, "type": "supergroup", "title": "Gerçek Grup Adı"}


def fake_api(chat=CHAT, member_status="administrator", bot_in_chat=True):
    def _call(method, **params):
        if not bot_in_chat:
            req = httpx.Request("POST", "https://api.telegram.org")
            raise httpx.HTTPStatusError("400 chat not found", request=req, response=httpx.Response(400, request=req))
        if method == "getChat":
            return {"ok": True, "result": chat}
        if method == "getChatMember":
            return {"ok": True, "result": {"status": member_status}}
        raise AssertionError(method)
    return _call


results = []


def case(name, api, expect_ok, expect_text=""):
    tb._call = api
    try:
        title = tb.verify_chat_admin(-100123, "555")
        ok, info = True, title
    except tb.ChatCheckError as e:
        ok, info = False, str(e)
    passed = ok == expect_ok and expect_text in info
    results.append(passed)
    print(("  OK  " if passed else "  HATA") + f"  {name}" + ("" if passed else f"  [{info}]"))


case("kurucu kabul edilir, gerçek grup adı döner", fake_api(member_status="creator"), True, "Gerçek Grup Adı")
case("yönetici kabul edilir", fake_api(member_status="administrator"), True)
case("sıradan üye reddedilir", fake_api(member_status="member"), False, "kurucusu veya yöneticisi değilsiniz")
case("gruptan çıkmış kullanıcı reddedilir", fake_api(member_status="left"), False, "yöneticisi değilsiniz")
case("bot grupta değilse reddedilir", fake_api(bot_in_chat=False), False, "botunu")
case("kişisel sohbet reddedilir", fake_api(chat={"id": 1, "type": "private"}), False, "kişisel sohbet")

print(f"\n{sum(results)}/{len(results)} kontrol geçti")
sys.exit(0 if all(results) else 1)
