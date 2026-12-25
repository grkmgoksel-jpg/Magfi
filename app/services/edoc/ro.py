"""Romanya: RO e-Factura (UBL 2.1, CIUS-RO 1.0.1) ve SAF-T D406."""
from lxml import etree

from . import _ubl as u
from .base import LEDGER, Adapter, el, money, percent, tostring

CIUS = "urn:cen.eu:en16931:2017#compliant#urn:efactura.mfinante.ro:CIUS-RO:1.0.1"
SAFT = "mfp:anaf:dgti:d406t:declaratie:v1"


class EFactura(Adapter):
    code, country = "RO-CIUS", "RO"

    def missing(self, doc):
        return super().missing(doc) + u.address_problems(doc)

    def render(self, doc):
        note = doc["document"] == "CREDIT_NOTE"
        r = u.root("CreditNote", u.CN) if note else u.root("Invoice", u.INV)
        cat, cur, local = u.category(doc["taxes"]), doc["currency"], doc["local"]["currency"]
        u.b(r, "CustomizationID", CIUS)
        u.b(r, "ID", doc["number"])
        u.b(r, "IssueDate", doc["issue_date"])
        if note:
            u.b(r, "CreditNoteTypeCode", 381)
        else:
            u.b(r, "DueDate", doc["issue_date"])   # komisyon ödemeden kesilir: vade düzenleme günüdür
            u.b(r, "InvoiceTypeCode", 380)
        u.b(r, "DocumentCurrencyCode", cur)
        if local != cur:
            u.b(r, "TaxCurrencyCode", local)       # vergi toplamı RON olarak da yazılır
        if note:
            u.billing_reference(r, doc)
        s, c = doc["supplier"], doc["customer"]
        u.party(r, "AccountingSupplierParty", s["name"], s["tax_number"], s["country"], s["address"],
                "RO" if s["country"] == "RO" and not s["tax_number"].upper().startswith("RO") else "")
        u.party(r, "AccountingCustomerParty", c["name"], c.get("tax_number"), c["country"], {"street": c.get("address")})
        u.totals(r, doc, cat)
        if local != cur:
            u.local_tax(r, doc["local"])
        u.monetary(r, doc)
        u.lines(r, doc, cat, "CreditNoteLine" if note else "InvoiceLine", "CreditedQuantity" if note else "InvoicedQuantity")
        return tostring(r)


