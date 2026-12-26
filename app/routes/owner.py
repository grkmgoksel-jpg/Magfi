"""Topluluk sahibi paneli: kazançlar, topluluklar, 2FA'lı çekim, komisyon faturaları ve e-Fatura XML."""
import datetime as dt
import json
import re
import uuid
from decimal import Decimal

from fastapi import APIRouter, File, Form, Request, UploadFile
from fastapi.responses import HTMLResponse, Response

from .. import db, notify, telegram_bot
from ..config import settings
from ..services import bank, documents, edoc, efatura, limits, sanctions, transfer, withholding
from ..web import monthly_chart, parse_amount, redirect, render, require

router = APIRouter(prefix="/topluluk")
ROLE = ("COMMUNITY_OWNER",)


@router.get("", response_class=HTMLResponse)
def dashboard(request: Request):
    u = require(request, *ROLE)
    wallets = db.query("""SELECT w.*, (SELECT COALESCE(sum(h.share_amount), 0) FROM chargeback_hold h
                                         WHERE h.wallet_id = w.wallet_id AND h.status = 'HELD') AS cb_held,
                                  (SELECT COALESCE(sum(p.remaining), 0) FROM payout_hold p
                                    WHERE p.wallet_id = w.wallet_id AND p.status = 'HELD') AS payout_held
                             FROM wallet w WHERE w.crm_account_id=%s ORDER BY w.currency_code""", (u["id"],))
    # FR-54: bekleme süresindeki hakedişler ve serbest kalma tarihi
    holds = db.query("""SELECT * FROM v_payout_hold WHERE crm_account_id=%s
                          AND (status = 'HELD' OR released_at > now() - INTERVAL '7 days')
                        ORDER BY (status = 'HELD') DESC, release_at LIMIT 20""", (u["id"],))
    earnings = db.query("""SELECT f.occurred_at, f.amount, f.corrected_amount, f.currency_code, f.amount_local, f.local_currency_code, f.commission_rate, f.withholding_amount,
                                  cm.title AS community, c.title AS campaign, adv.display_name AS advertiser
                             FROM financial_transaction f JOIN community cm USING (community_id)
                             JOIN campaign c USING (campaign_id) JOIN crm_account adv ON adv.crm_account_id = f.advertiser_id
                            WHERE f.community_owner_id=%s AND f.transaction_type='PAYOUT' AND f.status='POSTED' ORDER BY f.occurred_at DESC LIMIT 8""",
                        (u["id"],))
    communities = db.query("SELECT cm.*, (SELECT count(*) FROM financial_transaction f WHERE f.community_id=cm.community_id "
                           "AND f.transaction_type='PAYOUT' AND f.status='POSTED') AS posts FROM community cm WHERE owner_id=%s "
                           "AND (verification_status <> 'REJECTED' OR reviewed_at > now() - INTERVAL '30 days') ORDER BY title", (u["id"],))
    platforms = db.query("SELECT * FROM platform WHERE is_active ORDER BY platform_code")
    currencies = db.query("SELECT currency_code FROM currency WHERE is_active ORDER BY currency_code")
    home_currency = db.one("SELECT j.reporting_currency AS code FROM crm_account c JOIN jurisdiction j ON j.jurisdiction_id = c.country_id "
                           "WHERE c.crm_account_id=%s", (u["id"],))["code"]
    withdrawals = db.query("SELECT w.*, fn_withdrawal_block(w.withdrawal_id) AS block "
                           "FROM withdrawal w JOIN wallet USING (wallet_id) WHERE wallet.crm_account_id=%s "
                           "ORDER BY w.created_at DESC LIMIT 10", (u["id"],))
    cur = wallets[0]["currency_code"] if wallets else "TRY"
    monthly = db.query("""SELECT date_trunc('month', occurred_at) AS m,
                                 sum(COALESCE(amount_local, amount * (1 - COALESCE(commission_rate, 0)) - withholding_amount)
                                     * (amount - corrected_amount) / amount) AS v
                            FROM financial_transaction WHERE community_owner_id=%s AND transaction_type='PAYOUT' AND status='POSTED'
                             AND COALESCE(local_currency_code, currency_code)=%s AND occurred_at >= date_trunc('month', now()) - INTERVAL '5 months' GROUP BY 1""", (u["id"], cur))
    offers = db.query("""SELECT o.*, cm.title AS community, c.title AS campaign, c.currency_code, c.ad_text, c.ad_url,
                                adv.display_name AS advertiser, replace(p.post_url_example, '{id}', cm.external_id) AS url_example,
                                cm.platform_code
                           FROM ad_offer o JOIN community cm USING (community_id) JOIN platform p USING (platform_code) JOIN campaign c USING (campaign_id)
                           JOIN crm_account adv ON adv.crm_account_id = c.advertiser_id
                          WHERE cm.owner_id=%s AND (o.status IN ('PENDING','ACCEPTED','PUBLISHED')
                                OR o.decided_at > now() - INTERVAL '7 days' OR o.paid_at > now() - INTERVAL '7 days')
                          ORDER BY CASE o.status WHEN 'PENDING' THEN 0 WHEN 'ACCEPTED' THEN 1 WHEN 'PUBLISHED' THEN 2 ELSE 3 END,
                                   o.created_at DESC LIMIT 30""", (u["id"],))
    # FR-59: yayınlanan kampanyaların ülke dağılımı; DHV hasılatı buradan hesaplanır
    shown = db.query("""SELECT DISTINCT o.campaign_id, o.community_id, c.title AS campaign, cm.title AS community, max(o.created_at) AS last_offer,
                               (SELECT jsonb_object_agg(COALESCE(i.jurisdiction_id, 0), i.impressions) FROM campaign_impression i
                                 WHERE i.campaign_id = o.campaign_id AND i.community_id = o.community_id) AS counts
                          FROM ad_offer o JOIN community cm USING (community_id) JOIN campaign c USING (campaign_id)
                         WHERE cm.owner_id=%s AND o.status IN ('PUBLISHED','PAID')
                         GROUP BY o.campaign_id, o.community_id, c.title, cm.title ORDER BY last_offer DESC LIMIT 5""", (u["id"],))
    countries = db.query("SELECT jurisdiction_id, name FROM jurisdiction WHERE level = 'COUNTRY' AND is_active ORDER BY name")
    return render(request, "owner/dashboard.html", shown=shown, countries=countries, wallets=wallets, earnings=earnings, communities=communities, platforms=platforms,
                  currencies=currencies, home_currency=home_currency,
                  withdrawals=withdrawals, chart=monthly_chart(f"Aylık kazanç ({cur})", monthly, cur), offers=offers,
                  holds=holds)


