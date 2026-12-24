"""e-Fatura XSD doğrulaması birim testleri (sunucu ve veritabanı gerekmez; veri taklit edilir).

Kullanım:  python tests/test_efatura_xsd.py
"""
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


CUSTOMER = {"ref": "ref-1", "name": "Teknoloji Haberleri TR", "status": "B2B", "party_type": "COMPANY", "country": "TR",
            "country_name": "Türkiye", "tax_number": "1234567890"}


def build(taxes=(("VAT", "0.20", "7.50", "STANDARD"),), **extra):
    """fn_edocument_data'nın döndürdüğü yapı; `extra` alanları değiştirir."""
    return efatura.render({
        "document": "INVOICE", "id": 1, "number": "MGF2026000000001", "issue_date": "2026-12-19", "currency": "USD",
        "net": Decimal("37.50"), "tax": Decimal("7.50"), "gross": Decimal("45.00"),
        "taxes": [{"type": t, "rate": Decimal(r), "base": Decimal("37.50"), "amount": Decimal(a), "reason": c} for t, r, a, c in taxes],
        "lines": [{"no": 1, "net": Decimal("37.50"), "tax": Decimal("7.50"), "description": "Reklam aracılık komisyonu"}],
        "supplier": {"name": "Magfi Teknoloji A.Ş.", "tax_number": "6080000000", "country": "TR", "country_name": "Türkiye"},
        "customer": CUSTOMER, **extra})


XML = build().decode("utf-8")


def problems(old, new):
    assert XML.count(old) >= 1, f"örnek XML'de yok: {old}"
    return efatura.validate(XML.replace(old, new, 1).encode("utf-8"))


r = efatura.validate(XML.encode("utf-8"))
check("uygulamanın ürettiği fatura geçerli", r == [], r)
x = build([("COFINS", "0.076", "2.85", "STANDARD"), ("ISS", "0.03", "1.13", "STANDARD"), ("PIS", "0.0165", "0.62", "STANDARD")])
check("birden çok vergi ayrı satırlarda (Brezilya)", efatura.validate(x) == [] and x.count(b"<cac:TaxSubtotal>") == 3
      and b"<cbc:Percent>1.65<" in x, efatura.validate(x))
x = build([("VAT", "0", "0", "REVERSE_CHARGE")])
check("ters yükümlülük gerekçesi yazılır", efatura.validate(x) == [] and b"Reverse charge" in x and b"<cbc:Percent>0<" in x, efatura.validate(x))
check("Türkiye'deki vergi numaralı işletmeye e-Fatura, VKN ile", "TEMELFATURA" in XML and 'schemeID="VKN">1234567890<' in XML)
x = build(customer={**CUSTOMER, "status": "B2C", "party_type": "INDIVIDUAL"})
check("bireysel alıcıya e-Arşiv Fatura", efatura.validate(x) == [] and b"EARSIVFATURA" in x, efatura.validate(x))
x = build(customer={**CUSTOMER, "country": "RO", "tax_number": "RO123"})
check("yurt dışı alıcıya e-Arşiv Fatura, vergi numarası VKN sayılmaz", efatura.validate(x) == [] and b"EARSIVFATURA" in x and b"MAGFI_REF" in x)
note = {"document": "CREDIT_NOTE", "number": "MGI2026000000001", "original": {"number": "MGF2026000000001", "issue_date": "2026-12-19"}}
x = build(**note)
check("düzeltme belgesi özgün faturaya bağlı IADE faturasıdır (FR-49)", efatura.validate(x) == [] and b">IADE<" in x
      and x.count(b"MGF2026000000001") == 1, efatura.validate(x))
r = efatura.validate(x.replace(b">IADE<", b">SATIS<"))
check("özgün faturası olan belge satış faturası sayılmaz", r == ["İade faturası özgün faturaya bağlı olmalı"], r)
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
