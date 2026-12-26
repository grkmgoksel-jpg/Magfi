"""Reklamveren paneli: cüzdanlar, bakiye yükleme (test PSP), kampanyalar, yayın onayı/ödeme, işlemler."""
import uuid
from decimal import Decimal

from fastapi import APIRouter, Form, Request
from fastapi.responses import HTMLResponse, Response

from .. import db
from ..config import settings
from ..services import limits, transfer
from ..web import monthly_chart, redirect, render, require

router = APIRouter(prefix="/reklamveren")
ROLE = ("ADVERTISER",)


def _wallets(uid):
    return db.query("SELECT * FROM wallet WHERE crm_account_id=%s ORDER BY currency_code <> 'USD', currency_code", (uid,))


def _transactions(uid, limit=50, offset=0, f=None):
    """Reklamverenin işlemleri, yeniden eskiye. f: _txn_filters() çıktısı (tür, para birimi, tarih aralığı)."""
    where, args = ["f.advertiser_id = %s"], [uid]
    f = f or {}
    if f.get("tur"):
        where.append("f.transaction_type = %s"); args.append(f["tur"])
    if f.get("para"):
        where.append("f.currency_code = %s"); args.append(f["para"])
    if f.get("bas"):
        where.append("f.occurred_at >= %s::date"); args.append(f["bas"])
    if f.get("bit"):
        where.append("f.occurred_at < %s::date + 1"); args.append(f["bit"])
    return db.query(f"""SELECT f.transaction_id, f.occurred_at, f.transaction_type, f.amount, f.corrected_amount, f.currency_code, f.status,
                              c.title AS campaign, cm.title AS community
                         FROM financial_transaction f
                         LEFT JOIN campaign c ON c.campaign_id = f.campaign_id
                         LEFT JOIN community cm ON cm.community_id = f.community_id
                        WHERE {" AND ".join(where)}
                        ORDER BY f.occurred_at DESC, f.transaction_id DESC LIMIT %s OFFSET %s""", (*args, limit, offset))


TXN_TYPES = ("TOPUP", "SPEND", "PAYOUT", "REFUND", "FEE")
PAGE_SIZE = 25


def _txn_filters(request: Request):
    """Adres satırındaki filtreleri doğrular; geçersiz değerleri yok sayar (SQL'e yalnız bilinen değerler gider)."""
    import datetime as dt
    q = request.query_params
    f = {"tur": q.get("tur") if q.get("tur") in TXN_TYPES else "",
         "para": q.get("para", "") if len(q.get("para", "")) == 3 and q.get("para", "").isalpha() else ""}
    for k in ("bas", "bit"):
        try:
            f[k] = dt.date.fromisoformat(q.get(k, "")).isoformat()
        except ValueError:
            f[k] = ""
    return f


@router.get("", response_class=HTMLResponse)
def dashboard(request: Request):
    u = require(request, *ROLE)
    campaigns = db.query("""SELECT c.*, e.balance AS escrow,
                                   COALESCE((SELECT sum(amount - corrected_amount) FROM financial_transaction f WHERE f.campaign_id=c.campaign_id
                                             AND f.transaction_type='PAYOUT' AND f.status='POSTED'),0) AS spent
                              FROM campaign c JOIN escrow_account e USING (campaign_id)
                             WHERE c.advertiser_id=%s ORDER BY c.campaign_id DESC LIMIT 5""", (u["id"],))
    wallets = _wallets(u["id"])
    cur = wallets[0]["currency_code"] if wallets else "USD"
    spend = db.query("""SELECT date_trunc('month', occurred_at) AS m, sum(amount - corrected_amount) AS v FROM financial_transaction
                         WHERE advertiser_id=%s AND transaction_type='PAYOUT' AND status='POSTED' AND currency_code=%s
                           AND occurred_at >= date_trunc('month', now()) - INTERVAL '5 months' GROUP BY 1""", (u["id"], cur))
    return render(request, "adv/dashboard.html", wallets=wallets, campaigns=campaigns, txns=_transactions(u["id"], 8),
                  chart=monthly_chart(f"Aylık yayın harcaması ({cur})", spend, cur))


