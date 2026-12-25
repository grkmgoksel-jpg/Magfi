"""E-belge eklentileri ve kuyruk işçisi (FR-41, S8, S13). Veritabanı, sunucu ve ağ gerekmez.

Belgelerin yapısı burada denetlenir; otoritelerin resmî şemaları depoda değildir.
Kullanım:  python tests/test_edoc.py
"""
import copy
import logging
import pathlib
import sys
from decimal import Decimal as D

from lxml import etree

for _s in (sys.stdout, sys.stderr):
    if hasattr(_s, "reconfigure"):
        _s.reconfigure(encoding="utf-8", errors="replace")

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent.parent))
from app import notify  # noqa: E402
from app.services import edoc  # noqa: E402

logging.disable(logging.CRITICAL)
results = []
KEY = "TEST-355030822" + "3" * 41   # kabul edilmiş NFS-e'nin erişim anahtarı


def check(name, cond, info=""):
    results.append(bool(cond))
    print(("  OK  " if cond else "  HATA") + f"  {name}" + ("" if cond else f"  [{info}]"))


def invoice(country, currency, taxes, local, rate="1"):
    """fn_edocument_data'nın döndürdüğü yapı."""
    net, rate = D("1000.00"), D(rate)
    lines = [{"type": t, "rate": D(r), "base": net, "amount": D(a), "reason": reason, "base_local": net * rate,
              "amount_local": (D(a) * rate).quantize(D("0.01"))} for t, r, a, reason in taxes]
    tax = sum((x["amount"] for x in lines), D(0))
    return {"document": "INVOICE", "id": 7, "number": "MGF2026000000007", "sequence": 7, "issue_date": "2026-12-24",
            "issued_at": "2026-12-24T10:00:00Z", "currency": currency, "net": net, "tax": tax, "gross": net + tax, "taxes": lines,
            "lines": [{"no": 1, "description": "Komisyon <Kış & bahar>", "net": net, "tax": tax}],
            "local": {"currency": local, "rate": rate, "net": net * rate, "tax": sum((x["amount_local"] for x in lines), D(0))},
            "supplier": {"name": "Magfi Teknoloji A.Ş.", "tax_number": "6080000000", "country": "TR", "country_name": "Türkiye",
                         "address": {"street": "Cad. 1", "city": "İstanbul", "postal_code": "34000"}},
            "customer": {"ref": "0d5c5a63-5a4b-4d5e-8d11-111111111111", "name": "Müşteri", "status": "B2B", "party_type": "COMPANY",
                         "country": country, "country_name": country, "tax_id_valid": True,
                         "tax_number": "12345678000195" if country == "BR" else "99999909"},
            "chain": {"count": 0, "hash": None}}


def credit_note(doc, part):
    n, part = copy.deepcopy(doc), D(part)
    n.update(document="CREDIT_NOTE", id=9, number="MGI2026000000002", sequence=2, reason="CANCELLATION", previous_ref=KEY,
             previous_status="ACCEPTED", original={"id": 7, "number": doc["number"], "sequence": 7, "issue_date": doc["issue_date"]})
    for k in ("net", "tax", "gross"):
        n[k] = doc[k] * part
    n["after"] = {"net": doc["net"] - n["net"], "tax": doc["tax"] - n["tax"], "net_local": doc["local"]["net"] * (1 - part),
                  "tax_local": doc["local"]["tax"] * (1 - part),
                  "taxes": [{**t, "amount_local": (t["amount_local"] * (1 - part)).quantize(D("0.01"))} for t in doc["taxes"]]}
    return n


edoc.parameters = lambda code: {"municipality": "3550308", "service_code": "170601"} if code == "NFS-E" else {}
DOCS = {"UBL-TR": invoice("TR", "TRY", [("VAT", "0.20", "200", "STANDARD")], "TRY"),
        "NFS-E": invoice("BR", "USD", [("COFINS", "0.076", "76", "STANDARD"), ("ISS", "0.03", "30", "STANDARD"),
                                       ("PIS", "0.0165", "16.5", "STANDARD")], "BRL", "5.4321"),
        "RO-CIUS": invoice("RO", "EUR", [("VAT", "0.21", "210", "STANDARD")], "RON", "5.0912"),
        "ESF": invoice("KZ", "KZT", [("VAT", "0.16", "160", "STANDARD")], "KZT"),
        "FATOORA": invoice("SA", "USD", [("VAT", "0.15", "150", "STANDARD")], "SAR", "3.75")}