# ---------- Vitrin ve teklifler ----------
CATEGORIES = ["Teknoloji", "Kripto ve finans", "Haber", "Oyun", "Eğitim", "Yaşam ve moda", "Spor", "Yemek", "Seyahat", "Diğer"]


@router.get("/topluluklar/{cmid}/vitrin", response_class=HTMLResponse)
def storefront_form(request: Request, cmid: int):
    u = require(request, *ROLE)
    cm = db.one("SELECT * FROM community WHERE community_id=%s AND owner_id=%s AND verification_status='VERIFIED'", (cmid, u["id"]))
    if not cm:
        return redirect("/topluluk", "danger", "Topluluk bulunamadı.")
    return render(request, "owner/storefront.html", cm=cm, categories=CATEGORIES)


@router.post("/topluluklar/{cmid}/vitrin")
def storefront_save(request: Request, cmid: int, category: str = Form(""), member_count: str = Form(""),
                    price_per_post: str = Form(""), description: str = Form(""), is_listed: str = Form("")):
    u = require(request, *ROLE)
    back = f"/topluluk/topluluklar/{cmid}/vitrin"
    try:
        members = int(member_count) if member_count.strip() else None
        price = Decimal(price_per_post.replace(",", ".")) if price_per_post.strip() else None
        if price is not None and not price.is_finite():   # Decimal "NaN" ve "Infinity" yazılarını da kabul eder
            raise ValueError
    except (ValueError, ArithmeticError):
        return redirect(back, "warning", "Üye sayısı ve fiyat sayı olmalı.")
    if members is not None and members < 0 or price is not None and price <= 0:
        return redirect(back, "warning", "Üye sayısı negatif, fiyat sıfır olamaz.")
    listed = is_listed == "1"
    if listed and price is None:
        return redirect(back, "warning", "Vitrine çıkmak için gönderi başı fiyat girin.")
    db.run("storefront_save", lambda cur: cur.execute(
        "SELECT fn_storefront_save(%s::bigint, %s::text, %s::int, %s::numeric, %s::text, %s::boolean, %s::bigint)",
        (cmid, category if category in CATEGORIES else None, members, price, description.strip()[:500] or None, listed, u["id"])), u["id"], serializable=False)
    return redirect("/topluluk", "success", "Vitrin bilgileri kaydedildi." + (" Topluluk artık teklif alıyor." if listed else ""))