# ---------- Bakiye yükleme ----------
@router.get("/bakiye-yukle", response_class=HTMLResponse)
def topup_form(request: Request):
    u = require(request, *ROLE)
    rules = limits.rules_for("TOPUP", u["id"])
    payments = db.query("""SELECT t.topup_id, t.created_at, t.amount, t.fee_amount, t.currency_code, t.payment_method,
                                  t.psp_reference, t.status, fn_topup_refunded(t.topup_id) AS refunded,
                                  i.invoice_number AS document_no,
                                  (SELECT string_agg(cn.credit_note_number, ', ' ORDER BY cn.credit_note_id) FROM credit_note cn
                                    WHERE cn.original_invoice_id = i.invoice_id AND cn.status = 'ISSUED') AS credit_notes,
                                  w.available_balance
                             FROM topup t JOIN wallet w USING (wallet_id)
                             LEFT JOIN invoice i ON i.topup_id = t.topup_id AND i.status = 'ISSUED'
                            WHERE w.crm_account_id=%s AND (t.status <> 'PENDING' OR (t.payment_method = 'BANK_TRANSFER' AND %s))
                            ORDER BY t.topup_id DESC LIMIT 12""", (u["id"], settings.live_mode))
    for t in payments:  # FR-10: hizmet bedeli iade edilmez; cüzdandaki harcanmamış bakiyeden fazlası da edilemez
        t["refundable"] = max(min(t["amount"] - t["fee_amount"] - t["refunded"], t["available_balance"]), 0) \
            if t["status"] in ("CONFIRMED", "REFUNDED_PARTIAL") else 0
    return render(request, "adv/topup.html", wallets=_wallets(u["id"]), rules=rules, idem=uuid.uuid4().hex,
                  payments=payments, refund_rules={r["currency_code"]: r for r in limits.rules_for("REFUND", u["id"])}, new_key=lambda: uuid.uuid4().hex)


@router.post("/odemeler/{tid}/iade")
def topup_refund(request: Request, tid: int, amount: Decimal = Form(...), reason: str = Form(""), idem: str = Form(...)):
    """FR-10: harcanmamış bakiyenin ödeme yöntemine iadesi (kısmi veya tam)."""
    u = require(request, *ROLE)

    def work(cur):
        txn = cur.execute("SELECT fn_topup_refund('WEB', %s, %s, %s, %s, %s) AS txn", (idem, tid, amount, reason[:200], u["id"])).fetchone()["txn"]
        if settings.live_mode:   # defterle aynı işlemde: ödeme emri olmayan iade kalmasın
            cur.execute("SELECT fn_bank_order_refund(%s::bigint)", (txn,))
    db.run("topup_refund", work, u["id"], idem)
    if settings.live_mode:
        return redirect("/reklamveren/bakiye-yukle#odemeler", "success",
                        "İade talebiniz alındı; tutar banka transferiyle geri gönderilince haber vereceğiz.")
    return redirect("/reklamveren/bakiye-yukle#odemeler", "success",
                    "İade talebiniz işlendi; tutar ödediğiniz yönteme geri gönderildi.")


@router.post("/bakiye-yukle")
def topup_create(request: Request, wallet_id: int = Form(...), amount: Decimal = Form(...), method: str = Form("CARD"),
                 idem: str = Form(...)):
    u = require(request, *ROLE)
    if settings.live_mode:
        if method != "BANK_TRANSFER":   # kart sağlayıcısı bağlı değil; test ödeme sayfası canlıda açılmaz
            return redirect("/reklamveren/bakiye-yukle", "warning", "Kart ödemesi şu an kullanılamıyor; havale / EFT seçin.")
        w = db.one("SELECT currency_code FROM wallet WHERE wallet_id = %s AND crm_account_id = %s", (wallet_id, u["id"]))
        if w and not _company_account(w["currency_code"]):
            return redirect("/reklamveren/bakiye-yukle", "warning", "Bu para biriminde henüz havale alınamıyor; başka bir cüzdan seçin.")
    tid = db.run("topup_create", lambda cur: cur.execute("SELECT fn_topup_create('WEB', %s, %s, %s, %s, %s) AS id",
                                                          (idem, wallet_id, amount, method, u["id"])).fetchone()["id"],
                 u["id"], idem)
    return redirect(f"/reklamveren/odeme/{tid}")


def _company_account(currency: str):
    return db.one("""SELECT a.*, e.legal_name FROM company_bank_account a JOIN legal_entity e USING (legal_entity_id)
                      WHERE a.is_active AND a.currency_code = %s AND a.legal_entity_id = fn_default_entity()""", (currency,))


