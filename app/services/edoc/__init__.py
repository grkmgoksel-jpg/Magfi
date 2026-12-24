"""E-belge ve beyan eklentileri (FR-41, S8).

Her ülke biçimi bu klasörde ayrı bir dosyadır ve ortak arayüzü (base.Adapter) uygular. Dosyalar kendiliğinden bulunur:
yeni biçim için bir dosya eklemek ve edocument_format tablosuna satırını yazmak yeterlidir; işçi, ekranlar ve çekirdek
şema değişmez. Eklentisi olmayan biçimin belgesi, beyana hazır verisiyle kuyrukta bekler.
"""
import hashlib
import importlib
import json
import pkgutil
from decimal import Decimal

from ... import db
from .base import Adapter

ADAPTERS: dict[str, Adapter] = {}


def register(adapter: Adapter) -> None:
    ADAPTERS[adapter.code] = adapter


for _m in pkgutil.iter_modules(__path__):
    if _m.name != "base" and not _m.name.startswith("_"):
        _mod = importlib.import_module(f"{__name__}.{_m.name}")
        for _cls in vars(_mod).values():
            if isinstance(_cls, type) and issubclass(_cls, Adapter) and _cls.code and _cls.__module__ == _mod.__name__:
                register(_cls())


def loads(text: str) -> dict:
    """Tutarlar Decimal okunur; float yuvarlaması belgeye geçmez."""
    return json.loads(text, parse_float=Decimal)


def document(kind: str, ref: int, format_code: str) -> dict:
    """Belgenin ortak verisi; yükümlülük olmasa da üretilir (beyana hazır veri)."""
    return loads(db.one("""SELECT fn_edocument_data(%s, %s, j.jurisdiction_id)::text AS d
                             FROM edocument_format f JOIN jurisdiction j ON j.iso_country_code = f.country_code AND j.level = 'COUNTRY'
                            WHERE f.format_code = %s""", (kind, ref, format_code))["d"])


def declaration(format_code: str, entity: int, month) -> dict:
    return loads(db.one("SELECT fn_declaration_data(%s, %s, %s)::text AS d", (format_code, entity, month))["d"])


def job(queue_id: int) -> dict:
    """Kuyruktaki kaydın yükü ve belge zinciri (fn_edocument_job)."""
    text = db.one("SELECT fn_edocument_job(%s)::text AS d", (queue_id,))["d"]
    if text is None:
        raise ValueError("Yükün saklama süresi dolmuş")
    return loads(text)


def parameters(format_code: str) -> dict:
    r = db.one("SELECT parameters FROM edocument_format WHERE format_code = %s", (format_code,))
    return r["parameters"] if r else {}


def build(format_code: str, doc: dict) -> tuple[bytes, list[str]]:
    """Belgeyi biçime çevirir; (dosya, sorunlar) döndürür."""
    a = ADAPTERS[format_code]
    missing = a.missing(doc)
    if missing:
        return b"", missing
    out = a.render({**doc, "parameters": parameters(format_code)})
    return out, a.validate(out, doc)


def transmit(adapter: Adapter, doc: dict, payload: bytes) -> str:
    """Dış sisteme gönderim. Gerçek gönderim kapsam dışıdır (rapor 1.2): test yanıtı döner, numarası TEST- ile başlar."""
    return "TEST-" + adapter.test_reference(doc, payload)


def digest(payload: bytes) -> str:
    return hashlib.sha256(payload).hexdigest()
