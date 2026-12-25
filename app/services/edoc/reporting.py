"""Kuruma bildirimler (FR-60, FR-42): şüpheli işlem bildirimi (STR) ve DAC7 satıcı bildirimi.

Şüpheli işlem bildirimi her ülkenin mali istihbarat birimine o birimin kendi portalından verilir; buradaki dosya, portalın
istediği alanları (kişi, işlemler, gerekçe) tek XML'de taşır. DAC7 dosyası OECD DPI şemasının öğe adlarını kullanır.
"""
import hashlib

from lxml import etree

from .base import Adapter, el, money, tostring

DPI = "urn:oecd:ties:dpi:v1"


class SuspiciousReport(Adapter):
    code, country, kind = "STR-XML", "TR", "STR"

    def missing(self, doc):
        return [] if doc.get("case") and doc.get("account") else ["Vaka ya da hesap bilgisi eksik"]

    def render(self, doc):
        c, a, rule = doc["case"], doc["account"], doc["rule"]
        root = etree.Element("SuspiciousTransactionReport", version="1", country=doc["country"])
        el(root, "ReportReference", f"MAGFI-STR-{c['id']}")
        el(root, "OpenedAt", c["opened_at"])
        el(root, "ReportedAt", doc["review"]["reviewed_at"])
        r = el(root, "Rule", code=rule["code"])
        r.text = rule.get("description") or ""
        s = el(root, "Subject", id=a["id"], type=a["party_type"])
        for tag, key in (("Name", "name"), ("TaxNumber", "tax_number"), ("Country", "country"), ("Role", "role"), ("KycStatus", "kyc_status")):
            if a.get(key):
                el(s, tag, a[key])
        if c.get("ip"):
            el(s, "IpAddress", c["ip"])
        box = el(root, "Transactions")
        for x in doc["transactions"]:
            t = el(box, "Transaction", type=x["type"], id=x["id"])
            el(t, "At", x["at"])
            el(t, "Amount", money(x["amount"]), currency=x["currency"])
            el(t, "Status", x["status"])
            for tag, key in (("BankAccount", "bank_account"), ("PaymentMethod", "payment_method"), ("Reference", "psp_reference"),
                             ("CardCountry", "card_country"), ("IpAddress", "ip"), ("ToAccount", "to_account")):
                if x.get(key):
                    el(t, tag, x[key])
        totals = el(root, "Totals")
        for x in doc["totals"]:
            el(totals, "Total", money(x["amount"]), type=x["type"], currency=x["currency"], count=x["count"])
        el(root, "Grounds", doc["review"]["result"])
        return tostring(root)

    def check(self, doc):
        got = {}
        for x in doc["transactions"]:
            got[x["type"], x["currency"]] = got.get((x["type"], x["currency"]), 0) + x["amount"]
        return [] if got == {(x["type"], x["currency"]): x["amount"] for x in doc["totals"]} else ["İşlemlerin toplamı bildirim toplamına eşit değil"]


class Dac7(Adapter):
    code, country, kind = "DAC7-XML", "RO", "DAC7"

    def missing(self, doc):
        a = (doc.get("amounts") or [{}])[0]
        out = [text for key, text in (("seller_name", "Satıcının adı eksik"), ("address", "Satıcının adresi eksik"), ("iban", "Satıcının banka hesabı eksik")) if not a.get(key)]
        key, text = ("birth_date", "Satıcının doğum tarihi eksik") if a.get("party_type") == "INDIVIDUAL" else ("registration_no", "Satıcının sicil numarası eksik")
        return out + ([] if a.get(key) else [text])

    def render(self, doc):
        a, person = doc["amounts"][0], doc["amounts"][0]["party_type"] == "INDIVIDUAL"
        q = lambda name: f"{{{DPI}}}{name}"   # noqa: E731
        root = etree.Element(q("DPI_OECD"), nsmap={"dpi": DPI}, version="1.0")
        spec = el(root, q("MessageSpec"))
        ref = f"MAGFI-DAC7-{doc['reporting_year']}-{doc['seller']}"
        el(spec, q("MessageType"), "DPI")
        el(spec, q("MessageRefId"), ref)
        el(spec, q("ReportingPeriod"), f"{doc['reporting_year']}-12-31")
        seller = el(el(root, q("DPIBody")), q("ReportableSeller"))
        who = el(el(seller, q("Identity")), q("IndividualSeller" if person else "EntitySeller"))
        s = el(who, q("Standard" if person else "EntSellerId"))
        el(s, q("ResCountryCode"), a["tax_residence"])
        if a.get("tax_number"):
            el(s, q("TIN"), a["tax_number"], issuedBy=a["tax_residence"])
        if not person:
            el(s, q("IN"), a["registration_no"], INType="BRN")
        el(s, q("Name"), a["seller_name"])
        ad = el(s, q("Address"))
        el(ad, q("CountryCode"), a["address_country"])
        el(ad, q("AddressFree"), a["address"])
        if person:
            el(el(s, q("BirthInfo")), q("BirthDate"), a["birth_date"])
        el(el(who, q("FinancialIdentifier")), q("Identifier"), a["iban"], AccNumberType="IBAN")
        services = el(el(seller, q("RelevantActivities")), q("PersonalServices"))
        for x in doc["amounts"]:   # her para birimi ayrı
            for tag, field, amount in (("Consideration", "consideration", True), ("NumberOfActivities", "activities", False)):
                box = el(services, q(tag))
                for n in range(1, 5):
                    v = x[f"q{n}_{field}"]
                    el(box, q(f"{'Cons' if amount else 'Numb'}Q{n}"), money(v) if amount else v, **({"currCode": x["currency_code"]} if amount else {}))
            el(services, q("Fees"), money(x["fees"]), currCode=x["currency_code"])
            el(services, q("Taxes"), money(x["taxes_withheld"]), currCode=x["currency_code"])
        ds = el(seller, q("DocSpec"))
        el(ds, q("DocTypeIndic"), "OECD1")
        el(ds, q("DocRefId"), f"{ref}-{hashlib.sha256(repr(sorted(map(str, doc['amounts']))).encode()).hexdigest()[:8]}")
        return tostring(root)

    def check(self, doc):
        return [f"{x['currency_code']}: çeyreklerin toplamı yıllık kazanca eşit değil" for x in doc["amounts"]
                if sum(x[f"q{n}_consideration"] for n in range(1, 5)) != x["total_consideration"]]