@router.post("/teklifler/{oid}/karar")
def offer_decide(request: Request, oid: int, accept: str = Form(...)):
    u = require(request, *ROLE)
    ok = accept == "1"
    db.run("offer_decide", lambda cur: cur.execute("SELECT fn_offer_decide(%s, %s, %s)", (oid, ok, u["id"])), u["id"])
    return redirect("/topluluk#teklifler", "success" if ok else "info",
                    "Teklif kabul edildi. Reklamı yayınlayınca gönderi bağlantısını girin." if ok else "Teklif reddedildi.")


@router.post("/gosterim/{cid}/{cmid}")
async def impressions_save(request: Request, cid: int, cmid: int):
    """FR-59: gösterimlerin ülke dağılımı. Alan adları ülke numarasıdır; 0 = diğer ülkeler."""
    u = require(request, *ROLE)
    form = await request.form()
    rows = [{"country": int(k[1:]) or None, "count": int(v)} for k, v in form.items()
            if re.fullmatch(r"j\d{1,9}", k) and re.fullmatch(r"\d{1,12}", str(v)) and int(v) > 0]
    if not rows:
        return redirect("/topluluk#gosterimler", "warning", "En az bir ülke için gösterim sayısı girin.")
    db.run("impressions", lambda cur: cur.execute("SELECT fn_impressions_set(%s::bigint, %s::bigint, %s::jsonb, %s::bigint)",
                                                  (cid, cmid, json.dumps(rows), u["id"])), u["id"])
    return redirect("/topluluk#gosterimler", "success", "Gösterim dağılımı kaydedildi.")


@router.post("/teklifler/{oid}/yayin")
def offer_publish(request: Request, oid: int, post_url: str = Form(...)):
    u = require(request, *ROLE)
    post_url = post_url.strip()
    # Biçim platform tablosundan gelir; aynı kural veritabanında fn_offer_publish içinde de uygulanır (MG029).
    p = db.one("""SELECT fn_post_url_ok(o.community_id, %s) AS ok, replace(p.post_url_example, '{id}', cm.external_id) AS example
                    FROM ad_offer o JOIN community cm USING (community_id) JOIN platform p USING (platform_code)
                   WHERE o.offer_id=%s AND cm.owner_id=%s""", (post_url, oid, u["id"]))
    if p and not p["ok"]:
        return redirect("/topluluk#teklifler", "warning",
                        f"Gönderi bağlantısı {p['example']} biçiminde olmalı. Gönderiye uzun basıp bağlantıyı kopyalayın.")
    db.run("offer_publish", lambda cur: cur.execute("SELECT fn_offer_publish(%s, %s, %s)", (oid, post_url, u["id"])), u["id"])
    return redirect("/topluluk#teklifler", "success", "Yayın bildirildi; reklamveren onaylayınca ödeme cüzdanınıza geçer.")


@router.post("/topluluklar")
def add_community(request: Request, title: str = Form(...), ref: str = Form(...), platform: str = Form("TELEGRAM"), currency: str = Form("")):
    u = require(request, *ROLE)
    currency = currency.strip().upper() or None   # boş: ülkenin para birimi (FR-03)
    title, ref, note = title.strip(), ref.strip(), ""
    p = db.one("SELECT * FROM platform WHERE platform_code=%s AND is_active", (platform,))
    if not p:
        return redirect("/topluluk", "danger", "Geçersiz platform.")
    if p["ownership_check"] == "CODE":
        # Botla doğrulanamayan platform (WhatsApp): kod üretilir, yönetici kanala bakıp onaylar.
        db.run("community_add", lambda cur: cur.execute("SELECT fn_community_add(%s,%s,%s,%s,%s::char(3))", (platform, ref, title, u["id"], currency)), u["id"])
        return redirect("/topluluk#topluluklar", "info",
                        "Başvurunuz alındı. Listede görünen kodu kanal açıklamanıza ekleyin; kontrol edilince topluluk açılır.")
    if not re.fullmatch(r"-?\d+", ref):
        return redirect("/topluluk", "warning", "Telegram chat id bir sayı olmalı (ör. -1001234567890).")
    if settings.telegram_bot_token:
        # Sahiplik kontrolü: kullanıcının bağlı Telegram hesabı sohbetin kurucusu/yöneticisi olmalı.
        tg = db.one("SELECT provider_user_id FROM auth_identity WHERE crm_account_id=%s AND provider='TELEGRAM' AND is_active",
                    (u["id"],))
        if not tg:
            return redirect("/profil", "warning", "Topluluk eklemeden önce Telegram hesabınızı bağlayın (Profil → Telegram'ı bağla).")
        try:
            title = telegram_bot.verify_chat_admin(int(ref), tg["provider_user_id"])
        except telegram_bot.ChatCheckError as e:
            db.log_error("MG018", "community_add", str(e), account=u["id"], request_ref=ref)
            return redirect("/topluluk", "danger", str(e))
    elif settings.dev_mode:
        note = " Telegram botu ayarlı olmadığı için sahiplik doğrulanmadı (yalnız geliştirme modunda izin verilir)."
    else:
        return redirect("/topluluk", "danger", "Topluluk sahipliği doğrulanamıyor: Telegram botu ayarlı değil. Yöneticiye başvurun.")
    db.run("community_add", lambda cur: cur.execute(
        "SELECT fn_community_add(%s,%s,%s,%s,%s::char(3))", (platform, ref, title, u["id"], currency)), u["id"])
    return redirect("/topluluk", "warning" if note else "success",
                    "Topluluk eklendi; reklamverenler artık bu topluluğu seçebilir." + note)


