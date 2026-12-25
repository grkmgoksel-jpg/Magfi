"""Türkiye e-Fatura XML'i (UBL-TR 1.2 yapısında, temel alanlar) — FR-67.

Belge verisi fn_edocument_data'dan gelir; bu dosya onu XML'e çevirir (edoc/tr.py eklentisi). Alıcı Türkiye'de vergi
numaralı işletmeyse e-Fatura, değilse e-Arşiv Fatura düzenlenir. Düzeltme belgesi özgün faturaya bağlı IADE faturasıdır.
Not: GİB'e gerçek gönderim ve resmî UBL-TR şema paketi kapsam dışıdır. Üretilen temel alanlar, bu klasördeki
yerel XSD şemalarıyla (ubl_tr_*.xsd) doğrulanır.
"""
import functools
import pathlib
import threading
from decimal import Decimal

from lxml import etree

from .edoc.base import stable_uuid

NS = {
    None: "urn:oasis:names:specification:ubl:schema:xsd:Invoice-2",
    "cac": "urn:oasis:names:specification:ubl:schema:xsd:CommonAggregateComponents-2",
    "cbc": "urn:oasis:names:specification:ubl:schema:xsd:CommonBasicComponents-2",
}
CBC, CAC = "{%s}" % NS["cbc"], "{%s}" % NS["cac"]
XSD = pathlib.Path(__file__).with_name("ubl_tr_invoice.xsd")
_schema_lock = threading.Lock()  # XMLSchema.error_log nesnede tutulur; eşzamanlı doğrulamalar karışmasın


def _parser():
    # Ağ erişimi ve dış varlıklar kapalı (XXE).
    return etree.XMLParser(no_network=True, resolve_entities=False)


@functools.lru_cache(maxsize=1)
def _schema():
    return etree.XMLSchema(etree.parse(str(XSD), _parser()))


def _e(parent, tag, text=None, **attrs):
    el = etree.SubElement(parent, tag, **{k: str(v) for k, v in attrs.items()})
    if text is not None:
        el.text = str(text)
    return el


def _amt(parent, tag, value, cur):
    return _e(parent, CBC + tag, f"{Decimal(value):.2f}", currencyID=cur)


def _party(parent, wrapper, name, id_scheme, id_value, country):
    w = _e(parent, CAC + wrapper)
    p = _e(w, CAC + "Party")
    pid = _e(p, CAC + "PartyIdentification")
    _e(pid, CBC + "ID", id_value, schemeID=id_scheme)
    _e(_e(p, CAC + "PartyName"), CBC + "Name", name)
    addr = _e(p, CAC + "PostalAddress")
    _e(_e(addr, CAC + "Country"), CBC + "Name", country)


def profile(customer) -> str:
    """e-Fatura yalnız Türkiye'deki vergi numaralı işletmeye; bireysel ve yurt dışı alıcıya e-Arşiv Fatura."""
    registered = customer["country"] == "TR" and customer["status"] == "B2B" and customer.get("tax_number")
    return "TEMELFATURA" if registered else "EARSIVFATURA"


def _customer_id(c):
    number = c.get("tax_number") or ""
    if c["country"] == "TR" and number.isdigit() and len(number) in (10, 11):
        return ("VKN" if len(number) == 10 else "TCKN"), number
    return "MAGFI_REF", c["ref"]


