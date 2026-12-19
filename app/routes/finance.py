"""Finans / yönetici paneli: özet, kurlar (TCMB), kurallar, dönemler, mutabakat, ekstre, raporlar, e-belge, hata ve denetim günlükleri."""
import datetime as dt
from decimal import Decimal

from fastapi import APIRouter, File, Form, Request, UploadFile
from fastapi.responses import HTMLResponse, Response

from .. import db
from ..config import settings
from ..services import fx_auto, transfer
from ..web import monthly_chart, redirect, render, require

router = APIRouter(prefix="/finans")
ROLE = ("FINANCE", "PLATFORM_ADMIN", "AUDITOR")
WRITE = ("FINANCE", "PLATFORM_ADMIN")
XLSX = "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet"


def _recon_counts():
    return db.one("""SELECT (SELECT count(*) FROM v_recon_wallet_ledger) AS wallet, (SELECT count(*) FROM v_recon_escrow) AS escrow,
                            (SELECT count(*) FROM v_recon_outbox) AS outbox, (SELECT count(*) FROM v_recon_psp) AS psp,
                            (SELECT count(*) FROM v_recon_journal_balance) AS journal""")


@router.get("", response_class=HTMLResponse)
def dashboard(request: Request):
    require(request, *ROLE)
    kpi = db.query("""SELECT currency_code,
                             sum(amount) FILTER (WHERE transaction_type='TOPUP') AS topup,
                             sum(amount) FILTER (WHERE transaction_type='PAYOUT') AS payout,
                             count(*) AS txns FROM financial_transaction GROUP BY 1 ORDER BY 1""")
    balances = db.query("""SELECT a.account_type, a.currency_code, sum(l.credit - l.debit) AS bal
                             FROM ledger_line l JOIN account a USING (account_id)
                            WHERE a.account_type IN ('COMMISSION_INCOME','FEE_INCOME','TAX_PAYABLE','ESCROW')
                            GROUP BY 1, 2 ORDER BY 1, 2""")
    stats = db.one("""SELECT (SELECT count(*) FROM crm_account WHERE role='ADVERTISER') AS advertisers,
                             (SELECT count(*) FROM crm_account WHERE role='COMMUNITY_OWNER') AS owners,
                             (SELECT count(*) FROM community WHERE is_active) AS communities,
                             (SELECT count(*) FROM campaign WHERE status='ACTIVE') AS campaigns,
                             (SELECT count(*) FROM error_log WHERE occurred_at > now() - interval '24 hours') AS errors24,
                             (SELECT count(*) FROM external_compliance_queue WHERE status IN ('PENDING','SENT')) AS outbox""")
    recent = db.query("""SELECT f.occurred_at, f.transaction_type, f.amount, f.currency_code, a.display_name AS adv, o.display_name AS own
                           FROM financial_transaction f LEFT JOIN crm_account a ON a.crm_account_id=f.advertiser_id
                           LEFT JOIN crm_account o ON o.crm_account_id=f.community_owner_id ORDER BY f.occurred_at DESC LIMIT 10""")
    monthly = db.query("""SELECT date_trunc('month', occurred_at) AS m, count(*) AS v FROM financial_transaction
                           WHERE occurred_at >= date_trunc('month', now()) - INTERVAL '5 months' GROUP BY 1""")
    return render(request, "fin/dashboard.html", kpi=kpi, balances=balances, stats=stats, recon=_recon_counts(), recent=recent,
                  fx=fx_auto.staleness(), chart=monthly_chart("Aylık işlem sayısı", monthly, "işlem", digits=0))


# ---------- Kurlar (FR-15–17, FR-53, FR-66) ----------
# Kurlar sayfasında Türkçe arayüzde gösterilen ve aramada eşleşen Türkçe para birimi adları.
CURRENCY_TR = {"AED": "BAE Dirhemi", "AUD": "Avustralya Doları", "AZN": "Azerbaycan Manatı", "BRL": "Brezilya Reali",
               "CAD": "Kanada Doları", "CHF": "İsviçre Frangı", "CNY": "Çin Yuanı", "DKK": "Danimarka Kronu", "EUR": "Euro",
               "GBP": "İngiliz Sterlini", "JPY": "Japon Yeni", "KRW": "Güney Kore Wonu", "KWD": "Kuveyt Dinarı",
               "KZT": "Kazakistan Tengesi", "NOK": "Norveç Kronu", "PKR": "Pakistan Rupisi", "QAR": "Katar Riyali",
               "RON": "Rumen Leyi", "RUB": "Rus Rublesi", "SAR": "Suudi Arabistan Riyali", "SEK": "İsveç Kronu",
               "USD": "ABD Doları", "TRY": "Türk Lirası"}

