"""xls / xml içe ve dışa aktarım (FR-66, FR-67).

İçe: TCMB günlük kur XML'i (internetten veya dosyadan), banka/PSP ekstresi (xlsx veya csv).
Dışa: rapor xlsx'leri.
Her aktarım data_exchange_job kaydı açar; hatalı satırlar data_exchange_error'a yazılır, işi durdurmaz.
"""
import csv
import hashlib
import io
from datetime import date, datetime
from decimal import Decimal, InvalidOperation

import httpx
from openpyxl import Workbook, load_workbook
from openpyxl.styles import Alignment, Font, PatternFill

from .. import db
from ..config import settings


# ---------------- TCMB ----------------
def fetch_tcmb(attempts: int = 3, timeout: float = 15, pause: float = 2, deadline: float | None = None) -> bytes:
    """TCMB bültenini çeker. Geçici ağ hatalarında kısa aralıklarla yeniden dener; ikinci denemeden itibaren
    IPv4'e zorlar (IPv6 yolu olmayan sunucularda "Network is unreachable" hatası görülebiliyor).

    `deadline` (time.monotonic() değeri) verilirse bütün denemeler ve aradaki beklemeler o ana kadar biter:
    kullanıcı düğmeye bastığında istek, TCMB yanıt vermese bile sınırsız beklemez."""
    import time
    last = None
    for i in range(attempts):
        left = timeout if deadline is None else deadline - time.monotonic()
        if left <= 0.5:
            break
        try:
            transport = httpx.HTTPTransport(local_address="0.0.0.0") if i else None
            t = min(timeout, left)
            with httpx.Client(transport=transport, timeout=httpx.Timeout(t, connect=min(t, 5))) as c:
                r = c.get(settings.tcmb_url)
                r.raise_for_status()
                return r.content
        except (httpx.TransportError, httpx.HTTPStatusError) as e:
            last = e
            if i + 1 < attempts:
                wait = pause * (i + 1)
                if deadline is not None:
                    wait = min(wait, max(0.0, deadline - time.monotonic() - 1))
                time.sleep(wait)
    raise last or httpx.TimeoutException("TCMB için ayrılan süre doldu")


def import_tcmb(xml_bytes: bytes, file_name: str, actor: int) -> int:
    digest = hashlib.sha256(xml_bytes).hexdigest()

    def work(cur):
        cur.execute("INSERT INTO data_exchange_job (direction, job_type, file_format, file_name, file_hash, requested_by) "
                    "VALUES ('IMPORT','FX_RATES_TCMB','XML',%s,%s,%s) RETURNING data_exchange_job_id",
                    (file_name, digest, actor))
        job = cur.fetchone()["data_exchange_job_id"]
        cur.execute("SELECT fn_import_tcmb_xml(%s, %s::xml)", (job, xml_bytes.decode("utf-8", errors="replace")))
        return job
    return db.run("tcmb_import", work, actor, file_name)


# ---------------- PSP / banka ekstresi ----------------
COLUMNS = ["psp_reference", "amount", "currency", "value_date"]


def rows_from_file(content: bytes, name: str, columns=COLUMNS):
    if name.lower().endswith(".csv"):
        text = content.decode("utf-8-sig")
        reader = csv.reader(io.StringIO(text), delimiter=";" if text.count(";") > text.count(",") else ",")
        rows = list(reader)
    else:
        ws = load_workbook(io.BytesIO(content), read_only=True, data_only=True).active
        rows = [list(r) for r in ws.iter_rows(values_only=True)]
    if not rows:
        raise db.AppError("MGI01", "Dosya boş.")
    header = [str(h or "").strip().lower() for h in rows[0]]
    idx = {c: header.index(c) for c in columns if c in header}
    missing = [c for c in columns if c not in idx]
    if missing:
        raise db.AppError("MGI01", f"Dosyada eksik sütun: {', '.join(missing)}. Beklenen: {', '.join(columns)}")
    return [{c: (r[idx[c]] if idx[c] < len(r) else None) for c in columns} for r in rows[1:] if any(v not in (None, "") for v in r)]


