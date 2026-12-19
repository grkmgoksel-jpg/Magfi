"""Telegram botu (long polling; alan adı gerekmez, localhost'ta çalışır).

Komutlar:
  /start <kod>  → Profil sayfasındaki bağlantı koduyla Telegram hesabını Magfi hesabına bağlar
  /bakiye       → Bağlı hesabın cüzdan bakiyeleri
  /yardim       → Komut listesi

Ayrıca:
  - Yeni teklif bildirimi "Kabul et / Reddet" düğmeleriyle gelir; düğmeye basınca teklif karara bağlanır
    (yalnız teklifin topluluğunun sahibi; yetki veritabanında fn_offer_decide ile denetlenir).
  - Bot yönetici olduğu kanal/grupta Magfi takip bağlantısı (/r/<kod>) içeren gönderiyi görünce teklif
    kendiliğinden "yayınlandı" olur ve gönderi doğrulanmış işaretlenir (fn_offer_seen_post).
"""
import re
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


TRACK_RE = re.compile(r"/r/([0-9a-f]{18})\b")


def tracking_tokens(msg) -> set:
    """Gönderideki Magfi takip kodları: düz metin, açıklama (caption) ve gizli bağlantılar (text_link)."""
    found = set()
    for field in ("text", "caption"):
        found.update(TRACK_RE.findall(msg.get(field) or ""))
    for ent in (msg.get("entities") or []) + (msg.get("caption_entities") or []):
        found.update(TRACK_RE.findall(ent.get("url") or ""))
    return found


def handle_post(msg):
    """Kanal/grup gönderisi: takip bağlantısı varsa ilgili teklif yayınlandı/doğrulandı olur."""
    chat = msg.get("chat", {})
    for token in tracking_tokens(msg):
        try:
            oid = db.run("offer_seen_post", lambda cur, t=token: cur.execute(
                "SELECT fn_offer_seen_post(%s, %s, %s, %s) AS o",
                (t, str(chat.get("id")), chat.get("username") or "", msg["message_id"])).fetchone()["o"],
                request_ref=token)
            if oid:
                log.info("takip bağlantılı gönderi görüldü: teklif %s, sohbet %s", oid, chat.get("id"))
        except db.AppError as e:
            log.warning("gönderi doğrulanamadı (%s): %s", token, e.message)


def _account_of(telegram_user_id):
    from . import notify
    row = db.one(f"""SELECT c.crm_account_id AS id, {notify.LANG_SQL} AS lang FROM auth_identity a
                       JOIN crm_account c ON c.crm_account_id = a.crm_account_id
                       LEFT JOIN jurisdiction j ON j.jurisdiction_id = c.country_id
                      WHERE a.provider='TELEGRAM' AND a.provider_user_id=%s AND a.is_active""", (str(telegram_user_id),))
    return row


def handle_callback(cq):
    """Bildirimdeki "Kabul et / Reddet" düğmesi. callback_data: offer:<id>:<1|0>."""
    from . import notify
    m = re.fullmatch(r"offer:(\d+):([01])", cq.get("data") or "")
    acc = _account_of(cq.get("from", {}).get("id"))
    lang = acc["lang"] if acc else "tr"
    if not m:
        answer = "?"
    elif not acc:
        answer = notify.localize("Bu Telegram hesabı bir Magfi hesabına bağlı değil.", lang)
    else:
        oid, accept = int(m[1]), m[2] == "1"
        try:
            db.run("offer_decide_telegram", lambda cur: cur.execute("SELECT fn_offer_decide(%s, %s, %s)", (oid, accept, acc["id"])),
                   acc["id"], str(oid))
            answer = notify.localize("✅ Teklif kabul edildi." if accept else "Teklif reddedildi.", lang)
            msg = cq.get("message") or {}
            if msg:
                try:  # düğmeleri kaldır: aynı teklif iki kez karara bağlanmasın
                    _call("editMessageReplyMarkup", chat_id=msg["chat"]["id"], message_id=msg["message_id"],
                          reply_markup={"inline_keyboard": []})
                except Exception:  # noqa: BLE001
                    log.warning("düğmeler kaldırılamadı")
        except db.AppError as e:
            answer = f"❌ {notify.localize(e.message, lang)}"
    try:
        _call("answerCallbackQuery", callback_query_id=cq["id"], text=answer[:200], show_alert=not answer.startswith("✅"))
    except Exception:  # noqa: BLE001
        log.exception("düğme yanıtı gönderilemedi")


def handle(msg):
    chat_id = msg["chat"]["id"]
    text = (msg.get("text") or "").strip()
    user = msg.get("from", {})
    if msg["chat"].get("type") != "private":
        # Grupta yalnız takip bağlantılarına bakılır; komut dışı mesajlara yanıt verip sohbeti kirletmeyiz.
        handle_post(msg)
        return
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


def dispatch(upd):
    """Tek bir Telegram güncellemesini ilgili işleyiciye yollar; birinin hatası diğerlerini durdurmaz."""
    try:
        if "message" in upd:
            handle(upd["message"])
        elif "channel_post" in upd or "edited_channel_post" in upd:
            handle_post(upd.get("channel_post") or upd["edited_channel_post"])
        elif "callback_query" in upd:
            handle_callback(upd["callback_query"])
    except Exception:  # noqa: BLE001
        log.exception("Telegram güncellemesi işlenemedi")


def poller(stop: threading.Event):
    offset = None
    while not stop.is_set():
        try:
            data = _call("getUpdates", timeout=25, offset=offset,
                         allowed_updates=["message", "channel_post", "edited_channel_post", "callback_query"])
            for upd in data.get("result", []):
                offset = upd["update_id"] + 1
                dispatch(upd)
        except Exception:  # noqa: BLE001
            log.exception("Telegram polling hatası")
            stop.wait(5)