# ---------- Çekim (FR-07, FR-09, FR-37, FR-65) ----------
@router.get("/cekim", response_class=HTMLResponse)
def withdraw_form(request: Request):
    u = require(request, *ROLE)
    wallets = db.query("SELECT * FROM wallet WHERE crm_account_id=%s ORDER BY currency_code", (u["id"],))
    # Hesap biçimi ülkeden gelir: Meksika CLABE, diğerleri IBAN
    fmt = db.one("SELECT b.* FROM jurisdiction j JOIN bank_account_format b ON b.format_code = j.bank_account_format "
                 "WHERE j.jurisdiction_id=%s", (u["country_id"],))
    kyc = kyc_state(u["id"])
    # FR-07: kazanç, kuru bulunan herhangi bir etkin para biriminde çekilebilir
    currencies = [r["currency_code"] for r in db.query(
        "SELECT currency_code FROM currency WHERE is_active AND currency_code IN "
        "(SELECT currency_code FROM wallet UNION SELECT reporting_currency FROM jurisdiction) ORDER BY currency_code")]
    return render(request, "owner/withdraw.html", wallets=wallets, fmt=fmt, idem=uuid.uuid4().hex, kyc=kyc, currencies=currencies,
                  rules=limits.rules_for("WITHDRAWAL", u["id"]))


# ---------- Kimlik doğrulama (FR-35) ----------
def kyc_state(account: int) -> dict:
    """Hesabın KYC durumu ve çekim eşiği (ülkenin kuralı, yoksa genel eşik), her cüzdanın para biriminde.
    Kullanılan tutar hesabın bütün cüzdanlarının toplamıdır; kur yoksa boş gelir."""
    acc = db.one("SELECT kyc_status FROM crm_account WHERE crm_account_id=%s", (account,))
    limits = db.query("""SELECT w.currency_code, t.amount AS threshold, t.window_days,
                                fn_kyc_used(w.wallet_id, t.window_days) AS used
                           FROM wallet w CROSS JOIN LATERAL fn_kyc_threshold(w.wallet_id) t
                          WHERE w.crm_account_id=%s AND t.amount > 0 ORDER BY w.currency_code""", (account,))
    return {"status": acc["kyc_status"], "limits": limits}


@router.get("/kimlik", response_class=HTMLResponse)
def kyc_form(request: Request):
    u = require(request, *ROLE)
    docs = db.query("""SELECT kyc_document_id, doc_type, file_name, mime_type, size_bytes, status, uploaded_at, review_note
                         FROM kyc_document WHERE crm_account_id=%s AND status <> 'REPLACED'
                        ORDER BY uploaded_at DESC LIMIT 10""", (u["id"],))
    return render(request, "owner/kyc.html", kyc=kyc_state(u["id"]), docs=docs)


@router.post("/kimlik")
async def kyc_upload(request: Request, doc_type: str = Form(...), file: UploadFile = File(...)):
    u = require(request, *ROLE)
    data = await file.read(documents.MAX_BYTES + 1)
    mime = documents.sniff(data)
    db.run("kyc_upload", lambda cur: cur.execute("SELECT fn_kyc_upload(%s, %s, %s, %s, %s)",
                                                  (u["id"], doc_type, (file.filename or "")[:200], mime, data)), u["id"])
    st = db.one("SELECT kyc_status FROM crm_account WHERE crm_account_id=%s", (u["id"],))["kyc_status"]
    return redirect("/topluluk/kimlik", "success",
                    "Belgeleriniz incelemeye gönderildi; sonuç bildirim olarak gelecek." if st == "PENDING"
                    else "Belge yüklendi. İncelemeye gönderilmesi için diğer belgeyi de yükleyin.")