@router.get("/odeme/{tid}", response_class=HTMLResponse)
def psp_page(request: Request, tid: int):
    u = require(request, *ROLE)
    t = db.one("SELECT t.* FROM topup t JOIN wallet w USING (wallet_id) WHERE t.topup_id=%s AND w.crm_account_id=%s", (tid, u["id"]))
    if not t:
        return redirect("/reklamveren", "danger", "Ödeme bulunamadı.")
    if settings.live_mode:
        code = db.one("SELECT fn_topup_code(%s::bigint) AS c", (tid,))["c"]
        return render(request, "adv/transfer.html", t=t, code=code, account=_company_account(t["currency_code"]))
    countries = db.query("SELECT iso_country_code AS code, name FROM jurisdiction WHERE level = 'COUNTRY' "
                         "AND iso_country_code IS NOT NULL ORDER BY name")
    own = db.one("SELECT iso_country_code FROM jurisdiction WHERE jurisdiction_id=%s", (u["country_id"],))
    return render(request, "adv/psp.html", t=t, countries=countries + [{"code": c, "name": n} for c, n in CARD_COUNTRIES],
                  own_country=own["iso_country_code"] if own else "TR")


# Test sağlayıcısında seçilebilen, platformun hizmet vermediği kart ülkeleri
CARD_COUNTRIES = (("DE", "Almanya"), ("US", "ABD"), ("GB", "Birleşik Krallık"), ("NG", "Nijerya"))


def client_ip(request: Request) -> str | None:
    return request.client.host if request.client else None


@router.post("/odeme/{tid}")
def psp_result(request: Request, tid: int, result: str = Form(...), card_country: str = Form("")):
    """Test sağlayıcısı: ödemenin sonucunu kullanıcı seçer. Canlıda kapalıdır; bakiyeyi yalnız finans onayı yükler."""
    u = require(request, *ROLE)
    if settings.live_mode:
        return redirect(f"/reklamveren/odeme/{tid}", "danger", "Ödemeyi yalnız finans ekibi onaylar.")
    t = db.one("SELECT t.payment_method FROM topup t JOIN wallet w USING (wallet_id) WHERE t.topup_id=%s AND w.crm_account_id=%s",
               (tid, u["id"]))
    if not t:
        return redirect("/reklamveren", "danger", "Ödeme bulunamadı.")
    # FR-38: sonuç ne olursa olsun deneme kaydedilir; aynı IP'den farklı ülke kartları fraud uyarısı açar.
    # Kart ödemesinde ülke zorunludur: boş bırakmak sahtekârlık kuralını atlatırdı.
    country = card_country.strip().upper()
    if t["payment_method"] == "CARD":
        if not db.one("SELECT 1 AS ok FROM iso_country WHERE iso_code=%s", (country,)):   # DR-01: ISO 3166-1
            return redirect(f"/reklamveren/odeme/{tid}", "warning", "Kartın ülkesini seçin.")
        db.run("card_attempt", lambda cur: cur.execute("SELECT fn_card_attempt(%s, %s, %s, %s)",
                                                        (tid, country, client_ip(request), u["id"])), u["id"], str(tid))
    if result == "ok":
        ref = "PSP-" + uuid.uuid4().hex[:10].upper()
        txn = db.run("topup_confirm", lambda cur: cur.execute("SELECT fn_topup_confirm(%s, %s, %s) AS txn", (tid, ref, u["id"])).fetchone()["txn"],
                     u["id"], str(tid))
        if txn is None:  # FR-38: sahtekârlık kuralı tetiklendi; ödeme uyum kararına kadar Beklemede
            return redirect("/reklamveren", "warning", "Ödemeniz güvenlik incelemesine alındı; inceleme olumlu sonuçlanınca bakiyenize geçer.")
        return redirect("/reklamveren", "success", f"Ödeme onaylandı, bakiyeniz yüklendi. PSP referansı: {ref}")
    db.run("topup_fail", lambda cur: cur.execute("SELECT fn_transition_state('TOPUP', %s, 'FAILED', %s, 'Kart reddedildi (test)')",
                                                  (tid, u["id"])), u["id"], str(tid))
    return redirect("/reklamveren", "warning", "Ödeme reddedildi; bakiyenize bir şey yansımadı.")


# ---------- Kampanyalar ----------
@router.get("/kampanyalar", response_class=HTMLResponse)
def campaigns(request: Request):
    u = require(request, *ROLE)
    rows = db.query("""SELECT c.*, e.balance AS escrow,
                              COALESCE((SELECT sum(amount) FROM financial_transaction f WHERE f.campaign_id=c.campaign_id
                                        AND f.transaction_type='SPEND' AND f.status='POSTED'),0) AS funded,
                              COALESCE((SELECT sum(amount - corrected_amount) FROM financial_transaction f WHERE f.campaign_id=c.campaign_id
                                        AND f.transaction_type='PAYOUT' AND f.status='POSTED'),0) AS spent
                         FROM campaign c JOIN escrow_account e USING (campaign_id)
                        WHERE c.advertiser_id=%s ORDER BY c.campaign_id DESC""", (u["id"],))
    countries = db.query("SELECT jurisdiction_id, name FROM jurisdiction WHERE level = 'COUNTRY' AND is_active ORDER BY name")
    return render(request, "adv/campaigns.html", rows=rows, wallets=_wallets(u["id"]), countries=countries, targets=[u["country_id"]])