@router.get("/kurlar", response_class=HTMLResponse)
def rates(request: Request):
    require(request, *ROLE)
    # Her kur çifti tek satır: güncel alış/satış, bir önceki bültenin alışı (değişim için), kaynak ve inceleme durumu.
    pairs = db.query("""WITH r AS (
                          SELECT r.*, p.provider_code, row_number() OVER (PARTITION BY r.base_currency, r.quote_currency, r.rate_type
                                                                          ORDER BY r.valid_from DESC) AS n
                            FROM fx_rate r JOIN fx_provider p USING (fx_provider_id))
                        SELECT r.base_currency, r.quote_currency, c.name,
                               max(r.rate) FILTER (WHERE r.rate_type='BUY' AND n=1)  AS buy,
                               max(r.rate) FILTER (WHERE r.rate_type='SELL' AND n=1) AS sell,
                               max(r.rate) FILTER (WHERE r.rate_type='BUY' AND n=2)  AS prev_buy,
                               max(r.provider_code) FILTER (WHERE n=1) AS provider_code,
                               max(r.valid_from) FILTER (WHERE n=1) AS valid_from,
                               max(r.review_status) FILTER (WHERE n=1 AND r.review_status <> 'ACCEPTED') AS review_status
                          FROM r LEFT JOIN currency c ON c.currency_code = r.base_currency
                         WHERE r.rate_type IN ('BUY','SELL') AND n <= 2
                         GROUP BY r.base_currency, r.quote_currency, c.name
                         ORDER BY r.base_currency, r.quote_currency""")
    cross = db.query("""SELECT DISTINCT ON (r.base_currency, r.quote_currency) r.*, p.provider_code
                          FROM fx_rate r JOIN fx_provider p USING (fx_provider_id)
                         WHERE r.rate_type NOT IN ('BUY','SELL')
                         ORDER BY r.base_currency, r.quote_currency, r.valid_from DESC""")
    jobs = db.query("""SELECT j.*, (SELECT json_agg(json_build_object('row', e.row_no, 'field', e.field_name, 'value', e.raw_value,
                                   'code', e.sqlstate, 'msg', e.message) ORDER BY e.row_no) FROM data_exchange_error e
                                   WHERE e.data_exchange_job_id=j.data_exchange_job_id) AS errors
                         FROM data_exchange_job j WHERE job_type='FX_RATES_TCMB' ORDER BY data_exchange_job_id DESC LIMIT 8""")
    fx = fx_auto.staleness()
    summary = {"count": len(pairs), "pending": sum(1 for r in pairs if r["review_status"]),
               "sources": sorted({r["provider_code"] for r in pairs if r["provider_code"]}),
               "bulletin": max((r["valid_from"] for r in pairs if r["provider_code"] == "TCMB"), default=None)}
    for r in pairs:
        r["name_tr"] = CURRENCY_TR.get(r["base_currency"])
    return render(request, "fin/rates.html", pairs=pairs, cross=cross, jobs=jobs, fx=fx, summary=summary)


@router.post("/kurlar/tcmb")
def rates_import(request: Request, source: str = Form("online")):
    """Kurlar yalnız doğrudan TCMB'den alınır; dosya veya örnek kur yüklenemez."""
    u = require(request, *WRITE)
    if source != "online":
        return redirect("/finans/kurlar", "danger", "Geçersiz kur kaynağı: kurlar yalnız TCMB'den çekilir.")
    try:
        result = fx_auto.fetch_and_import(u["id"])
    except db.AppError:
        raise
    except Exception as e:  # noqa: BLE001
        ref = db.log_error("MG007", "tcmb_fetch", str(e), account=u["id"], handling="ALERT")
        return redirect("/finans/kurlar", "danger", f"TCMB'ye ulaşılamadı, biraz sonra tekrar deneyin. (Hata ref: #{ref})")
    return redirect("/finans/kurlar", "info" if "zaten" in result else "success", result + ".")


