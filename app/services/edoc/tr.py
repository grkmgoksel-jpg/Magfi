"""Türkiye: e-Fatura / e-Arşiv Fatura (UBL-TR) ve muhtasar beyanına hazır stopaj verisi."""
from lxml import etree

from .. import efatura
from .base import WITHHOLDING, Adapter, el, money, percent, tostring


class UblTr(Adapter):
    code, country = "UBL-TR", "TR"
    needs_local = False   # belge kendi para birimiyle düzenlenir

    def render(self, doc):
        return efatura.render(doc)

    def validate(self, payload, doc):
        return efatura.validate(payload)


class Muhtasar(Adapter):
    """Aylık stopaj: her alıcı ve kural için matrah ile kesinti. Sütunlar beyannamenin ödemeler bölümüne karşılık gelir."""
    code, country, kind = "TR-MUHTASAR", "TR", WITHHOLDING

    def render(self, doc):
        root = etree.Element("StopajBeyani", surum="1")
        el(root, "VergiKimlikNo", doc["supplier"]["tax_number"])
        el(root, "Unvan", doc["supplier"]["name"])
        el(root, "Donem", doc["period"])
        el(root, "ParaBirimi", doc["currency"])
        lines = el(root, "Odemeler")
        for n, x in enumerate(doc["lines"], 1):
            o = el(lines, "Odeme", sira=n)
            el(o, "AliciNo", x.get("tax_number") or x["ref"], tur="VKN_TCKN" if x.get("tax_number") else "MAGFI_REF")
            el(o, "AliciAdi", x["name"])
            el(o, "AliciTuru", "GERCEK_KISI" if x["party_type"] == "INDIVIDUAL" else "TUZEL_KISI")
            el(o, "VergiKurali", x["rule"])
            el(o, "GayrisafiTutar", money(x["base"]))
            el(o, "Oran", percent(x["rate"]))
            el(o, "KesilenVergi", money(x["amount"]))
        t = el(root, "Toplam")
        el(t, "GayrisafiTutar", money(doc["base"]))
        el(t, "KesilenVergi", money(doc["amount"]))
        return tostring(root)

    def check(self, doc):
        return [] if sum(x["amount"] for x in doc["lines"]) == doc["amount"] else ["Satırların toplamı beyan toplamına eşit değil"]
