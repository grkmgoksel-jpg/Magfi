"""Magfi web uygulaması (FastAPI + Jinja2 + HTMX).

Çalıştırma:  uvicorn app.main:app --reload
"""
import datetime as dt
import logging
import re
import pathlib
import threading
from contextlib import asynccontextmanager

import psycopg
import psycopg_pool
from fastapi import FastAPI, Form, Request
from fastapi.exceptions import HTTPException
from fastapi.responses import HTMLResponse, JSONResponse, RedirectResponse
from fastapi.staticfiles import StaticFiles
from starlette.middleware.gzip import GZipMiddleware
from starlette.concurrency import run_in_threadpool

from . import auth, db, guard, notify, telegram_bot
from .config import settings
from .routes import admin, advertiser, banking, finance, owner
from .web import Redirect, redirect, render, require

logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(name)s: %(message)s")
logging.getLogger("httpx").setLevel(logging.WARNING)   # INFO'da her isteğin adresini yazar; Telegram adresinde bot anahtarı var
stop = threading.Event()


@asynccontextmanager
async def lifespan(app):
    settings.check_production()
    db.pool.open()

    def start_jobs(job_stop):
        # Birden çok işçi süreci olsa da bildirim, e-Fatura, kur ve Telegram yalnız lider süreçte çalışır (guard.py).
        threading.Thread(target=notify.worker, args=(job_stop,), daemon=True, name="notify").start()
        if settings.telegram_bot_token:
            threading.Thread(target=telegram_bot.poller, args=(job_stop,), daemon=True, name="telegram").start()

    threading.Thread(target=guard.run_as_leader, args=(stop, start_jobs), daemon=True, name="leader").start()
    yield
    stop.set()
    db.pool.close()


class CachedStatic(StaticFiles):
    """Statik dosyalara önbellek başlığı ekler.

    - Sürüm damgalı adres (?v=…, web.static) içerik değişince değişir: tarayıcı bir yıl boyunca sunucuya hiç sormaz.
    - vendor/ altı (Bootstrap, ikon yazı tipleri): bir hafta.
    - Diğerleri: her seferinde ETag ile doğrulanır (değişmemişse 304, gövde gönderilmez)."""

    async def get_response(self, path, scope):
        resp = await super().get_response(path, scope)
        path = path.replace("\\", "/")  # Windows'ta yol ters bölüyle gelir
        if resp.status_code in (200, 304):
            if b"v=" in scope.get("query_string", b""):
                resp.headers["Cache-Control"] = "public, max-age=31536000, immutable"
            elif path.startswith("vendor/"):
                resp.headers["Cache-Control"] = "public, max-age=604800"
            else:
                resp.headers["Cache-Control"] = "no-cache"
        return resp


app = FastAPI(title="Magfi", lifespan=lifespan, docs_url=None, redoc_url=None)
app.mount("/static", CachedStatic(directory=str(pathlib.Path(__file__).parent / "static")), name="static")
app.include_router(advertiser.router)
app.include_router(owner.router)
app.include_router(finance.router)
app.include_router(banking.router)
app.include_router(admin.router)


@app.middleware("http")
async def load_user(request: Request, call_next):
    request.state.user = None
    from . import i18n
    i18n.CURRENT.set(i18n.pick(request))  # rota içinde biçimlenen tutarlar (grafik, bildirim) da seçili dilde olsun
    if not request.url.path.startswith("/static") and request.url.path != "/saglik":
        try:
            # Senkron veritabanı sorgusu olay döngüsünü kilitlemesin: iş parçacığı havuzunda çalışır.
            request.state.user = await run_in_threadpool(auth.current_user, request)
        except (psycopg_pool.PoolTimeout, psycopg.OperationalError):
            return _busy()
        except Exception:  # noqa: BLE001
            logging.exception("oturum okunamadı")
    resp = await call_next(request)
    if settings.public_url.startswith("https://"):   # NFR-07: tarayıcı siteye yalnız HTTPS ile bağlansın
        resp.headers["Strict-Transport-Security"] = "max-age=31536000"
    return resp


def _busy():
    return HTMLResponse(guard.BUSY_HTML.format(retry=3), status_code=503, headers={"Retry-After": "3", "Cache-Control": "no-store"})


@app.exception_handler(psycopg_pool.PoolTimeout)
@app.exception_handler(psycopg.OperationalError)
async def _db_busy(request: Request, exc):
    # Havuz dolu ya da veritabanına ulaşılamıyor: 500 yerine kullanıcıya "yoğunuz, tekrar deneyin".
    logging.getLogger("magfi").warning("veritabanı meşgul/erişilemez: %s", type(exc).__name__)
    return _busy()


