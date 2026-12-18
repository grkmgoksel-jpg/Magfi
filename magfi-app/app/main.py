"""Magfi web uygulaması (FastAPI + Jinja2 + HTMX).

Çalıştırma:  uvicorn app.main:app --reload
"""
import logging
import pathlib
import threading
from contextlib import asynccontextmanager

from fastapi import FastAPI, Form, Request
from fastapi.exceptions import HTTPException
from fastapi.responses import HTMLResponse, RedirectResponse
from fastapi.staticfiles import StaticFiles

from . import auth, db, notify, telegram_bot
from .config import settings
from .routes import advertiser, finance, owner
from .web import Redirect, redirect, render, require

logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(name)s: %(message)s")
stop = threading.Event()


@asynccontextmanager
async def lifespan(app):
    settings.check_production()
    db.pool.open()
    threading.Thread(target=notify.worker, args=(stop,), daemon=True, name="notify").start()
    if settings.telegram_bot_token:
        threading.Thread(target=telegram_bot.poller, args=(stop,), daemon=True, name="telegram").start()
    yield
    stop.set()
    db.pool.close()


app = FastAPI(title="Magfi", lifespan=lifespan, docs_url=None, redoc_url=None)
app.mount("/static", StaticFiles(directory=str(pathlib.Path(__file__).parent / "static")), name="static")
app.include_router(advertiser.router)
app.include_router(owner.router)
app.include_router(finance.router)


@app.middleware("http")
async def load_user(request: Request, call_next):
    request.state.user = None
    if not request.url.path.startswith("/static"):
        try:
            request.state.user = auth.current_user(request)
        except Exception:  # noqa: BLE001
            logging.exception("oturum okunamadı")
    return await call_next(request)


@app.exception_handler(Redirect)
async def _redir(request, exc):
    return RedirectResponse(exc.url, status_code=303)


@app.exception_handler(db.AppError)
async def _app_error(request: Request, exc: db.AppError):
    back = request.headers.get("referer") or "/"
    return redirect(back, "danger", str(exc))


@app.exception_handler(HTTPException)
async def _http_error(request: Request, exc: HTTPException):
    return render(request, "error.html", code=exc.status_code, message=exc.detail)


# ---------------- Ortak sayfalar ----------------
@app.get("/", response_class=HTMLResponse)
def home(request: Request):
    user = request.state.user
    return RedirectResponse(auth.ROLE_HOME.get(user["role"], "/giris") if user else "/giris", status_code=303)


@app.get("/giris", response_class=HTMLResponse)
def login_page(request: Request):
    return render(request, "login.html")


@app.post("/giris")
def login(request: Request, username: str = Form(...), password: str = Form(...)):
    ip = request.client.host if request.client else None

    def work(cur):
        cur.execute("SELECT * FROM fn_login(%s, %s)", (username, password))
        r = cur.fetchone()
        return r["crm_account_id"], auth.create_session(cur, r["crm_account_id"], r["auth_identity_id"], ip)
    try:
        acc, token = db.run("login", work, request_ref=username.strip().lower(), serializable=False)
    except db.AppError as e:
        return redirect("/giris", "danger", e.message)
    role = db.one("SELECT role FROM crm_account WHERE crm_account_id=%s", (acc,))["role"]
    resp = redirect(auth.ROLE_HOME[role])
    resp.set_cookie(auth.COOKIE, token, httponly=True, samesite="lax", max_age=settings.session_hours * 3600)
    return resp


@app.get("/auth/telegram")
def telegram_login(request: Request):
    """Telegram Login Widget dönüşü (FR-63). Alan adı gerektirir; localhost'ta bot ile bağlama kullanılır."""
    data = dict(request.query_params)
    if not auth.verify_telegram_login(data):
        db.log_error("MG013", "telegram_login", "imza veya süre geçersiz", request_ref=data.get("id"))
        return redirect("/giris", "danger", "Telegram doğrulaması başarısız.")
    row = db.one("SELECT crm_account_id, auth_identity_id FROM auth_identity WHERE provider='TELEGRAM' "
                 "AND provider_user_id=%s AND is_active", (data["id"],))
    if not row:
        return redirect("/giris", "warning", "Bu Telegram hesabı bir Magfi hesabına bağlı değil. Önce şifreyle girip Profil'den bağlayın.")
    token = db.run("telegram_login", lambda cur: auth.create_session(cur, row["crm_account_id"], row["auth_identity_id"],
                                                                      request.client.host if request.client else None))
    role = db.one("SELECT role FROM crm_account WHERE crm_account_id=%s", (row["crm_account_id"],))["role"]
    resp = redirect(auth.ROLE_HOME[role])
    resp.set_cookie(auth.COOKIE, token, httponly=True, samesite="lax", max_age=settings.session_hours * 3600)
    return resp


@app.get("/giris/telegram", response_class=HTMLResponse)
def telegram_bot_login(request: Request):
    """Telegram ile giriş (bot üzerinden; alan adı gerektirmez, localhost'ta çalışır)."""
    if not (settings.telegram_bot_token and settings.telegram_bot_username):
        return redirect("/giris", "warning", "Telegram botu ayarlı değil (README → Telegram botu).")
    tok = telegram_bot.new_login_token()
    return render(request, "telegram_login.html", token=tok,
                  link=f"https://t.me/{settings.telegram_bot_username}?start=login_{tok}")


