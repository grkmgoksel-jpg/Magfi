"""Oturum yönetimi ve Telegram Login Widget doğrulaması (FR-63).

Oturum anahtarı rastgele üretilir, tarayıcıya HttpOnly çerez olarak verilir;
veritabanında (auth_session) yalnız SHA-256 özeti tutulur.
"""
import hashlib
import hmac
import secrets
import time

from fastapi import Request

from . import db
from .config import settings

COOKIE = "magfi_session"
ROLE_HOME = {"ADVERTISER": "/reklamveren", "COMMUNITY_OWNER": "/topluluk",
             "FINANCE": "/finans", "PLATFORM_ADMIN": "/yonetim", "AUDITOR": "/finans", "COMPLIANCE": "/yonetim/supheli"}
ROLE_TR = {"ADVERTISER": "Reklamveren", "COMMUNITY_OWNER": "Topluluk sahibi", "FINANCE": "Finans",
           "PLATFORM_ADMIN": "Yönetici", "AUDITOR": "Denetçi", "COMPLIANCE": "Uyum"}


def set_cookie(resp, name, value, max_age):
    """Uygulamanın bütün çerezleri buradan yazılır: HttpOnly, SameSite=Lax ve HTTPS kurulumda Secure (COOKIE_SECURE)."""
    resp.set_cookie(name, value, max_age=max_age, httponly=True, samesite="lax", secure=settings.cookie_secure)


def delete_cookie(resp, name):
    resp.delete_cookie(name, httponly=True, samesite="lax", secure=settings.cookie_secure)


def set_session_cookie(resp, token):
    set_cookie(resp, COOKIE, token, settings.session_hours * 3600)


def _hash(token):
    return hashlib.sha256(token.encode()).hexdigest()


def create_session(cur, account_id, identity_id, ip):
    token = secrets.token_urlsafe(32)
    cur.execute("INSERT INTO auth_session (crm_account_id, auth_identity_id, token_hash, expires_at, client_ip) "
                "VALUES (%s, %s, %s, now() + make_interval(hours => %s), %s)",
                (account_id, identity_id, _hash(token), settings.session_hours, ip))
    return token


def current_user(request: Request):
    token = request.cookies.get(COOKIE)
    if not token:
        return None
    return db.one("""SELECT c.crm_account_id AS id, c.role, c.display_name, c.country_id, c.b2b_status, c.segment,
                            j.iso_country_code AS country, j.reporting_currency, s.auth_session_id
                       FROM auth_session s JOIN crm_account c USING (crm_account_id)
                       JOIN jurisdiction j ON j.jurisdiction_id = c.country_id
                      WHERE s.token_hash = %s AND s.revoked_at IS NULL AND s.expires_at > now()""", (_hash(token),))


def revoke(token):
    if token:
        db.query("UPDATE auth_session SET revoked_at = now() WHERE token_hash = %s", (_hash(token),))


def verify_telegram_login(data: dict) -> bool:
    """Telegram Login Widget verisi: HMAC-SHA256(data_check_string, SHA256(bot_token)) == hash ve auth_date ≤ 24 saat."""
    if not settings.telegram_bot_token or "hash" not in data:
        return False
    check = "\n".join(f"{k}={data[k]}" for k in sorted(data) if k != "hash")
    secret = hashlib.sha256(settings.telegram_bot_token.encode()).digest()
    calc = hmac.new(secret, check.encode(), hashlib.sha256).hexdigest()
    # Bayt karşılaştırılır: ASCII dışı karakter içeren metinde compare_digest hata verir
    if not hmac.compare_digest(calc.encode(), data["hash"].encode("utf-8", "replace")):
        return False
    try:
        return time.time() - int(data.get("auth_date", 0)) <= 86400
    except ValueError:
        return False