@app.exception_handler(psycopg.DataError)
async def _bad_value(request: Request, exc):
    # Adresteki değer veritabanı türüne sığmıyor (13. ay, çok büyük sayfa numarası): 500 yerine 400.
    logging.getLogger("magfi").warning("geçersiz değer (%s): %s", request.url.path, exc.sqlstate)
    return await _http_error(request, HTTPException(400, "Geçersiz parametre."))


@app.exception_handler(Redirect)
async def _redir(request, exc):
    return RedirectResponse(exc.url, status_code=303)


@app.exception_handler(db.AppError)
async def _app_error(request: Request, exc: db.AppError):
    back = request.headers.get("referer") or "/"
    return redirect(back, "danger", str(exc))


@app.exception_handler(HTTPException)
async def _http_error(request: Request, exc: HTTPException):
    resp = render(request, "error.html", code=exc.status_code, message=exc.detail)
    resp.status_code = exc.status_code
    return resp


@app.get("/saglik")
def health():
    """Yük dengeleyici ve Docker için sağlık kontrolü: veritabanına ulaşılıyorsa 200, ulaşılamıyorsa 503."""
    try:
        with db.pool.connection(timeout=2) as conn:
            conn.execute("SELECT 1")
        st = db.pool.get_stats()
        return {"durum": "ok", "havuz": {"boyut": st.get("pool_size"), "bos": st.get("pool_available"),
                                         "bekleyen": st.get("requests_waiting", 0)}}
    except Exception:  # noqa: BLE001
        return JSONResponse({"durum": "veritabani_yok"}, status_code=503)


# Sayfa, CSS ve JS gzip ile sıkıştırılır (Bootstrap CSS 227 KB → ~31 KB); 1 KB altı yanıtlar olduğu gibi gider.
app.add_middleware(GZipMiddleware, minimum_size=1024, compresslevel=6)
# Dış katman: aynı anda işlenen istek sınırı ve giriş denemesi sınırı (en son eklenen en dışta çalışır).
app.add_middleware(guard.InflightLimiter)


# ---------------- Ortak sayfalar ----------------
@app.get("/dil/{code}")
def set_language(request: Request, code: str, geri: str = "/"):
    """Arayüz dilini seçer (çerezde 1 yıl saklanır) ve kullanıcıyı bulunduğu sayfaya geri gönderir."""
    from . import i18n
    # Yalnız site içi yola dön (açık yönlendirme olmasın): "/..." ile başlamalı, "//" ya da "/\\" ile değil.
    if not geri.startswith("/") or geri.startswith(("//", "/\\")):
        geri = "/"
    resp = RedirectResponse(geri, status_code=303)
    if code in i18n.LANGS:
        auth.set_cookie(resp, i18n.COOKIE, code, 365 * 24 * 3600)
        user = request.state.user
        if user:
            # Hesaba da yazılır: bildirimler bu dille gider, başka cihazdan girişte de bu dil açılır.
            db.query("UPDATE crm_account SET preferred_language=%s WHERE crm_account_id=%s AND "
                     "preferred_language IS DISTINCT FROM %s", (code, user["id"], code), actor=user["id"])
    return resp


def country_language(request: Request, resp, account_id: int):
    """Bu tarayıcıda dil seçilmemişse arayüz, kullanıcının hesabında sakladığı dille, o da yoksa ülkesinin
    diliyle açılır (crm_account.preferred_language → jurisdiction.default_language)."""
    from . import i18n
    if request.cookies.get(i18n.COOKIE) in i18n.LANGS:
        return
    row = db.one("SELECT COALESCE(c.preferred_language, j.default_language) AS code FROM crm_account c "
                 "JOIN jurisdiction j ON j.jurisdiction_id = c.country_id WHERE c.crm_account_id=%s", (account_id,))
    if row and row["code"] in i18n.LANGS:
        auth.set_cookie(resp, i18n.COOKIE, row["code"], 365 * 24 * 3600)


# Bağlantı önizlemesi yapan botlar ve tarayıcı dışı istemciler tıklama sayılmaz (yönlendirme yine yapılır).
_NOT_HUMAN = re.compile(r"bot|crawl|spider|preview|facebookexternalhit|whatsapp|slack|discord|curl|wget|python|httpx", re.I)