# ---------- Eklentiler ----------
check("bütün ülke biçimlerinin eklentisi kendiliğinden bulunur (S8)",
      set(edoc.ADAPTERS) == {"UBL-TR", "TR-MUHTASAR", "NFS-E", "RO-CIUS", "RO-SAFT", "ESF", "FATOORA", "STR-XML", "DAC7-XML"}, list(edoc.ADAPTERS))
for code, d in DOCS.items():
    out, problems = edoc.build(code, copy.deepcopy(d))
    check(f"{code}: fatura üretilir ve denetimden geçer", out and not problems and b"MGF2026000000007" in out or code == "NFS-E" and out and not problems, problems)
    out, problems = edoc.build(code, credit_note(d, "0.2"))
    check(f"{code}: kısmi düzeltme belgesi üretilir (FR-49)", bool(out) and not problems, problems)


def tag(payload):
    return etree.QName(etree.fromstring(payload)).localname


full, part = (edoc.build("NFS-E", credit_note(DOCS["NFS-E"], p))[0] for p in ("1", "0.2"))
check("NFS-e: tam iptal bir iptal olayıdır, kısmi düzeltme yerine geçen DPS'tir", tag(full) == "pedRegEvento" and tag(part) == "DPS", (tag(full), tag(part)))
check("NFS-e: ikisi de önceki belgenin erişim anahtarını taşır", all(KEY[5:].encode() in x for x in (full, part)))
d = credit_note(DOCS["NFS-E"], "1")
d["previous_ref"] = None
check("NFS-e: önceki anahtar yoksa belge üretilmez, neden yazılır", edoc.build("NFS-E", d) == (b"", ["Önceki NFS-e'nin erişim anahtarı yok"]), edoc.build("NFS-E", d)[1])
for code in ("RO-CIUS", "FATOORA"):
    d = copy.deepcopy(DOCS[code])
    d["supplier"]["address"] = {}
    check(f"{code}: adres eksikse neden bildirilir", "adresi eksik" in " ".join(edoc.build(code, d)[1]))
d = copy.deepcopy(DOCS["NFS-E"])
d["local"] = None
check("yerel para birimi kuru yoksa tutar uydurulmaz", edoc.build("NFS-E", d)[0] == b"" and "kuru yok" in edoc.build("NFS-E", d)[1][0])

# Fiyata gömülü vergi (PIS, COFINS) hiçbir ülkenin belgesinde ek vergi olarak yer almaz (FR-25)
for code in ("UBL-TR", "RO-CIUS"):
    d = copy.deepcopy(DOCS[code])
    d["taxes"].insert(0, {"type": "PIS", "class": "EMBEDDED", "rate": D("0.0165"), "base": D("1000"), "amount": D("16.50"), "reason": "STANDARD",
                          "base_local": D("1000"), "amount_local": D("16.50")})
    check(f"{code}: gömülü vergi belgeye yazılmaz", edoc.build(code, d)[0] == edoc.build(code, copy.deepcopy(DOCS[code]))[0], edoc.build(code, d)[1])

# ---------- S13: işçi ----------
QUEUE, LOG = {}, []


def fake_query(sql, params=None, actor=None):
    if "unnest" in sql:
        return [{"queue_id": i, "target_system": q["service"], "document_format": q["format"]} for i, q in sorted(QUEUE.items())
                if q["status"] == "PENDING" and q["format"] in params[0] and q["due"]]
    if "fn_outbox_document" in sql:
        QUEUE[params[0]]["hash"] = params[1]
    elif "fn_outbox_defer" in sql:
        QUEUE[params[0]]["due"] = False
    elif "fn_outbox_result" in sql:
        q = QUEUE[params[0]]
        if "TRUE, %s" in sql:
            q.update(status="ACCEPTED", ref=params[1])
        else:   # veritabanındaki kural: 5 denemede ya da belge hatalıysa elle inceleme
            q["attempts"] += 1
            if q["attempts"] >= 5 or sql.rstrip().endswith("TRUE)"):
                q["status"] = "MANUAL_REVIEW"
    return []