@router.post("/kampanyalar")
def campaign_create(request: Request, title: str = Form(...), currency: str = Form(...), budget: Decimal = Form(...),
                    days: int = Form(30), targets: list[int] = Form(...)):
    u = require(request, *ROLE)

    def work(cur):
        cid = cur.execute("SELECT fn_campaign_create(%s,%s,%s,%s, now(), now() + make_interval(days => %s)) AS id",
                          (u["id"], title.strip(), currency, budget, days)).fetchone()["id"]
        cur.execute("SELECT fn_campaign_targets_set(%s::bigint, %s::bigint[], %s::bigint)", (cid, targets, u["id"]))   # FR-59
        return cid
    cid = db.run("campaign_create", work, u["id"])
    return redirect(f"/reklamveren/kampanyalar/{cid}", "success", "Kampanya oluşturuldu. Şimdi bütçe ayırarak yayına alın.")


MARKET_SORTS = {"uye": "Üye sayısı (çoktan aza)", "fiyat": "Fiyat (ucuzdan pahalıya)",
                "fiyat_azalan": "Fiyat (pahalıdan ucuza)", "yayin": "En çok yayın yapan"}


def _storefront(request: Request, currency: str):
    """Vitrindeki toplulukları süzgeç ve sıralamayla döndürür.

    Fiyatlar topluluğun para biriminde; sıralama ve "≈" gösterimi için kampanyanın para birimine son TCMB
    kuruyla yaklaşık çevrilir (yalnız okuma: kur tablosuna yazmaz, ödeme anındaki kesin hesap değişmez).
    """
    q = request.query_params
    f = {"kat": q.get("kat", "").strip(), "ulke": q.get("ulke", "").strip().upper(),
         "plat": q.get("plat", "").strip().upper(),
         "sirala": q.get("sirala", "uye") if q.get("sirala") in MARKET_SORTS else "uye"}
    where, args = ["cm.is_active", "cm.is_listed"], []
    if f["kat"]:
        where.append("cm.category = %s"); args.append(f["kat"])
    if f["ulke"]:
        where.append("j.iso_country_code = %s"); args.append(f["ulke"])
    if f["plat"]:
        where.append("cm.platform_code = %s"); args.append(f["plat"])
    rows = db.query(f"""SELECT cm.community_id, cm.title, cm.platform_code, p.name AS platform, cm.category, cm.member_count, cm.price_per_post, cm.currency_code,
                               cm.description, j.name AS country,
                               (SELECT count(*) FROM financial_transaction ft WHERE ft.community_id = cm.community_id
                                   AND ft.transaction_type = 'PAYOUT' AND ft.status = 'POSTED') AS posts
                          FROM community cm JOIN jurisdiction j ON j.jurisdiction_id = cm.country_id JOIN platform p USING (platform_code)
                         WHERE {' AND '.join(where)}""", args)
    try_rates = {r["base_currency"]: r["rate"] for r in db.query(
        """SELECT DISTINCT ON (base_currency) base_currency, rate FROM fx_rate
            WHERE quote_currency = 'TRY' AND rate_type = 'BUY' AND review_status = 'ACCEPTED'
            ORDER BY base_currency, valid_from DESC""")}
    try_rates["TRY"] = Decimal(1)
    for r in rows:
        if r["currency_code"] == currency:
            r["price_est"] = r["price_per_post"]
        elif r["currency_code"] in try_rates and currency in try_rates:
            r["price_est"] = r["price_per_post"] * try_rates[r["currency_code"]] / try_rates[currency]
        else:
            r["price_est"] = None
    big = Decimal("1e30")
    key = {"uye": lambda r: (-(r["member_count"] or 0), r["title"]),
           "fiyat": lambda r: (r["price_est"] if r["price_est"] is not None else big, r["title"]),
           "fiyat_azalan": lambda r: (-(r["price_est"] if r["price_est"] is not None else -big), r["title"]),
           "yayin": lambda r: (-r["posts"], r["title"])}[f["sirala"]]
    rows.sort(key=key)
    opts = db.query("""SELECT DISTINCT cm.category, j.iso_country_code, j.name, p.platform_code, p.name AS platform
                         FROM community cm JOIN platform p USING (platform_code)
                         JOIN jurisdiction j ON j.jurisdiction_id = cm.country_id WHERE cm.is_active AND cm.is_listed""")
    f["categories"] = sorted({o["category"] for o in opts if o["category"]})
    f["countries"] = sorted({(o["iso_country_code"], o["name"]) for o in opts}, key=lambda x: x[1])
    f["platforms"] = sorted({(o["platform_code"], o["platform"]) for o in opts})
    f["sorts"] = MARKET_SORTS
    f["active"] = bool(f["kat"] or f["ulke"] or f["plat"])
    return rows, f


