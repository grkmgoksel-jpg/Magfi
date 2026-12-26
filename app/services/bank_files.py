"""Banka dosyaları: çekimlerin toplu ödeme dosyası (ISO 20022 pain.001 ve Excel) ve gelen havalelerin ekstresi."""
import datetime as dt
import io
import re
import unicodedata
import xml.etree.ElementTree as ET
from decimal import Decimal, InvalidOperation

from openpyxl import Workbook

from .. import db
from . import transfer

NS = "urn:iso:std:iso:20022:tech:xsd:pain.001.001.03"
IBAN = re.compile(r"[A-Z]{2}\d{2}[A-Z0-9]{10,30}")


def _latin(text: str, limit: int = 70) -> str:
    """Bankaların kabul ettiği harf kümesi: Türkçe ve aksanlı Latin harfleri sadeleşir (ş → s, ı → i)."""
    s = unicodedata.normalize("NFKD", (text or "").replace("ı", "i").replace("ß", "ss").replace("ø", "o"))
    s = "".join(c for c in s if not unicodedata.combining(c))
    return re.sub(r"\s+", " ", s).strip()[:limit] or "-"


def pain001(batch: int, rows: list[dict], company: dict) -> bytes:
    """Müşteri toplu ödeme talimatı. Bankaların internet şubesi bu biçimi doğrudan alır."""
    ET.register_namespace("", NS)
    created = rows[0]["exported_at"]
    total, cur = sum(r["amount"] for r in rows), rows[0]["currency_code"]

    def add(parent, path, text=None, **attrs):
        for tag in path.split("/"):
            parent = ET.SubElement(parent, f"{{{NS}}}{tag}")
        parent.text = text
        parent.attrib.update(attrs)
        return parent

    def account(parent, tag, no):
        ident = add(parent, f"{tag}/Id")
        if IBAN.fullmatch(no):
            add(ident, "IBAN", no)
        else:
            add(ident, "Othr/Id", no[:34])

    def agent(parent, tag, bic=None):
        if bic:
            add(parent, f"{tag}/FinInstnId/BIC", bic)
        else:
            add(parent, f"{tag}/FinInstnId/Othr/Id", "NOTPROVIDED")

    root = ET.Element(f"{{{NS}}}Document")
    msg = add(root, "CstmrCdtTrfInitn")
    head = add(msg, "GrpHdr")
    add(head, "MsgId", f"MAGFI-{batch:06d}")
    add(head, "CreDtTm", created.replace(microsecond=0).isoformat())
    add(head, "NbOfTxs", str(len(rows)))
    add(head, "CtrlSum", f"{total:.2f}")
    add(head, "InitgPty/Nm", _latin(company["legal_name"]))
    p = add(msg, "PmtInf")
    add(p, "PmtInfId", f"MAGFI-{batch:06d}-1")
    add(p, "PmtMtd", "TRF")
    add(p, "NbOfTxs", str(len(rows)))
    add(p, "CtrlSum", f"{total:.2f}")
    sepa = cur == "EUR" and all(IBAN.fullmatch(r["account_no"]) for r in rows) and IBAN.fullmatch(company["account_no"])
    if sepa:
        add(p, "PmtTpInf/SvcLvl/Cd", "SEPA")
    add(p, "ReqdExctnDt", created.date().isoformat())
    add(p, "Dbtr/Nm", _latin(company["legal_name"]))
    account(p, "DbtrAcct", company["account_no"])
    agent(p, "DbtrAgt", company["bic"])
    add(p, "ChrgBr", "SLEV" if sepa else "SHAR")
    for r in rows:
        t = add(p, "CdtTrfTxInf")
        add(t, "PmtId/EndToEndId", f"MGF-C{r['withdrawal_id']}")
        add(t, "Amt/InstdAmt", f"{r['amount']:.2f}", Ccy=cur)
        cdtr = add(t, "Cdtr")
        add(cdtr, "Nm", _latin(r["holder"]))
        if r["country"]:
            add(cdtr, "PstlAdr/Ctry", r["country"])
        account(t, "CdtrAcct", r["account_no"])
        add(t, "RmtInf/Ustrd", f"MAGFI C{r['withdrawal_id']}")
    ET.indent(root)
    return ET.tostring(root, encoding="utf-8", xml_declaration=True)


