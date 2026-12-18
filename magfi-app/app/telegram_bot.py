"""Telegram botu (long polling; alan adı gerekmez, localhost'ta çalışır).

Komutlar:
  /start <kod>  → Profil sayfasındaki bağlantı koduyla Telegram hesabını Magfi hesabına bağlar
  /bakiye       → Bağlı hesabın cüzdan bakiyeleri
  /yardim       → Komut listesi
"""
import logging
import threading
import time

import httpx

from . import db
from .config import settings

log = logging.getLogger("magfi.telegram")
API = "https://api.telegram.org/bot{token}/{method}"
# Telegram ile giriş: tarayıcıdaki tek kullanımlık giriş anahtarları (tek sunucu için bellekte, 5 dk)
LOGIN_TOKENS = {}


def new_login_token():
    import secrets
    for k in [k for k, v in LOGIN_TOKENS.items() if time.time() - v["t"] > 300]:
        LOGIN_TOKENS.pop(k, None)
    tok = secrets.token_urlsafe(12).replace("-", "x").replace("_", "y")
    LOGIN_TOKENS[tok] = {"t": time.time(), "account": None}
    return tok


def _call(method, **params):
    r = httpx.post(API.format(token=settings.telegram_bot_token, method=method), json=params, timeout=40)
    r.raise_for_status()
    return r.json()


class ChatCheckError(Exception):
    """Topluluk sahipliği doğrulanamadı; mesaj kullanıcıya gösterilir."""


def verify_chat_admin(chat_id, telegram_user_id):
    """Telegram grubunun/kanalının gerçekten bu kullanıcıya ait olduğunu doğrular; sohbetin gerçek adını döndürür.

    Şartlar: bot sohbete eklenmiş olmalı (kanallarda yönetici olarak) ve kullanıcı sohbetin
    kurucusu ya da yöneticisi olmalı. Böylece kimse başkasının grubunu kendi topluluğu diye ekleyemez.
    """
    try:
        chat = _call("getChat", chat_id=chat_id)["result"]
    except httpx.HTTPStatusError:
        raise ChatCheckError(f"Bot bu sohbete erişemiyor. @{settings.telegram_bot_username} botunu grubunuza/kanalınıza "
                             "yönetici olarak ekleyip tekrar deneyin.") from None
    if chat.get("type") == "private":
        raise ChatCheckError("Bu bir kişisel sohbet; topluluk olarak yalnız grup veya kanal eklenebilir.")
    try:
        member = _call("getChatMember", chat_id=chat_id, user_id=int(telegram_user_id))["result"]
    except httpx.HTTPStatusError:
        raise ChatCheckError("Sohbetteki yetkiniz okunamadı. Botu yönetici yapıp tekrar deneyin.") from None
    if member.get("status") not in ("creator", "administrator"):
        raise ChatCheckError("Bu sohbetin kurucusu veya yöneticisi değilsiniz; yalnız kendi topluluğunuzu ekleyebilirsiniz.")
    return chat.get("title") or str(chat_id)


def reply(chat_id, text):
    try:
        _call("sendMessage", chat_id=chat_id, text=text)
    except Exception:  # noqa: BLE001
        log.exception("Telegram mesajı gönderilemedi")


def handle(msg):
    chat_id = msg["chat"]["id"]
    text = (msg.get("text") or "").strip()
    user = msg.get("from", {})
    if text.startswith("/start login_"):
        tok = text.split("login_", 1)[1].strip()
        entry = LOGIN_TOKENS.get(tok)
        row = db.one("SELECT crm_account_id, auth_identity_id FROM auth_identity WHERE provider='TELEGRAM' "
                     "AND provider_user_id=%s AND is_active", (str(user.get("id")),))
        if not entry or time.time() - entry["t"] > 300:
            reply(chat_id, "❌ Giriş bağlantısının süresi dolmuş. Tarayıcıda yeniden deneyin.")
        elif not row:
            db.log_error("MG013", "telegram_login", "bağlı hesap yok", request_ref=str(user.get("id")))
            reply(chat_id, "❌ Bu Telegram hesabı bir Magfi hesabına bağlı değil. Önce şifreyle girip Profil → Telegram'ı bağla adımını yapın.")
        else:
            entry["account"] = (row["crm_account_id"], row["auth_identity_id"])
            reply(chat_id, "✅ Giriş onaylandı. Tarayıcınıza dönebilirsiniz.")
        return
    if text.startswith("/start"):
        parts = text.split(maxsplit=1)
        if len(parts) < 2:
            reply(chat_id, "Merhaba! Hesabınızı bağlamak için Magfi'de Profil → Telegram'ı bağla adımını izleyin.")
            return
        try:
            acc = db.run("telegram_link", lambda cur: cur.execute(
                "SELECT fn_telegram_link_finish(%s, %s, %s, %s) AS acc",
                (parts[1], str(user.get("id")), user.get("username"), str(chat_id))).fetchone()["acc"],
                request_ref=str(user.get("id")))
            name = db.one("SELECT display_name FROM crm_account WHERE crm_account_id=%s", (acc,))["display_name"]
            reply(chat_id, f"✅ {name} hesabı bağlandı. /bakiye ile bakiyenizi görebilirsiniz.")
        except db.AppError as e:
            reply(chat_id, f"❌ {e.message}")
    elif text.startswith("/bakiye"):
        rows = db.query("""SELECT w.currency_code, w.available_balance, w.held_balance FROM auth_identity a
                             JOIN wallet w ON w.crm_account_id = a.crm_account_id
                            WHERE a.provider='TELEGRAM' AND a.provider_user_id=%s AND a.is_active ORDER BY 1""",
                        (str(user.get("id")),))
        if not rows:
            reply(chat_id, "Bu Telegram hesabı bir Magfi hesabına bağlı değil.")
        else:
            from app.web import money
            lines = [f"{money(r['available_balance'], r['currency_code'])} (blokeli {money(r['held_balance'])})" for r in rows]
            reply(chat_id, "💰 Bakiyeleriniz\n" + "\n".join(lines))
    else:
        reply(chat_id, "Komutlar: /bakiye – bakiyelerim, /start <kod> – hesabı bağla")


def poller(stop: threading.Event):
    offset = None
    while not stop.is_set():
        try:
            data = _call("getUpdates", timeout=25, offset=offset, allowed_updates=["message"])
            for upd in data.get("result", []):
                offset = upd["update_id"] + 1
                if "message" in upd:
                    handle(upd["message"])
        except Exception:  # noqa: BLE001
            log.exception("Telegram polling hatası")
            stop.wait(5)