@app.get("/giris/telegram/durum/{tok}")
def telegram_bot_login_status(request: Request, tok: str):
    entry = telegram_bot.LOGIN_TOKENS.get(tok)
    if not entry:
        return HTMLResponse('<span class="text-danger">Süre doldu, sayfayı yenileyin.</span>')
    if not entry["account"]:
        return HTMLResponse('<span class="text-muted"><span class="spinner-border spinner-border-sm"></span> Telegram onayı bekleniyor…</span>')
    telegram_bot.LOGIN_TOKENS.pop(tok, None)
    acc, ident = entry["account"]
    token = db.run("telegram_login", lambda cur: auth.create_session(cur, acc, ident, request.client.host if request.client else None))
    role = db.one("SELECT role FROM crm_account WHERE crm_account_id=%s", (acc,))["role"]
    resp = HTMLResponse("Giriş yapıldı", headers={"HX-Redirect": auth.ROLE_HOME[role]})
    resp.set_cookie(auth.COOKIE, token, httponly=True, samesite="lax", max_age=settings.session_hours * 3600)
    return resp


@app.get("/kayit", response_class=HTMLResponse)
def register_page(request: Request):
    countries = db.query("SELECT iso_country_code, name, reporting_currency FROM jurisdiction WHERE level='COUNTRY' ORDER BY name")
    return render(request, "register.html", countries=countries)


@app.post("/kayit")
def register(request: Request, role: str = Form(...), username: str = Form(...), password: str = Form(...),
             display_name: str = Form(...), country: str = Form(...), b2b: str = Form("B2C"), email: str = Form(""),
             consent: str = Form(None)):
    if role not in ("ADVERTISER", "COMMUNITY_OWNER"):
        return redirect("/kayit", "danger", "Geçersiz rol.")
    if not consent:
        return redirect("/kayit", "warning", "Devam etmek için aydınlatma metnini onaylayın.")
    db.run("register", lambda cur: cur.execute("SELECT fn_register_user(%s,%s,%s,%s,%s,%s,%s)",
                                                (role, username, password, display_name, country, b2b, email)),
           request_ref=username.strip().lower())
    return redirect("/giris", "success", "Hesabınız oluşturuldu. Şimdi giriş yapabilirsiniz.")


@app.post("/cikis")
def logout(request: Request):
    auth.revoke(request.cookies.get(auth.COOKIE))
    resp = redirect("/giris", "info", "Çıkış yapıldı.")
    resp.delete_cookie(auth.COOKIE)
    return resp


@app.get("/profil", response_class=HTMLResponse)
def profile(request: Request):
    user = require(request)
    contacts = db.query("SELECT channel, fn_contact_address(contact_point_id) AS address, is_verified, verified_at "
                        "FROM contact_point WHERE crm_account_id=%s ORDER BY channel", (user["id"],))
    sessions = db.query("SELECT created_at, expires_at, client_ip, auth_session_id = %s AS current FROM auth_session "
                        "WHERE crm_account_id=%s AND revoked_at IS NULL AND expires_at > now() ORDER BY created_at DESC",
                        (user["auth_session_id"], user["id"]))
    tg = db.one("SELECT provider_username, linked_at FROM auth_identity WHERE crm_account_id=%s AND provider='TELEGRAM' AND is_active",
                (user["id"],))
    return render(request, "profile.html", contacts=contacts, sessions=sessions, tg=tg)


@app.post("/profil/telegram", response_class=HTMLResponse)
def telegram_link(request: Request):
    user = require(request)
    token = db.run("telegram_link_start", lambda cur: cur.execute("SELECT fn_telegram_link_start(%s) AS t", (user["id"],))
                   .fetchone()["t"], user["id"])
    link = f"https://t.me/{settings.telegram_bot_username}?start={token}" if settings.telegram_bot_username else None
    return render(request, "telegram_link.html", token=token, link=link)


@app.get("/bildirimler", response_class=HTMLResponse)
def notifications(request: Request):
    user = require(request)
    rows = db.query("SELECT template_code, template_params, channel, status, provider, created_at, sent_at FROM notification "
                    "WHERE crm_account_id=%s ORDER BY created_at DESC LIMIT 50", (user["id"],))
    for r in rows:
        r["text"] = notify.render(r["template_code"], r["template_params"]) if not r["template_code"].startswith("OTP") \
            else "Doğrulama kodu gönderildi (kod güvenlik nedeniyle saklanmaz)."
    return render(request, "notifications.html", rows=rows)


@app.get("/gelistirici/gelen-kutusu", response_class=HTMLResponse)
def dev_inbox(request: Request):
    user = require(request)
    if not settings.dev_mode:
        raise HTTPException(404, "Bulunamadı")
    # Doğrulama kodları da burada durur: herkes yalnız kendine gelen mesajı görür, tümünü yalnız yönetici görür.
    show_all = user["role"] == "PLATFORM_ADMIN"
    rows = [m for m in notify.DEV_INBOX if show_all or m.get("account") == user["id"]]
    return render(request, "dev_inbox.html", rows=rows, show_all=show_all)


@app.get("/saglik")
def health():
    db.one("SELECT 1 AS ok")
    return {"durum": "çalışıyor"}
