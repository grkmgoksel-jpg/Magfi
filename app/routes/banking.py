"""Banka sayfası (finans): şirket hesapları, gelen havaleler, çekim ve iade ödeme emirleri."""
from fastapi import APIRouter, File, Form, Request, UploadFile
from fastapi.responses import HTMLResponse, Response

from .. import db
from ..services import bank_files, transfer
from ..web import parse_amount, redirect, render, require_page

router = APIRouter(prefix="/finans/banka")
PAGE = "/finans/banka"
XLSX = "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet"


def _page(request: Request, results=None):
    accounts = db.query("SELECT a.*, e.legal_name FROM company_bank_account a JOIN legal_entity e USING (legal_entity_id) WHERE a.is_active ORDER BY currency_code")
    incoming = db.query("""SELECT t.topup_id, t.created_at, t.amount, t.currency_code, fn_topup_code(t.topup_id) AS code, c.display_name
                             FROM topup t JOIN wallet w USING (wallet_id) JOIN crm_account c USING (crm_account_id)
                            WHERE t.payment_method = 'BANK_TRANSFER' AND t.status = 'PENDING' ORDER BY t.topup_id DESC LIMIT 200""")
    orders = db.query("""SELECT o.*, fn_sanctions_blocked(o.withdrawal_id) IS NOT NULL AS blocked, c.display_name, t.psp_reference AS source_reference, t.payment_method
                           FROM bank_order o LEFT JOIN withdrawal d ON d.withdrawal_id = o.withdrawal_id LEFT JOIN topup t ON t.topup_id = o.topup_id
                           JOIN wallet w ON w.wallet_id = COALESCE(d.wallet_id, t.wallet_id) JOIN crm_account c USING (crm_account_id)
                          WHERE o.status IN ('READY','EXPORTED') ORDER BY o.bank_order_id LIMIT 200""")
    done = db.query("""SELECT o.*, c.display_name FROM bank_order o LEFT JOIN withdrawal d ON d.withdrawal_id = o.withdrawal_id
                         LEFT JOIN topup t ON t.topup_id = o.topup_id JOIN wallet w ON w.wallet_id = COALESCE(d.wallet_id, t.wallet_id)
                         JOIN crm_account c USING (crm_account_id) WHERE o.status IN ('PAID','FAILED') ORDER BY o.settled_at DESC LIMIT 20""")
    ready = db.query("""SELECT currency_code, count(*) AS n, sum(amount) AS total,
                               EXISTS (SELECT 1 FROM company_bank_account a WHERE a.currency_code = o.currency_code AND a.is_active) AS has_account
                          FROM bank_order o WHERE status = 'READY' AND order_kind = 'WITHDRAWAL' AND fn_sanctions_blocked(withdrawal_id) IS NULL GROUP BY 1 ORDER BY 1""")
    batches = db.query("""SELECT batch_no, currency_code, count(*) AS n, sum(amount) AS total, max(exported_at) AS exported_at,
                                 count(*) FILTER (WHERE status = 'EXPORTED') AS open
                            FROM bank_order WHERE batch_no IS NOT NULL GROUP BY 1, 2 ORDER BY 1 DESC LIMIT 10""")
    currencies = db.query("SELECT currency_code FROM currency WHERE is_active ORDER BY currency_code")
    return render(request, "fin/bank.html", accounts=accounts, incoming=incoming, orders=orders, done=done, ready=ready, batches=batches,
                  currencies=currencies, results=results)


@router.get("", response_class=HTMLResponse)
def page(request: Request):
    require_page(request, PAGE)
    return _page(request)


@router.post("/hesap")
def account_set(request: Request, currency: str = Form(...), bank_name: str = Form(...), account_no: str = Form(...), bic: str = Form("")):
    u = require_page(request, PAGE, write=True)
    db.run("company_account_set", lambda cur: cur.execute(
        "SELECT fn_company_account_set(%s::char(3), %s::text, %s::text, %s::text, %s::bigint)",
        (currency.strip().upper()[:3], bank_name[:100], account_no, bic, u["id"])), u["id"])
    return redirect(PAGE, "success", "Şirket hesabı kaydedildi; reklamverenler bu para biriminde havaleyi bu hesaba yapar.")


@router.post("/havale/{tid}/onayla")
def transfer_confirm(request: Request, tid: int, amount: str = Form(...), currency: str = Form(...), reference: str = Form(...)):
    u = require_page(request, PAGE, write=True)
    txn = bank_files.confirm(tid, parse_amount(amount), currency.strip().upper()[:3], reference, u["id"])
    if txn is None:
        return redirect(PAGE, "warning", "Havale kaydedildi; yükleme uyum incelemesinde olduğu için bakiye karardan sonra geçer.")
    return redirect(PAGE, "success", "Havale onaylandı; tutar reklamverenin bakiyesine geçti.")