# ---------- Mukimlik belgesi (FR-51) ----------
@router.get("/mukimlik", response_class=HTMLResponse)
def residency_form(request: Request):
    u = require(request, *ROLE)
    certs = db.query("""SELECT r.*, j.iso_country_code, lower(r.valid_period) AS valid_from, upper(r.valid_period) - 1 AS valid_to
                          FROM residency_certificate r JOIN jurisdiction j ON j.jurisdiction_id = r.country_id
                         WHERE r.crm_account_id=%s ORDER BY lower(r.valid_period) DESC""", (u["id"],))
    history = db.query("""SELECT h.*, j.iso_country_code, lower(h.valid_period) AS valid_from, upper(h.valid_period) - 1 AS valid_to
                            FROM residency_certificate_history h JOIN jurisdiction j ON j.jurisdiction_id = h.country_id
                           WHERE h.crm_account_id=%s ORDER BY h.changed_at DESC LIMIT 30""", (u["id"],))
    countries = db.query("SELECT jurisdiction_id, iso_country_code FROM jurisdiction WHERE level='COUNTRY' ORDER BY iso_country_code")
    return render(request, "owner/residency.html", certs=certs, history=history, countries=countries, today=dt.date.today())


@router.post("/mukimlik")
async def residency_save(request: Request, country_id: int = Form(...), valid_from: dt.date = Form(...), valid_to: dt.date = Form(...),
                   received_on: dt.date = Form(...), document_ref: str = Form(...), certificate_id: int = Form(None),
                   file: UploadFile = File(None)):
    u = require(request, *ROLE)
    doc = await documents.read(file)
    if doc is None and certificate_id is None:
        return redirect("/topluluk/mukimlik", "warning", "Mukimlik belgesinin dosyasını seçin.")

    def work(cur):
        cur.execute("SELECT fn_residency_save(%s,%s,%s,%s,%s,%s,%s,%s) AS id",
                    (u["id"], certificate_id, country_id, valid_from, valid_to, received_on, document_ref, u["id"]))
        cid = cur.fetchone()["id"]
        if doc:   # DR-27: dosya şifreli saklanır
            cur.execute("SELECT fn_residency_file_set(%s::bigint, %s::bigint, %s::bigint)", (cid, documents.add(cur, u["id"], "RESIDENCY", doc, u["id"]), u["id"]))
    db.run("residency_save", work, u["id"])
    return redirect("/topluluk/mukimlik", "success", "Mukimlik belgesi kaydedildi ve incelemeye gönderildi; onaylanınca anlaşma oranı uygulanır.")


@router.get("/belge/{fid}")
def document_file(request: Request, fid: int):
    u = require(request, *ROLE, "ADVERTISER")   # stopaj belgesi reklamverenin de olabilir
    return documents.open_file(fid, u["id"]) or redirect("/profil", "warning", "Belge bulunamadı.")


@router.post("/cekim")
def withdraw_request(request: Request, wallet_id: int = Form(...), amount: Decimal = Form(...), account_no: str = Form(...),
                     idem: str = Form(...), target_currency: str = Form(""), quote_id: int = Form(None)):
    u = require(request, *ROLE)
    target = target_currency.strip().upper()[:3]
    wallet = db.one("SELECT currency_code FROM wallet WHERE wallet_id=%s AND crm_account_id=%s", (wallet_id, u["id"]))
    if wallet and target == wallet["currency_code"]:
        target = ""
    if target and quote_id is None:   # FR-53: önce teklif gösterilir; onay, teklifin süresi içinde aynı kurla işlenir
        q = db.run("fx_quote", lambda cur: cur.execute("SELECT * FROM fn_fx_quote_create(%s::bigint, %s::numeric, %s::char(3), %s::bigint)",
                                                       (wallet_id, amount, target, u["id"])).fetchone(), u["id"])
        seconds = round((q["expires_at"] - q["created_at"]).total_seconds())
        return render(request, "owner/quote.html", q=q, seconds=seconds, account_no=account_no, idem=idem)

    found = sanctions.look_up(u["id"])

    def work(cur):
        cur.execute("SELECT fn_withdrawal_request('WEB', %s, %s, %s, %s, %s) AS id", (idem, wallet_id, amount, account_no, u["id"]))
        wid = cur.fetchone()["id"]
        if target:   # FR-07: seçilen para biriminde ödeme, onaylanan teklifin kuruyla
            cur.execute("SELECT fn_withdrawal_apply_quote(%s::bigint, %s::bigint, %s::bigint)", (wid, quote_id, u["id"]))
        # FR-36: çekim anında yaptırım taraması; eşleşme ya da taranamama çekimi Onay Bekliyor'a alır
        if sanctions.screen(cur, u["id"], "WITHDRAWAL", wid, u["id"], found) != "CLEAR":
            return wid, None, None, "SANCTIONS"
        cur.execute("SELECT fn_withdrawal_block(%s::bigint) AS b", (wid,))
        if cur.fetchone()["b"]:   # FR-35: tutar bloke, çekim kimlik belgelerinin onayını bekler
            return wid, None, None, "KYC"
        return (wid, *_issue_2fa(cur, u["id"], wid), None)
    wid, code, notif, held = db.run("withdrawal_request", work, u["id"], idem)
    if held == "KYC":
        return redirect("/topluluk/kimlik", "warning", "Çekim talebiniz alındı ve tutar bloke edildi (Onay bekliyor). Kimlik ve ikametgah belgeniz onaylanınca devam edebilirsiniz.")
    if held:
        return redirect("/topluluk", "warning", "Çekim talebiniz uyum incelemesine alındı (Onay bekliyor). İnceleme bitince size haber vereceğiz.")
    return _after_2fa_issue(u, wid, code, notif)


