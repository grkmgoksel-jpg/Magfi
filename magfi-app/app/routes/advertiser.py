"""Reklamveren paneli: cüzdanlar, bakiye yükleme (test PSP), kampanyalar, yayın onayı/ödeme, işlemler."""
import uuid
from decimal import Decimal

from fastapi import APIRouter, Form, Request
from fastapi.responses import HTMLResponse, Response

from .. import db
from ..services import transfer
from ..web import redirect, render, require

router = APIRouter(prefix="/reklamveren")
ROLE = ("ADVERTISER",)


def _wallets(uid):
    return db.query("SELECT * FROM wallet WHERE crm_account_id=%s ORDER BY currency_code <> 'USD', currency_code", (uid,))


def _transactions(uid, limit=50):
    return db.query("""SELECT f.transaction_id, f.occurred_at, f.transaction_type, f.amount, f.currency_code, f.status,
                              c.title AS campaign, cm.title AS community
                         FROM financial_transaction f
                         LEFT JOIN campaign c ON c.campaign_id = f.campaign_id
                         LEFT JOIN community cm ON cm.community_id = f.community_id
                        WHERE f.advertiser_id = %s ORDER BY f.occurred_at DESC LIMIT %s""", (uid, limit))


@router.get("", response_class=HTMLResponse)
def dashboard(request: Request):
    u = require(request, *ROLE)
    campaigns = db.query("""SELECT c.*, e.balance AS escrow,
                                   COALESCE((SELECT sum(amount) FROM financial_transaction f WHERE f.campaign_id=c.campaign_id
                                             AND f.transaction_type='PAYOUT'),0) AS spent
                              FROM campaign c JOIN escrow_account e USING (campaign_id)
                             WHERE c.advertiser_id=%s ORDER BY c.campaign_id DESC LIMIT 5""", (u["id"],))
    return render(request, "adv/dashboard.html", wallets=_wallets(u["id"]), campaigns=campaigns,
                  txns=_transactions(u["id"], 8))


# ---------- Bakiye yükleme ----------
@router.get("/bakiye-yukle", response_class=HTMLResponse)
def topup_form(request: Request):
    u = require(request, *ROLE)
    rules = db.query("SELECT currency_code, min_amount, max_amount, fee_rate, fee_min FROM limit_fee_rule "
                     "WHERE operation_type='TOPUP' AND valid_period @> current_date ORDER BY currency_code")
    return render(request, "adv/topup.html", wallets=_wallets(u["id"]), rules=rules, idem=uuid.uuid4().hex)


@router.post("/bakiye-yukle")
def topup_create(request: Request, wallet_id: int = Form(...), amount: Decimal = Form(...), method: str = Form("CARD"),
                 idem: str = Form(...)):
    u = require(request, *ROLE)
    tid = db.run("topup_create", lambda cur: cur.execute("SELECT fn_topup_create('WEB', %s, %s, %s, %s, %s) AS id",
                                                          (idem, wallet_id, amount, method, u["id"])).fetchone()["id"],
                 u["id"], idem)
    return redirect(f"/reklamveren/odeme/{tid}")


@router.get("/odeme/{tid}", response_class=HTMLResponse)
def psp_page(request: Request, tid: int):
    u = require(request, *ROLE)
    t = db.one("SELECT t.* FROM topup t JOIN wallet w USING (wallet_id) WHERE t.topup_id=%s AND w.crm_account_id=%s", (tid, u["id"]))
    if not t:
        return redirect("/reklamveren", "danger", "Ödeme bulunamadı.")
    return render(request, "adv/psp.html", t=t)


