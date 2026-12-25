"""Canlı kullanım birimleri: banka dosyaları, resmî yaptırım listeleri, merkez bankası kurları, SMTP ve üretim ayarları. Ağ ve veritabanı gerekmez.

Kullanım:  python tests/test_live.py
"""
import datetime as dt
import io
import pathlib
import sys
import xml.etree.ElementTree as ET
from decimal import Decimal

for _s in (sys.stdout, sys.stderr):
    if hasattr(_s, "reconfigure"):
        _s.reconfigure(encoding="utf-8", errors="replace")

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent.parent))
from app import notify  # noqa: E402
from app.config import Settings, settings  # noqa: E402
from app.services import bank_files, fx_central, sanctions, sanctions_lists  # noqa: E402

results = []


def check(name, cond, info=""):
    results.append(bool(cond))
    print(f"  {'OK  ' if cond else 'HATA'}  {name}" + (f"  [{info}]" if info and not cond else ""))


# ---------- Ödeme dosyası (pain.001) ----------
when = dt.datetime(2026, 12, 25, 10, 0, tzinfo=dt.timezone.utc)
iban, company = "TR330006100519786457841326", {"legal_name": "Magfi Teknoloji A.Ş.", "account_no": "TR330006100519786457841326", "bic": "TGBATRIS"}
rows = [{"withdrawal_id": 7, "amount": Decimal("100.5"), "currency_code": "EUR", "exported_at": when, "holder": "Işıl Güneş", "country": "TR", "account_no": iban},
        {"withdrawal_id": 8, "amount": Decimal("20"), "currency_code": "EUR", "exported_at": when, "holder": "João", "country": "BR", "account_no": "123456789"}]
root = ET.fromstring(bank_files.pain001(3, rows, company))
N = {"p": bank_files.NS}
check("pain.001: satır sayısı ve toplam", root.findtext(".//p:GrpHdr/p:NbOfTxs", None, N) == "2" and root.findtext(".//p:GrpHdr/p:CtrlSum", None, N) == "120.50")
tx = root.findall(".//p:CdtTrfTxInf", N)
check("pain.001: tutar, IBAN ve sadeleşmiş ad", tx[0].findtext("p:Amt/p:InstdAmt", None, N) == "100.50" and tx[0].findtext("p:CdtrAcct/p:Id/p:IBAN", None, N) == iban
      and tx[0].findtext("p:Cdtr/p:Nm", None, N) == "Isil Gunes", ET.tostring(tx[0], encoding="unicode"))
check("pain.001: IBAN olmayan hesap Othr ile yazılır", tx[1].findtext("p:CdtrAcct/p:Id/p:Othr/p:Id", None, N) == "123456789")
check("pain.001: IBAN'sız ödeme varsa SEPA denmez", root.find(".//p:SvcLvl", N) is None)
check("pain.001: hepsi IBAN ve EUR ise SEPA", ET.fromstring(bank_files.pain001(3, rows[:1], company)).findtext(".//p:SvcLvl/p:Cd", None, N) == "SEPA")
order = [c.tag.split("}")[1] for c in root.find(".//p:PmtInf", N)]
check("pain.001: öğe sırası şemadaki gibi", order == ["PmtInfId", "PmtMtd", "NbOfTxs", "CtrlSum", "ReqdExctnDt", "Dbtr", "DbtrAcct", "DbtrAgt", "ChrgBr", "CdtTrfTxInf", "CdtTrfTxInf"], order)

# ---------- Ekstre okuma ----------
check("tutar biçimleri", [bank_files.amount(x) for x in ("1.250,50", "1,250.50", "1250,50", 1250.5)] == [Decimal("1250.50")] * 4)
code = "MGF00000042" + f"{98 - 4200 % 97:02d}"
check("açıklamadaki kod bulunur (boşluk ve tire olsa da)", bank_files.topup_code(f"havale {code[:5]} {code[5:9]}-{code[9:]} tesekkurler") == 42, code)
check("denetim hanesi yanlışsa kod sayılmaz", bank_files.topup_code(code[:-1] + str((int(code[-1]) + 1) % 10)) is None and bank_files.topup_code("kod yok") is None)