def _issue_2fa(cur, uid, wid):
    """Yeni banka hesabına ilk çekimde doğrulama kodu üretir; gerekmiyorsa (None, None)."""
    cur.execute("SELECT is_new_bank_account, two_factor_verified_at FROM withdrawal WHERE withdrawal_id=%s", (wid,))
    w = cur.fetchone()
    if not (w["is_new_bank_account"] and not w["two_factor_verified_at"]):
        return None, None
    cur.execute("SELECT contact_point_id FROM contact_point WHERE crm_account_id=%s AND is_verified "
                "ORDER BY (channel='TELEGRAM') DESC LIMIT 1", (uid,))
    cp = cur.fetchone()
    if cp is None:
        raise db.AppError("MG011", db.user_message("MG011"))
    cur.execute("SELECT fn_issue_otp(%s, 'WITHDRAWAL_2FA', 'WITHDRAWAL', %s, %s) AS code", (uid, wid, cp["contact_point_id"]))
    code = cur.fetchone()["code"]
    cur.execute("SELECT notification_id FROM one_time_code WHERE related_id=%s AND purpose='WITHDRAWAL_2FA' "
                "AND consumed_at IS NULL", (wid,))
    return code, cur.fetchone()["notification_id"]


def _pay_out(u, wid, paid_message):
    """Çekimi İşleniyor durumuna alır, sonra bankanın yanıtını işler (S20 c). İkisi ayrı işlemdir: yanıt gelmezse çekim
    İşleniyor durumunda bekler ve arka plan işi sonuçlandırır."""
    db.run("withdrawal_process", lambda cur: cur.execute("SELECT fn_withdrawal_process(%s,%s)", (wid, u["id"])), u["id"], str(wid))
    status = bank.settle(wid, u["id"])
    if status == "PROCESSING":   # canlı: ödeme emri finansta, sonuç bildirimle gelir
        return redirect("/topluluk", "success", "Çekim talebiniz onaylandı ve ödeme sırasına alındı. Banka transferi yapılınca haber vereceğiz.")
    if status == "FAILED":
        return redirect("/topluluk", "danger", "Banka çekimi geri çevirdi; tutar kullanılabilir bakiyenize döndü. Hesap numaranızı kontrol edin.")
    return redirect("/topluluk", "success", paid_message)


def _after_2fa_issue(u, wid, code, notif):
    if code:
        notify.send_direct(notif, f"Magfi çekim doğrulama kodunuz: {code}. 5 dakika geçerlidir. Kimseyle paylaşmayın.")
        return redirect(f"/topluluk/cekim/{wid}/dogrula", "info",
                        "Bu banka hesabına ilk kez çekim yapıyorsunuz. Telegram veya e-posta ile gelen 6 haneli kodu girin.")
    return _pay_out(u, wid, "Çekim talebiniz işlendi ve banka hesabınıza gönderildi (test).")


