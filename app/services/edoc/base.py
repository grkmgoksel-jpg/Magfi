"""E-belge eklentilerinin ortak arayüzü."""
import uuid
from decimal import ROUND_HALF_UP, Decimal

from lxml import etree

INVOICE, WITHHOLDING, LEDGER = "INVOICE", "WITHHOLDING", "LEDGER"


class Adapter:
    """Bir otoritenin belge ya da beyan biçimi. Alt sınıf en az `code`, `country` ve `render` tanımlar."""
    code = ""            # edocument_format.format_code
    country = ""         # ISO ülke kodu
    kind = INVOICE
    needs_local = True   # tutarlar ülkenin para birimiyle yazılıyorsa kur gerekir
    waits_previous = False   # düzeltme, önceki belgenin dış referansını ister (ör. NFS-e erişim anahtarı)

    def missing(self, doc: dict) -> list[str]:
        """Belge üretilemeyecekse nedenleri (yeniden denemek düzeltmez → elle inceleme)."""
        if self.kind == INVOICE and self.needs_local and not doc.get("local"):
            return [f"{doc['currency']} için yerel para birimi kuru yok"]
        if self.kind == WITHHOLDING and doc.get("missing_rate"):
            return ["Stopaj satırlarından birinin kuru yok"]
        return []

    def render(self, doc: dict) -> bytes:
        raise NotImplementedError

    def validate(self, payload: bytes, doc: dict) -> list[str]:
        """Üretilen dosyanın denetimi; hata listesi (boşsa geçerli)."""
        try:
            etree.fromstring(payload, etree.XMLParser(no_network=True, resolve_entities=False))
        except etree.XMLSyntaxError as e:
            return [f"XML okunamadı: {e}"]
        return self.check(doc)

    def check(self, doc: dict) -> list[str]:
        if self.kind == INVOICE and Decimal(doc["net"]) + Decimal(doc["tax"]) != Decimal(doc["gross"]):
            return ["Toplamlar tutmuyor (net + vergi ≠ brüt)"]
        return []

    def test_reference(self, doc: dict, payload: bytes) -> str:
        return uuid.uuid4().hex[:10].upper()


def el(parent, tag, text=None, **attrs):
    """Alt öğe; `text` None ise yalnız kapsayıcıdır."""
    e = etree.SubElement(parent, tag, **{k: str(v) for k, v in attrs.items()})
    if text is not None:
        e.text = str(text)
    return e


def stable_uuid(doc: dict) -> str:
    kind = "invoice" if doc["document"] == "INVOICE" else "credit-note"
    return str(uuid.uuid5(uuid.NAMESPACE_URL, f"magfi-{kind}-{doc['id']}"))


def money(v) -> str:
    return f"{Decimal(v).quantize(Decimal('0.01'), ROUND_HALF_UP):f}"


def percent(rate, digits=None) -> str:
    p = Decimal(rate) * 100
    if digits is not None:
        return f"{p.quantize(Decimal(1).scaleb(-digits), ROUND_HALF_UP):f}"
    s = f"{p:.4f}".rstrip("0").rstrip(".")
    return s or "0"


def only_digits(v) -> str:
    return "".join(c for c in str(v or "") if c.isdigit())


def vat(taxes) -> dict | None:
    """KDV satırı (ülkenin tek KDV'si varsa)."""
    return next((t for t in taxes if t["type"] == "VAT"), None)


def tostring(root) -> bytes:
    return etree.tostring(root, xml_declaration=True, encoding="UTF-8", pretty_print=True)