@app.get("/r/{token}")
def ad_redirect(request: Request, token: str):
    """Reklam takip bağlantısı: tıklamayı sayar ve reklamverenin adresine yönlendirir.

    Kişisel veri saklanmaz: ziyaretçi, günle değişen tuzlu bir özetle (gün + IP + tarayıcı + gizli anahtar) ayırt
    edilir; aynı kişinin aynı gün tekrar tıklaması tekil sayımda bir kez görünür."""
    import datetime as dt
    import hashlib
    if not re.fullmatch(r"[0-9a-f]{18}", token):
        raise HTTPException(404, "Bağlantı bulunamadı.")
    ua = request.headers.get("user-agent", "")
    ip = request.client.host if request.client else ""
    visitor = hashlib.sha256(f"{dt.date.today()}|{ip}|{ua}|{settings.data_key}".encode()).hexdigest()
    row = db.one("SELECT fn_ad_click(%s, %s, %s) AS url", (token, visitor, bool(ua) and not _NOT_HUMAN.search(ua)))
    if not row or not row["url"]:
        raise HTTPException(404, "Bağlantı bulunamadı.")
    return RedirectResponse(row["url"], status_code=302, headers={"Cache-Control": "no-store", "Referrer-Policy": "no-referrer"})


@app.get("/", response_class=HTMLResponse)
def home(request: Request):
    user = request.state.user
    return RedirectResponse(auth.ROLE_HOME.get(user["role"], "/giris") if user else "/giris", status_code=303)


@app.get("/giris", response_class=HTMLResponse)
def login_page(request: Request):
    # Ülke ve platform listesi veriden gelir; yeni ülke eklenince giriş sayfası da güncellenir.
    countries = db.query("SELECT name FROM jurisdiction WHERE level='COUNTRY' AND is_active ORDER BY jurisdiction_id")
    return render(request, "login.html", countries=[c["name"] for c in countries])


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
    auth.set_session_cookie(resp, token)
    country_language(request, resp, acc)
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
    auth.set_session_cookie(resp, token)
    country_language(request, resp, row["crm_account_id"])
    return resp


@app.get("/giris/telegram", response_class=HTMLResponse)
def telegram_bot_login(request: Request):
    """Telegram ile giriş (bot üzerinden; alan adı gerektirmez, localhost'ta çalışır)."""
    if not (settings.telegram_bot_token and settings.telegram_bot_username):
        return redirect("/giris", "warning", "Telegram botu ayarlı değil (README → Telegram botu).")
    tok = telegram_bot.new_login_token(request.client.host if request.client else None, request.headers.get("user-agent", ""))
    return render(request, "telegram_login.html", token=tok,
                  link=f"https://t.me/{settings.telegram_bot_username}?start=login_{tok}")


@app.get("/giris/telegram/durum/{tok}")
def telegram_bot_login_status(request: Request, tok: str):
    def work(cur):   # anahtarın tüketilmesi ve oturumun açılması tek transaction: biri olmazsa diğeri de olmaz
        r = cur.execute("SELECT * FROM fn_telegram_login_claim(%s)", (tok,)).fetchone()
        if r["status"] != "APPROVED":
            return r, None
        return r, auth.create_session(cur, r["account_id"], r["identity_id"], request.client.host if request.client else None)
    login, token = db.run("telegram_login", work, serializable=False)
    if login["status"] == "EXPIRED":
        return HTMLResponse('<span class="text-danger">Süre doldu, sayfayı yenileyin.</span>')
    if login["status"] == "REJECTED":   # 286: htmx durum sorgusunu bırakır
        from . import i18n
        return HTMLResponse(f'<span class="text-danger">{i18n.text(i18n.pick(request), "Giriş reddedildi.")}</span>', status_code=286)
    if login["status"] == "PENDING":
        return HTMLResponse('<span class="text-muted"><span class="spinner-border spinner-border-sm"></span> Telegram onayı bekleniyor…</span>')
    acc = login["account_id"]
    role = db.one("SELECT role FROM crm_account WHERE crm_account_id=%s", (acc,))["role"]
    resp = HTMLResponse("Giriş yapıldı", headers={"HX-Redirect": auth.ROLE_HOME[role]})
    auth.set_session_cookie(resp, token)
    country_language(request, resp, acc)
    return resp


@app.get("/aydinlatma", response_class=HTMLResponse)
def privacy_notice(request: Request, surum: str = ""):
    """FR-61: yürürlükteki (ya da istenen eski sürümdeki) aydınlatma metni; giriş gerekmez."""
    versions = db.query("SELECT version, effective_from FROM legal_text WHERE text_type = 'PRIVACY_NOTICE' AND effective_from <= current_date ORDER BY effective_from DESC")
    text = next((v for v in versions if v["version"] == surum), versions[0])
    return render(request, "aydinlatma.html", t=text, versions=versions)


