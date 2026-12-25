"""FR-67 [S] Dışa aktarım (xlsx/xml)

Vergi ve komisyon raporları xlsx olarak alınır; Türkiye için e-Fatura temel alanlarıyla XML üretilir; hatalı XML gönderilmez.

Kullanım:  python tests/gereksinim/test_fr_67.py
"""
import io
from decimal import Decimal
import openpyxl

from ortak import main, test
from app.services import edoc, transfer  # noqa: E402


@test("S33: rapor xlsx'inin toplamı veritabanı toplamına eşittir")
def _(db):
    db.obligation("TR", is_withholding_agent=True)
    for amount in (100, 250):
        db.pay(db.campaign(db.advertiser(), amount), db.community(db.owner(status="B2C")), amount)
    rows = db.rows("SELECT tax_type, currency_code, tax_amount FROM v_tax_totals WHERE legal_entity_id = %s", db.entity)
    ws = openpyxl.load_workbook(io.BytesIO(transfer.to_xlsx("Vergi", [("tax_type", "Vergi"), ("currency_code", "Para"), ("tax_amount", "Tutar")], rows))).active
    got = sum(r[2] for r in ws.iter_rows(min_row=2, values_only=True))
    assert rows and Decimal(str(got)) == sum(r["tax_amount"] for r in rows) == 42, got


@test("formül gibi başlayan metin hücrede formül olmaz")
def _():
    ws = openpyxl.load_workbook(io.BytesIO(transfer.to_xlsx("R", [("a", "Ad")], [{"a": "=1+1"}]))).active
    assert ws["A2"].data_type == "s", ws["A2"].data_type


def document(db):
    t = db.pay(db.campaign(db.advertiser(), 1000, "TRY"), db.community(db.owner(), "TRY"), 1000)
    i = db.val("SELECT invoice_id FROM invoice JOIN invoice_line USING (invoice_id) WHERE transaction_id = %s AND direction = 'ISSUED_BY_MAGFI'", t)
    return edoc.loads(db.val("SELECT fn_edocument_data('INVOICE', %s, %s)::text", i, db.country("TR")))


def build(db, doc):
    original = edoc.parameters
    edoc.parameters = lambda code: db.val("SELECT parameters FROM edocument_format WHERE format_code = %s", code)
    try:
        return edoc.build("UBL-TR", doc)
    finally:
        edoc.parameters = original


@test("e-Fatura XML'i numara, tarih ve tutarla üretilir; şemaya uygundur")
def _(db):
    db.run("UPDATE legal_entity SET tax_number = '1234567890' WHERE legal_entity_id = %s", db.entity)
    doc = document(db)
    xml, problems = build(db, doc)
    assert not problems and b"<cbc:ID" in xml and str(doc["number"]).encode() in xml, problems


@test("alanı eksik belge sorun listesiyle döner, gönderilmez")
def _(db):
    doc = document(db)
    doc["number"] = None
    try:
        problems = build(db, doc)[1]
    except Exception as e:  # noqa: BLE001  üretilemeyen belge de gönderilmez
        problems = [str(e)]
    assert problems, "hatalı belge sorunsuz sayıldı"


if __name__ == "__main__":
    main("FR-67")
