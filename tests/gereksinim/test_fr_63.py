"""FR-63 [M] Telegram ile giriş

İmza sunucuda doğrulanır; imza tutmazsa ya da veri 24 saatten eskiyse giriş reddedilir; bir Telegram hesabı yalnız bir Magfi hesabına bağlanır.

Kullanım:  python tests/gereksinim/test_fr_63.py
"""
import hashlib
import hmac
import time

from ortak import key, main, settings, test
from app import auth  # noqa: E402
from app.config import settings  # noqa: E402


TOKEN = "123456789:TEST-sahte-bot-anahtari"


def signed(age=60, token=TOKEN):
    data = {"id": "424242", "first_name": "Deneme", "auth_date": str(int(time.time()) - age)}
    text = "\n".join(f"{k}={data[k]}" for k in sorted(data))
    return {**data, "hash": hmac.new(hashlib.sha256(token.encode()).digest(), text.encode(), hashlib.sha256).hexdigest()}


@test("S29: geçerli veri girer; değiştirilmiş, başka botla imzalı ve 24 saatten eski veri reddedilir")
def _():
    original, settings.telegram_bot_token = settings.telegram_bot_token, TOKEN
    try:
        assert auth.verify_telegram_login(signed()) and auth.verify_telegram_login(signed(age=86000))
        for bad in ({**signed(), "id": "1"}, signed(token="987:baska"), signed(age=86401 + 60), {"id": "1"}):
            assert not auth.verify_telegram_login(bad), bad
    finally:
        settings.telegram_bot_token = original


@test("bir Telegram hesabı ikinci Magfi hesabına bağlanamaz (23505)")
def _(db):
    sql = "INSERT INTO auth_identity (crm_account_id, provider, provider_user_id) VALUES (%s, 'TELEGRAM', %s)"
    tg = key()
    db.run(sql, db.advertiser(), tg)
    db.fails("23505", sql, db.advertiser(), tg)


if __name__ == "__main__":
    main("FR-63")