@router.get("/kampanyalar/{cid}", response_class=HTMLResponse)
def campaign_detail(request: Request, cid: int):
    u = require(request, *ROLE)
    c = db.one("SELECT c.*, e.balance AS escrow, e.account_id, fn_campaign_shortfall(c.campaign_id) AS shortfall, "
               "COALESCE((SELECT sum(amount - corrected_amount) FROM financial_transaction f WHERE f.campaign_id=c.campaign_id "
               "AND f.transaction_type='PAYOUT' AND f.status='POSTED'),0) AS spent FROM campaign c JOIN escrow_account e USING (campaign_id) "
               "WHERE c.campaign_id=%s AND c.advertiser_id=%s", (cid, u["id"]))
    if not c:
        return redirect("/reklamveren/kampanyalar", "danger", "Kampanya bulunamadı.")
    communities = db.query("""SELECT cm.community_id, cm.title, cm.currency_code, j.name AS country, o.display_name AS owner, p.name AS platform
                                FROM community cm JOIN platform p USING (platform_code) JOIN crm_account o ON o.crm_account_id = cm.owner_id
                                JOIN jurisdiction j ON j.jurisdiction_id = cm.country_id
                               WHERE cm.is_active ORDER BY cm.title""")
    payouts = db.query("""SELECT f.occurred_at, f.amount, f.corrected_amount, f.currency_code, f.amount_local, f.local_currency_code,
                                 f.commission_rate, f.withholding_amount, cm.title AS community, r.rate AS fx, i.invoice_number,
                                 CASE WHEN f.advertiser_billed THEN i.invoice_id END AS own_invoice_id, i.gross_amount AS invoice_total
                            FROM financial_transaction f JOIN community cm USING (community_id)
                            LEFT JOIN fx_rate r ON r.fx_rate_id = f.fx_rate_id
                            LEFT JOIN LATERAL (   -- sahip adına düzenlenen belge (FR-48) burada gösterilmez
                                 SELECT x.invoice_id, x.invoice_number, x.gross_amount FROM invoice_line il JOIN invoice x USING (invoice_id)
                                  WHERE il.transaction_id = f.transaction_id AND il.transaction_occurred_at = f.occurred_at
                                    AND x.document_type = 'INVOICE' AND x.status = 'ISSUED' ORDER BY x.invoice_id DESC LIMIT 1) i ON TRUE
                           WHERE f.campaign_id=%s AND f.transaction_type='PAYOUT' AND f.status='POSTED' ORDER BY f.occurred_at DESC""", (cid,))
    # Defter açıklamaları "kampanya 1 → topluluk 3" gibi numara içerir ve kayıtlar değiştirilemez.
    # Okunur etiketi gösterirken kaynak işlemden isimleri alırız; asıl açıklama `description`da kalır.
    ledger = db.query("""SELECT je.posted_at, je.entry_type, je.description, l.debit, l.credit, l.currency_code,
                                CASE je.entry_type
                                     WHEN 'PAYOUT' THEN 'Yayın ödemesi → ' || COALESCE(cm.title, 'topluluk')
                                     WHEN 'SPEND'  THEN 'Cüzdandan bütçe aktarımı'
                                     ELSE je.description END AS label
                           FROM ledger_line l JOIN journal_entry je USING (journal_entry_id)
                           LEFT JOIN financial_transaction f ON f.transaction_id = je.source_transaction_id
                                                            AND f.occurred_at = je.source_transaction_at
                           LEFT JOIN community cm ON cm.community_id = f.community_id
                          WHERE l.account_id = %s ORDER BY je.posted_at DESC, l.line_no""", (c["account_id"],))
    wallet = db.one("SELECT * FROM wallet WHERE crm_account_id=%s AND currency_code=%s", (u["id"], c["currency_code"]))
    offers = db.query("""SELECT o.*, cm.title AS community, cm.currency_code AS community_currency,
                                (SELECT count(*) FROM ad_click k WHERE k.offer_id = o.offer_id) AS clicks,
                                (SELECT count(DISTINCT k.visitor_hash) FROM ad_click k WHERE k.offer_id = o.offer_id) AS visitors
                           FROM ad_offer o JOIN community cm USING (community_id)
                          WHERE o.campaign_id=%s ORDER BY (o.status = 'PUBLISHED') DESC, o.created_at DESC""", (cid,))
    open_ids = {o["community_id"] for o in offers if o["status"] in ("PENDING", "ACCEPTED", "PUBLISHED")}
    market, market_filter = _storefront(request, c["currency_code"])
    committed = db.one("SELECT fn_campaign_committed(%s) AS v", (cid,))["v"]
    countries = db.query("SELECT jurisdiction_id, name FROM jurisdiction WHERE level = 'COUNTRY' AND is_active ORDER BY name")
    targets = [r["jurisdiction_id"] for r in db.query("SELECT jurisdiction_id FROM campaign_target_country WHERE campaign_id=%s", (cid,))]
    impressions = db.query("""SELECT j.name AS country, sum(i.impressions) AS n FROM campaign_impression i LEFT JOIN jurisdiction j USING (jurisdiction_id)
                               WHERE i.campaign_id=%s GROUP BY j.name ORDER BY n DESC""", (cid,))
    return render(request, "adv/campaign.html", countries=countries, targets=targets, impressions=impressions, c=c, communities=communities, payouts=payouts, ledger=ledger,
                  wallet=wallet, idem=uuid.uuid4().hex, offers=offers, market=market, open_ids=open_ids, mf=market_filter,
                  committed=committed, free_escrow=(c["escrow"] or 0) - committed)


