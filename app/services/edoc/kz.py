"""Kazakistan: IS ESF elektronik faturası. Düzeltme, özgün faturaya bağlı eksi tutarlı ek faturadır (ADDITIONAL_INVOICE)."""
import datetime as dt

from lxml import etree

from .base import Adapter, el, money, percent, tostring, vat

NS = {"a": "abstractInvoice.esf", "v2": "v2.esf"}


def _date(iso):
    return dt.date.fromisoformat(iso).strftime("%d.%m.%Y")


class Esf(Adapter):
    code, country = "ESF", "KZ"

    def render(self, doc):
        note = doc["document"] == "CREDIT_NOTE"
        sign = -1 if note else 1
        s, c, cur = doc["supplier"], doc["customer"], doc["currency"]
        r = etree.Element("{v2.esf}invoice", nsmap=NS)
        el(r, "date", _date(doc["issue_date"]))
        el(r, "invoiceType", "ADDITIONAL_INVOICE" if note else "ORDINARY_INVOICE")
        el(r, "num", doc["number"])
        el(r, "operatorFullname", s["name"])
        if note:
            rel = el(r, "relatedInvoice")
            el(rel, "date", _date(doc["original"]["issue_date"]))
            el(rel, "num", doc["original"]["number"])
            if doc.get("previous_ref"):
                el(rel, "registrationNumber", doc["previous_ref"])
        el(r, "turnoverDate", _date(doc["issue_date"]))
        cu = el(el(r, "customers"), "customer")
        if c.get("address"):
            el(cu, "address", c["address"])
        el(cu, "countryCode", c["country"])
        el(cu, "name", c["name"])
        if c.get("tax_number"):
            el(cu, "tin", c["tax_number"])
        p = el(r, "productSet")
        el(p, "currencyCode", cur)
        if cur != doc["local"]["currency"]:
            el(p, "currencyRate", doc["local"]["rate"])
        t, products = vat(doc["taxes"]), el(p, "products")
        for ln in doc["lines"]:
            x = el(products, "product")
            el(x, "description", ln["description"])
            el(x, "ndsAmount", money(sign * ln["tax"]))
            if t:
                el(x, "ndsRate", percent(t["rate"]))
            el(x, "priceWithTax", money(sign * (ln["net"] + ln["tax"])))
            el(x, "priceWithoutTax", money(sign * ln["net"]))
            el(x, "quantity", 1)
            el(x, "truOriginCode", 6)   # 6: hizmet
            el(x, "turnoverSize", money(sign * ln["net"]))
        el(p, "totalExciseAmount", "0.00")
        el(p, "totalNdsAmount", money(sign * doc["tax"]))
        el(p, "totalPriceWithTax", money(sign * doc["gross"]))
        el(p, "totalPriceWithoutTax", money(sign * doc["net"]))
        el(p, "totalTurnoverSize", money(sign * doc["net"]))
        se = el(el(r, "sellers"), "seller")
        ad = s["address"]
        if ad.get("street"):
            el(se, "address", ", ".join(v for v in (ad.get("city"), ad["street"]) if v))
        el(se, "name", s["name"])
        el(se, "tin", s["tax_number"])
        return tostring(r)