def add(i, code, service, doc):
    QUEUE[i] = {"format": code, "service": service, "status": "PENDING", "attempts": 0, "due": True, "doc": doc}


down, open_circuit = set(), set()
real_transmit = edoc.transmit


def transmit(adapter, doc, payload):
    if adapter.code in down:
        raise ConnectionError("servis yanıt vermiyor")
    return real_transmit(adapter, doc, payload)


notify.db.query = fake_query
notify.db.log_error = lambda *a, **k: LOG.append(a[0])
notify.breaker.allow = lambda s: s not in open_circuit
notify.breaker.record = lambda *a, **k: None
edoc.job = lambda i: copy.deepcopy(QUEUE[i]["doc"])
edoc.transmit = transmit

add(1, "NFS-E", "NFSE", DOCS["NFS-E"])
add(2, "UBL-TR", "GIB_EFATURA", DOCS["UBL-TR"])
add(3, "YENI-BICIM", "YENI-BICIM", {})
add(4, "NFS-E", "NFSE", {**credit_note(DOCS["NFS-E"], "0.2"), "previous_status": "PENDING"})
down.add("NFS-E")
notify.process_outbox()
check("S13: NFS-e kapalıyken kayıt PENDING kalır, deneme sayılır", QUEUE[1]["status"] == "PENDING" and QUEUE[1]["attempts"] == 1, QUEUE[1]["attempts"])
check("S13: bir servisin kapalı olması diğer ülkeyi durdurmaz", QUEUE[2]["status"] == "ACCEPTED" and QUEUE[2]["ref"].startswith("TEST-"), QUEUE[2]["status"])
check("gönderilen dosyanın özeti kaydedilir", len(QUEUE[2].get("hash", "")) == 64)
check("S8: eklentisi olmayan biçim beklemede kalır, deneme harcanmaz", QUEUE[3]["status"] == "PENDING" and QUEUE[3]["attempts"] == 0)
check("düzeltme, özgün belge kabul edilmeden gönderilmez ve deneme harcamaz", QUEUE[4]["status"] == "PENDING" and QUEUE[4]["attempts"] == 0, QUEUE[4]["attempts"])
open_circuit.add("NFSE")
notify.process_outbox()
check("NFR-10: devre açıkken deneme harcanmaz", QUEUE[1]["attempts"] == 1, QUEUE[1]["attempts"])
open_circuit.clear()
for _ in range(4):
    notify.process_outbox()
check("S13: beşinci başarısız denemede elle incelemeye düşer", QUEUE[1]["status"] == "MANUAL_REVIEW" and QUEUE[1]["attempts"] == 5, QUEUE[1]["attempts"])
check("her başarısız gönderim hata günlüğüne yazılır", LOG.count("MGX01") == 5, LOG)
down.clear()
add(5, "NFS-E", "NFSE", DOCS["NFS-E"])
notify.process_outbox()
check("S13: servis dönünce kayıt kabul edilir", QUEUE[5]["status"] == "ACCEPTED" and QUEUE[5]["ref"].startswith("TEST-"), QUEUE[5]["status"])
bad = copy.deepcopy(DOCS["UBL-TR"])
bad["gross"] += 1
add(6, "UBL-TR", "GIB_EFATURA", bad)
notify.process_outbox()
check("hatalı belge gönderilmez, doğrudan elle incelemeye düşer", QUEUE[6]["status"] == "MANUAL_REVIEW" and QUEUE[6]["attempts"] == 1 and "MGI01" in LOG, QUEUE[6]["status"])

print(f"\n{sum(results)}/{len(results)} kontrol geçti")
sys.exit(0 if all(results) else 1)
