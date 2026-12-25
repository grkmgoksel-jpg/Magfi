"""Şablon, flash mesajı ve yetki yardımcıları."""
import json
import urllib.parse
import uuid
from decimal import Decimal, InvalidOperation

from fastapi import HTTPException, Request
from fastapi.responses import HTMLResponse, RedirectResponse
from fastapi.templating import Jinja2Templates

from . import access, auth, db, i18n
from .config import settings

import pathlib

templates = Jinja2Templates(directory=str(pathlib.Path(__file__).parent / "templates"))
STATIC_DIR = pathlib.Path(__file__).parent / "static"
_STATIC_VERSIONS = {}


def static(path: str) -> str:
    """'/static/<path>?v=<içerik özeti>' döndürür. Dosya değişince adres de değişir; bu yüzden tarayıcı dosyayı
    bir yıl önbellekte tutabilir (main.CachedStatic) ve yeni sürüm yayınlanınca eski kopyayı kullanmaz."""
    v = _STATIC_VERSIONS.get(path)
    if v is None:
        import hashlib
        try:
            v = hashlib.sha256((STATIC_DIR / path).read_bytes()).hexdigest()[:10]
        except OSError:
            v = ""
        _STATIC_VERSIONS[path] = v
    return f"/static/{path}?v={v}" if v else f"/static/{path}"


def money(v, cur=None, digits=2):
    if v is None:
        return "–"
    lang = i18n.current()
    s = i18n.number(Decimal(v), digits)
    out = f"{s} {cur}" if cur else s
    # Sağdan sola metin içinde "−123.45 USD" ters dönmesin: tutar soldan sağa yalıtılır (görünmez LRI…PDI)
    return f"\u2066{out}\u2069" if i18n.direction(lang) == "rtl" else out


STATUS_TR = {
    "IN_PROGRESS": ("Uygulanıyor", "info"), "PARTIALLY_COMPLETED": ("Kısmen tamamlandı", "info"), "NOTIFIED": ("Bildirildi", "info"),
    "PENDING": ("Bekliyor", "warning"), "CONFIRMED": ("Onaylandı", "success"), "FAILED": ("Başarısız", "danger"),
    "REQUESTED": ("Talep edildi", "warning"), "PROCESSING": ("İşleniyor", "info"), "COMPLETED": ("Tamamlandı", "success"),
    "CANCELLED": ("İptal", "secondary"), "PENDING_APPROVAL": ("Onay bekliyor", "warning"),
    "DRAFT": ("Taslak", "secondary"), "ACTIVE": ("Aktif", "success"), "PAUSED": ("Duraklatıldı", "warning"),
    "OPEN": ("Açık", "success"), "CLOSED": ("Kapalı", "secondary"), "QUEUED": ("Kuyrukta", "warning"),
    "SENT": ("Gönderildi", "success"), "ACCEPTED": ("Kabul edildi", "success"), "MANUAL_REVIEW": ("Manuel inceleme", "danger"),
    "REJECTED": ("Reddedildi", "danger"), "ISSUED": ("Düzenlendi", "success"), "MATCHED": ("Eşleşti", "success"),
    "AMOUNT_MISMATCH": ("Tutar farkı", "danger"), "MISSING_IN_STATEMENT": ("Ekstrede yok", "warning"), "MISSING_IN_LEDGER": ("Defterde yok", "danger"),
    "DUPLICATE": ("Mükerrer", "warning"), "COMPLETED_WITH_ERRORS": ("Hatalı satırlarla tamamlandı", "warning"),
    "RUNNING": ("Çalışıyor", "info"), "REFUNDED_FULL": ("İade edildi", "secondary"), "POSTED": ("Kaydedildi", "success"),
    "REFUNDED_PARTIAL": ("Kısmen iade edildi", "info"), "CHARGEBACK": ("Ters ibraz", "danger"),
    "CHARGEBACK_DISPUTE": ("Ters ibraz incelemede", "warning"), "CHARGEBACK_WON": ("Ters ibraz kazanıldı", "success"),
    "CHARGEBACK_LOST": ("Ters ibraz kaybedildi", "secondary"), "WON": ("Kazanıldı", "success"), "LOST": ("Kaybedildi", "secondary"),
    "EXPECTED": ("Bekleniyor", "warning"), "RECEIVED": ("Alındı", "success"), "OVERDUE": ("Gecikti", "danger"),
    "READY": ("Hazır", "success"),
    "UNDER_REVIEW": ("İncelemede", "warning"), "CLOSED_NO_ACTION": ("Sorun yok, kapandı", "secondary"),
    "REPORTED": ("Bildirildi", "danger"),
    "VERIFIED": ("Doğrulandı", "success"), "NONE": ("Belge yok", "secondary"), "REPLACED": ("Yenisiyle değişti", "secondary"),
    "HELD": ("Bloke", "danger"), "ON_HOLD": ("Beklemede", "warning"), "RELEASED": ("Serbest", "success"), "COLLECTED": ("Geri alındı", "secondary"),
    "PUBLISHED": ("Yayınlandı · onay bekliyor", "info"), "PAID": ("Ödendi", "success"),
    "REVERSED": ("Ters çevrildi", "secondary"),
}
TXN_TR = {"TOPUP": "Bakiye yükleme", "SPEND": "Kampanya bütçesi", "PAYOUT": "Yayın ödemesi", "WITHDRAWAL": "Çekim",
          "REFUND": "İade", "CHARGEBACK": "Ters ibraz", "ADJUSTMENT": "Düzeltme", "FEE": "Hizmet bedeli"}