@router.post("/odeme/{tid}")
def psp_result(request: Request, tid: int, result: str = Form(...)):
    u = require(request, *ROLE)
    if result == "ok":
        ref = "PSP-" + uuid.uuid4().hex[:10].upper()
        db.run("topup_confirm", lambda cur: cur.execute("SELECT fn_topup_confirm(%s, %s, %s)", (tid, ref, u["id"])), u["id"], str(tid))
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
                                        AND f.transaction_type='SPEND'),0) AS funded,
                              COALESCE((SELECT sum(amount) FROM financial_transaction f WHERE f.campaign_id=c.campaign_id
                                        AND f.transaction_type='PAYOUT'),0) AS spent
                         FROM campaign c JOIN escrow_account e USING (campaign_id)
                        WHERE c.advertiser_id=%s ORDER BY c.campaign_id DESC""", (u["id"],))
    return render(request, "adv/campaigns.html", rows=rows, wallets=_wallets(u["id"]))


@router.post("/kampanyalar")
def campaign_create(request: Request, title: str = Form(...), currency: str = Form(...), budget: Decimal = Form(...),
                    days: int = Form(30)):
    u = require(request, *ROLE)
    cid = db.run("campaign_create", lambda cur: cur.execute(
        "SELECT fn_campaign_create(%s,%s,%s,%s, now(), now() + make_interval(days => %s)) AS id",
        (u["id"], title.strip(), currency, budget, days)).fetchone()["id"], u["id"])
    return redirect(f"/reklamveren/kampanyalar/{cid}", "success", "Kampanya oluşturuldu. Şimdi bütçe ayırarak yayına alın.")


@router.get("/kampanyalar/{cid}", response_class=HTMLResponse)
def campaign_detail(request: Request, cid: int):
    u = require(request, *ROLE)
    c = db.one("SELECT c.*, e.balance AS escrow, e.account_id FROM campaign c JOIN escrow_account e USING (campaign_id) "
               "WHERE c.campaign_id=%s AND c.advertiser_id=%s", (cid, u["id"]))
    if not c:
        return redirect("/reklamveren/kampanyalar", "danger", "Kampanya bulunamadı.")
    communities = db.query("""SELECT cm.community_id, cm.title, cm.currency_code, j.name AS country, o.display_name AS owner
                                FROM community cm JOIN crm_account o ON o.crm_account_id = cm.owner_id
                                JOIN jurisdiction j ON j.jurisdiction_id = cm.country_id
                               WHERE cm.is_active ORDER BY cm.title""")
    payouts = db.query("""SELECT f.occurred_at, f.amount, f.currency_code, f.amount_local, f.local_currency_code,
                                 f.commission_rate, cm.title AS community, r.rate AS fx, i.invoice_number
                            FROM financial_transaction f JOIN community cm USING (community_id)
                            LEFT JOIN fx_rate r ON r.fx_rate_id = f.fx_rate_id
                            LEFT JOIN invoice_line il ON il.transaction_id = f.transaction_id AND il.transaction_occurred_at = f.occurred_at
                            LEFT JOIN invoice i ON i.invoice_id = il.invoice_id
                           WHERE f.campaign_id=%s AND f.transaction_type='PAYOUT' ORDER BY f.occurred_at DESC""", (cid,))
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
    return render(request, "adv/campaign.html", c=c, communities=communities, payouts=payouts, ledger=ledger,
                  wallet=wallet, idem=uuid.uuid4().hex)


@router.post("/kampanyalar/{cid}/butce")
def campaign_fund(request: Request, cid: int, amount: Decimal = Form(...), idem: str = Form(...)):
    u = require(request, *ROLE)
    db.run("campaign_fund", lambda cur: cur.execute("SELECT fn_campaign_fund('WEB', %s, %s, %s, %s)", (idem, cid, amount, u["id"])),
           u["id"], idem)
    return redirect(f"/reklamveren/kampanyalar/{cid}", "success", "Bütçe kampanya emanet hesabına aktarıldı.")


@router.post("/kampanyalar/{cid}/yayin")
def campaign_payout(request: Request, cid: int, community_id: int = Form(...), amount: Decimal = Form(...), idem: str = Form(...)):
    u = require(request, *ROLE)
    db.run("campaign_payout", lambda cur: cur.execute("SELECT fn_campaign_payout('WEB', %s, %s, %s, %s, %s)",
                                                       (idem, cid, community_id, amount, u["id"])), u["id"], idem)
    return redirect(f"/reklamveren/kampanyalar/{cid}", "success",
                    "Yayın onaylandı: topluluk sahibine ödeme yapıldı, komisyon faturası kesildi.")


@router.post("/kampanyalar/{cid}/durum")
def campaign_status(request: Request, cid: int, status: str = Form(...)):
    u = require(request, *ROLE)
    if status not in ("ACTIVE", "PAUSED"):
        return redirect(f"/reklamveren/kampanyalar/{cid}", "danger", "Geçersiz durum.")
    db.run("campaign_status", lambda cur: cur.execute(
        "UPDATE campaign SET status=%s WHERE campaign_id=%s AND advertiser_id=%s AND status IN ('ACTIVE','PAUSED')",
        (status, cid, u["id"])), u["id"])
    return redirect(f"/reklamveren/kampanyalar/{cid}", "info", "Kampanya durumu güncellendi.")


# ---------- İşlemler ----------
@router.get("/islemler", response_class=HTMLResponse)
def transactions(request: Request):
    u = require(request, *ROLE)
    return render(request, "adv/transactions.html", txns=_transactions(u["id"], 200))


@router.get("/islemler.xlsx")
def transactions_xlsx(request: Request):
    u = require(request, *ROLE)
    rows = _transactions(u["id"], 10000)
    data = transfer.to_xlsx("Islemler", [("occurred_at", "Tarih"), ("transaction_type", "Tür"), ("amount", "Tutar"),
                                         ("currency_code", "Para birimi"), ("campaign", "Kampanya"), ("community", "Topluluk")],
                            [{**r, "occurred_at": r["occurred_at"].replace(tzinfo=None)} for r in rows])
    transfer.log_export("REPORT_XLSX", "islemler.xlsx", len(rows), u["id"])
    return Response(data, media_type="application/vnd.openxmlformats-officedocument.spreadsheetml.sheet",
                    headers={"Content-Disposition": "attachment; filename=magfi_islemler.xlsx"})


@router.post("/kampanyalar/{cid}/onizleme", response_class=HTMLResponse)
def payout_preview(request: Request, cid: int, community_id: int = Form(...), amount: str = Form("")):
    """HTMX: yayın ödemesinin komisyon/KDV/kur önizlemesi. Yazma yapmaz (transaction geri alınır)."""
    u = require(request, *ROLE)
    try:
        gross = Decimal(amount)
        if gross <= 0:
            raise ValueError
    except Exception:  # noqa: BLE001
        return render(request, "adv/_preview.html", p=None, err=None)
    try:
        with db.pool.connection() as conn:
            cur = conn.cursor()
            cur.execute("SELECT set_config('magfi.data_key', %s, true)", (db.settings.data_key,))
            cur.execute("""SELECT c.currency_code AS cur, cm.currency_code AS local_cur,
                                  COALESCE((SELECT r.rate FROM commission_rule r WHERE r.applies_to='COMMUNITY_OWNER'
                                     AND r.segment=o.segment AND r.valid_period @> current_date AND r.volume_range @> %s::numeric
                                     AND (r.jurisdiction_id IS NULL OR r.jurisdiction_id=cm.country_id)
                                     ORDER BY r.jurisdiction_id NULLS LAST LIMIT 1), 0) AS rate,
                                  COALESCE((SELECT t.rate FROM tax_rule t WHERE t.jurisdiction_id=(SELECT registration_country_id
                                     FROM legal_entity WHERE legal_entity_id=fn_default_entity()) AND t.tax_type='VAT' AND t.tax_class='LINE'
                                     AND t.valid_period @> current_date AND t.customer_status IN (o.b2b_status,'ANY') LIMIT 1), 0) AS vat
                             FROM campaign c, community cm JOIN crm_account o ON o.crm_account_id=cm.owner_id
                            WHERE c.campaign_id=%s AND c.advertiser_id=%s AND cm.community_id=%s""", (gross, cid, u["id"], community_id))
            r = cur.fetchone()
            fx = None
            if r and r["cur"] != r["local_cur"]:
                cur.execute("SELECT rate FROM fn_fx_rate(%s, %s)", (r["cur"], r["local_cur"]))
                fx = cur.fetchone()["rate"]
            conn.rollback()
    except Exception as e:  # noqa: BLE001
        state = getattr(e, "sqlstate", None) or "XX000"
        return render(request, "adv/_preview.html", p=None, err=db.user_message(state))
    if not r:
        return render(request, "adv/_preview.html", p=None, err=None)
    comm = round(gross * r["rate"], 2)
    vat = round(comm * r["vat"] / (1 + r["vat"]), 2) if comm else Decimal(0)
    share = gross - comm
    p = {"gross": gross, "cur": r["cur"], "local_cur": r["local_cur"], "rate_pct": f"{r['rate'] * 100:.0f}",
         "vat_pct": f"{r['vat'] * 100:.0f}", "comm": comm, "vat": vat, "fx": fx,
         "share_local": round(share * fx, 2) if fx else share}
    return render(request, "adv/_preview.html", p=p, err=None)