# ---------- Yaptırım listeleri ----------
UN = b"""<CONSOLIDATED_LIST><INDIVIDUALS><INDIVIDUAL><FIRST_NAME>ERIC</FIRST_NAME><SECOND_NAME>BADEGE</SECOND_NAME><UN_LIST_TYPE>DRC</UN_LIST_TYPE>
<REFERENCE_NUMBER>CDi.001</REFERENCE_NUMBER><INDIVIDUAL_ALIAS><QUALITY>Good</QUALITY><ALIAS_NAME>Erik Badeg</ALIAS_NAME></INDIVIDUAL_ALIAS>
<INDIVIDUAL_ALIAS><QUALITY>Low</QUALITY><ALIAS_NAME>Komutan</ALIAS_NAME></INDIVIDUAL_ALIAS></INDIVIDUAL></INDIVIDUALS>
<ENTITIES><ENTITY><FIRST_NAME>ADF</FIRST_NAME><UN_LIST_TYPE>DRC</UN_LIST_TYPE><REFERENCE_NUMBER>CDe.001</REFERENCE_NUMBER></ENTITY></ENTITIES></CONSOLIDATED_LIST>"""
check("BM listesi: ad, güçlü takma ad, kuruluş; zayıf takma ad alınmaz", list(sanctions_lists.parse_un(io.BytesIO(UN))) == [
    ("CDi.001", "ERIC BADEGE", "DRC", False), ("CDi.001", "Erik Badeg", "DRC", False), ("CDe.001", "ADF", "DRC", True)])
sdn = io.BytesIO(b'36,"AEROCARIBBEAN",-0- ,"CUBA",-0- \r\n99,"DOE, John",individual,"SDGT",-0- \r\n50,"GEMI",vessel,"CUBA",-0- \r\n\x1a')
alt = io.BytesIO(b'99,1,"aka","DOE, Johnny",-0- \r\n50,2,"aka","GEMI 2",-0- \r\n')
check("OFAC listesi: kişi, kuruluş ve takma ad; gemi alınmaz", list(sanctions_lists.parse_ofac(sdn, alt)) == [
    ("36", "AEROCARIBBEAN", "CUBA", True), ("99", "DOE, John", "SDGT", False), ("99", "DOE, Johnny", "SDGT", False)])
EU = "\ufefffileGenerationDate;Entity_LogicalId;Entity_EU_ReferenceNumber;Entity_SubjectType;Entity_Regulation_Programme;NameAlias_WholeName\n" \
     "16/12/2026;13;EU.27.28;P;IRQ;Saddam Hussein\n16/12/2026;13;EU.27.28;P;IRQ;\n16/12/2026;14;;E;UKR;Şirket\n"
check("AB listesi: boş ad atlanır, numara yoksa kayıt no", list(sanctions_lists.parse_eu(io.BytesIO(EU.encode()))) == [
    ("EU.27.28", "Saddam Hussein", "IRQ", False), ("14", "Şirket", "UKR", True)])
check("Kiril ve Arap harfli ad da sözcüklere ayrılır", sanctions.tokens("Иван ИВАНОВ") == {"иван", "иванов"} and len(sanctions.tokens("صدام حسين")) == 2)
try:
    sanctions_lists.store("UN", [("a", "b c", "", False)])
    check("yarım inen liste kaydedilmez", False)
except ValueError:
    check("yarım inen liste kaydedilmez", True)
settings.sanctions_source, settings.sanctions_url = "public", ""
sanctions.db.query = lambda sql, params=None, actor=None: [{"source_code": "UN", "content_hash": "x", "entry_count": 1, "changed_at": when}]
check("listelerin biri eksikse sonuç UNAVAILABLE (temiz sayılmaz)", sanctions.check("Ayşe Yılmaz", "TR")["result"] == "UNAVAILABLE")

# ---------- Merkez bankası kurları ----------
bcb = b'{"value":[{"cotacaoCompra":5.70,"cotacaoVenda":5.71,"dataHoraCotacao":"2026-12-24 10:08:12.3","tipoBoletim":"Abertura"},' \
      b'{"cotacaoCompra":5.6772,"cotacaoVenda":5.6779,"dataHoraCotacao":"2026-12-24 13:08:38.1","tipoBoletim":"Fechamento PTAX"}]}'
