"""Telegram Bot API çağrısı.

Bot anahtarı istek adresinin içindedir; httpx hata metnine adresi yazar. Hata buradan adressiz çıkar, böylece anahtar
sunucu günlüğüne, hata günlüğüne veya devre kesici kaydına geçmez.
"""
import httpx

from .config import settings

API = "https://api.telegram.org/bot{token}/{method}"


def post(method: str, params: dict, timeout: float) -> httpx.Response:
    r = httpx.post(API.format(token=settings.telegram_bot_token, method=method), json=params, timeout=timeout)
    try:
        r.raise_for_status()
    except httpx.HTTPStatusError as e:
        raise httpx.HTTPStatusError(f"Telegram {method}: HTTP {e.response.status_code}", request=e.request, response=e.response) from None
    return r