@app.post("/profil/aydinlatma")
def privacy_accept(request: Request):
    user = require(request)
    db.run("consent_accept", lambda cur: cur.execute("SELECT fn_consent_accept(%s::bigint, 'PRIVACY_NOTICE', 'WEB')", (user["id"],)), user["id"])
    return redirect("/profil", "success", "Aydınlatma metninin güncel sürümünü okuduğunuz kaydedildi.")


@app.get("/kayit", response_class=HTMLResponse)
def register_page(request: Request):
    countries = db.query("SELECT iso_country_code, name, reporting_currency FROM jurisdiction WHERE level='COUNTRY' AND is_active ORDER BY name")
    return render(request, "register.html", countries=countries)


@app.post("/kayit")
def register(request: Request, role: str = Form(...), username: str = Form(...), password: str = Form(...),
             display_name: str = Form(...), country: str = Form(...), b2b: str = Form("B2C"), email: str = Form(""),
             consent: str = Form(None)):
    if role not in ("ADVERTISER", "COMMUNITY_OWNER"):
        return redirect("/kayit", "danger", "Geçersiz rol.")
    if not consent:
        return redirect("/kayit", "warning", "Devam etmek için aydınlatma metnini onaylayın.")
    from .services import sanctions

    def work(cur):
        cur.execute("SELECT fn_register_user(%s,%s,%s,%s,%s,%s,%s) AS id", (role, username, password, display_name, country, b2b, email))
        uid = cur.fetchone()["id"]
        sanctions.screen(cur, uid, "REGISTRATION", actor=uid)   # FR-36: kayıt anında tarama; eşleşme uyum vakası açar
    db.run("register", work, request_ref=username.strip().lower())
    return redirect("/giris", "success", "Hesabınız oluşturuldu. Şimdi giriş yapabilirsiniz.")


@app.post("/cikis")
def logout(request: Request):
    auth.revoke(request.cookies.get(auth.COOKIE))
    resp = redirect("/giris", "info", "Çıkış yapıldı.")
    auth.delete_cookie(resp, auth.COOKIE)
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
    # FR-61: veri sahibi başvuruları yalnız müşteri hesaplarında (personel hesabı bu yolla silinmez)
    dsr = db.query("""SELECT data_subject_request_id, request_type, legal_basis, received_at, due_at, status, review_note,
                             retention_reason, has_export, rectify_field FROM v_dsr_queue WHERE crm_account_id=%s ORDER BY received_at DESC""",
                   (user["id"],)) if user["role"] in ("ADVERTISER", "COMMUNITY_OWNER") else None
    notice = db.one("""SELECT fn_legal_text_current('PRIVACY_NOTICE') AS current, c.text_version, c.accepted_at FROM (SELECT 1) x
                         LEFT JOIN LATERAL (SELECT * FROM consent_record WHERE crm_account_id = %s AND consent_type = 'PRIVACY_NOTICE' AND withdrawn_at IS NULL
                                             ORDER BY accepted_at DESC, consent_record_id DESC LIMIT 1) c ON TRUE""", (user["id"],))
    return render(request, "profile.html", notice=notice, contacts=contacts, sessions=sessions, tg=tg, vat=_vat_id(user), dsr=dsr,
                  seller=_seller_details(user))


def _seller_details(user):
    """FR-42: AB'de vergi mukimi topluluk sahibinden DAC7'nin istediği tam adres, doğum tarihi ya da sicil numarası."""
    if user["role"] != "COMMUNITY_OWNER":
        return None
    return db.run("seller_details_read", lambda cur: cur.execute(
        """SELECT c.party_type,
                  CASE WHEN c.address_enc IS NOT NULL THEN pgp_sym_decrypt(fn_pii(c.address_enc), fn_data_key()) END AS address,
                  CASE WHEN c.birth_date_enc IS NOT NULL THEN pgp_sym_decrypt(fn_pii(c.birth_date_enc), fn_data_key()) END AS birth_date,
                  CASE WHEN c.registration_no_enc IS NOT NULL THEN pgp_sym_decrypt(fn_pii(c.registration_no_enc), fn_data_key()) END AS registration_no,
                  fn_seller_iban(c.crm_account_id) IS NOT NULL AS has_iban
             FROM crm_account c JOIN jurisdiction j ON j.jurisdiction_id = COALESCE(c.tax_residence_country_id, c.country_id)
            WHERE c.crm_account_id = %s AND j.residency_region = 'EU'""", (user["id"],)).fetchone(), user["id"], serializable=False)