class SafT(Adapter):
    """Aylık SAF-T: hesap planı ve bakiyeler, yevmiye, satış belgeleri. Tutarlar RON'dur; hareketin kendi para birimi de yazılır."""
    code, country, kind = "RO-SAFT", "RO", LEDGER

    def missing(self, doc):
        return super().missing(doc) + u.address_problems(doc)

    def render(self, doc):
        q = lambda parent, tag, text=None: el(parent, f"{{{SAFT}}}{tag}", text)  # noqa: E731
        cur, s = doc["currency"], doc["supplier"]
        year, month = doc["period"].split("-")
        month = str(int(month))

        def amt(parent, tag, local, value, code):
            x = q(parent, tag)
            q(x, "Amount", money(local))
            q(x, "CurrencyCode", code)
            q(x, "CurrencyAmount", money(value))

        def address(parent, tag, ad, country):
            x = q(parent, tag)
            if ad.get("street"):
                q(x, "StreetName", ad["street"][:70])
            q(x, "City", (ad.get("city") or "-")[:35])
            if ad.get("postal_code"):
                q(x, "PostalCode", ad["postal_code"][:18])
            q(x, "Country", country)

        root = etree.Element(f"{{{SAFT}}}AuditFile", nsmap={None: SAFT})
        h = q(root, "Header")
        for tag, v in (("AuditFileVersion", "2.0"), ("AuditFileCountry", "RO"), ("AuditFileDateCreated", doc["to"]),
                       ("SoftwareCompanyName", "Magfi"), ("SoftwareID", "Magfi"), ("SoftwareVersion", "1.0")):
            q(h, tag, v)
        co = q(h, "Company")
        q(co, "RegistrationNumber", s["tax_number"])
        q(co, "Name", s["name"][:70])
        address(co, "Address", s["address"], s["country"])
        ct = q(co, "Contact")
        cp = q(ct, "ContactPerson")
        q(cp, "FirstName", "-")
        q(cp, "LastName", "-")
        q(ct, "Telephone", "-")
        q(q(co, "BankAccount"), "IBANNumber", "-")
        q(h, "DefaultCurrencyCode", cur)
        sc = q(h, "SelectionCriteria")
        for tag, v in (("PeriodStart", month), ("PeriodStartYear", year), ("PeriodEnd", month), ("PeriodEndYear", year)):
            q(sc, tag, v)
        q(h, "HeaderComment", "L")   # aylık beyan
        q(h, "SegmentIndex", 1)
        q(h, "TotalSegmentsInsequence", 1)
        q(h, "TaxAccountingBasis", "A")

        m = q(root, "MasterFiles")
        ga = q(m, "GeneralLedgerAccounts")
        for x in doc["accounts"]:
            ac = q(ga, "Account")
            q(ac, "AccountID", x["code"][:70])
            q(ac, "AccountDescription", x["type"])
            q(ac, "AccountType", "Activ" if x["side"].startswith("D") else "Pasiv")
            q(ac, "OpeningDebitBalance" if x["opening"] >= 0 else "OpeningCreditBalance", money(abs(x["opening"])))
            q(ac, "ClosingDebitBalance" if x["closing"] >= 0 else "ClosingCreditBalance", money(abs(x["closing"])))
        cu = q(m, "Customers")
        for ref, c in {d["customer"]["ref"]: d["customer"] for d in doc["documents"]}.items():
            x = q(cu, "Customer")
            st = q(x, "CompanyStructure")
            q(st, "RegistrationNumber", (c.get("tax_number") or ref)[:35])
            q(st, "Name", c["name"][:70])
            address(st, "Address", {"street": c.get("address")}, c["country"])
            q(x, "CustomerID", self._id(ref))
            q(x, "AccountID", "COMMISSION_INCOME")
            q(x, "OpeningDebitBalance", "0.00")   # komisyon ödemeden kesilir: müşterinin açık bakiyesi yoktur
            q(x, "ClosingDebitBalance", "0.00")
        q(m, "Suppliers")
        tt = q(m, "TaxTable")
        rates = {(t["type"], t["rate"], t["reason"]) for d in doc["documents"] for t in d["taxes"] if t.get("class") != "EMBEDDED"}
        for ty in sorted({r[0] for r in rates}):
            te = q(tt, "TaxTableEntry")
            q(te, "TaxType", self._tax(ty))
            q(te, "Description", ty)
            for _, rate, reason in sorted(r for r in rates if r[0] == ty):
                td = q(te, "TaxCodeDetails")
                q(td, "TaxCode", self._code(rate, reason))
                q(td, "Description", reason)
                q(td, "TaxPercentage", percent(rate, 2))
                q(td, "BaseRate", "100")
                q(td, "Country", "RO")
        uo = q(q(m, "UOMTable"), "UOMTableEntry")
        q(uo, "UnitOfMeasure", "C62")
        q(uo, "Description", "Unitate")
        for tag in ("AnalysisTypeTable", "MovementTypeTable", "Products", "Owners", "Assets"):
            q(m, tag)

        g = q(root, "GeneralLedgerEntries")
        q(g, "NumberOfEntries", len(doc["entries"]))
        q(g, "TotalDebit", money(sum(ln["debit_local"] for e in doc["entries"] for ln in e["lines"])))
        q(g, "TotalCredit", money(sum(ln["credit_local"] for e in doc["entries"] for ln in e["lines"])))
        if doc["entries"]:
            j = q(g, "Journal")
            q(j, "JournalID", "GL")
            q(j, "Description", "Jurnal general")
            q(j, "Type", "GL")
            for e in doc["entries"]:
                t = q(j, "Transaction")
                for tag, v in (("TransactionID", e["id"]), ("Period", month), ("PeriodYear", year), ("TransactionDate", e["date"]),
                               ("Description", e["description"][:256]), ("SystemEntryDate", e["date"]), ("GLPostingDate", e["date"]),
                               ("CustomerID", "0"), ("SupplierID", "0")):
                    q(t, tag, v)
                for ln in e["lines"]:
                    x = q(t, "TransactionLine")
                    q(x, "RecordID", ln["no"])
                    q(x, "AccountID", ln["account"][:70])
                    q(x, "CustomerID", "0")
                    q(x, "SupplierID", "0")
                    q(x, "Description", e["type"])
                    side = "debit" if ln["debit"] else "credit"
                    amt(x, side.capitalize() + "Amount", ln[side + "_local"], ln[side], ln["currency"])
                    ti = q(x, "TaxInformation")
                    q(ti, "TaxType", "000")
                    q(ti, "TaxCode", "000000")
                    amt(ti, "TaxAmount", 0, 0, cur)

        sd = q(root, "SourceDocuments")
        si = q(sd, "SalesInvoices")
        q(si, "NumberOfEntries", len(doc["documents"]))
        notes = [d for d in doc["documents"] if d["document"] == "CREDIT_NOTE"]
        q(si, "TotalDebit", money(sum(d["local"]["net"] for d in notes)))
        q(si, "TotalCredit", money(sum(d["local"]["net"] for d in doc["documents"] if d["document"] == "INVOICE")))
        for d in doc["documents"]:
            self._invoice(q, amt, address, si, d, s, month, year)
        q(sd, "PurchaseInvoices")
        q(sd, "Payments")
        q(sd, "MovementOfGoods")
        return tostring(root)

    @staticmethod
    def _id(ref):
        return str(ref).replace("-", "")[:35]

    @staticmethod
    def _tax(kind):
        return "300" if kind == "VAT" else "000"

    @staticmethod
    def _code(rate, reason):
        """Bilgi amaçlı kod: oran ve gerekçe. ANAF kod listesiyle eşlemeyi mali müşavir tamamlar."""
        return ("RC" if reason == "REVERSE_CHARGE" else "ST") + percent(rate, 2).replace(".", "")

    def _invoice(self, q, amt, address, parent, d, s, month, year):
        cur, c, note = d["local"]["currency"], d["customer"], d["document"] == "CREDIT_NOTE"
        i = q(parent, "Invoice")
        q(i, "InvoiceNo", d["number"])
        ci = q(i, "CustomerInfo")
        q(ci, "CustomerID", self._id(c["ref"]))
        address(ci, "BillingAddress", {"street": c.get("address")}, c["country"])
        q(i, "AccountID", "COMMISSION_INCOME")
        q(i, "Period", month)
        q(i, "PeriodYear", year)
        q(i, "InvoiceDate", d["issue_date"])
        q(i, "InvoiceType", 381 if note else 380)
        q(i, "SelfBillingIndicator", 0)
        ln = q(i, "InvoiceLine")
        q(ln, "LineNumber", 1)
        q(ln, "AccountID", "COMMISSION_INCOME")
        q(ln, "Quantity", 1)
        q(ln, "InvoiceUOM", "C62")
        q(ln, "UnitPrice", money(d["local"]["net"]))
        q(ln, "TaxPointDate", d["issue_date"])
        if note:
            r = q(q(ln, "References"), "CreditNote")
            q(r, "Reference", d["original"]["number"])
            q(r, "Reason", d["reason"])
        q(ln, "Description", d["lines"][0]["description"][:256])
        amt(ln, "InvoiceLineAmount", d["local"]["net"], d["net"], d["currency"])
        q(ln, "DebitCreditIndicator", "D" if note else "C")
        for t in [t for t in d["taxes"] if t.get("class") != "EMBEDDED"] or [None]:
            ti = q(ln, "TaxInformation")
            q(ti, "TaxType", self._tax(t["type"]) if t else "000")
            q(ti, "TaxCode", self._code(t["rate"], t["reason"]) if t else "000000")
            if t:
                q(ti, "TaxPercentage", percent(t["rate"], 2))
                q(ti, "TaxBase", money(t["base_local"]))
            amt(ti, "TaxAmount", t["amount_local"] if t else 0, t["amount"] if t else 0, d["currency"] if t else cur)
        to = q(i, "InvoiceDocumentTotals")
        q(to, "NetTotal", money(d["local"]["net"]))
        q(to, "GrossTotal", money(d["local"]["net"] + d["local"]["tax"]))

    def check(self, doc):
        for e in doc["entries"]:
            by = {}
            for ln in e["lines"]:
                by[ln["currency"]] = by.get(ln["currency"], 0) + ln["debit"] - ln["credit"]
            if any(by.values()):
                return [f"Yevmiye {e['id']} dengeli değil"]
        return ["Bir belgenin RON kuru yok"] if any(not d.get("local") for d in doc["documents"]) else []
