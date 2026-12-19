"""Türkiye e-Fatura XML'i (UBL-TR 1.2 temel alt kümesi ve XSD doğrulaması) — FR-67, S33.

Temel UBL-TR 1.2 fatura alt kümesi için yerel XSD şeması (`ubl_tr_invoice.xsd`) üzerinden
gerçek `lxml.etree.XMLSchema` doğrulaması ve toplam tutarlılığı (`net + KDV == brüt`) kontrolü
etkindir. Gerçek GİB gönderimi kapsam dışıdır; Brezilya (NFS-e) ve Romanya (e-Factura) tasarım
aşamasındadır.
"""
from decimal import Decimal
from functools import lru_cache
import pathlib
import uuid

from lxml import etree

NS = {
    None: "urn:oasis:names:specification:ubl:schema:xsd:Invoice-2",
    "cac": "urn:oasis:names:specification:ubl:schema:xsd:CommonAggregateComponents-2",
    "cbc": "urn:oasis:names:specification:ubl:schema:xsd:CommonBasicComponents-2",
}
INV_NS = "{%s}" % NS[None]
CBC, CAC = "{%s}" % NS["cbc"], "{%s}" % NS["cac"]
SCHEMA_PATH = pathlib.Path(__file__).resolve().parent / "ubl_tr_invoice.xsd"


@lru_cache(maxsize=1)
def get_schema() -> etree.XMLSchema:
    """Yerel UBL-TR 1.2 XSD şemasını bir kez derler ve önbellekte tutar."""
    parser = etree.XMLParser(resolve_entities=False, no_network=True)
    doc = etree.parse(str(SCHEMA_PATH), parser)
    return etree.XMLSchema(doc)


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


def render_invoice_xml(inv: dict, lines: list, vat_rate: Decimal = Decimal(0)) -> bytes:
    """Verilen fatura ve satır kayıtlarından UBL-TR 1.2 XML üretir (veritabanı gerektirmez)."""
    pct = Decimal(vat_rate) * Decimal(100)
    cur = inv["currency_code"]
    issue_date = inv["issue_date"].isoformat() if hasattr(inv["issue_date"], "isoformat") else str(inv["issue_date"])
    inv_uuid = inv.get("uuid") or str(uuid.uuid5(uuid.NAMESPACE_URL, f"magfi-invoice-{inv['invoice_id']}"))

    root = etree.Element(INV_NS + "Invoice", nsmap=NS)
    _e(root, CBC + "UBLVersionID", "2.1")
    _e(root, CBC + "CustomizationID", "TR1.2")
    _e(root, CBC + "ProfileID", "TEMELFATURA")
    _e(root, CBC + "ID", inv["invoice_number"])
    _e(root, CBC + "UUID", inv_uuid)
    _e(root, CBC + "IssueDate", issue_date)
    _e(root, CBC + "InvoiceTypeCode", "SATIS")
    _e(root, CBC + "DocumentCurrencyCode", cur)
    _e(root, CBC + "LineCountNumeric", len(lines))
    _party(root, "AccountingSupplierParty", inv["legal_name"], "VKN", inv["tax_number"], "Türkiye")
    _party(root, "AccountingCustomerParty", inv["display_name"], "MAGFI_REF", inv["public_ref"], inv["country_name"])
    tt = _e(root, CAC + "TaxTotal")
    _amt(tt, "TaxAmount", inv["tax_amount"], cur)
    st = _e(tt, CAC + "TaxSubtotal")
    _amt(st, "TaxableAmount", inv["net_amount"], cur)
    _amt(st, "TaxAmount", inv["tax_amount"], cur)
    _e(st, CBC + "Percent", f"{pct:.0f}")
    ts = _e(_e(st, CAC + "TaxCategory"), CAC + "TaxScheme")
    _e(ts, CBC + "Name", "KDV")
    _e(ts, CBC + "TaxTypeCode", "0015")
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


def build_invoice_xml(invoice_id) -> bytes:
    """Veritabanındaki faturayı okuyup UBL-TR 1.2 XML belgesi üretir."""
    from .. import db

    inv = db.one("""SELECT i.*, le.legal_name, le.tax_number, c.display_name, c.public_ref, j.name AS country_name
                      FROM invoice i JOIN legal_entity le USING (legal_entity_id)
                      JOIN crm_account c ON c.crm_account_id = i.counterparty_id
                      JOIN jurisdiction j ON j.jurisdiction_id = c.country_id WHERE i.invoice_id = %s""", (invoice_id,))
    lines = db.query("SELECT * FROM invoice_line WHERE invoice_id = %s ORDER BY line_no", (invoice_id,))
    rate = db.one("""SELECT t.rate FROM invoice_line il JOIN tax_line t ON t.transaction_id = il.transaction_id
                       AND t.transaction_occurred_at = il.transaction_occurred_at WHERE il.invoice_id = %s LIMIT 1""", (invoice_id,))
    return render_invoice_xml(inv, lines, Decimal(rate["rate"]) if rate else Decimal(0))


def validate(xml: bytes) -> list:
    """Gerçek UBL-TR 1.2 XSD şema doğrulaması ve toplam tutarlılık kontrolü; hata listesi döndürür (boşsa geçerli)."""
    parser = etree.XMLParser(resolve_entities=False, no_network=True)
    try:
        root = etree.fromstring(xml, parser=parser)
    except etree.XMLSyntaxError as exc:
        return [f"XML sözdizimi hatası: {exc}"]

    problems = []
    schema = get_schema()
    if not schema.validate(root):
        for entry in schema.error_log:
            problems.append(f"XSD (satır {entry.line}): {entry.message}")

    try:
        net_txt = root.findtext(f"{CAC}LegalMonetaryTotal/{CBC}TaxExclusiveAmount")
        tax_txt = root.findtext(f"{CAC}TaxTotal/{CBC}TaxAmount")
        gross_txt = root.findtext(f"{CAC}LegalMonetaryTotal/{CBC}TaxInclusiveAmount")
        if net_txt is None or tax_txt is None or gross_txt is None:
            problems.append("Tutar alanları okunamadı")
        elif Decimal(net_txt) + Decimal(tax_txt) != Decimal(gross_txt):
            problems.append("Toplamlar tutmuyor (net + KDV ≠ brüt)")
    except Exception:  # noqa: BLE001
        problems.append("Tutar alanları okunamadı")

    return problems