@router.post("/kampanyalar/{cid}/hedef")
def campaign_targets(request: Request, cid: int, targets: list[int] = Form(...)):
    u = require(request, *ROLE)
    db.run("campaign_targets", lambda cur: cur.execute(
        "SELECT fn_campaign_targets_set(%s::bigint, %s::bigint[], %s::bigint)", (cid, targets, u["id"])), u["id"])
    return redirect(f"/reklamveren/kampanyalar/{cid}", "success", "Hedef ülkeler kaydedildi.")


@router.post("/kampanyalar/{cid}/icerik")
def campaign_content(request: Request, cid: int, ad_text: str = Form(...), ad_url: str = Form("")):
    u = require(request, *ROLE)
    ad_text, ad_url = ad_text.strip(), ad_url.strip()
    if not (10 <= len(ad_text) <= 1000):
        return redirect(f"/reklamveren/kampanyalar/{cid}", "warning", "Reklam metni 10 ile 1000 karakter arasında olmalı.")
    if ad_url and not ad_url.startswith(("http://", "https://")):
        return redirect(f"/reklamveren/kampanyalar/{cid}", "warning", "Bağlantı http:// ya da https:// ile başlamalı.")
    db.run("campaign_content", lambda cur: cur.execute(
        "SELECT fn_campaign_content_set(%s::bigint, %s::text, %s::text, %s::bigint)", (cid, ad_text, ad_url or None, u["id"])), u["id"], serializable=False)
    return redirect(f"/reklamveren/kampanyalar/{cid}", "success", "Reklam içeriği kaydedildi.")


@router.post("/kampanyalar/{cid}/teklif")
def offer_create(request: Request, cid: int, community_id: int = Form(...), amount: Decimal = Form(...), note: str = Form("")):
    u = require(request, *ROLE)
    db.run("offer_create", lambda cur: cur.execute("SELECT fn_offer_create(%s, %s, %s, %s, %s)",
                                                   (cid, community_id, amount, note[:300], u["id"])), u["id"])
    return redirect(f"/reklamveren/kampanyalar/{cid}#teklifler", "success",
                    "Teklif gönderildi; topluluk sahibi kabul edince haber vereceğiz.")


@router.post("/teklifler/{oid}/iptal")
def offer_cancel(request: Request, oid: int):
    u = require(request, *ROLE)
    cid = db.one("SELECT o.campaign_id FROM ad_offer o JOIN campaign c USING (campaign_id) "
                 "WHERE o.offer_id=%s AND c.advertiser_id=%s", (oid, u["id"]))
    if not cid:
        return redirect("/reklamveren/kampanyalar", "danger", "Teklif bulunamadı.")
    db.run("offer_cancel", lambda cur: cur.execute("SELECT fn_offer_cancel(%s, %s)", (oid, u["id"])), u["id"])
    return redirect(f"/reklamveren/kampanyalar/{cid['campaign_id']}#teklifler", "info", "Teklif geri çekildi.")


