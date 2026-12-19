"""Türkiye e-Fatura (UBL-TR 1.2) XSD şema doğrulama birim testleri (veritabanı gerekmez).

Kullanım:  python tests/test_efatura_xsd.py
"""
import datetime as dt
from decimal import Decimal
import pathlib
import sys

for _s in (sys.stdout, sys.stderr):
    if hasattr(_s, "reconfigure"):
        _s.reconfigure(encoding="utf-8", errors="replace")

ROOT = pathlib.Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT))

from lxml import etree  # noqa: E402
from app.services import efatura  # noqa: E402

results = []


def check(name, cond, info=""):
    results.append(bool(cond))
    print(f"  {'OK  ' if cond else 'HATA'}  {name}" + (f"  [{info}]" if info and not cond else ""))


SAMPLE_INV = {
    "invoice_id": 101,
    "invoice_number": "MGF2026000000001",
    "issue_date": dt.date(2026, 12, 19),
    "currency_code": "TRY",
    "legal_name": "Magfi Teknoloji A.Ş.",
    "tax_number": "6080000000",
    "display_name": "Teknoloji Haberleri TR",
    "public_ref": "ACC-TR-00042",
    "country_name": "Türkiye",
    "net_amount": Decimal("1000.00"),
    "tax_amount": Decimal("200.00"),
    "gross_amount": Decimal("1200.00"),
}

SAMPLE_LINES = [
    {"line_no": 1, "description": "Platform aracılık komisyonu", "net_amount": Decimal("1000.00")},
]

# 1. Geçerli örnek UBL-TR XML -> boş hata listesi
valid_xml = efatura.render_invoice_xml(SAMPLE_INV, SAMPLE_LINES, Decimal("0.20"))
errs = efatura.validate(valid_xml)
check("geçerli UBL-TR XML XSD ve tutar kontrolünden geçer", errs == [], errs)

# 2. Çok satırlı geçerli fatura
multi_lines = [
    {"line_no": 1, "description": "Komisyon satırı 1", "net_amount": Decimal("600.00")},
    {"line_no": 2, "description": "Komisyon satırı 2", "net_amount": Decimal("400.00")},
]
errs = efatura.validate(efatura.render_invoice_xml(SAMPLE_INV, multi_lines, Decimal("0.20")))
check("çok satırlı geçerli UBL-TR XML doğrulanır", errs == [], errs)

# 3. Zorunlu eleman eksik (cbc:ID silinmiş)
root = etree.fromstring(valid_xml)
id_el = root.find(efatura.CBC + "ID")
root.remove(id_el)
errs = efatura.validate(etree.tostring(root, xml_declaration=True, encoding="UTF-8"))
check("zorunlu cbc:ID eksikse XSD reddeder", len(errs) > 0 and any("XSD" in e for e in errs), errs)

# 4. Zorunlu satır eksik (cac:InvoiceLine silinmiş)
root = etree.fromstring(valid_xml)
for ln in root.findall(efatura.CAC + "InvoiceLine"):
    root.remove(ln)
errs = efatura.validate(etree.tostring(root, xml_declaration=True, encoding="UTF-8"))
check("fatura satırı (cac:InvoiceLine) eksikse XSD reddeder", len(errs) > 0 and any("XSD" in e for e in errs), errs)

# 5. Geçersiz IssueDate biçimi (xs:date değil)
root = etree.fromstring(valid_xml)
root.find(efatura.CBC + "IssueDate").text = "19.12.2026"
errs = efatura.validate(etree.tostring(root, xml_declaration=True, encoding="UTF-8"))
check("geçersiz IssueDate (xs:date dışı) XSD tarafından reddeder", len(errs) > 0 and any("XSD" in e for e in errs), errs)

# 6. Geçersiz currencyID (3 harfli ISO kodu değil)
root = etree.fromstring(valid_xml)
root.find(f"{efatura.CAC}TaxTotal/{efatura.CBC}TaxAmount").set("currencyID", "TL")
errs = efatura.validate(etree.tostring(root, xml_declaration=True, encoding="UTF-8"))
check("3 harfli olmayan currencyID XSD tarafından reddeder", len(errs) > 0 and any("XSD" in e for e in errs), errs)

# 7. Geçersiz tutar tipi (xs:decimal değil)
root = etree.fromstring(valid_xml)
root.find(f"{efatura.CAC}LegalMonetaryTotal/{efatura.CBC}PayableAmount").text = "bin iki yüz"
errs = efatura.validate(etree.tostring(root, xml_declaration=True, encoding="UTF-8"))
check("sayısal olmayan tutar XSD tarafından reddeder", len(errs) > 0 and any("XSD" in e for e in errs), errs)

# 8. XSD geçerli ancak toplam tutarsız (net + KDV != brüt)
bad_totals = dict(SAMPLE_INV, gross_amount=Decimal("1250.00"))
errs = efatura.validate(efatura.render_invoice_xml(bad_totals, SAMPLE_LINES, Decimal("0.20")))
check("tutarsız toplam (net + KDV ≠ brüt) reddeder", any("Toplamlar tutmuyor" in e for e in errs), errs)

# 9. Bozuk XML sözdizimi
errs = efatura.validate(b"<Invoice><broken>")
check("bozuk XML sözdizimi hata döndürür", len(errs) > 0 and any("sözdizimi" in e for e in errs), errs)

print(f"\n{sum(results)}/{len(results)} kontrol geçti")
sys.exit(0 if all(results) else 1)
