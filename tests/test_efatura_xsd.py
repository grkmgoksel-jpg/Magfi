"""e-Fatura XSD doğrulaması birim testleri (sunucu ve veritabanı gerekmez; veri taklit edilir).

Kullanım:  python tests/test_efatura_xsd.py
"""
import datetime as dt
import pathlib
import sys
from decimal import Decimal

for _s in (sys.stdout, sys.stderr):
    if hasattr(_s, "reconfigure"):
        _s.reconfigure(encoding="utf-8", errors="replace")

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent.parent))
from app.services import efatura  # noqa: E402

results = []


def check(name, cond, info=""):
    results.append(bool(cond))
    print(f"  {'OK  ' if cond else 'HATA'}  {name}" + (f"  [{info}]" if info and not cond else ""))


INVOICE = {"legal_name": "Magfi Teknoloji A.Ş.", "tax_number": "6080000000", "display_name": "Teknoloji Haberleri TR",
           "public_ref": "ref-1", "country_name": "Türkiye", "currency_code": "USD", "invoice_number": "MGF2026000000001",
           "issue_date": dt.date(2026, 12, 19), "net_amount": Decimal("37.50"), "tax_amount": Decimal("7.50"),
           "gross_amount": Decimal("45.00")}


class FakeDb:
    @staticmethod
    def one(sql, params=None):
        return INVOICE

    taxes = [("VAT", "0.20", "7.50", "STANDARD")]

    @classmethod
    def query(cls, sql, params=None):
        if "tax_line" in sql:
            return [{"tax_type": t, "rate": Decimal(r), "taxable_base": Decimal("37.50"), "tax_amount": Decimal(a), "reason_code": c}
                    for t, r, a, c in cls.taxes]
        return [{"line_no": 1, "net_amount": Decimal("37.50"), "description": "Reklam aracılık komisyonu"}]


efatura.db = FakeDb
XML = efatura.build_invoice_xml(1).decode("utf-8")


def problems(old, new):
    assert XML.count(old) >= 1, f"örnek XML'de yok: {old}"
    return efatura.validate(XML.replace(old, new, 1).encode("utf-8"))


r = efatura.validate(XML.encode("utf-8"))
check("uygulamanın ürettiği fatura geçerli", r == [], r)
FakeDb.taxes = [("COFINS", "0.076", "2.85", "STANDARD"), ("ISS", "0.03", "1.13", "STANDARD"), ("PIS", "0.0165", "0.62", "STANDARD")]
x = efatura.build_invoice_xml(1)
check("birden çok vergi ayrı satırlarda (Brezilya)", efatura.validate(x) == [] and x.count(b"<cac:TaxSubtotal>") == 3
      and b"<cbc:Percent>1.65<" in x, efatura.validate(x))
FakeDb.taxes = [("VAT", "0", "0", "REVERSE_CHARGE")]
x = efatura.build_invoice_xml(1)
check("ters yükümlülük gerekçesi yazılır", efatura.validate(x) == [] and b"Reverse charge" in x and b"<cbc:Percent>0<" in x, efatura.validate(x))
# S33 (XML kısmı; rapor toplamları tests/test_report_totals.py): hatalı e-Fatura XML'i doğrulamadan geçmez. Doğrulamadan geçmeyen belgeyi notify.process_outbox
# göndermez, MANUAL_REVIEW'a alır; o dal burada değil, yalnız validate() sınanır.
r = problems("<cbc:IssueDate>2026-12-19</cbc:IssueDate>", "")
check("eksik etiket XSD ile reddedilir", r and r[0].startswith("XSD") and "IssueDate" in r[0], r)
r = problems("2026-12-19", "19.12.2026")
check("bozuk tarih XSD ile reddedilir", r and r[0].startswith("XSD") and "xs:date" in r[0], r)
r = problems('currencyID="USD"', 'currencyID="TL"')
check("geçersiz para birimi kodu XSD ile reddedilir", r and r[0].startswith("XSD") and "currencyID" in r[0], r)
r = problems('currencyID="USD"', 'currencyID="EUR"')
check("belgeden farklı para birimi reddedilir", r == ["Tutarların para birimi belgeninkinden farklı"], r)
r = problems(">45.00</cbc:TaxInclusiveAmount>", ">46.00</cbc:TaxInclusiveAmount>")
check("tutarsız toplam reddedilir", r == ["Toplamlar tutmuyor (net + KDV ≠ brüt)"], r)
r = efatura.validate((XML[:XML.index("<cac:InvoiceLine>")] + "</Invoice>").encode("utf-8"))
check("satırsız fatura reddedilir", r and "InvoiceLine" in r[0], r)
r = efatura.validate(b"<Invoice><yarim>")
check("bozuk XML istisna fırlatmaz, hata listesi döner", len(r) == 1 and r[0].startswith("XML okunamadı"), r)
secret = pathlib.Path(__file__).resolve().as_uri()
r = efatura.validate(XML.replace("<Invoice ", f'<!DOCTYPE Invoice [<!ENTITY x SYSTEM "{secret}">]>\n<Invoice ', 1)
                     .replace("Reklam aracılık komisyonu", "&x;").encode("utf-8"))
check("DOCTYPE / dış varlık (XXE) reddedilir", r == ["DOCTYPE kabul edilmez"], r)

print(f"\n{sum(results)}/{len(results)} kontrol geçti")
sys.exit(0 if all(results) else 1)