@app.post("/profil/satici-bilgisi")
def seller_details_save(request: Request, address: str = Form(...), birth_date: str = Form(""), registration_no: str = Form("")):
    user = require(request, "COMMUNITY_OWNER")
    try:
        birth = dt.date.fromisoformat(birth_date) if birth_date else None
    except ValueError:
        birth = None
    db.run("seller_details_set", lambda cur: cur.execute("SELECT fn_seller_details_set(%s, %s, %s, %s, %s)",
           (user["id"], address[:300], birth, registration_no[:40], user["id"])), user["id"])
    return redirect("/profil", "success", "Satıcı bilgileriniz kaydedildi.")


@app.post("/profil/veri-talebi")
def dsr_create(request: Request, request_type: str = Form(...), note: str = Form("")):
    user = require(request, "ADVERTISER", "COMMUNITY_OWNER")
    if request_type not in ("ACCESS", "PORTABILITY", "ERASURE"):
        return redirect("/profil", "warning", "Başvuru türü geçersiz.")
    db.run("dsr_create", lambda cur: cur.execute("SELECT fn_dsr_create(%s,%s,%s)", (user["id"], request_type, note[:500])), user["id"])
    return redirect("/profil", "success", "Başvurunuz alındı; yasal süre içinde yanıtlanacak ve size bildirilecek.")


@app.post("/profil/duzeltme-talebi")
def dsr_rectify(request: Request, field: str = Form(...), value: str = Form(...), note: str = Form("")):
    """FR-61 düzeltme: kişi alanı ve doğru değeri yazar; değer yönetici onayıyla hesaba işlenir (MG067: alana uymayan değer)."""
    user = require(request, "ADVERTISER", "COMMUNITY_OWNER")
    db.run("dsr_create", lambda cur: cur.execute("SELECT fn_dsr_create(%s, 'RECTIFICATION', %s, %s, %s)",
                                                 (user["id"], note[:500], field, value[:500])), user["id"])
    return redirect("/profil", "success", "Başvurunuz alındı; yasal süre içinde yanıtlanacak ve size bildirilecek.")


@app.get("/profil/veri-talebi/{rid}.json")
def dsr_download(request: Request, rid: int):
    user = require(request, "ADVERTISER", "COMMUNITY_OWNER")
    return admin._dsr_json(rid, user["id"])


def _vat_id(user):
    """KDV numarası yalnız doğrulama servisi olan ülkedeki B2B kullanıcıdan istenir: sahipte komisyon, reklamverende yayın faturası (ters yükümlülük, FR-28; doğrulama FR-29)."""
    if user["role"] not in ("COMMUNITY_OWNER", "ADVERTISER") or user["b2b_status"] != "B2B":
        return None
    # fn_tax_number şifre çözer; veri anahtarı db.run'ın açtığı oturumda tanımlıdır
    return db.run("vat_id_read", lambda cur: cur.execute(
        """SELECT j.iso_country_code AS country, fn_tax_number(%s) AS number, fn_has_valid_tax_id(%s) AS valid,
                  (SELECT max(checked_at) FROM tax_id_validation_history WHERE crm_account_id=%s) AS checked_at
             FROM jurisdiction j WHERE j.jurisdiction_id=%s AND j.tax_id_service='VIES'""",
        (user["id"], user["id"], user["id"], user["country_id"])).fetchone(), user["id"], serializable=False)


@app.post("/profil/kdv-no")
def vat_id_save(request: Request, number: str = Form(...)):
    from .services import vies
    user = require(request, "ADVERTISER", "COMMUNITY_OWNER")
    info = _vat_id(user)
    if not info:
        return redirect("/profil", "danger", "Bu işlem için yetkiniz yok.")
    no = vies.normalize(info["country"], number)
    if not no:
        return redirect("/profil", "warning", "KDV numarasının biçimi geçersiz.")
    # NFR-10: VIES devresi açıksa beklenmez; numara kaydedilir, standart KDV uygulanır, işçi yeniden sorar (FR-29)
    result, ref = vies.ask(info["country"], no)
    db.run("vat_id_save", lambda cur: cur.execute("SELECT fn_tax_id_record(%s,%s,'VIES',%s,%s)", (user["id"], no, result, ref)), user["id"])
    kind, msg = {"VALID": ("success", "KDV numaranız doğrulandı; faturanıza KDV eklenmez (ters yükümlülük)."),
                 "INVALID": ("danger", "KDV numarası VIES'te geçerli görünmüyor; standart KDV uygulanır."),
                 "UNAVAILABLE": ("warning", "VIES şu an yanıt vermiyor; numara kaydedildi ve otomatik olarak yeniden sorulacak. Doğrulanırsa arada kesilen KDV geri verilir.")}[result]
    return redirect("/profil", kind, msg)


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