# ---------- Kurallar (FR-06, FR-22, FR-23, DR-05) ----------
@router.get("/kurallar", response_class=HTMLResponse)
def rules(request: Request):
    require(request, *ROLE)
    tax = db.query("SELECT t.*, j.iso_country_code FROM tax_rule t JOIN jurisdiction j USING (jurisdiction_id) ORDER BY rule_code, version")
    comm = db.query("SELECT c.*, j.iso_country_code FROM commission_rule c LEFT JOIN jurisdiction j USING (jurisdiction_id) ORDER BY segment, valid_period")
    limits = db.query("SELECT * FROM limit_fee_rule ORDER BY operation_type, currency_code")
    countries = db.query("SELECT jurisdiction_id, iso_country_code, name FROM jurisdiction WHERE level='COUNTRY' ORDER BY name")
    return render(request, "fin/rules.html", tax=tax, comm=comm, limits=limits, countries=countries)


@router.post("/kurallar/vergi")
def add_tax_rule(request: Request, rule_code: str = Form(...), jurisdiction_id: int = Form(...), tax_type: str = Form(...),
                 tax_class: str = Form(...), customer_status: str = Form("ANY"), rate: Decimal = Form(...),
                 valid_from: dt.date = Form(...), valid_to: str = Form("")):
    u = require(request, *WRITE)

    def work(cur):
        cur.execute("SELECT COALESCE(max(version),0)+1 AS v FROM tax_rule WHERE rule_code=%s", (rule_code.strip().upper(),))
        v = cur.fetchone()["v"]
        cur.execute("""INSERT INTO tax_rule (rule_code, version, jurisdiction_id, tax_type, tax_class, customer_status, rate,
                         liable_party, valid_period) VALUES (%s,%s,%s,%s,%s,%s,%s,'MAGFI', daterange(%s, %s))""",
                    (rule_code.strip().upper(), v, jurisdiction_id, tax_type.strip().upper(), tax_class, customer_status,
                     rate / 100, valid_from, valid_to or None))
        return v
    v = db.run("tax_rule_add", work, u["id"], rule_code)
    return redirect("/finans/kurallar", "success", f"{rule_code.upper()} kuralının {v}. sürümü eklendi; değişiklik denetim izine yazıldı.")


@router.post("/kurallar/vergi/{rid}/bitir")
def end_tax_rule(request: Request, rid: int, end_date: dt.date = Form(...)):
    u = require(request, *WRITE)
    db.run("tax_rule_end", lambda cur: cur.execute(
        "UPDATE tax_rule SET valid_period = daterange(lower(valid_period), %s) WHERE tax_rule_id=%s", (end_date, rid)), u["id"])
    return redirect("/finans/kurallar", "success", "Kuralın geçerlilik sonu güncellendi.")


@router.post("/kurallar/komisyon")
def add_commission(request: Request, segment: str = Form(...), rate: Decimal = Form(...), valid_from: dt.date = Form(...)):
    u = require(request, *WRITE)
    db.run("commission_add", lambda cur: cur.execute(
        "INSERT INTO commission_rule (segment, applies_to, rate, valid_period) VALUES (%s,'COMMUNITY_OWNER',%s,daterange(%s,NULL))",
        (segment.strip().upper(), rate / 100, valid_from)), u["id"])
    return redirect("/finans/kurallar", "success", "Komisyon kuralı eklendi.")


# ---------- Dönemler (FR-47, DR-26) ----------
@router.get("/donemler", response_class=HTMLResponse)
def periods(request: Request):
    require(request, *ROLE)
    rows = db.query("""SELECT p.*, c.display_name AS closer,
                              (SELECT count(*) FROM journal_entry je WHERE je.legal_entity_id=p.legal_entity_id
                                AND p.period @> je.entry_date) AS entries
                         FROM accounting_period p LEFT JOIN crm_account c ON c.crm_account_id = p.closed_by
                        ORDER BY lower(p.period) DESC""")
    return render(request, "fin/periods.html", rows=rows)


@router.post("/donemler/{pid}/kapat")
def close_period(request: Request, pid: int):
    u = require(request, *WRITE)
    db.run("period_close", lambda cur: cur.execute("SELECT fn_close_period(%s,%s)", (pid, u["id"])), u["id"], str(pid))
    return redirect("/finans/donemler", "success", "Dönem kapatıldı; bu döneme artık kayıt eklenemez.")


@router.post("/donemler/{pid}/ac")
def reopen_period(request: Request, pid: int, reason: str = Form("")):
    u = require(request, *WRITE)
    db.run("period_reopen", lambda cur: cur.execute("SELECT fn_reopen_period(%s,%s,%s)", (pid, u["id"], reason)), u["id"], str(pid))
    return redirect("/finans/donemler", "warning", "Dönem gerekçeyle yeniden açıldı; işlem denetim izine yazıldı.")