def payment_xlsx(rows: list[dict]) -> bytes:
    """pain.001 almayan bankalar için aynı ödemelerin tablosu."""
    ws = (wb := Workbook()).active
    ws.title = "odemeler"
    ws.append(["Referans", "Alıcı", "Hesap / IBAN", "Tutar", "Para birimi", "Açıklama"])
    for i, r in enumerate(rows, start=2):
        ws.append([f"MGF-C{r['withdrawal_id']}", r["holder"], r["account_no"], float(r["amount"]), r["currency_code"],
                   f"MAGFI C{r['withdrawal_id']}"])
        if (cell := ws.cell(i, 2)).data_type == "f":   # "=" ile başlayan ad formül olarak çalışmasın
            cell.data_type, cell.quotePrefix = "s", True
    for col, width in zip("ABCDEF", (16, 34, 36, 14, 12, 20)):
        ws.column_dimensions[col].width = width
    wb.save(buf := io.BytesIO())
    return buf.getvalue()


# ---------- Gelen havaleler ----------
def amount(value) -> Decimal:
    """1250.5 · "1.250,50" · "1,250.50" · "1250,50". Son ayırıcı ondalıktır; tutar yüklemeyle birebir karşılaştırıldığı için yanlış okuma onay üretmez."""
    if isinstance(value, (int, float, Decimal)):
        return round(Decimal(str(value)), 2)
    s = re.sub(r"[^\d,.\-]", "", str(value or ""))
    if "," in s and "." in s:
        s = s.replace("." if s.rfind(",") > s.rfind(".") else ",", "")
    return Decimal(s.replace(",", "."))


def topup_code(text: str) -> int | None:
    """Açıklamadaki MGF kodundan yükleme numarası; denetim hanesi tutmuyorsa None."""
    for m in re.finditer(r"MGF(\d{8})(\d{2})(?!\d)", re.sub(r"[\s\-./]", "", str(text or "")).upper()):
        n = int(m[1])
        if 98 - n * 100 % 97 == int(m[2]):
            return n
    return None


def match_incoming(content: bytes, name: str, actor: int) -> list[dict]:
    """Ekstredeki her havaleyi açıklama kodundan yüklemesine bağlar ve onaylar. Satırlar birbirinden bağımsızdır."""
    out = []
    for i, r in enumerate(transfer.rows_from_file(content, name, transfer.COLUMNS + ["description"]), start=2):
        res = {"row": i, "ref": str(r["psp_reference"] or "").strip(), "amount": None, "currency": str(r["currency"] or "").strip().upper(),
               "topup": topup_code(r["description"]), "ok": False}
        out.append(res)
        try:
            res["amount"] = amount(r["amount"])
        except InvalidOperation:
            res["message"] = "Tutar okunamadı"
            continue
        if res["amount"] <= 0:
            res["message"] = "Giden ödeme; atlandı"
            continue
        if not res["topup"]:
            res["message"] = "Açıklamada yükleme kodu yok; elle eşleştirin"
            continue
        t = db.one("SELECT status, psp_reference FROM topup WHERE topup_id = %s", (res["topup"],))
        if t and t["psp_reference"] == res["ref"]:
            res.update(ok=True, message="Daha önce işlenmiş")
            continue
        if t and t["status"] != "PENDING":
            res["message"] = "Yükleme beklemede değil"
            continue
        try:
            txn = confirm(res["topup"], res["amount"], res["currency"], res["ref"], actor)
            res.update(ok=True, message="Onaylandı" if txn else "Uyum incelemesinde; karar bekliyor")
        except db.AppError as e:
            res["message"] = e.message
    return out


def confirm(topup: int, value: Decimal, currency: str, ref: str, actor: int):
    return db.run("topup_bank_confirm", lambda cur: cur.execute(
        "SELECT fn_topup_bank_confirm(%s::bigint, %s::numeric, %s::char(3), %s::text, %s::bigint) AS t",
        (topup, value, currency, ref, actor)).fetchone()["t"], actor, str(topup))


def sample() -> bytes:
    """Bekleyen havalelerle doldurulmuş örnek ekstre: sütun adlarını ve kodu gösterir."""
    ws = (wb := Workbook()).active
    ws.title = "ekstre"
    ws.append(transfer.COLUMNS + ["description"])
    for r in db.query("SELECT topup_id, amount, currency_code, fn_topup_code(topup_id) AS code FROM topup "
                      "WHERE payment_method = 'BANK_TRANSFER' AND status = 'PENDING' ORDER BY topup_id DESC LIMIT 20"):
        ws.append([f"DEKONT-{r['topup_id']}", float(r["amount"]), r["currency_code"], dt.date.today(), f"Havale {r['code']}"])
    wb.save(buf := io.BytesIO())
    return buf.getvalue()
