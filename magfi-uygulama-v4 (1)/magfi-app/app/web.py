"""Şablon, flash mesajı ve yetki yardımcıları."""
import json
import urllib.parse
import uuid
from decimal import Decimal

from fastapi import HTTPException, Request
from fastapi.responses import RedirectResponse
from fastapi.templating import Jinja2Templates

from . import auth
from .config import settings

import pathlib

templates = Jinja2Templates(directory=str(pathlib.Path(__file__).parent / "templates"))


def money(v, cur=None, digits=2):
    if v is None:
        return "–"
    s = f"{Decimal(v):,.{digits}f}".replace(",", "X").replace(".", ",").replace("X", ".")
    return f"{s} {cur}" if cur else s


STATUS_TR = {
    "PENDING": ("Bekliyor", "warning"), "CONFIRMED": ("Onaylandı", "success"), "FAILED": ("Başarısız", "danger"),
    "REQUESTED": ("Talep edildi", "warning"), "PROCESSING": ("İşleniyor", "info"), "COMPLETED": ("Tamamlandı", "success"),
    "CANCELLED": ("İptal", "secondary"), "PENDING_APPROVAL": ("Onay bekliyor", "warning"),
    "DRAFT": ("Taslak", "secondary"), "ACTIVE": ("Aktif", "success"), "PAUSED": ("Duraklatıldı", "warning"),
    "OPEN": ("Açık", "success"), "CLOSED": ("Kapalı", "secondary"), "QUEUED": ("Kuyrukta", "warning"),
    "SENT": ("Gönderildi", "success"), "ACCEPTED": ("Kabul edildi", "success"), "MANUAL_REVIEW": ("Manuel inceleme", "danger"),
    "REJECTED": ("Reddedildi", "danger"), "ISSUED": ("Düzenlendi", "success"), "MATCHED": ("Eşleşti", "success"),
    "AMOUNT_MISMATCH": ("Tutar farkı", "danger"), "MISSING_IN_LEDGER": ("Defterde yok", "danger"),
    "DUPLICATE": ("Mükerrer", "warning"), "COMPLETED_WITH_ERRORS": ("Hatalı satırlarla tamamlandı", "warning"),
    "RUNNING": ("Çalışıyor", "info"), "REFUNDED_FULL": ("İade edildi", "secondary"), "POSTED": ("Kaydedildi", "success"),
}
TXN_TR = {"TOPUP": "Bakiye yükleme", "SPEND": "Kampanya bütçesi", "PAYOUT": "Yayın ödemesi", "WITHDRAWAL": "Çekim",
          "REFUND": "İade", "CHARGEBACK": "Ters ibraz", "ADJUSTMENT": "Düzeltme", "FEE": "Hizmet bedeli"}


def badge(status):
    label, color = STATUS_TR.get(status, (status, "secondary"))
    return f'<span class="badge text-bg-{color}">{label}</span>'


templates.env.filters["money"] = money
templates.env.globals.update(badge=badge, ROLE_TR=auth.ROLE_TR, TXN_TR=TXN_TR, settings=settings,
                             new_key=lambda: uuid.uuid4().hex)


def flash(resp, kind, msg):
    resp.set_cookie("flash", urllib.parse.quote(json.dumps([kind, msg])), max_age=30, httponly=True, samesite="lax")
    return resp


def redirect(url, kind=None, msg=None):
    resp = RedirectResponse(url, status_code=303)
    return flash(resp, kind, msg) if kind else resp


def render(request: Request, name: str, **ctx):
    raw = request.cookies.get("flash")
    fl = json.loads(urllib.parse.unquote(raw)) if raw else None
    resp = templates.TemplateResponse(request, name, {"user": getattr(request.state, "user", None), "flash": fl, **ctx})
    if raw:
        resp.delete_cookie("flash")
    return resp


class Redirect(Exception):
    def __init__(self, url):
        self.url = url


def require(request: Request, *roles):
    user = request.state.user
    if not user:
        raise Redirect("/giris")
    if roles and user["role"] not in roles:
        raise HTTPException(403, "Bu sayfaya erişim yetkiniz yok.")
    return user