# ---------- Yevmiye defteri, ters kayıt ve manuel düzeltme (FR-11, FR-12, S15, S28) ----------
ENTRY_TR = {
    "TOPUP": "Bakiye yükleme", "SPEND": "Kampanya bütçesi", "PAYOUT": "Yayın ödemesi",
    "WITHDRAWAL": "Çekim", "REFUND": "İade", "CHARGEBACK": "Ters ibraz",
    "ADJUSTMENT": "Düzeltme", "FX_REVALUATION": "Kur değerlemesi", "REVERSAL": "Ters kayıt",
    "WRITE_OFF": "Şüpheli alacak silme", "FEE": "Hizmet bedeli", "TAX": "Vergi",
}


@router.get("/yevmiye", response_class=HTMLResponse)
def journal(request: Request):
    u = require(request, *ROLE)
    rows = db.query("""SELECT je.journal_entry_id, je.entry_date, je.posted_at, je.entry_type, je.description,
                              je.reverses_entry_id, je.ticket_ref,
                              rev.journal_entry_id AS reversed_by_id,
                              cr.display_name AS creator,
                              ap.display_name AS approver,
                              (SELECT json_agg(json_build_object('currency', x.currency_code, 'debit', x.total_debit, 'lines', x.line_count)
                                               ORDER BY x.currency_code)
                                 FROM (SELECT l.currency_code, sum(l.debit) AS total_debit, count(*) AS line_count
                                         FROM ledger_line l WHERE l.journal_entry_id = je.journal_entry_id
                                        GROUP BY l.currency_code) x) AS totals
                         FROM journal_entry je
                         LEFT JOIN journal_entry rev ON rev.reverses_entry_id = je.journal_entry_id
                         LEFT JOIN crm_account cr ON cr.crm_account_id = je.created_by
                         LEFT JOIN crm_account ap ON ap.crm_account_id = je.approved_by
                        ORDER BY je.journal_entry_id DESC
                        LIMIT 50""")
    can_write = u["role"] in WRITE
    entities = accounts = currencies = approvers = []
    if can_write:
        entities = db.query("SELECT legal_entity_id, legal_name, functional_currency FROM legal_entity WHERE is_active ORDER BY legal_entity_id")
        accounts = db.query("""SELECT account_id, account_code, account_type, currency_code, owner_legal_entity_id
                                 FROM account
                                WHERE status = 'ACTIVE'
                                  AND account_type NOT IN ('WALLET_AVAILABLE', 'WALLET_HELD', 'WALLET_RECEIVABLE', 'ESCROW')
                                ORDER BY currency_code, account_code""")
        currencies = db.query("SELECT currency_code FROM currency WHERE is_active ORDER BY currency_code")
        approvers = db.query("""SELECT crm_account_id, display_name, role
                                  FROM crm_account
                                 WHERE role IN ('FINANCE', 'PLATFORM_ADMIN') AND crm_account_id <> %s
                                 ORDER BY display_name""", (u["id"],))
    return render(request, "fin/journal.html", rows=rows, entry_tr=ENTRY_TR, can_write=can_write,
                  entities=entities, accounts=accounts, currencies=currencies, approvers=approvers)


@router.post("/yevmiye/{je_id}/ters-kayit")
def reverse_journal_entry(request: Request, je_id: int, reason: str = Form("")):
    u = require(request, *WRITE)

    def work(cur):
        cur.execute("CALL magfi.sp_reverse_journal_entry(%s, %s, %s, NULL)", (je_id, u["id"], reason.strip()))
        return cur.fetchone()["p_reversal_entry_id"]

    rev_id = db.run("journal_reverse", work, u["id"], str(je_id))
    return redirect("/finans/yevmiye", "success", f"#{je_id} numaralı kayıt için ters kayıt (#{rev_id}) oluşturuldu.")