r = fx_central.parse_bcb(bcb, "USD")
check("BCB: yalnız kapanış bülteni", [(x[2], x[3]) for x in r] == [("BUY", Decimal("5.6772")), ("SELL", Decimal("5.6779"))], r)
check("BCB: kapanış yoksa kur yok", fx_central.parse_bcb(bcb.replace(b"Fechamento", b"Intermedi"), "USD") == [])
r = fx_central.parse_bnr(b'<DataSet xmlns="https://www.bnr.ro/xsd"><Body><Cube date="2026-12-24"><Rate currency="EUR">5.3490</Rate>'
                         b'<Rate currency="HUF" multiplier="100">1.4618</Rate></Cube></Body></DataSet>')
check("BNR: çarpan uygulanır", [(x[0], x[1], x[3]) for x in r] == [("EUR", "RON", Decimal("5.3490")), ("HUF", "RON", Decimal("0.014618"))], r)
r = fx_central.parse_nbk(b"<rates><date>25.12.2026</date><item><title>AMD</title><description>12.99</description><quant>10</quant></item></rates>")
check("NBK: birim miktarı uygulanır", r[0][:4] == ("AMD", "KZT", "REFERENCE", Decimal("1.299")) and r[0][4].date() == dt.date(2026, 12, 25), r)

# ---------- SMTP ----------
log = []


class FakeSMTP:
    def __init__(self, host, port, timeout=None, context=None):
        log.append((type(self).__name__, port, context is not None))

    def __enter__(self):
        return self

    def __exit__(self, *a):
        return False

    def starttls(self, context=None):
        log.append(("starttls", context.verify_mode.name))

    def login(self, user, password):
        log.append(("login", user))

    def send_message(self, msg):
        log.append(("send", msg["To"]))


class FakeSSL(FakeSMTP):
    pass


notify.smtplib.SMTP, notify.smtplib.SMTP_SSL = FakeSMTP, FakeSSL
settings.smtp_host, settings.smtp_port, settings.smtp_user, settings.smtp_password, settings.smtp_tls = "x", 587, "u", "p", "starttls"
check("SMTP: önce şifreli bağlantı, sonra oturum", notify.send("EMAIL", "a@b", "m") == "SMTP"
      and log == [("FakeSMTP", 587, False), ("starttls", "CERT_REQUIRED"), ("login", "u"), ("send", "a@b")], log)
log.clear()
settings.smtp_tls, settings.smtp_port = "ssl", 465
notify.send("EMAIL", "a@b", "m")
check("SMTP: 465'te baştan şifreli", log[0] == ("FakeSSL", 465, True) and ("login", "u") in log, log)
settings.smtp_host, settings.telegram_bot_token, settings.dev_mode = "", "", False
try:
    notify.send("EMAIL", "a@b", "123456")
    check("üretimde kanal yoksa mesaj gönderildi sayılmaz", False)
except RuntimeError as e:
    check("üretimde kanal yoksa mesaj gönderildi sayılmaz", "123456" not in str(e))

# ---------- Üretim ayarları ----------
s = Settings()
s.dev_mode, s.audit_key, s.data_key, s.app_db_password = False, "a" * 20, "b" * 20, "c" * 20
s.live_mode, s.sanctions_source, s.sanctions_url, s.smtp_host, s.smtp_user, s.smtp_tls, s.telegram_bot_token = True, "public", "", "x", "u", "starttls", ""


def refused(**kw):
    old = {k: getattr(s, k) for k in kw}
    for k, v in kw.items():
        setattr(s, k, v)
    try:
        s.check_production()
        return ""
    except RuntimeError as e:
        return str(e)
    finally:
        for k, v in old.items():
            setattr(s, k, v)


check("doğru üretim ayarı kabul edilir", refused() == "", refused())
for kw, word in (({"live_mode": False}, "LIVE_MODE"), ({"sanctions_source": "test"}, "SANCTIONS_SOURCE"), ({"smtp_host": ""}, "SMTP_HOST"), ({"smtp_tls": ""}, "SMTP_TLS"),
                 ({"db_host": "db.ornek.com", "db_sslmode": "prefer"}, "DB_SSLMODE"), ({"public_url": "http://magfi.ornek.com"}, "PUBLIC_URL"),
                 ({"public_url": "https://magfi.ornek.com", "cookie_secure": False}, "COOKIE_SECURE")):
    check(f"üretimde reddedilir: {word}", word in refused(**kw))

print(f"\n{sum(results)}/{len(results)} kontrol geçti")
sys.exit(0 if all(results) else 1)
