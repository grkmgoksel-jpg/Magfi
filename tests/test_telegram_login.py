"""Telegram ile giriş doğrulaması (auth.verify_telegram_login, FR-63) için birim testi — S29.

S29: geçerli, değiştirilmiş ve eski giriş verisi gönderilir; yalnız geçerli olan girer.
Telegram Login Widget verisi sahte bir bot anahtarıyla, Telegram'ın yaptığı gibi imzalanır:
HMAC-SHA256(data_check_string, SHA256(bot_token)). Ağ ve veritabanı gerekmez.
Kullanım:  python tests/test_telegram_login.py
"""
import hashlib
import hmac
import pathlib
import sys
import time

# Windows konsolu/borusu varsayılan olarak cp1252/cp1254 kullanır; '→' gibi karakterler çökme yaratmasın.
for _s in (sys.stdout, sys.stderr):
    if hasattr(_s, "reconfigure"):
        _s.reconfigure(encoding="utf-8", errors="replace")

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent.parent))
from app import auth  # noqa: E402
from app.config import settings  # noqa: E402

TOKEN = "123456789:TEST-sahte-bot-anahtari"
settings.telegram_bot_token = TOKEN
results = []


def check(name, cond, info=""):
    results.append(bool(cond))
    print(f"  {'OK  ' if cond else 'HATA'}  {name}" + (f"  [{info}]" if info and not cond else ""))


def signed(age_seconds=60, token=TOKEN, **fields):
    """Telegram'ın göndereceği biçimde imzalı giriş verisi."""
    data = {"id": "424242", "first_name": "Deneme", "username": "deneme_kullanici",
            "auth_date": str(int(time.time()) - age_seconds), **fields}
    check_string = "\n".join(f"{k}={data[k]}" for k in sorted(data))
    secret = hashlib.sha256(token.encode()).digest()
    data["hash"] = hmac.new(secret, check_string.encode(), hashlib.sha256).hexdigest()
    return data


# S29 (a): geçerli giriş verisi kabul edilir
check("S29 geçerli imza ve taze auth_date kabul edilir", auth.verify_telegram_login(signed()))

# S29 (b): değiştirilmiş veri reddedilir
d = signed()
d["hash"] = ("0" if d["hash"][0] != "0" else "1") + d["hash"][1:]
check("S29 kurcalanmış hash reddedilir", not auth.verify_telegram_login(d))
d = signed()
d["id"] = "999999"                      # imza aynı kalır, kimlik değiştirilir: başka hesaba girme denemesi
check("S29 imzadan sonra değiştirilen kimlik reddedilir", not auth.verify_telegram_login(d))
check("S29 başka bot anahtarıyla imzalanan veri reddedilir",
      not auth.verify_telegram_login(signed(token="987654321:baska-bot")))

# S29 (c): eski giriş verisi reddedilir (24 saat sınırı)
check("S29 25 saat önceki auth_date reddedilir (imza geçerli olsa da)", not auth.verify_telegram_login(signed(age_seconds=25 * 3600)))
check("24 saatten az önceki auth_date kabul edilir", auth.verify_telegram_login(signed(age_seconds=24 * 3600 - 60)))

# Eksik veri ve ayar
d = signed()
del d["hash"]
check("hash alanı olmayan veri reddedilir", not auth.verify_telegram_login(d))
d = signed()
d["auth_date"] = str(int(d["auth_date"]) + 1)
check("imzalandıktan sonra değiştirilen auth_date reddedilir", not auth.verify_telegram_login(d))
check("ASCII dışı hash hata vermeden reddedilir", not auth.verify_telegram_login({**signed(), "hash": "ş"}))
check("sayı olmayan auth_date hata vermeden reddedilir", not auth.verify_telegram_login({**signed(), "auth_date": "abc"})
      and not auth.verify_telegram_login(signed(auth_date="abc")))
settings.telegram_bot_token = ""
check("bot anahtarı ayarlı değilse hiçbir giriş kabul edilmez", not auth.verify_telegram_login(signed()))
settings.telegram_bot_token = TOKEN

print(f"\n{sum(results)}/{len(results)} kontrol geçti")
sys.exit(0 if all(results) else 1)