@router.post("/yevmiye/duzeltme")
def create_manual_adjustment(
    request: Request,
    legal_entity_id: int = Form(...),
    debit_account_id: int = Form(...),
    credit_account_id: int = Form(...),
    currency: str = Form(...),
    amount: Decimal = Form(...),
    entry_type: str = Form("ADJUSTMENT"),
    description: str = Form(""),
    ticket_ref: str = Form(""),
    approved_by: int = Form(...),
):
    u = require(request, *WRITE)
    kind = entry_type.strip().upper()
    if kind not in ("ADJUSTMENT", "WRITE_OFF"):
        return redirect("/finans/yevmiye", "danger", "Geçersiz kayıt türü.")
    if amount <= Decimal(0):
        return redirect("/finans/yevmiye", "danger", "Tutar sıfırdan büyük olmalı.")
    if debit_account_id == credit_account_id:
        return redirect("/finans/yevmiye", "danger", "Borç ve alacak hesapları farklı olmalı.")

    def work(cur):
        cur.execute(
            "CALL magfi.sp_create_manual_adjustment(%s, %s, %s, %s, %s, %s, %s, %s, %s, %s, NULL)",
            (
                legal_entity_id,
                debit_account_id,
                credit_account_id,
                currency.strip().upper(),
                amount,
                kind,
                description.strip(),
                ticket_ref.strip(),
                u["id"],
                approved_by,
            ),
        )
        return cur.fetchone()["p_journal_entry_id"]

    je_id = db.run("manual_adjustment", work, u["id"], ticket_ref.strip() or None)
    return redirect("/finans/yevmiye", "success", f"Manuel düzeltme kaydı (#{je_id}) oluşturuldu.")


# ---------- Mutabakat (DR-09) ve PSP ekstresi (FR-56, FR-66) ----------
@router.get("/mutabakat", response_class=HTMLResponse)
def recon(request: Request):
    require(request, *ROLE)
    data = {k: db.query(f"SELECT * FROM {v}") for k, v in
            [("wallet", "v_recon_wallet_ledger"), ("escrow", "v_recon_escrow"), ("outbox", "v_recon_outbox"),
             ("psp", "v_recon_psp"), ("journal", "v_recon_journal_balance")]}
    jobs = db.query("""SELECT j.*, s.psp_statement_id,
                              (SELECT json_agg(json_build_object('row', e.row_no, 'field', e.field_name, 'value', e.raw_value,
                                      'code', e.sqlstate, 'msg', e.message)) FROM data_exchange_error e
                                WHERE e.data_exchange_job_id=j.data_exchange_job_id) AS errors,
                              (SELECT json_object_agg(match_status, n) FROM (SELECT match_status, count(*) n FROM psp_statement_line l
                                WHERE l.psp_statement_id = s.psp_statement_id GROUP BY 1) x) AS summary
                         FROM data_exchange_job j LEFT JOIN psp_statement s USING (data_exchange_job_id)
                        WHERE j.job_type='PSP_STATEMENT' ORDER BY j.data_exchange_job_id DESC LIMIT 5""")
    return render(request, "fin/recon.html", data=data, jobs=jobs)


@router.post("/mutabakat/ekstre")
async def upload_statement(request: Request, file: UploadFile = File(...)):
    u = require(request, *WRITE)
    if not file.filename:
        return redirect("/finans/mutabakat", "warning", "Dosya seçin.")
    job = transfer.import_psp_statement(await file.read(), file.filename, u["id"])
    j = db.one("SELECT ok_rows, error_rows FROM data_exchange_job WHERE data_exchange_job_id=%s", (job,))
    return redirect("/finans/mutabakat", "success" if j["error_rows"] == 0 else "warning",
                    f"Ekstre işlendi: {j['ok_rows']} satır karşılaştırıldı, {j['error_rows']} hatalı satır raporlandı.")


@router.get("/mutabakat/ornek-ekstre.xlsx")
def sample_statement(request: Request):
    require(request, *ROLE)
    return Response(transfer.sample_statement(), media_type=XLSX,
                    headers={"Content-Disposition": "attachment; filename=ornek_psp_ekstresi.xlsx"})