@router.post("/teklifler/{oid}/ode")
def offer_pay(request: Request, oid: int, idem: str = Form(...)):
    u = require(request, *ROLE)
    cid = db.one("SELECT o.campaign_id FROM ad_offer o JOIN campaign c USING (campaign_id) "
                 "WHERE o.offer_id=%s AND c.advertiser_id=%s", (oid, u["id"]))
    if not cid:
        return redirect("/reklamveren/kampanyalar", "danger", "Teklif bulunamadı.")
    db.run("offer_pay", lambda cur: cur.execute("SELECT fn_offer_pay(%s, %s, %s)", (oid, idem, u["id"])), u["id"], idem)
    return redirect(f"/reklamveren/kampanyalar/{cid['campaign_id']}#teklifler", "success",
                    "Yayın onaylandı: topluluk sahibine ödeme yapıldı, komisyon faturası kesildi.")


@router.post("/kampanyalar/{cid}/butce")
def campaign_fund(request: Request, cid: int, amount: Decimal = Form(...), idem: str = Form(...)):
    u = require(request, *ROLE)
    db.run("campaign_fund", lambda cur: cur.execute("SELECT fn_campaign_fund('WEB', %s, %s, %s, %s)", (idem, cid, amount, u["id"])),
           u["id"], idem)
    return redirect(f"/reklamveren/kampanyalar/{cid}", "success", "Bütçe kampanya emanet hesabına aktarıldı.")


@router.post("/kampanyalar/{cid}/yayin")
def campaign_payout(request: Request, cid: int, community_id: int = Form(...), amount: Decimal = Form(...), idem: str = Form(...),
                    quote_id: int = Form(None)):
    u = require(request, *ROLE)
    db.run("campaign_payout", lambda cur: cur.execute(
        "SELECT fn_campaign_payout_quoted('WEB', %s, %s::bigint, %s::bigint, %s::numeric, %s::bigint, %s::bigint)",
        (idem, cid, community_id, amount, quote_id, u["id"])), u["id"], idem)
    return redirect(f"/reklamveren/kampanyalar/{cid}", "success",
                    "Yayın onaylandı: topluluk sahibine ödeme yapıldı, komisyon faturası kesildi.")


@router.post("/kampanyalar/{cid}/durum")
def campaign_status(request: Request, cid: int, status: str = Form(...)):
    u = require(request, *ROLE)
    if status not in ("ACTIVE", "PAUSED"):
        return redirect(f"/reklamveren/kampanyalar/{cid}", "danger", "Geçersiz durum.")
    db.run("campaign_status", lambda cur: cur.execute(
        "SELECT fn_campaign_status_set(%s::bigint, %s::text, %s::bigint)", (cid, status, u["id"])), u["id"])
    return redirect(f"/reklamveren/kampanyalar/{cid}", "info", "Kampanya durumu güncellendi.")


# ---------- İşlemler ----------
@router.get("/islemler", response_class=HTMLResponse)
def transactions(request: Request):
    u = require(request, *ROLE)
    f = _txn_filters(request)
    try:
        page = max(1, int(request.query_params.get("sayfa", "1")))
    except ValueError:
        page = 1
    rows = _transactions(u["id"], PAGE_SIZE + 1, (page - 1) * PAGE_SIZE, f)  # bir fazlası: sonraki sayfa var mı?
    qs = "&".join(f"{k}={v}" for k, v in f.items() if v)
    return render(request, "adv/transactions.html", txns=rows[:PAGE_SIZE], f=f, page=page, has_next=len(rows) > PAGE_SIZE,
                  qs=qs, types=TXN_TYPES, currencies=[w["currency_code"] for w in _wallets(u["id"])])


@router.get("/islemler.xlsx")
def transactions_xlsx(request: Request):
    u = require(request, *ROLE)
    rows = _transactions(u["id"], 10000, 0, _txn_filters(request))
    data = transfer.to_xlsx("Islemler", [("occurred_at", "Tarih"), ("transaction_type", "Tür"), ("amount", "Tutar"),
                                         ("currency_code", "Para birimi"), ("campaign", "Kampanya"), ("community", "Topluluk")],
                            [{**r, "occurred_at": r["occurred_at"].replace(tzinfo=None)} for r in rows])
    transfer.log_export("REPORT_XLSX", "islemler.xlsx", len(rows), u["id"])
    return Response(data, media_type="application/vnd.openxmlformats-officedocument.spreadsheetml.sheet",
                    headers={"Content-Disposition": "attachment; filename=magfi_islemler.xlsx"})


