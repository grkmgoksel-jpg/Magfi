"""Türkiye e-Fatura XML'i (UBL-TR 1.2 yapısında, temel alanlar) — FR-67.

Not: GİB'e gerçek gönderim ve resmî UBL-TR şema paketi kapsam dışıdır. Üretilen temel alanlar, bu klasördeki
yerel XSD şemalarıyla (ubl_tr_*.xsd) doğrulanır. Brezilya (NFS-e) ve Romanya (e-Factura) tasarım aşamasındadır.
"""
import functools
import pathlib
import threading
import uuid
from decimal import Decimal

from lxml import etree

from .. import db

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


def build_invoice_xml(invoice_id) -> bytes:
    inv = db.one("""SELECT i.*, le.legal_name, le.tax_number, c.display_name, c.public_ref, j.name AS country_name
                      FROM invoice i JOIN legal_entity le USING (legal_entity_id)
                      JOIN crm_account c ON c.crm_account_id = i.counterparty_id
                      JOIN jurisdiction j ON j.jurisdiction_id = c.country_id WHERE i.invoice_id = %s""", (invoice_id,))
    lines = db.query("SELECT * FROM invoice_line WHERE invoice_id = %s ORDER BY line_no", (invoice_id,))
    # Komisyonun içindeki vergiler (ülkeye göre bir ya da birkaç satır). Stopaj ödemeden kesilir, faturada yer almaz.
    taxes = db.query("""SELECT t.tax_type, t.rate, t.taxable_base, t.tax_amount, t.reason_code
                          FROM invoice_line il JOIN tax_line t ON t.transaction_id = il.transaction_id
                           AND t.transaction_occurred_at = il.transaction_occurred_at
                         WHERE il.invoice_id = %s AND t.tax_type <> 'WHT' AND t.reverses_tax_line_id IS NULL
                         ORDER BY t.tax_type""", (invoice_id,)) \
        or [{"tax_type": "VAT", "rate": Decimal(0), "taxable_base": inv["net_amount"], "tax_amount": Decimal(0), "reason_code": "STANDARD"}]
    cur = inv["currency_code"]
    root = etree.Element("Invoice", nsmap=NS)
    _e(root, CBC + "UBLVersionID", "2.1")
    _e(root, CBC + "CustomizationID", "TR1.2")
    _e(root, CBC + "ProfileID", "TEMELFATURA")
    _e(root, CBC + "ID", inv["invoice_number"])
    _e(root, CBC + "UUID", str(uuid.uuid5(uuid.NAMESPACE_URL, f"magfi-invoice-{invoice_id}")))
    _e(root, CBC + "IssueDate", inv["issue_date"].isoformat())
    _e(root, CBC + "InvoiceTypeCode", "SATIS")
    _e(root, CBC + "DocumentCurrencyCode", cur)
    _e(root, CBC + "LineCountNumeric", len(lines))
    _party(root, "AccountingSupplierParty", inv["legal_name"], "VKN", inv["tax_number"], "Türkiye")
    _party(root, "AccountingCustomerParty", inv["display_name"], "MAGFI_REF", inv["public_ref"], inv["country_name"])
    tt = _e(root, CAC + "TaxTotal")
    _amt(tt, "TaxAmount", inv["tax_amount"], cur)
    for t in taxes:
        st = _e(tt, CAC + "TaxSubtotal")
        _amt(st, "TaxableAmount", t["taxable_base"], cur)
        _amt(st, "TaxAmount", t["tax_amount"], cur)
        pct = f"{t['rate'] * 100:.2f}"
        _e(st, CBC + "Percent", pct.rstrip("0").rstrip("."))
        tc = _e(st, CAC + "TaxCategory")
        if t["reason_code"] == "REVERSE_CHARGE":
            _e(tc, CBC + "TaxExemptionReason", "Reverse charge")
        ts = _e(tc, CAC + "TaxScheme")
        _e(ts, CBC + "Name", "KDV" if t["tax_type"] == "VAT" else t["tax_type"])
        _e(ts, CBC + "TaxTypeCode", "0015" if t["tax_type"] == "VAT" else t["tax_type"])
    mt = _e(root, CAC + "LegalMonetaryTotal")
    _amt(mt, "LineExtensionAmount", inv["net_amount"], cur)
    _amt(mt, "TaxExclusiveAmount", inv["net_amount"], cur)
    _amt(mt, "TaxInclusiveAmount", inv["gross_amount"], cur)
    _amt(mt, "PayableAmount", inv["gross_amount"], cur)
    for ln in lines:
        il = _e(root, CAC + "InvoiceLine")
        _e(il, CBC + "ID", ln["line_no"])
        _e(il, CBC + "InvoicedQuantity", "1", unitCode="C62")
        _amt(il, "LineExtensionAmount", ln["net_amount"], cur)
        _e(_e(il, CAC + "Item"), CBC + "Name", ln["description"])
        _amt(_e(il, CAC + "Price"), "PriceAmount", ln["net_amount"], cur)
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
    if net + tax != gross:
        problems.append("Toplamlar tutmuyor (net + KDV ≠ brüt)")
    return problems
