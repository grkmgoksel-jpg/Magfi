"""Suudi Arabistan: FATOORA (UBL 2.1, ZATCA). Belge sayacı, önceki belgenin özeti ve QR alanı zincir olarak yazılır."""
import base64
import hashlib

from . import _ubl as u
from .base import Adapter, money, stable_uuid, tostring

FIRST = base64.b64encode(hashlib.sha256(b"0").hexdigest().encode()).decode()   # ilk belgede önceki özet yerine


def qr(name, tax_number, timestamp, gross, tax) -> str:
    """Etiket–uzunluk–değer (TLV), base64: satıcı, vergi no, zaman, toplam, KDV."""
    out = b""
    for tag, v in enumerate((name, tax_number, timestamp, gross, tax), 1):
        raw = v.encode("utf-8")[:255]
        out += bytes((tag, len(raw))) + raw
    return base64.b64encode(out).decode()


class Fatoora(Adapter):
    code, country = "FATOORA", "SA"

    def missing(self, doc):
        return super().missing(doc) + u.address_problems(doc)

    def render(self, doc):
        note = doc["document"] == "CREDIT_NOTE"
        s, c, local = doc["supplier"], doc["customer"], doc["local"]
        cat, chain = u.category(doc["taxes"]), doc.get("chain") or {}
        r = u.root("Invoice", u.INV)
        u.b(r, "ProfileID", "reporting:1.0")
        u.b(r, "ID", doc["number"])
        u.b(r, "UUID", stable_uuid(doc))
        u.b(r, "IssueDate", doc["issued_at"][:10])
        u.b(r, "IssueTime", doc["issued_at"][11:])
        # 01 vergi faturası (işletme), 02 basitleştirilmiş (bireysel); 5. hane ihracat
        u.b(r, "InvoiceTypeCode", 381 if note else 388,
            name=("01" if c["status"] == "B2B" else "02") + "00" + ("1" if c["country"] != "SA" and c["status"] == "B2B" else "0") + "00")
        u.b(r, "DocumentCurrencyCode", doc["currency"])
        u.b(r, "TaxCurrencyCode", local["currency"])
        if note:
            u.billing_reference(r, doc)
        for ident, value in (("ICV", str((chain.get("count") or 0) + 1)), ("PIH", None), ("QR", None)):
            ref = u.a(r, "AdditionalDocumentReference")
            u.b(ref, "ID", ident)
            if value:
                u.b(ref, "UUID", value)
                continue
            data = (base64.b64encode(chain["hash"].encode()).decode() if chain.get("hash") else FIRST) if ident == "PIH" \
                else qr(s["name"], s["tax_number"], doc["issued_at"], money(doc["gross"]), money(doc["tax"]))
            u.b(u.a(ref, "Attachment"), "EmbeddedDocumentBinaryObject", data, mimeCode="text/plain")
        u.party(r, "AccountingSupplierParty", s["name"], s["tax_number"], s["country"], s["address"])
        u.party(r, "AccountingCustomerParty", c["name"], c.get("tax_number"), c["country"], {"street": c.get("address")})
        u.b(u.a(r, "Delivery"), "ActualDeliveryDate", doc["issue_date"])
        if note:
            pm = u.a(r, "PaymentMeans")
            u.b(pm, "PaymentMeansCode", 10)
            u.b(pm, "InstructionNote", doc["reason"])
        u.totals(r, doc, cat)
        u.local_tax(r, local)
        u.monetary(r, doc)
        u.lines(r, doc, cat, "InvoiceLine", "InvoicedQuantity", with_tax=True)
        return tostring(r)