# ---------- Raporlar (FR-39, FR-40, FR-67) ----------
REPORTS = {
    "vergi": ("Vergi toplamları", "SELECT * FROM v_tax_totals ORDER BY period_month DESC, iso_country_code, tax_type",
              [("period_month", "Dönem"), ("iso_country_code", "Ülke"), ("tax_type", "Vergi"), ("tax_class", "Sınıf"),
               ("currency_code", "Para birimi"), ("tax_amount", "Vergi tutarı"), ("line_count", "Satır")]),
    "komisyon": ("Segment bazında komisyon", "SELECT * FROM v_commission_by_segment ORDER BY period_month DESC",
                 [("period_month", "Dönem"), ("segment", "Segment"), ("currency_code", "Para birimi"),
                  ("commission_income", "Komisyon geliri (KDV hariç)")]),
    "kur": ("Kur kaynağına göre dönüşüm", "SELECT * FROM v_fx_conversion_volume ORDER BY period_month DESC",
            [("period_month", "Dönem"), ("provider_code", "Kaynak"), ("base_currency", "Kaynak para"),
             ("quote_currency", "Hedef para"), ("conversions", "Dönüşüm"), ("volume", "Hacim")]),
    "emanet": ("Emanet yaşlandırma", "SELECT * FROM v_escrow_aging ORDER BY currency_code, age_bucket",
               [("currency_code", "Para birimi"), ("age_bucket", "Gün"), ("campaigns", "Kampanya"), ("escrow_balance", "Emanet bakiyesi")]),
    "islemler": ("Tüm işlemler", """SELECT f.occurred_at, f.transaction_type, f.amount, f.currency_code, f.amount_local,
                    f.local_currency_code, a.display_name AS advertiser, o.display_name AS owner FROM financial_transaction f
                    LEFT JOIN crm_account a ON a.crm_account_id=f.advertiser_id LEFT JOIN crm_account o ON o.crm_account_id=f.community_owner_id
                    ORDER BY f.occurred_at DESC""",
                 [("occurred_at", "Tarih"), ("transaction_type", "Tür"), ("amount", "Tutar"), ("currency_code", "Para"),
                  ("amount_local", "Yerel tutar"), ("local_currency_code", "Yerel para"), ("advertiser", "Reklamveren"),
                  ("owner", "Topluluk sahibi")]),
}


@router.get("/raporlar", response_class=HTMLResponse)
def reports(request: Request, r: str = "vergi"):
    require(request, *ROLE)
    title, sql, cols = REPORTS.get(r, REPORTS["vergi"])
    return render(request, "fin/reports.html", reports=REPORTS, current=r, title=title, cols=cols, rows=db.query(sql))


@router.get("/raporlar/{r}.xlsx")
def report_xlsx(request: Request, r: str):
    u = require(request, *ROLE)
    title, sql, cols = REPORTS[r]
    rows = [{k: (v.replace(tzinfo=None) if isinstance(v, dt.datetime) else v) for k, v in row.items()} for row in db.query(sql)]
    transfer.log_export("REPORT_XLSX", f"{r}.xlsx", len(rows), u["id"])
    return Response(transfer.to_xlsx(title, cols, rows), media_type=XLSX,
                    headers={"Content-Disposition": f"attachment; filename=magfi_{r}.xlsx"})


# ---------- e-Belge, hatalar, denetim ----------
@router.get("/e-belge", response_class=HTMLResponse)
def outbox(request: Request):
    require(request, *ROLE)
    rows = db.query("""SELECT q.*, i.invoice_number, i.gross_amount, i.currency_code, c.display_name
                         FROM external_compliance_queue q LEFT JOIN invoice i ON q.reference_type='INVOICE' AND i.invoice_id=q.reference_id
                         LEFT JOIN crm_account c ON c.crm_account_id = i.counterparty_id ORDER BY q.queue_id DESC LIMIT 100""")
    return render(request, "fin/outbox.html", rows=rows)


@router.get("/hatalar", response_class=HTMLResponse)
def errors(request: Request):
    require(request, *ROLE)
    rows = db.query("""SELECT e.*, c.name, c.message_tr, a.display_name FROM error_log e LEFT JOIN error_code c USING (sqlstate)
                         LEFT JOIN crm_account a ON a.crm_account_id = e.crm_account_id ORDER BY e.error_log_id DESC LIMIT 200""")
    summary = db.query("SELECT * FROM v_error_summary_24h ORDER BY occurrences DESC")
    codes = db.query("SELECT * FROM error_code ORDER BY sqlstate")
    return render(request, "fin/errors.html", rows=rows, summary=summary, codes=codes)


@router.get("/denetim", response_class=HTMLResponse)
def audit(request: Request):
    u = require(request, *ROLE)
    show = u["role"] in ("PLATFORM_ADMIN", "AUDITOR")
    rows = db.query("""SELECT a.audit_log_id, a.table_name, a.record_id, a.action, a.changed_at, a.reason, c.display_name,
                              CASE WHEN %s THEN fn_try_decrypt(a.new_value_enc, %s) END AS new_value,
                              CASE WHEN %s THEN fn_try_decrypt(a.old_value_enc, %s) END AS old_value
                         FROM audit_log a LEFT JOIN crm_account c ON c.crm_account_id = a.changed_by
                        WHERE a.table_name <> 'error_code' ORDER BY a.audit_log_id DESC LIMIT 100""",
                    (show, settings.audit_key, show, settings.audit_key))
    return render(request, "fin/audit.html", rows=rows, show=show)