def badge(status):
    label, color = STATUS_TR.get(status, (status, "secondary"))
    return f'<span class="badge text-bg-{color}">{label}</span>'


templates.env.filters["money"] = money
templates.env.filters["num"] = i18n.number
# Tarihler sayfanın diliyle: {{ x|d }} 19.12.2026 / 19 Dec 2026 · {{ x|dt }} saatli · {{ x|dm }} gün.ay saat · {{ x|my }} Aralık 2026
templates.env.filters["d"] = lambda v: i18n.date(v, 0)
templates.env.filters["dt"] = lambda v: i18n.date(v, 1)
templates.env.filters["dm"] = lambda v: i18n.date(v, 2)
templates.env.filters["dms"] = lambda v: i18n.date(v, 3)
templates.env.filters["my"] = i18n.month_year


def percent(v) -> str:
    """0.0165 → '1,65', 0.15 → '15' (dilin ondalık ayracıyla)."""
    d = (Decimal(v or 0) * 100).quantize(Decimal("0.01"))
    return i18n.number(d, 0 if d == d.to_integral() else 2)


templates.env.filters["percent"] = percent
# Vergi türü → ekranda görünen ad; listede olmayan tür (ISS, PIS, COFINS …) kendi koduyla görünür
TAX_TR = {"VAT": "KDV", "WHT": "Stopaj", "DST": "DHV", "CIT": "Kurumlar vergisi"}
templates.env.globals["TAX_TR"] = TAX_TR
templates.env.globals.update(menu=access.menu, menu_active=access.active)
templates.env.globals.update(static=static, badge=badge, ROLE_TR=auth.ROLE_TR, TXN_TR=TXN_TR, settings=settings,
                             new_key=lambda: uuid.uuid4().hex)


def flash(resp, kind, msg):
    auth.set_cookie(resp, "flash", urllib.parse.quote(json.dumps([kind, msg])), 30)
    return resp


def parse_amount(text: str) -> Decimal:
    """Formdaki serbest metin tutarı okur ("1250,50" ya da "1250.50"). Okunamazsa kullanıcıya uyarı gösterilir."""
    try:
        value = Decimal(text.strip().replace(",", "."))
    except InvalidOperation:
        value = None
    if value is None or not value.is_finite():
        raise db.AppError("22P02", "Tutar okunamadı; binlik ayırıcı kullanmadan yazın (ör. 1250,50).")
    return value


def redirect(url, kind=None, msg=None):
    resp = RedirectResponse(url, status_code=303)
    return flash(resp, kind, msg) if kind else resp


def render(request: Request, name: str, **ctx):
    raw = request.cookies.get("flash")
    fl = json.loads(urllib.parse.unquote(raw)) if raw else None
    lang = i18n.pick(request)
    i18n.CURRENT.set(lang)  # para biçimi gibi istek bağlamı olmayan yardımcılar dili buradan okur
    page = templates.TemplateResponse(request, name, {"user": getattr(request.state, "user", None), "flash": fl,
                                                      "lang": lang, "dir": i18n.direction(lang), "LANGS": i18n.LANGS,
                                                      "locale": i18n.FORMATS[lang][0],
                                                      "can_write": getattr(request.state, "can_write", False),
                                                      **ctx})
    # Şablonlar Türkçe; seçilen dil farklıysa üretilen sayfa çevrilir (bkz. app/i18n).
    body = i18n.translate_html(page.body.decode("utf-8"), lang)
    resp = HTMLResponse(body, status_code=page.status_code)
    if raw:
        auth.delete_cookie(resp, "flash")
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


def require_page(request: Request, page: str, write: bool = False):
    """Sayfanın iznini access.PAGES tablosundan denetler; şablon yazma izni için can_write görür."""
    user = require(request)
    if not access.can(user["role"], page, write):
        raise HTTPException(403, "Bu sayfaya erişim yetkiniz yok.")
    request.state.can_write = access.can(user["role"], page, write=True)
    return user


# ---------- Aylık grafik ----------


def monthly_chart(title, rows, unit=None, months=6, digits=2):
    """rows: [{"m": ayın ilk günü (date/datetime), "v": değer}] → _bar_chart.html için son `months` ay (boş aylar 0)."""
    import datetime as dt
    today = dt.date.today().replace(day=1)
    keys = []
    y, mo = today.year, today.month
    for _ in range(months):
        keys.append((y, mo))
        y, mo = (y, mo - 1) if mo > 1 else (y - 1, 12)
    keys.reverse()
    got = {(r["m"].year, r["m"].month): Decimal(r["v"] or 0) for r in rows}
    top = max([got.get(k, Decimal(0)) for k in keys] + [Decimal(0)])
    points = []
    for k in keys:
        v = got.get(k, Decimal(0))
        points.append({"label": f"{i18n.month_short(k[1])} {str(k[0])[2:]}", "value": v,
                       "display": money(v, unit, digits) if digits else f"{int(v)}{' ' + unit if unit else ''}",
                       "pct": float(v / top * 100) if top else 0})
    return {"title": title, "points": points, "empty": top == 0, "unit": unit}