@router.get("/faturalar", response_class=HTMLResponse)
def invoices(request: Request):
    """FR-39: reklamverene kesilen faturalar, düzeltme belgeleri ve yükleme makbuzları."""
    u = require(request, *ROLE)
    rows = db.query("""SELECT i.*, n.invoice_number AS reissued_by, q.status AS efatura_status, c.title AS campaign, t.psp_reference,
                              (SELECT json_agg(json_build_object('no', cn.credit_note_number, 'date', to_char(cn.issue_date, 'DD.MM.YYYY'),
                                                                 'amount', cn.net_amount + cn.tax_amount) ORDER BY cn.credit_note_id)
                                 FROM credit_note cn WHERE cn.original_invoice_id = i.invoice_id AND cn.status = 'ISSUED') AS credit_notes
                         FROM invoice i LEFT JOIN topup t ON t.topup_id = i.topup_id
                         LEFT JOIN invoice n ON n.reissues_invoice_id = i.invoice_id   -- FR-43: iptal edilenin yerine düzenlenen
                         LEFT JOIN LATERAL (SELECT cp.title FROM invoice_line il JOIN financial_transaction f ON f.transaction_id = il.transaction_id AND f.occurred_at = il.transaction_occurred_at
                                              JOIN campaign cp ON cp.campaign_id = f.campaign_id WHERE il.invoice_id = i.invoice_id ORDER BY il.line_no LIMIT 1) c ON TRUE
                         LEFT JOIN LATERAL (SELECT x.status FROM external_compliance_queue x WHERE x.reference_type = 'INVOICE' AND x.reference_id = i.invoice_id AND x.status <> 'REJECTED'
                                             ORDER BY (x.document_format = 'UBL-TR') DESC, x.queue_id DESC LIMIT 1) q ON TRUE
                        WHERE i.counterparty_id = %s ORDER BY i.invoice_id DESC LIMIT 200""", (u["id"],))
    return render(request, "adv/invoices.html", rows=rows)


@router.get("/faturalar/{iid}.xml")
def invoice_xml(request: Request, iid: int):
    from .owner import invoice_file
    return invoice_file(require(request, *ROLE), iid, "/reklamveren/kampanyalar")


@router.post("/kampanyalar/{cid}/onizleme", response_class=HTMLResponse)
def payout_preview(request: Request, cid: int, community_id: int = Form(...), amount: str = Form("")):
    """HTMX: yayın ödemesinin komisyon/vergi/kur önizlemesi. Hesap geri alınan işlemde yapılır;
    para birimleri farklıysa gösterilen kur, süresi boyunca geçerli bir teklif olarak kilitlenir (FR-53)."""
    u = require(request, *ROLE)
    try:
        gross = Decimal(amount)
        if gross <= 0:
            raise ValueError
    except Exception:  # noqa: BLE001
        return render(request, "adv/_preview.html", p=None, err=None)
    if not db.one("SELECT 1 AS ok FROM campaign WHERE campaign_id=%s AND advertiser_id=%s", (cid, u["id"])):
        return render(request, "adv/_preview.html", p=None, err=None)
    # Gerçek ödemeyle (fn_campaign_payout) aynı fonksiyon: ekranda görülen tutar ödenecek tutardır.
    # fn_fx_rate çapraz kur kaydı yazabileceği için işlem her durumda geri alınır.
    try:
        quote = db.run("payout_fx_quote", lambda cur: cur.execute(
            "SELECT * FROM fn_payout_fx_quote_create(%s::bigint, %s::bigint, %s::numeric, %s::bigint)", (cid, community_id, gross, u["id"])).fetchone(), u["id"])
        quote = quote if quote and quote["payout_fx_quote_id"] else None
        with db.pool.connection() as conn:
            cur = conn.cursor()
            cur.execute("SELECT set_config('magfi.payout_quote', %s, true)", (str(quote["payout_fx_quote_id"]) if quote else "",))
            cur.execute("SELECT * FROM fn_payout_quote(%s, %s, %s)", (cid, community_id, gross))
            q = cur.fetchone()
            cur.execute("SELECT * FROM fn_sale_quote(%s, %s, %s)", (cid, community_id, gross))   # FR-22: reklamveren faturası
            sale = cur.fetchone()
            conn.rollback()
    except Exception as e:  # noqa: BLE001
        state = getattr(e, "sqlstate", None) or "XX000"
        return render(request, "adv/_preview.html", p=None, err=db.user_message(state))
    p = {"gross": gross, "cur": q["cur"], "local_cur": q["local_cur"],
         "rate": q["commission_rate"], "comm": q["commission"], "taxes": q["taxes"], "fx": q["fx_rate"], "share_local": q["share_local"],
         "spread_rate": q["spread_rate"], "spread": q["spread_local"], "sale": sale if sale["billed"] else None, "quote_id": quote and quote["payout_fx_quote_id"],
         "seconds": quote and round((quote["expires_at"] - quote["created_at"]).total_seconds())}
    return render(request, "adv/_preview.html", p=p, err=None)
