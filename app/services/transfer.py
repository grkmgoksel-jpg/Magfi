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
from openpyxl.cell import WriteOnlyCell
from openpyxl.styles import Alignment, Font, PatternFill
from openpyxl.utils import get_column_letter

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


def start_job(cur, direction, kind, fmt, name, digest, actor) -> int:
    cur.execute("SELECT fn_exchange_start(%s::text, %s::text, %s::text, %s::text, %s::text, %s::bigint) AS id", (direction, kind, fmt, name, digest, actor))
    return cur.fetchone()["id"]


def import_tcmb(xml_bytes: bytes, file_name: str, actor: int) -> int:
    digest = hashlib.sha256(xml_bytes).hexdigest()

    def work(cur):
        job = start_job(cur, "IMPORT", "FX_RATES_TCMB", "XML", file_name, digest, actor)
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


def read_date(value) -> date | None:
    """Ekstredeki valör tarihi: Excel tarihi, 2026-12-01 ya da 01.12.2026 (saat eki olabilir); okunamazsa None."""
    if isinstance(value, datetime):
        return value.date()
    if isinstance(value, date):
        return value
    text = str(value or "").strip().replace("T", " ").split(" ")[0]
    for fmt in ("%Y-%m-%d", "%d.%m.%Y"):
        try:
            return datetime.strptime(text, fmt).date()
        except ValueError:
            pass
    return None


def import_psp_statement(content: bytes, name: str, actor: int) -> int:
    rows = rows_from_file(content, name)
    digest = hashlib.sha256(content).hexdigest()

    def work(cur):
        fmt = "CSV" if name.lower().endswith(".csv") else "XLSX"
        job = start_job(cur, "IMPORT", "PSP_STATEMENT", fmt, name, digest, actor)
        cur.execute("SELECT fn_psp_statement_open(%s::text, %s::text, %s::text, %s::text, %s::bigint) AS id",
                    ("BANKA" if settings.live_mode else "TEST-PSP", name, digest, str(rows[0]["currency"] or "").strip().upper() if rows else "", job))
        st = cur.fetchone()["id"]

        def error(row, field, value, code, message):
            cur.execute("SELECT fn_exchange_error(%s::bigint, %s::int, %s::text, %s::text, %s::text, %s::text)", (job, row, field, value, code, message))
        ok = err = 0
        for i, r in enumerate(rows, start=2):
            ref = str(r["psp_reference"] or "").strip()
            try:
                amount = Decimal(str(r["amount"]).replace(",", "."))
            except (InvalidOperation, TypeError):
                error(i, "amount", str(r["amount"]), "MGI01", "Tutar okunamadı")
                err += 1
                continue
            cur_code = str(r["currency"] or "").strip().upper()
            cur.execute("SELECT 1 FROM currency WHERE currency_code=%s AND is_active", (cur_code,))
            if not cur.fetchone():
                error(i, "currency", cur_code, "MGI02", "Para birimi tanımlı değil")
                err += 1
                continue
            vd = read_date(r["value_date"])
            if vd is None:   # bugünün tarihiyle kaydetmek mutabakatı sessizce bozardı
                error(i, "value_date", str(r["value_date"] or ""), "MGI01", "Tarih okunamadı")
                err += 1
                continue
            # FR-56: yükleme, çekim, iade, ters ibraz ve ücret hareketiyle eşleştirme veritabanındadır
            cur.execute("SELECT fn_psp_statement_line_add(%s::bigint, %s::int, %s::text, %s::numeric, %s::char(3), %s::date)", (st, i - 1, ref, amount, cur_code, vd))
            ok += 1
        cur.execute("SELECT fn_exchange_finish(%s::bigint, %s::int, %s::int)", (job, ok, err))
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
SHEET_ROWS = 1_048_576   # bir Excel sayfasının satır sınırı


def to_xlsx(title: str, columns: list, rows) -> bytes:
    """Satırlar geldikçe yazılır (NFR-08): süre satır sayısıyla doğru orantılıdır, rapor belleğe toplanmaz.
    Bir Excel sayfasına sığmayan rapor, başlığı yinelenerek yeni sayfada sürer."""
    wb = Workbook(write_only=True)

    def sheet():
        n = len(wb.worksheets) + 1
        ws = wb.create_sheet(title[:31] if n == 1 else f"{title[:27]} {n}")
        for i, c in enumerate(columns, start=1):
            ws.column_dimensions[get_column_letter(i)].width = max(12, len(c[1]) + 4)
        ws.freeze_panes = "A2"
        head = [WriteOnlyCell(ws, c[1]) for c in columns]
        for cell in head:
            cell.font = Font(bold=True, color="FFFFFF")
            cell.fill = PatternFill("solid", fgColor="4338CA")
            cell.alignment = Alignment(horizontal="center")
        ws.append(head)
        return ws

    def value(v):
        if isinstance(v, Decimal):
            return float(v)
        if isinstance(v, str) and v.startswith("="):   # kullanıcı metni (ör. şirket adı) formül olarak çalışmasın
            v = WriteOnlyCell(ws, v)
            v.data_type, v.quotePrefix = "s", True
        return v

    try:
        ws, n = sheet(), 1
        for r in rows:
            if n == SHEET_ROWS:
                ws, n = sheet(), 1
            ws.append([value(r[c[0]]) for c in columns])
            n += 1
    finally:   # yarıda kalan raporun geçici dosyası da silinir
        buf = io.BytesIO()
        wb.save(buf)
    return buf.getvalue()


def log_export(job_type: str, name: str, rows: int, actor: int):
    with db.tx(actor) as cur:
        job = start_job(cur, "EXPORT", job_type, "XML" if name.endswith(".xml") else "XLSX", name, None, actor)
        cur.execute("SELECT fn_exchange_finish(%s::bigint, %s::int, 0)", (job, rows))