@router.post("/havale/{tid}/reddet")
def transfer_reject(request: Request, tid: int, reason: str = Form(...)):
    u = require_page(request, PAGE, write=True)
    db.run("topup_bank_reject", lambda cur: cur.execute("SELECT fn_topup_bank_reject(%s::bigint, %s::text, %s::bigint)", (tid, reason, u["id"])), u["id"], str(tid))
    return redirect(PAGE, "success", "Havale reddedildi; reklamverene haber verildi.")


@router.post("/ekstre", response_class=HTMLResponse)
async def statement(request: Request, file: UploadFile = File(...)):
    from starlette.concurrency import run_in_threadpool
    u = require_page(request, PAGE, write=True)
    if not file.filename:
        return redirect(PAGE, "warning", "Dosya seçin.")
    results = await run_in_threadpool(bank_files.match_incoming, await file.read(), file.filename, u["id"])
    return await run_in_threadpool(_page, request, results)


@router.get("/ornek-ekstre.xlsx")
def statement_sample(request: Request):
    require_page(request, PAGE, write=True)
    return Response(bank_files.sample(), media_type=XLSX, headers={"Content-Disposition": "attachment; filename=ornek_banka_ekstresi.xlsx"})


@router.post("/odeme-dosyasi")
def batch_create(request: Request, currency: str = Form(...)):
    u = require_page(request, PAGE, write=True)
    n = db.run("bank_order_export", lambda cur: cur.execute("SELECT fn_bank_order_export(%s::char(3), %s::bigint) AS n",
                                                            (currency.strip().upper()[:3], u["id"])).fetchone()["n"], u["id"])
    return redirect(PAGE + "#dosyalar", "success", f"Ödeme dosyası #{n} hazırlandı. İndirip bankanızın internet şubesine yükleyin.")


@router.get("/odeme-dosyasi/{batch}.{kind}")
def batch_file(request: Request, batch: int, kind: str):
    """Hesap numaralarını içerir: yalnız finans indirir, her indirme kayda geçer."""
    u = require_page(request, PAGE, write=True)
    if kind not in ("xml", "xlsx"):
        return redirect(PAGE, "warning", "Dosya biçimi xml ya da xlsx olmalı.")
    rows = db.run("bank_order_batch", lambda cur: cur.execute("SELECT * FROM fn_bank_order_batch(%s::int, %s::bigint)", (batch, u["id"])).fetchall(), u["id"])
    if not rows:
        return redirect(PAGE, "warning", "Ödeme dosyası bulunamadı.")
    company = db.one("""SELECT a.*, e.legal_name FROM company_bank_account a JOIN legal_entity e USING (legal_entity_id)
                         WHERE a.currency_code = %s AND a.created_at <= %s ORDER BY a.company_bank_account_id DESC LIMIT 1""",
                     (rows[0]["currency_code"], rows[0]["exported_at"]))
    data = bank_files.pain001(batch, rows, company) if kind == "xml" else bank_files.payment_xlsx(rows)
    name = f"magfi_odeme_{batch}.{kind}"
    transfer.log_export("BANK_PAYMENTS", name, len(rows), u["id"])
    return Response(data, media_type="application/xml" if kind == "xml" else XLSX,
                    headers={"Content-Disposition": f"attachment; filename={name}", "Cache-Control": "no-store"})


@router.post("/emir/{oid}")
def order_settle(request: Request, oid: int, result: str = Form(...), reference: str = Form(""), reason: str = Form("")):
    u = require_page(request, PAGE, write=True)
    status = db.run("bank_order_settle", lambda cur: cur.execute(
        "SELECT fn_bank_order_settle(%s::bigint, %s::boolean, %s::text, %s::text, %s::bigint) AS s",
        (oid, result == "paid", reference, reason, u["id"])).fetchone()["s"], u["id"], str(oid))
    if status == "PAID":
        return redirect(PAGE, "success", "Ödeme tamamlandı olarak işlendi; alıcıya haber verildi.")
    if status == "FAILED":
        return redirect(PAGE, "warning", "Çekim ödenemedi olarak işlendi; tutar kullanıcının bakiyesine döndü.")
    return redirect(PAGE, "warning", "Gerekçe kaydedildi. İade borcu sürüyor; emir listede açık kalır.")
