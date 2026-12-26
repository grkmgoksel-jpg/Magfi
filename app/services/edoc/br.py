"""Brezilya: ulusal standart NFS-e (DPS). İptal ve tutar değişikliği ayrı belgeyle yapılır.

Brezilya'da düzeltme faturası yoktur: tamamı geri alınan hizmette NFS-e iptal edilir (olay e101101), bir kısmı geri alınan
hizmette kalan tutarla yeni DPS, eskisinin yerine geçer (subst). İkisi de önceki NFS-e'nin erişim anahtarını ister.
"""
import datetime as dt
import hashlib

from lxml import etree

from .base import Adapter, el, money, only_digits, percent, tostring

NS = "http://www.sped.fazenda.gov.br/nfse"
VERSION = "1.01"
APP = "Magfi-1.0"


class NfsE(Adapter):
    code, country = "NFS-E", "BR"
    waits_previous = True

    def missing(self, doc):
        out = super().missing(doc)
        if doc["document"] == "CREDIT_NOTE" and len(self._key(doc.get("previous_ref"))) != 50:
            out.append("Önceki NFS-e'nin erişim anahtarı yok")
        return out

    def test_reference(self, doc, payload):
        """Erişim anahtarı 50 rakamdır: belediye (7), ortam (2: test), düzenleyen türü (2: şirket), kalanı belge özetinden."""
        return ("355030822" + str(int(hashlib.sha256(payload).hexdigest(), 16)))[:50]

    @staticmethod
    def _key(ref):
        return only_digits(ref)

    def _dps_id(self, doc):
        number = only_digits(doc["supplier"]["tax_number"])[-14:]
        serie = "00001" if doc["document"] == "INVOICE" else "00002"
        return serie, "DPS" + doc["parameters"]["municipality"] + "2" + number.zfill(14) + serie + str(doc["sequence"]).zfill(15)

    def render(self, doc):
        note = doc["document"] == "CREDIT_NOTE"
        if note and not doc["after"]["net"]:
            return self._cancel(doc)
        part = doc["after"] if note else {"net_local": doc["local"]["net"], "tax_local": doc["local"]["tax"], "taxes": doc["taxes"]}
        city = doc["parameters"]["municipality"]
        root = etree.Element(f"{{{NS}}}DPS", nsmap={None: NS}, versao=VERSION)
        serie, ident = self._dps_id(doc)
        inf = el(root, f"{{{NS}}}infDPS", Id=ident)
        q = lambda parent, tag, text=None: el(parent, f"{{{NS}}}{tag}", text)  # noqa: E731
        q(inf, "tpAmb", 2)   # 2: test ortamı
        q(inf, "dhEmi", self._time(doc))
        q(inf, "verAplic", APP)
        q(inf, "serie", serie)
        q(inf, "nDPS", doc["sequence"])
        q(inf, "dCompet", doc["issue_date"])
        q(inf, "tpEmit", 1)
        q(inf, "finNFSe", 0)
        q(inf, "cLocEmi", city)
        if note:
            s = q(inf, "subst")
            q(s, "chSubstda", self._key(doc["previous_ref"]))
            q(s, "cMotivo", "99")
            q(s, "xMotivo", f"Valor corrigido pelo documento {doc['number']}")
        prest = q(inf, "prest")
        number = only_digits(doc["supplier"]["tax_number"])
        q(prest, *(("CNPJ", number) if doc["supplier"]["country"] == "BR" and len(number) == 14 else ("NIF", doc["supplier"]["tax_number"])))
        reg = q(prest, "regTrib")
        q(reg, "opSimpNac", 1)
        q(reg, "regEspTrib", 0)
        c = doc["customer"]
        toma = q(inf, "toma")
        number = only_digits(c.get("tax_number"))
        if c["country"] == "BR" and len(number) in (11, 14):
            q(toma, "CNPJ" if len(number) == 14 else "CPF", number)
        elif c["country"] != "BR" and c.get("tax_number"):
            q(toma, "NIF", c["tax_number"])
        else:
            q(toma, "cNaoNIF", 0)   # numara bildirilmedi
        q(toma, "xNome", c["name"][:300])
        serv = q(inf, "serv")
        q(q(serv, "locPrest"), "cLocPrestacao", city)
        cs = q(serv, "cServ")
        q(cs, "cTribNac", doc["parameters"]["service_code"])
        q(cs, "xDescServ", doc["lines"][0]["description"])
        val = q(inf, "valores")
        # Brezilya'da vergiler hizmet bedelinin içindedir: bedel = net + vergi
        q(q(val, "vServPrest"), "vServ", money(part["net_local"] + part["tax_local"]))
        trib = q(val, "trib")
        taxes = {t["type"]: t for t in part["taxes"]}
        mun = q(trib, "tribMun")
        q(mun, "tribISSQN", 1)
        q(mun, "tpRetISSQN", 1)
        if "ISS" in taxes:
            q(mun, "pAliq", percent(taxes["ISS"]["rate"], 2))
        # NOT (rapora eklenecek): 01.03.2027'de PIS/COFINS yerine CBS ve IBS gelir; bu alanlar henüz yazılmaz (README, bilinen sınırlar)
        pis, cofins = taxes.get("PIS"), taxes.get("COFINS")
        if pis and cofins:
            pc = q(q(trib, "tribFed"), "piscofins")
            q(pc, "CST", "01")
            q(pc, "vBCPisCofins", money(pis["base_local"]))
            q(pc, "pAliqPis", percent(pis["rate"], 2))
            q(pc, "pAliqCofins", percent(cofins["rate"], 2))
            q(pc, "vPis", money(pis["amount_local"]))
            q(pc, "vCofins", money(cofins["amount_local"]))
        tot = q(q(trib, "totTrib"), "vTotTrib")
        q(tot, "vTotTribFed", money(sum(t["amount_local"] for t in (pis, cofins) if t)))
        q(tot, "vTotTribEst", "0.00")
        q(tot, "vTotTribMun", money(taxes["ISS"]["amount_local"] if "ISS" in taxes else 0))
        return tostring(root)

    @staticmethod
    def _time(doc):
        """Brasília saati (UTC−3)."""
        t = dt.datetime.fromisoformat(doc["issued_at"].replace("Z", "+00:00"))
        return t.astimezone(dt.timezone(dt.timedelta(hours=-3))).isoformat(timespec="seconds")

    def _cancel(self, doc):
        key = self._key(doc["previous_ref"])
        root = etree.Element(f"{{{NS}}}pedRegEvento", nsmap={None: NS}, versao=VERSION)
        inf = el(root, f"{{{NS}}}infPedReg", Id=f"PRE{key}101101")
        q = lambda parent, tag, text=None: el(parent, f"{{{NS}}}{tag}", text)  # noqa: E731
        q(inf, "tpAmb", 2)
        q(inf, "verAplic", APP)
        q(inf, "dhEvento", self._time(doc))
        number = only_digits(doc["supplier"]["tax_number"])
        q(inf, "CNPJAutor", number.zfill(14))
        q(inf, "chNFSe", key)
        e = q(inf, "e101101")
        q(e, "xDesc", "Cancelamento de NFS-e")
        q(e, "cMotivo", 9)
        q(e, "xMotivo", f"Cancelado pelo documento {doc['number']}")
        return tostring(root)