@router.post("/cekim/{wid}/devam")
def withdraw_resume(request: Request, wid: int):
    """Uyum incelemesi ya da kimlik onayı biten (Onay bekliyor) çekime devam: gerekirse doğrulama kodu istenir."""
    u = require(request, *ROLE)
    w = db.one("SELECT w.status, fn_withdrawal_block(w.withdrawal_id) AS block FROM withdrawal w JOIN wallet USING (wallet_id) WHERE w.withdrawal_id=%s AND wallet.crm_account_id=%s",
               (wid, u["id"]))
    if not w or w["status"] != "PENDING_APPROVAL":
        return redirect("/topluluk", "danger", "Çekim bulunamadı.")
    if w["block"] == "KYC":
        return redirect("/topluluk/kimlik", "warning", db.user_message("MG037"))
    code, notif = db.run("withdrawal_resume", lambda cur: _issue_2fa(cur, u["id"], wid), u["id"], str(wid))
    return _after_2fa_issue(u, wid, code, notif)


@router.get("/cekim/{wid}/dogrula", response_class=HTMLResponse)
def withdraw_verify_form(request: Request, wid: int):
    u = require(request, *ROLE)
    w = db.one("SELECT w.* FROM withdrawal w JOIN wallet USING (wallet_id) WHERE w.withdrawal_id=%s AND wallet.crm_account_id=%s",
               (wid, u["id"]))
    if not w:
        return redirect("/topluluk", "danger", "Çekim bulunamadı.")
    return render(request, "owner/verify.html", w=w)


@router.post("/cekim/{wid}/dogrula")
def withdraw_verify(request: Request, wid: int, code: str = Form(...)):
    u = require(request, *ROLE)
    ok = db.run("otp_verify", lambda cur: cur.execute(
        "SELECT fn_verify_otp(%s,'WITHDRAWAL_2FA','WITHDRAWAL',%s,%s) AS ok", (u["id"], wid, code.strip())).fetchone()["ok"],
        u["id"], str(wid))
    if not ok:
        ref = db.log_error("MG008", "otp_verify", "hatalı kod", account=u["id"], request_ref=str(wid))
        return redirect(f"/topluluk/cekim/{wid}/dogrula", "danger", f"{db.user_message('MG008')} (Hata ref: #{ref})")
    return _pay_out(u, wid, "Kod doğrulandı. Çekim banka hesabınıza gönderildi (test).")


@router.post("/cekim/{wid}/iptal")
def withdraw_cancel(request: Request, wid: int):
    u = require(request, *ROLE)
    db.run("withdrawal_cancel", lambda cur: cur.execute("SELECT fn_withdrawal_cancel(%s,%s)", (wid, u["id"])), u["id"], str(wid))
    return redirect("/topluluk", "info", "Çekim iptal edildi; tutar kullanılabilir bakiyenize döndü.")


# ---------- Faturalar ----------
# ---------- Stopaj belgeleri ----------
@router.get("/stopaj", response_class=HTMLResponse)
def wht_certificates(request: Request):
    u = require(request, *ROLE)
    return render(request, "owner/wht.html", rows=withholding.groups(u["id"]))


@router.get("/stopaj/{month}/{currency}", response_class=HTMLResponse)
def wht_certificate(request: Request, month: str, currency: str):
    u = require(request, *ROLE)
    if not re.fullmatch(r"\d{4}-\d{2}", month) or not re.fullmatch(r"[A-Z]{3}", currency):
        return redirect("/topluluk/stopaj", "warning", "Belge bulunamadı.")
    lines = db.query("""SELECT w.*, t.rate, t.tax_point_date, j.name AS jurisdiction, le.legal_name, le.tax_number
                          FROM withholding_certificate w
                          JOIN tax_line t ON t.tax_line_id = w.tax_line_id AND t.transaction_occurred_at = w.tax_line_occurred_at
                          JOIN jurisdiction j ON j.jurisdiction_id = t.jurisdiction_id
                          JOIN legal_entity le ON le.legal_entity_id = w.legal_entity_id
                         WHERE w.community_owner_id = %s AND w.period_month = %s::date AND w.currency_code = %s
                           AND w.status = 'RECEIVED' ORDER BY t.tax_point_date, w.withholding_certificate_id""",
                     (u["id"], month + "-01", currency))
    if not lines:
        return redirect("/topluluk/stopaj", "warning", "Bu dönem için düzenlenmiş stopaj belgesi yok.")
    return render(request, "owner/wht_certificate.html", lines=lines, month=month, currency=currency,
                  base=sum(x["taxable_base"] for x in lines), amount=sum(x["tax_amount"] for x in lines))


