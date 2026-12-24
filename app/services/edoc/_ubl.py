"""UBL 2.1 fatura ve düzeltme belgesi: Romanya (CIUS-RO) ve Suudi Arabistan (ZATCA) ortak gövdesi."""
from lxml import etree

from .base import el, money, percent, vat

INV = "urn:oasis:names:specification:ubl:schema:xsd:Invoice-2"
CN = "urn:oasis:names:specification:ubl:schema:xsd:CreditNote-2"
CAC = "{urn:oasis:names:specification:ubl:schema:xsd:CommonAggregateComponents-2}"
CBC = "{urn:oasis:names:specification:ubl:schema:xsd:CommonBasicComponents-2}"


def root(name, ns):
    return etree.Element(f"{{{ns}}}{name}", nsmap={None: ns, "cac": CAC[1:-1], "cbc": CBC[1:-1]})


def b(parent, tag, text, **attrs):
    return el(parent, CBC + tag, text, **attrs)


def a(parent, tag):
    return el(parent, CAC + tag)


def amount(parent, tag, value, cur):
    return b(parent, tag, money(value), currencyID=cur)


def party(parent, wrapper, name, tax_number, country, address, tax_prefix="", ident=None):
    p = a(a(parent, wrapper), "Party")
    if ident:
        b(a(p, "PartyIdentification"), "ID", ident[1], schemeID=ident[0])
    ad = a(p, "PostalAddress")
    for tag, key in (("StreetName", "street"), ("CityName", "city"), ("PostalZone", "postal_code"), ("CountrySubentity", "region")):
        if address.get(key):
            b(ad, tag, address[key])
    b(a(ad, "Country"), "IdentificationCode", country)
    if tax_number:
        ts = a(p, "PartyTaxScheme")
        b(ts, "CompanyID", tax_prefix + tax_number)
        b(a(ts, "TaxScheme"), "ID", "VAT")
    le = a(p, "PartyLegalEntity")
    b(le, "RegistrationName", name)
    if tax_number:
        b(le, "CompanyID", tax_number)


def category(taxes):
    """KDV sınıfı: S standart, AE ters yükümlülük, O kapsam dışı; (kod, oran, gerekçe)."""
    t = vat(taxes)
    if not t:
        return "O", None, "Not subject to VAT"
    if t["reason"] == "REVERSE_CHARGE":
        return "AE", t["rate"], "Reverse charge"
    return ("S" if t["rate"] else "Z"), t["rate"], None


def tax_category(parent, tag, cat, reason=True):
    code, rate, why = cat
    c = a(parent, tag)
    b(c, "ID", code)
    if rate is not None:
        b(c, "Percent", percent(rate, 2))
    if reason and why:
        b(c, "TaxExemptionReason", why)
    b(a(c, "TaxScheme"), "ID", "VAT")


def totals(parent, doc, cat):
    """Belge para biriminde vergi dökümü, farklıysa yerel para biriminde vergi toplamı ve belge toplamları."""
    cur, local = doc["currency"], doc["local"]
    tt = a(parent, "TaxTotal")
    amount(tt, "TaxAmount", doc["tax"], cur)
    st = a(tt, "TaxSubtotal")
    amount(st, "TaxableAmount", doc["net"], cur)
    amount(st, "TaxAmount", doc["tax"], cur)
    tax_category(st, "TaxCategory", cat)
    return cur, local


def local_tax(parent, local):
    amount(a(parent, "TaxTotal"), "TaxAmount", local["tax"], local["currency"])


def monetary(parent, doc):
    mt = a(parent, "LegalMonetaryTotal")
    for tag, v in (("LineExtensionAmount", doc["net"]), ("TaxExclusiveAmount", doc["net"]), ("TaxInclusiveAmount", doc["gross"]),
                   ("PayableAmount", doc["gross"])):
        amount(mt, tag, v, doc["currency"])


def lines(parent, doc, cat, line_tag, qty_tag, with_tax=False):
    for ln in doc["lines"]:
        x = a(parent, line_tag)
        b(x, "ID", ln["no"])
        b(x, qty_tag, "1", unitCode="C62")
        amount(x, "LineExtensionAmount", ln["net"], doc["currency"])
        if with_tax:
            tt = a(x, "TaxTotal")
            amount(tt, "TaxAmount", ln["tax"], doc["currency"])
            amount(tt, "RoundingAmount", ln["net"] + ln["tax"], doc["currency"])
        item = a(x, "Item")
        b(item, "Name", ln["description"])
        tax_category(item, "ClassifiedTaxCategory", cat, reason=False)
        amount(a(x, "Price"), "PriceAmount", ln["net"], doc["currency"])


def billing_reference(parent, doc):
    r = a(a(parent, "BillingReference"), "InvoiceDocumentReference")
    b(r, "ID", doc["original"]["number"])
    b(r, "IssueDate", doc["original"]["issue_date"])


def address_problems(doc):
    ad = doc["supplier"]["address"]
    return [] if ad.get("street") and ad.get("city") else ["Tüzel kişiliğin adresi eksik (Finans → Kurallar)"]