def import_psp_statement(content: bytes, name: str, actor: int) -> int:
    rows = rows_from_file(content, name)
    digest = hashlib.sha256(content).hexdigest()

    def work(cur):
        fmt = "CSV" if name.lower().endswith(".csv") else "XLSX"
        cur.execute("INSERT INTO data_exchange_job (direction, job_type, file_format, file_name, file_hash, requested_by, status, started_at) "
                    "VALUES ('IMPORT','PSP_STATEMENT',%s,%s,%s,%s,'RUNNING',now()) RETURNING data_exchange_job_id",
                    (fmt, name, digest, actor))
        job = cur.fetchone()["data_exchange_job_id"]
        cur.execute("INSERT INTO psp_statement (psp_code, file_name, file_hash, statement_date, currency_code, data_exchange_job_id) "
                    "VALUES (%s, %s, %s, current_date, COALESCE((SELECT currency_code FROM currency WHERE currency_code = %s), 'USD'), %s) "
                    "RETURNING psp_statement_id", ("BANKA" if settings.live_mode else "TEST-PSP", name, digest,
                                                   str(rows[0]["currency"] or "").strip().upper() if rows else "", job))
        st = cur.fetchone()["psp_statement_id"]
        ok = err = 0
        seen = set()
        for i, r in enumerate(rows, start=2):
            ref = str(r["psp_reference"] or "").strip()
            try:
                amount = Decimal(str(r["amount"]).replace(",", "."))
            except (InvalidOperation, TypeError):
                cur.execute("INSERT INTO data_exchange_error (data_exchange_job_id,row_no,field_name,raw_value,sqlstate,message) "
                            "VALUES (%s,%s,'amount',%s,'MGI01','Tutar okunamadı')", (job, i, str(r["amount"])))
                err += 1
                continue
            cur_code = str(r["currency"] or "").strip().upper()
            cur.execute("SELECT 1 FROM currency WHERE currency_code=%s AND is_active", (cur_code,))
            if not cur.fetchone():
                cur.execute("INSERT INTO data_exchange_error (data_exchange_job_id,row_no,field_name,raw_value,sqlstate,message) "
                            "VALUES (%s,%s,'currency',%s,'MGI02','Para birimi tanımlı değil')", (job, i, cur_code))
                err += 1
                continue
            vd = r["value_date"]
            if isinstance(vd, datetime):
                vd = vd.date()
            elif not isinstance(vd, date):
                try:
                    vd = datetime.strptime(str(vd).strip()[:10], "%Y-%m-%d").date()
                except ValueError:
                    try:
                        vd = datetime.strptime(str(vd).strip()[:10], "%d.%m.%Y").date()
                    except ValueError:
                        vd = date.today()
            # eşleştirme: aynı PSP referanslı onaylı yükleme ve onun PSP takas satırı
            cur.execute("""SELECT t.amount, l.ledger_line_id, l.posted_at FROM topup t
                             JOIN financial_transaction f ON f.topup_id = t.topup_id AND f.transaction_type = 'TOPUP'
                             JOIN journal_entry je ON je.source_transaction_id = f.transaction_id AND je.source_transaction_at = f.occurred_at
                                                      AND je.entry_type = 'TOPUP'
                             JOIN ledger_line l ON l.journal_entry_id = je.journal_entry_id AND l.debit > 0
                            WHERE t.psp_reference = %s AND t.currency_code = %s LIMIT 1""", (ref, cur_code))
            m = cur.fetchone()
            if ref in seen:
                status, m = "DUPLICATE", None
            elif not m:
                status = "MISSING_IN_LEDGER"
            elif m["amount"] != amount:
                status = "AMOUNT_MISMATCH"
            else:
                status = "MATCHED"
            seen.add(ref)
            cur.execute("""INSERT INTO psp_statement_line (psp_statement_id, line_no, psp_reference, amount, currency_code, value_date,
                               matched_ledger_line_id, matched_posted_at, match_status) VALUES (%s,%s,%s,%s,%s,%s,%s,%s,%s)""",
                        (st, i - 1, ref, amount, cur_code, vd, m["ledger_line_id"] if m else None,
                         m["posted_at"] if m else None, status))
            ok += 1
        cur.execute("UPDATE data_exchange_job SET total_rows=%s, ok_rows=%s, error_rows=%s, finished_at=now(), "
                    "status=CASE WHEN %s=0 THEN 'COMPLETED' ELSE 'COMPLETED_WITH_ERRORS' END WHERE data_exchange_job_id=%s",
                    (ok + err, ok, err, err, job))
        return job
    return db.run("psp_import", work, actor, name)


def sample_statement() -> bytes:
    """Demo ekstresi: sistemdeki yüklemeler + bir tutar farkı + bir bilinmeyen kayıt + bir hatalı satır."""
    rows = db.query("SELECT psp_reference, amount, currency_code, created_at::date AS d FROM topup "
                    "WHERE psp_reference IS NOT NULL ORDER BY topup_id")
    wb = Workbook()
    ws = wb.active
    ws.title = "ekstre"
    ws.append(COLUMNS)
    for i, r in enumerate(rows):
        amt = r["amount"] + (Decimal("5") if i == len(rows) - 1 and len(rows) > 1 else 0)
        ws.append([r["psp_reference"], float(amt), r["currency_code"], r["d"]])
    ws.append(["PSP-BILINMEYEN-9999", 120.0, "USD", date.today()])
    ws.append(["PSP-HATALI-0001", "yüz yirmi", "USD", date.today()])
    buf = io.BytesIO()
    wb.save(buf)
    return buf.getvalue()


# ---------------- Dışa aktarım ----------------
def to_xlsx(title: str, columns: list, rows: list) -> bytes:
    wb = Workbook()
    ws = wb.active
    ws.title = title[:31]
    ws.append([c[1] for c in columns])
    for cell in ws[1]:
        cell.font = Font(bold=True, color="FFFFFF")
        cell.fill = PatternFill("solid", fgColor="4338CA")
        cell.alignment = Alignment(horizontal="center")
    for r in rows:
        ws.append([float(r[c[0]]) if isinstance(r[c[0]], Decimal) else r[c[0]] for c in columns])
        for cell in ws[ws.max_row]:
            if cell.data_type == "f":   # "=" ile başlayan kullanıcı metni (ör. şirket adı) formül olarak çalışmasın
                cell.data_type, cell.quotePrefix = "s", True
    for i, c in enumerate(columns, start=1):
        ws.column_dimensions[ws.cell(1, i).column_letter].width = max(12, len(c[1]) + 4)
    ws.freeze_panes = "A2"
    buf = io.BytesIO()
    wb.save(buf)
    return buf.getvalue()


def log_export(job_type: str, name: str, rows: int, actor: int):
    db.query("INSERT INTO data_exchange_job (direction, job_type, file_format, file_name, requested_by, status, total_rows, "
             "ok_rows, started_at, finished_at) VALUES ('EXPORT', %s, %s, %s, %s, 'COMPLETED', %s, %s, now(), now())",
             (job_type, "XML" if name.endswith(".xml") else "XLSX", name, actor, rows, rows), actor)