def render(doc) -> bytes:
    note = doc["document"] == "CREDIT_NOTE"
    cur, s, c = doc["currency"], doc["supplier"], doc["customer"]
    # Komisyonun içindeki vergiler (ülkeye göre bir ya da birkaç satır). Stopaj ödemeden kesilir, faturada yer almaz.
    # Fiyata gömülü vergi (PIS, COFINS) faturada ek vergi değildir (FR-25).
    taxes = [t for t in doc["taxes"] if t.get("class") != "EMBEDDED"] or [{"type": "VAT", "rate": Decimal(0), "base": doc["net"], "amount": Decimal(0), "reason": "STANDARD"}]
    root = etree.Element("Invoice", nsmap=NS)
    _e(root, CBC + "UBLVersionID", "2.1")
    _e(root, CBC + "CustomizationID", "TR1.2")
    _e(root, CBC + "ProfileID", profile(c))
    _e(root, CBC + "ID", doc["number"])
    _e(root, CBC + "UUID", stable_uuid(doc))
    _e(root, CBC + "IssueDate", doc["issue_date"])
    _e(root, CBC + "InvoiceTypeCode", "IADE" if note else "SATIS")
    _e(root, CBC + "DocumentCurrencyCode", cur)
    _e(root, CBC + "LineCountNumeric", len(doc["lines"]))
    if note:
        ref = _e(_e(root, CAC + "BillingReference"), CAC + "InvoiceDocumentReference")
        _e(ref, CBC + "ID", doc["original"]["number"])
        _e(ref, CBC + "IssueDate", doc["original"]["issue_date"])
    _party(root, "AccountingSupplierParty", s["name"], "VKN", s["tax_number"], s["country_name"])
    _party(root, "AccountingCustomerParty", c["name"], *_customer_id(c), c["country_name"])
    tt = _e(root, CAC + "TaxTotal")
    _amt(tt, "TaxAmount", doc["tax"], cur)
    for t in taxes:
        st = _e(tt, CAC + "TaxSubtotal")
        _amt(st, "TaxableAmount", t["base"], cur)
        _amt(st, "TaxAmount", t["amount"], cur)
        pct = f"{t['rate'] * 100:.2f}"
        _e(st, CBC + "Percent", pct.rstrip("0").rstrip("."))
        tc = _e(st, CAC + "TaxCategory")
        if t["reason"] == "REVERSE_CHARGE":
            _e(tc, CBC + "TaxExemptionReason", "Reverse charge")
        ts = _e(tc, CAC + "TaxScheme")
        _e(ts, CBC + "Name", "KDV" if t["type"] == "VAT" else t["type"])
        _e(ts, CBC + "TaxTypeCode", "0015" if t["type"] == "VAT" else t["type"])
    mt = _e(root, CAC + "LegalMonetaryTotal")
    _amt(mt, "LineExtensionAmount", doc["net"], cur)
    _amt(mt, "TaxExclusiveAmount", doc["net"], cur)
    _amt(mt, "TaxInclusiveAmount", doc["gross"], cur)
    _amt(mt, "PayableAmount", doc["gross"], cur)
    for ln in doc["lines"]:
        il = _e(root, CAC + "InvoiceLine")
        _e(il, CBC + "ID", ln["no"])
        _e(il, CBC + "InvoicedQuantity", "1", unitCode="C62")
        _amt(il, "LineExtensionAmount", ln["net"], cur)
        _e(_e(il, CAC + "Item"), CBC + "Name", ln["description"])
        _amt(_e(il, CAC + "Price"), "PriceAmount", ln["net"], cur)
    return etree.tostring(root, xml_declaration=True, encoding="UTF-8", pretty_print=True)


def validate(xml: bytes) -> list:
    """XSD ve toplam kontrolü; hata listesi döndürür (boşsa geçerli)."""
    try:
        root = etree.fromstring(xml, _parser())
    except etree.XMLSyntaxError as e:
        return [f"XML okunamadı: {e}"]
    if root.getroottree().docinfo.doctype:
        return ["DOCTYPE kabul edilmez"]
    with _schema_lock:
        schema = _schema()
        if not schema.validate(root):
            return [f"XSD satır {e.line}: {e.message}" for e in schema.error_log]
    # XSD 1.0'ın ifade edemediği alanlar arası kurallar (şema geçtiği için alanlar var ve sayısaldır)
    problems = []
    cur = root.findtext(CBC + "DocumentCurrencyCode").strip()
    if any(el.get("currencyID", cur) != cur for el in root.iter(etree.Element)):
        problems.append("Tutarların para birimi belgeninkinden farklı")
    net = Decimal(root.findtext(f"{CAC}LegalMonetaryTotal/{CBC}TaxExclusiveAmount"))
    tax = Decimal(root.findtext(f"{CAC}TaxTotal/{CBC}TaxAmount"))
    gross = Decimal(root.findtext(f"{CAC}LegalMonetaryTotal/{CBC}TaxInclusiveAmount"))
    if (root.findtext(CBC + "InvoiceTypeCode") == "IADE") != (root.find(CAC + "BillingReference") is not None):
        problems.append("İade faturası özgün faturaya bağlı olmalı")
    if net + tax != gross:
        problems.append("Toplamlar tutmuyor (net + KDV ≠ brüt)")
    return problems