@router.get("/faturalar", response_class=HTMLResponse)
def invoices(request: Request):
    u = require(request, *ROLE)
    # FR-49: ödeme ters çevrildiyse ya da kısmen düzeltildiyse faturanın düzeltme belgeleri (credit note) de gösterilir
    rows = db.query("""SELECT i.*, n.invoice_number AS reissued_by, q.status AS efatura_status, q.external_ref,
                              (SELECT json_agg(json_build_object('no', cn.credit_note_number, 'date', to_char(cn.issue_date, 'DD.MM.YYYY'),
                                                                 'amount', cn.net_amount + cn.tax_amount) ORDER BY cn.credit_note_id)
                                 FROM credit_note cn WHERE cn.original_invoice_id = i.invoice_id AND cn.status = 'ISSUED') AS credit_notes
                         FROM invoice i
                         LEFT JOIN invoice n ON n.reissues_invoice_id = i.invoice_id   -- FR-43: iptal edilenin yerine düzenlenen
                         LEFT JOIN LATERAL (   -- fatura birden çok ülkenin biçiminde kuyrukta olabilir; önce indirilen UBL-TR gösterilir
                              SELECT x.status, x.external_ref FROM external_compliance_queue x
                               WHERE x.reference_type = 'INVOICE' AND x.reference_id = i.invoice_id AND x.status <> 'REJECTED'
                               ORDER BY (x.document_format = 'UBL-TR') DESC, x.queue_id DESC LIMIT 1) q ON TRUE
                        WHERE i.counterparty_id=%s ORDER BY i.invoice_id DESC""", (u["id"],))
    due = db.query("SELECT * FROM v_owner_invoice_due WHERE crm_account_id = %s ORDER BY due_date, transaction_id", (u["id"],))
    return render(request, "owner/invoices.html", rows=rows, due=due, today=dt.date.today())


@router.post("/faturalar/kendi")
async def own_invoice(request: Request, number: str = Form(...), issue_date: dt.date = Form(...), tax: str = Form("0"), txn: list[int] = Form([]),
                      file: UploadFile = File(None)):
    """FR-48: belge kuralı "sahip fatura keser" olan ödemelerde topluluk sahibinin kendi faturası kaydedilir."""
    u = require(request, *ROLE)
    doc, vat = await documents.read(file), parse_amount(tax or "0")
    if doc is None or not txn:
        return redirect("/topluluk/faturalar", "warning", "Ödemeleri işaretleyin ve faturanın dosyasını seçin.")
    db.run("owner_invoice", lambda cur: cur.execute(
        "SELECT fn_owner_invoice_record(%s::bigint, %s::text, %s::date, %s::numeric, %s::bigint[], %s::bigint, %s::bigint)",
        (u["id"], number[:50], issue_date, vat, txn, documents.add(cur, u["id"], "OWNER_INVOICE", doc, u["id"]), u["id"])), u["id"], number[:50])
    return redirect("/topluluk/faturalar", "success", "Faturanız kaydedildi.")


@router.get("/faturalar/{iid}.xml")
def invoice_xml(request: Request, iid: int):
    u = require(request, *ROLE, "FINANCE", "PLATFORM_ADMIN", "AUDITOR")
    return invoice_file(u, iid, "/topluluk/faturalar")


def invoice_file(u, iid, back):
    """Faturanın UBL-TR dosyası; topluluk sahibi ve reklamveren yalnız kendi adına kesileni indirir."""
    inv = db.one("SELECT invoice_number, counterparty_id, status FROM invoice WHERE invoice_id=%s AND document_type='INVOICE' AND direction <> 'ISSUED_BY_COUNTERPARTY'", (iid,)) \
        if u["role"] == "ADVERTISER" else db.one("SELECT invoice_number, counterparty_id, status FROM invoice WHERE invoice_id=%s AND direction <> 'ISSUED_BY_COUNTERPARTY'", (iid,))
    if not inv or (u["role"] in ("COMMUNITY_OWNER", "ADVERTISER") and inv["counterparty_id"] != u["id"]):
        return redirect(back, "danger", "Fatura bulunamadı.")
    if inv["status"] == "CANCELLED":   # FR-43: iptal edilen belgenin dosyası geçerliymiş gibi dağıtılmaz
        return redirect(back, "warning", "Bu fatura iptal edildi; yerine düzenlenen faturayı indirin.")
    xml = efatura.render(edoc.document("INVOICE", iid, "UBL-TR"))
    transfer.log_export("EINVOICE_UBL_TR", f"{inv['invoice_number']}.xml", 1, u["id"])
    return Response(xml, media_type="application/xml",
                    headers={"Content-Disposition": f"attachment; filename={inv['invoice_number']}.xml"})
