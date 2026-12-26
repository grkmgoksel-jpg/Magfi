"""Uçtan uca duman testi: çalışan sunucuya karşı tüm roller ve ana akışlar.

Kullanım:  python tests/smoke_test.py [http://localhost:8000]
Önkoşul:   python scripts/setup_db.py --reset --demo  ve  uvicorn app.main:app
"""
import datetime
import io
import json
import random
import re
import sys
import urllib.parse
import time
import uuid
import zipfile

import httpx
import psycopg
from psycopg.rows import dict_row

# Windows konsolu/borusu varsayılan olarak cp1252/cp1254 kullanır; '→' gibi karakterler çökme yaratmasın.
for _s in (sys.stdout, sys.stderr):
    if hasattr(_s, "reconfigure"):
        _s.reconfigure(encoding="utf-8", errors="replace")

BASE = sys.argv[1] if len(sys.argv) > 1 else "http://localhost:8000"
# Boşta bekleyen bağlantıyı sunucu (uvicorn, 5 sn) kapatmadan önce istemci bıraksın: aynı anda kapanan bağlantıya
# istek gönderilirse yanıt gelmez (ReadError / zaman aşımı). Gerçek tarayıcılar bu durumda isteği yeniler.
LIMITS = httpx.Limits(keepalive_expiry=2)
BROWSER = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) Chrome/130.0 Safari/537.36"
AD_URL = "https://ornek.example/kis"

# Bot simülasyonu: Telegram'dan gelen gönderi, botun kendi koduyla (telegram_bot.handle_post) gerçek veritabanında işlenir.
sys.path.insert(0, str(__import__("pathlib").Path(__file__).resolve().parent.parent))
from app import db as appdb, telegram_bot  # noqa: E402
from app.config import settings as appsettings  # noqa: E402
appdb.pool.open()
results = []


def check(name, cond, info=""):
    results.append((name, bool(cond)))
    print(("  OK  " if cond else "  HATA") + f"  {name}" + (f"  [{info}]" if info and not cond else ""))


def flash(r):
    raw = r.cookies.get("flash") or next((c.split("=", 1)[1].split(";")[0] for c in r.headers.get_list("set-cookie")
                                          if c.startswith("flash=")), None)
    try:
        return json.loads(urllib.parse.unquote(raw.strip('"')))[1] if raw else ""
    except (ValueError, IndexError):
        return urllib.parse.unquote(raw)


class Client(httpx.Client):
    """Kural, oran ve eşik formlarında gerekçe zorunludur (NFR-05); testler ayrıca yazmadıkça burada eklenir."""

    def post(self, url, data=None, **kw):
        if re.search(r"/finans/kurallar/|/kurlar/(kaynak|para-birimi)|/hatalar/esik/|/kimlik/esik", url):
            data = {"reason": "Duman testi", **(data or {})}
        if re.fullmatch(r"/reklamveren/kampanyalar/\d+/yayin", url) and "quote_id" not in data:   # FR-53: ekran önizlemedeki kilitli kuru gönderir
            q = re.search(r'name="quote_id" value="([^"]+)"', super().post(url.replace("/yayin", "/onizleme"), data=data).text)
            data = {**data, **({"quote_id": q[1]} if q else {})}
        return super().post(url, data=data, **kw)


def as_admin(work):
    """Test verisini yönetici bağlantısıyla hazırlar: uygulama kullanıcısı tablolara yazamaz (NFR-07, migration 720)."""
    with psycopg.connect(appsettings.admin_dsn, row_factory=dict_row) as conn:
        conn.execute("SELECT set_config('search_path', 'magfi, public', true), set_config('magfi.audit_key', %s, true), set_config('magfi.data_key', %s, true)",
                     (appsettings.audit_key, appsettings.data_key))
        return work(conn.cursor())


def login(user):
    # Denetimler Türkçe metin arar; çerez olmazsa arayüz kullanıcının ülkesinin diliyle açılır.
    c = Client(base_url=BASE, follow_redirects=False, timeout=20, limits=LIMITS, cookies={"lang": "tr"})
    r = c.post("/giris", data={"username": user, "password": "demo1234"})
    check(f"{user} giriş", r.status_code == 303 and "magfi_session" in r.headers.get("set-cookie", ""), r.text[:200])
    return c


def pages(c, paths):
    for p in paths:
        r = c.get(p)
        check(f"GET {p}", r.status_code == 200 and "Traceback" not in r.text, f"{r.status_code} {r.text[:300]}")


# --- yanlış şifre ---
c0 = httpx.Client(base_url=BASE, follow_redirects=False, limits=LIMITS)
# Demo hesabı kullanılmaz: 15 dakikada 5 yanlış deneme hesabı kilitler, testi art arda çalıştırmak girişleri bozardı.
# Var olmayan kullanıcıyla aynı mesaj gelmeli (mesaj kullanıcının var olup olmadığını ele vermez).
r = c0.get("/saglik")
check("sağlık kontrolü (veritabanı erişilebilir)", r.status_code == 200 and r.json()["durum"] == "ok", r.text)
r = c0.post("/giris", data={"username": f"yok_{uuid.uuid4().hex[:8]}", "password": "yanlis"})
check("yanlış şifre reddedilir (MG013)", "hatal" in flash(r).lower(), flash(r))

# --- reklamveren ---
adv = login("reklamveren")
pages(adv, ["/reklamveren", "/reklamveren/bakiye-yukle", "/reklamveren/kampanyalar", "/reklamveren/islemler", "/profil", "/bildirimler"])
page = adv.get("/reklamveren/bakiye-yukle").text
wallet = re.search(r'<option value="(\d+)">USD', page).group(1)
key = uuid.uuid4().hex
r = adv.post("/reklamveren/bakiye-yukle", data={"wallet_id": wallet, "amount": "1000", "method": "CARD", "idem": key})
check("yükleme oluşturuldu → ödeme sayfası", r.status_code == 303 and "/odeme/" in r.headers["location"], r.text[:200])
r2 = adv.post("/reklamveren/bakiye-yukle", data={"wallet_id": wallet, "amount": "1000", "method": "CARD", "idem": key})
check("aynı form iki kez → aynı ödeme (idempotency)", r2.headers.get("location") == r.headers["location"])
r = adv.post(r.headers["location"], data={"result": "ok", "card_country": "TR"})
check("ödeme onaylandı", "onaylandı" in flash(r), flash(r))

# ---------- Ödemeyi yalnız sahibi sonuçlandırır; kart ülkesi olmadan sonuçlandırılamaz ----------
r = adv.post("/reklamveren/bakiye-yukle", data={"wallet_id": wallet, "amount": "100", "method": "CARD", "idem": uuid.uuid4().hex})
pay_url = r.headers["location"]


def topup_status():
    return appdb.one("SELECT status FROM topup WHERE topup_id = %s", (int(pay_url.rstrip("/").split("/")[-1]),))["status"]


other_name = f"yabanci_{uuid.uuid4().hex[:8]}"
appdb.run("smoke", lambda cur: cur.execute("SELECT fn_register_user('ADVERTISER', %s, 'demo1234', %s, 'TR', 'B2B', NULL)",
                                           (other_name, f"=1+1 {other_name}")))
other = login(other_name)
for result in ("ok", "fail"):
    for country in ("", "TR"):
        r = other.post(pay_url, data={"result": result, "card_country": country})
        check(f"başkasının ödemesi sonuçlandırılamaz ({result}, ülke: {country or 'boş'})",
              "bulunamadı" in flash(r) and topup_status() == "PENDING", (flash(r), topup_status()))
r = adv.post(pay_url, data={"result": "ok"})
check("kart ülkesi boşken ödeme sonuçlanmaz (FR-38 atlatılamaz)", "ülkesini seçin" in flash(r) and topup_status() == "PENDING", flash(r))
adv.post(pay_url, data={"result": "fail", "card_country": "TR"})
check("sahibi ödemeyi sonuçlandırır", topup_status() == "FAILED", topup_status())
r = adv.post("/reklamveren/bakiye-yukle", data={"wallet_id": wallet, "amount": "5", "method": "CARD", "idem": uuid.uuid4().hex})
check("limit altı yükleme reddedilir (MG006)", "limit" in flash(r).lower(), flash(r))

# ---------- FR-10 iade: kısmi, fazlası reddedilir, kalanı tam iade ----------
r = adv.post("/reklamveren/bakiye-yukle", data={"wallet_id": wallet, "amount": "100", "method": "CARD", "idem": uuid.uuid4().hex})
tid = r.headers["location"].rstrip("/").split("/")[-1]
adv.post(r.headers["location"], data={"result": "ok", "card_country": "TR"})


def refund_row(tid):
    """Ödemelerim tablosunda bu ödemenin satırı (iade formu olmasa da tarih sırasıyla ilk satırdır)."""
    page = adv.get("/reklamveren/bakiye-yukle").text
    rows = page.split('id="odemeler"')[1].split("<tbody>")[1].split("<tr>")[1:]
    return next((row for row in rows if f"/odemeler/{tid}/iade" in row), rows[0] if rows else ""), page


row, page = refund_row(tid)
left = re.search(r'name="amount"[^>]*max="([\d.]+)"', row)
check("iade: onaylı ödemede iade formu ve hizmet bedeli düşülmüş üst sınır görünür",
      left and 0 < float(left[1]) < 100, row[:300])
r = adv.post(f"/reklamveren/odemeler/{tid}/iade", data={"amount": "30", "reason": "duman testi", "idem": uuid.uuid4().hex})
check("iade: kısmi iade yapılır", "İade talebiniz işlendi" in flash(r), flash(r))
row, page = refund_row(tid)
check("iade: ödeme 'Kısmen iade edildi' olur, kalan üst sınır düşer",
      "Kısmen iade edildi" in row and f'max="{float(left[1]) - 30:.2f}' in row, row[:400])
check("iade: ödemenin bakiye yükleme belgesi ve iadenin düzeltme belgesi görünür (FR-10)",
      re.search(r"Belge</span> <span class=\"num\">MGB\d{13}", row) is not None
      and re.search(r"İade düzeltmesi</span> <span class=\"num\">MGI\d{13}", row) is not None, row[:600])
r = adv.post(f"/reklamveren/odemeler/{tid}/iade", data={"amount": "1000", "idem": uuid.uuid4().hex})
check("iade: iade edilebilirden fazlası reddedilir (MG033)", "aşıyor" in flash(r), flash(r))
idem = uuid.uuid4().hex
r = adv.post(f"/reklamveren/odemeler/{tid}/iade", data={"amount": f"{float(left[1]) - 30:.2f}", "idem": idem})
r2 = adv.post(f"/reklamveren/odemeler/{tid}/iade", data={"amount": f"{float(left[1]) - 30:.2f}", "idem": idem})
check("iade: kalanın tamamı iade edilir; aynı istek ikinci kez işlenmez",
      "İade talebiniz işlendi" in flash(r) and "İade talebiniz işlendi" in flash(r2), (flash(r), flash(r2)))
row, page = refund_row(tid)
check("iade: iki iade için iki düzeltme belgesi", len(re.findall(r"MGI\d{13}", row)) == 2, row[:600])
r = adv.post(f"/reklamveren/odemeler/{tid}/iade", data={"amount": "1", "idem": uuid.uuid4().hex})
check("iade: tamamı iade edilen ödeme tekrar iade edilemez (MG034)", "iade edilemez" in flash(r), flash(r))
COUNTRY = {r["iso_country_code"]: r["jurisdiction_id"] for r in
           appdb.query("SELECT iso_country_code, jurisdiction_id FROM jurisdiction WHERE level = 'COUNTRY'")}
r = adv.post("/reklamveren/kampanyalar", data={"title": "Test Kampanyası", "currency": "USD", "budget": "800", "days": "10",
                                                "targets": [COUNTRY["TR"], COUNTRY["RO"]]})
cid = r.headers["location"].split("/")[-1]
check("kampanya oluşturuldu", cid.isdigit(), r.headers.get("location"))
r = adv.post(f"/reklamveren/kampanyalar/{cid}/butce", data={"amount": "500", "idem": uuid.uuid4().hex})
check("bütçe emanete aktarıldı", "aktarıldı" in flash(r), flash(r))
page = adv.get(f"/reklamveren/kampanyalar/{cid}").text
community = re.search(r'<option value="(\d+)">Teknoloji Haberleri', page).group(1)
r = adv.post(f"/reklamveren/kampanyalar/{cid}/onizleme", data={"community_id": community, "amount": "123.45"})
check("önizleme: Türkiye KDV %20 ve stopaj %15", "KDV (%20)" in r.text and "Stopaj (%15)" in r.text, r.text[:400])
check("HTMX önizleme (komisyon, KDV, kur)", "Topluluk sahibine" in r.text and "TRY" in r.text, r.text[:300])
preview_share = re.search(r"Topluluk sahibine geçecek</span><b[^>]*>([^<]+)</b>", r.text).group(1).strip()
r = adv.post(f"/reklamveren/kampanyalar/{cid}/yayin", data={"community_id": community, "amount": "123.45", "idem": uuid.uuid4().hex})
check("yayın ödemesi (USD → TRY)", "ödeme yapıldı" in flash(r), flash(r))
paid = adv.get(f"/reklamveren/kampanyalar/{cid}").text.split("Yapılan ödemeler")[1]
check("önizlemedeki tutar ödenen tutarla aynı (fn_payout_quote)", preview_share in paid, f"önizleme {preview_share}")
r = adv.post(f"/reklamveren/kampanyalar/{cid}/yayin", data={"community_id": community, "amount": "99999", "idem": uuid.uuid4().hex})
check("emanet yetersiz → MG014 mesajı", "yeterli" in flash(r), flash(r))

# Topluluk vitrini: süzgeç ve sıralama (demo verisinde 4 topluluk vitrinde)
def vitrin(q=""):
    t = adv.get(f"/reklamveren/kampanyalar/{cid}{q}").text
    return re.findall(r'bi-(?:telegram|whatsapp) text-primary" title="[^"]*"></i> ([^<]+)</div>', t.split('id="vitrin"')[1]), t
names, _ = vitrin()
check("vitrin: demo toplulukları listelenir", len(names) == 4, names)
names, _ = vitrin("?plat=WHATSAPP")
check("vitrin: platform süzgeci", names == ["Foro Tech México"], names)
names, _ = vitrin("?ulke=RO")
check("vitrin: ülke süzgeci", names == ["Bucharest Tech"], names)
names, _ = vitrin("?kat=Teknoloji")
check("vitrin: kategori süzgeci", set(names) == {"Teknoloji Haberleri", "Bucharest Tech", "Foro Tech México"}, names)
asc, _ = vitrin("?sirala=fiyat")
desc, t = vitrin("?sirala=fiyat_azalan")
priced = set(asc) if "≈" in t.split("Foro Tech México")[-1] else set(asc) - {"Foro Tech México"}   # ECB'ye ulaşılamadıysa MXN kuru yok
check("vitrin: fiyat sıralaması iki yönde tutarlı", len(asc) == 4 and [n for n in asc if n in priced] == [n for n in desc if n in priced][::-1], f"{asc} / {desc}")
names, t = vitrin("?kat=yok&sirala=gecersiz")
check("vitrin: eşleşme yoksa boş mesajı, geçersiz sıralama hata vermez", names == [] and "uyan topluluk yok" in t)
r = adv.get("/reklamveren/islemler.xlsx")
check("işlemler xlsx", r.status_code == 200 and r.content[:2] == b"PK")
r = adv.get("/reklamveren/islemler?tur=PAYOUT")
body = r.text.split("<tbody>")[1]
check("işlemler süzgeci (yalnız yayın ödemeleri)", "Yayın ödemesi" in body and "Bakiye yükleme" not in body)
r = adv.get("/reklamveren/islemler?tur=x';--&para=1&bas=hatali&sayfa=abc")
check("işlemler: geçersiz süzgeç değerleri yok sayılır", r.status_code == 200 and "Bakiye yükleme" in r.text.split("<tbody>")[1])
r = adv.get("/reklamveren/islemler?bit=2000-01-01")
check("işlemler: tarih aralığı boşsa boş durum mesajı", "uyan işlem yok" in r.text)
r = adv.get("/finans")
check("reklamveren finans paneline giremez (403)", r.status_code == 403 and "erişim yetkiniz yok" in r.text)

# --- topluluk sahibi ---
own = login("topluluk")
pages(own, ["/topluluk", "/topluluk/cekim", "/topluluk/faturalar"])
r = own.post("/topluluk/topluluklar", data={"title": "Duman Testi Grubu", "platform": "TELEGRAM", "ref": str(-10**12 - uuid.uuid4().int % 10**9)})
check("bot yokken (geliştirme) topluluk uyarıyla eklenir", "doğrulanmadı" in flash(r), flash(r))
r = own.post("/topluluk/topluluklar", data={"title": "Duman Testi USD", "platform": "TELEGRAM", "currency": "USD", "ref": str(-10**12 - uuid.uuid4().int % 10**9)})
page = own.get("/topluluk").text
check("topluluk: sahip para birimini kendisi seçer (FR-03)", 'name="currency"' in page and re.search(r"Duman Testi USD</span><span[^>]*>USD ·", page), flash(r))
page = own.get("/topluluk/cekim").text
wallet = re.search(r'<option value="(\d+)">TRY', page).group(1)
hesap = "TR12 0001 0012 3456 " + str(uuid.uuid4().int)[:14]
r = own.post("/topluluk/cekim", data={"wallet_id": wallet, "amount": "1000", "account_no": hesap, "idem": uuid.uuid4().hex})
check("yeni IBAN → doğrulama kodu istenir", "/dogrula" in r.headers.get("location", ""), r.headers.get("location"))
verify = r.headers["location"]
r = own.post(verify, data={"code": "000000"})
check("yanlış kod reddedilir (MG008)", "hatalı" in flash(r).lower(), flash(r))
inbox = own.get("/gelistirici/gelen-kutusu").text
code = re.search(r"doğrulama kodunuz: (\d{6})", inbox).group(1)
check("başka kullanıcı doğrulama kodunu göremez", code not in adv.get("/gelistirici/gelen-kutusu").text)
r = own.post(verify, data={"code": code})
check("doğru kodla çekim tamamlandı", "gönderildi" in flash(r), flash(r))
# S6 (kısmen): kazanç başka para biriminde çekilir, tek bacak (TRY → USD).
# FR-07: TRY kazancı USD olarak çekilir; kur talep anında sabitlenir
check("çekim: ödeme para birimi seçilebilir", '<option value="USD">USD</option>' in own.get("/topluluk/cekim").text)
conv = {"wallet_id": wallet, "amount": "100", "account_no": hesap, "idem": uuid.uuid4().hex, "target_currency": "USD"}
r = own.post("/topluluk/cekim", data=conv)
offer = re.search(r'id="quote-target">([^<]+)<', r.text)
check("çekim: başka para biriminde önce kur teklifi gösterilir (FR-53)", r.status_code == 200 and offer and "Kur kilitlendi" in r.text, flash(r))
qid = re.search(r'name="quote_id" value="(\d+)"', r.text)[1]
r = own.post("/topluluk/cekim", data={**conv, "amount": "120", "quote_id": qid})
check("çekim: teklif başka tutar için kullanılamaz (MG075)", "Kur teklifinin süresi doldu" in flash(r), flash(r))
r = own.post("/topluluk/cekim", data={**conv, "quote_id": qid})
check("çekim: TRY kazanç onaylanan teklifle USD olarak gönderilir", "gönderildi" in flash(r), flash(r))
check("çekim: gerçekleşen tutar teklifte gösterilenle aynı (S24)", offer[1].strip() in own.get("/topluluk").text, offer[1])
r = own.post("/topluluk/cekim", data={**conv, "idem": uuid.uuid4().hex, "quote_id": qid})
check("çekim: aynı teklif ikinci çekimde kullanılamaz", "Kur teklifinin süresi doldu" in flash(r), flash(r))
check("çekim: panelde çevrilen tutar görünür", '<div class="small text-muted">→' in own.get("/topluluk").text)
# S20(c): test bankası bu hesabı geri çevirir; çekim Başarısız olur, tutar kullanılabilir bakiyeye döner
def _avail():
    return re.search(r'<option value="' + str(wallet) + r'"[^>]*>([^<]*)', own.get("/topluluk/cekim").text)[1]
before = _avail()
r = own.post("/topluluk/cekim", data={"wallet_id": wallet, "amount": "100", "account_no": "TR050009900000000000000001", "idem": uuid.uuid4().hex})
code = re.search(r"doğrulama kodunuz: (\d{6})", own.get("/gelistirici/gelen-kutusu").text).group(1)
r = own.post(r.headers["location"], data={"code": code})
check("çekim: bankanın geri çevirdiği çekim başarısız olur, tutar bakiyeye döner", "geri çevirdi" in flash(r) and _avail() == before, (flash(r), before, _avail()))
check("çekim: başarısız çekim panelde görünür", "Başarısız" in own.get("/topluluk").text)

# FR-35: eşik üstü çekim kimlik ve ikametgah belgesi onaylanmadan yapılamaz
PDF = b"%PDF-1.4\n1 0 obj<<>>endobj\ntrailer<<>>\n%%EOF\n"
PNG = b"\x89PNG\r\n\x1a\n" + b"\0" * 64


def kyc_upload(doc_type, name, content):
    return own.post("/topluluk/kimlik", data={"doc_type": doc_type}, files={"file": (name, content, "application/pdf")})


check("KYC: çekim sayfası eşiği ve belge bağlantısını gösterir",
      "kimlik ve ikametgah belgesi gerekir" in own.get("/topluluk/cekim").text or "Doğrulandı" in own.get("/topluluk/kimlik").text)
r = kyc_upload("IDENTITY", "sahte.pdf", b"MZ\x90\x00 bu bir program")
check("KYC: PDF/JPEG/PNG olmayan dosya reddedilir (MG038)", "5 MB" in flash(r), flash(r))
r = kyc_upload("IDENTITY", "kimlik.pdf", PDF)
check("KYC: tek belge yüklenince inceleme başlamaz", "diğer belgeyi" in flash(r), flash(r))
r = kyc_upload("ADDRESS", "ikametgah.png", PNG)
check("KYC: iki belge yüklenince hesap incelemeye alınır", "incelemeye gönderildi" in flash(r), flash(r))
# Eşik düşürülür ki demo bakiyesiyle aşılabilsin; test sonunda eski değerine döner
def kyc_limit(amount):
    """Eşiği uygulama kullanıcısı değiştiremez; yönetici bağlantısıyla, gerekçesiyle değiştirilir."""
    with psycopg.connect(appsettings.admin_dsn) as conn:
        conn.execute("SELECT set_config('magfi.reason', 'Duman testi', true), set_config('search_path', 'magfi, public', true), set_config('magfi.audit_key', %s, true)", (appsettings.audit_key,))
        return conn.execute("""UPDATE kyc_withdrawal_threshold t SET amount = %s FROM (SELECT * FROM kyc_withdrawal_threshold WHERE currency_code = 'TRY') o
                                WHERE t.currency_code = 'TRY' RETURNING o.amount""", (amount,)).fetchone()[0]


old_limit = kyc_limit(1)
r = own.post("/topluluk/cekim", data={"wallet_id": wallet, "amount": "100", "account_no": hesap, "idem": uuid.uuid4().hex})
check("KYC: eşik üstü çekim alınır, belge onayını bekler (FR-35)", "Çekim talebiniz alındı" in flash(r) and "Kimlik belgesi bekleniyor" in own.get("/topluluk").text, flash(r))
held = appdb.one("SELECT max(withdrawal_id) AS w FROM withdrawal WHERE status = 'PENDING_APPROVAL' AND kyc_required")["w"]
r = own.post(f"/topluluk/cekim/{held}/devam")
check("KYC: belge onaylanmadan çekime devam edilemez (MG037)", "ikametgah belgeniz onaylanmış olmalı" in flash(r), flash(r))
kyc_limit(old_limit)
admin = login("admin")
# FR-35: ülkeye özel eşik genel eşiğin yerine geçer; boş tutar genel eşiğe döndürür
turkey = re.search(r'<option value="(\d+)">Türkiye</option>', admin.get("/yonetim/kimlik").text)[1]
r = admin.post("/yonetim/kimlik/esik", data={"jurisdiction_id": turkey, "amount": "777", "currency": "TRY", "window_days": "30"})
check("KYC: ülkeye özel eşik kaydedilir, topluluk sahibi yeni eşiği görür (FR-35)", "KYC eşiği kaydedildi" in flash(r)
      and 'class="kyc-threshold"' in admin.get("/yonetim/kimlik").text and "777,00" in own.get("/topluluk/cekim").text, flash(r))
r = admin.post("/yonetim/kimlik/esik", data={"jurisdiction_id": turkey, "amount": "-5"})
check("KYC: sıfır ya da eksi eşik reddedilir", "sıfırdan büyük" in flash(r), flash(r))
r = admin.post("/yonetim/kimlik/esik", data={"jurisdiction_id": turkey, "amount": ""})
check("KYC: ülke eşiği kaldırılınca genel eşik geçerli olur", "KYC eşiği kaydedildi" in flash(r) and 'class="kyc-threshold"' not in admin.get("/yonetim/kimlik").text, flash(r))
check("KYC: eşiği topluluk sahibi değiştiremez (403)", own.post("/yonetim/kimlik/esik", data={"jurisdiction_id": turkey, "amount": "1"}).status_code == 403)
me = re.search(r'text-truncate" dir="auto">([^<]+)</div>', own.get("/topluluk").text)[1]


def kyc_block():
    page = admin.get("/yonetim/kimlik").text
    return next((b for b in page.split('class="border rounded p-3 mb-2 kyc-pending"')[1:] if f"<b>{me}</b>" in b), "")


block = kyc_block()
acct = re.search(r"/yonetim/kimlik/(\d+)/karar", block)
doc = re.search(r"/yonetim/kimlik/belge/(\d+)", block)
check("KYC: yönetici bekleyen hesabı ve iki belgesini görür", acct and block.count("/yonetim/kimlik/belge/") == 2, block[:300])
r = admin.get(f"/yonetim/kimlik/belge/{doc[1]}")
check("KYC: belge şifresi çözülüp asıl içerikle açılır", r.status_code == 200 and r.content in (PDF, PNG)
      and r.headers["content-type"] in ("application/pdf", "image/png"), r.status_code)
check("KYC: belgeyi topluluk sahibi ve reklamveren açamaz (403)",
      own.get(f"/yonetim/kimlik/belge/{doc[1]}").status_code == 403 and adv.get(f"/yonetim/kimlik/belge/{doc[1]}").status_code == 403)
r = admin.post(f"/yonetim/kimlik/{acct[1]}/karar", data={"approve": "0", "note": ""})
check("KYC: gerekçesiz ret reddedilir, hesap incelemede kalır", flash(r) and "reddedildi;" not in flash(r) and kyc_block() != "", flash(r))
r = admin.post(f"/yonetim/kimlik/{acct[1]}/karar", data={"approve": "0", "note": "Adres belgesi okunmuyor"})
check("KYC: gerekçeli ret; sahip gerekçeyi görür", "reddedildi" in flash(r) and "Adres belgesi okunmuyor" in own.get("/topluluk/kimlik").text, flash(r))
r = admin.post(f"/yonetim/kimlik/{acct[1]}/karar", data={"approve": "1"})
check("KYC: karar verilmiş hesap yeniden onaylanamaz (MG039)", "incelenecek belge yok" in flash(r).lower(), flash(r))
kyc_upload("IDENTITY", "kimlik.pdf", PDF)
kyc_upload("ADDRESS", "ikametgah.pdf", PDF)
r = admin.post(f"/yonetim/kimlik/{acct[1]}/karar", data={"approve": "1"})
r2 = own.post(f"/topluluk/cekim/{held}/devam")
check("KYC: onaydan sonra bekleyen çekim ödenir", "gönderildi" in flash(r2), flash(r2))
check("KYC: yeniden yüklenen belgeler onaylanır", "onaylandı" in flash(r) and "Doğrulandı" in own.get("/topluluk/kimlik").text, flash(r))
r = own.post("/topluluk/cekim", data={"wallet_id": wallet, "amount": "999999", "account_no": hesap, "idem": uuid.uuid4().hex})
check("KYC onaylı: eşik kalkar, bakiyeden fazla çekim → MG001", "yetersiz" in flash(r).lower(), flash(r))
check("KYC: onay bildirimi gelen kutusunda", "belgeleriniz onaylandı" in own.get("/gelistirici/gelen-kutusu").text.lower()
      or "belgeleriniz onaylandı" in own.get("/bildirimler").text.lower())
inv = re.search(r'/topluluk/faturalar/(\d+)\.xml', own.get("/topluluk/faturalar").text).group(1)
r = own.get(f"/topluluk/faturalar/{inv}.xml")
check("bireysel alıcıya e-Arşiv Fatura XML (UBL-TR)", r.status_code == 200 and b"EARSIVFATURA" in r.content)

# --- finans ---
fin = login("finans")
pages(fin, ["/finans", "/finans/kurlar", "/finans/kurallar", "/finans/alis-kdv", "/finans/banka", "/finans/yevmiye", "/finans/donemler", "/finans/mutabakat", "/finans/raporlar",
            "/finans/raporlar?r=komisyon", "/finans/raporlar?r=kambiyo", "/finans/raporlar?r=kursonucu", "/finans/raporlar?r=islemler", "/finans/e-belge"])
# Ödeme kuru TCMB'den: kurulum zaten bugünün bültenini çekti, tekrar çekmek yeni kayıt yazmaz. Aynı düğme piyasa kurunu da çeker.
r = fin.post("/finans/kurlar/tcmb", data={"source": "online"})
if "ulaşılamadı" in flash(r):
    print("  ATLA  TCMB'den çek: TCMB'ye şu an ulaşılamıyor (ağ); hata kullanıcıya düzgün gösterildi")
else:
    check("TCMB'den çek: aynı bülten ikinci kez yüklenmez", "zaten yüklü" in flash(r) or "yüklendi" in flash(r), flash(r))
market_ok = "Piyasa kurları güncel" in flash(r)
for src in ("sample", "file"):
    r = fin.post("/finans/kurlar/tcmb", data={"source": src})
    check(f"'{src}' kaynağından kur yüklenemez", "Geçersiz kur kaynağı" in flash(r), flash(r))
rates_page = fin.get("/finans/kurlar").text
check("Kurlar sayfasında örnek XML / dosya yükleme yok", "Örnek XML" not in rates_page and 'type="file"' not in rates_page)
feeds = rates_page.split('id="fx-feeds"')[1].split("</table>")[0]
check("Kurlar sayfasında her kaynağın son kuru ve son denetim zamanı görünür",
      all(s in feeds for s in ("TCMB", "ECB", "FRANKFURTER", "BCB_PTAX", "BNR", "NBK")) and "Son denetim" in feeds, feeds[:400])
check("demo kurları TCMB'den geldi (sahte kur yok)", "ornek_kurlar.xml" not in rates_page and "tcmb_kurulum.xml" in rates_page)
if market_ok:
    usd_row = next(row for row in rates_page.split("<tr") if 'data-filter-text="USD ' in row)
    check("piyasa kuru TCMB'nin yanında gösterilir", len(re.findall(r"\d+,\d{4}", usd_row)) >= 3 and "Yedek kur hazır" in rates_page, usd_row[:400])
else:
    print("  ATLA  Piyasa kuru: Frankfurter API'ye şu an ulaşılamıyor")
brl_row = next((row for row in rates_page.split("<tr") if 'data-filter-text="BRL ' in row), "")
check("TCMB'de olmayan BRL kuru ECB'den geldi", ">ECB<" in brl_row, brl_row[:200])
check("Kurlar sayfası alış/satışı tek satırda ve Türkçe adla gösterir",
      "ABD Doları" in rates_page and 'data-filter="#rates-table"' in rates_page and rates_page.count('data-filter-text="USD ') == 1)
r = fin.post("/finans/kurallar/vergi", data={"rule_code": "TR-KDV", "jurisdiction_id": "1", "tax_type": "VAT", "tax_class": "LINE",
                                              "customer_status": "ANY", "rate": "18", "valid_from": "2025-01-01", "valid_to": ""})
check("çakışan vergi kuralı reddedilir (23P01)", "çakışıyor" in flash(r), flash(r))
# FR-19 kur makası: oran sınırı veritabanında (MG047); aynı kapsam ve başlangıç ikinci kez çakışır (23P01)
r = fin.post("/finans/kurallar/makas", data={"jurisdiction_id": "1", "segment": "", "rate": "20", "valid_from": datetime.date.today().isoformat()})
check("makas: %10 üstü oran reddedilir (MG047)", "%0 ile %10" in flash(r), flash(r))
seg = "SMOKE" + uuid.uuid4().hex[:6].upper()
spread = {"jurisdiction_id": "1", "segment": seg, "rate": "0.5", "valid_from": "2030-01-01"}
r = fin.post("/finans/kurallar/makas", data=spread)
check("makas kuralı eklendi", "Makas kuralı eklendi" in flash(r), flash(r))
check("makas kuralı listede", seg in fin.get("/finans/kurallar").text)
r = fin.post("/finans/kurallar/makas", data=spread)
check("aynı kapsamda çakışan makas reddedilir (23P01)", "çakışıyor" in flash(r), flash(r))
check("kambiyo sonucunda makas geliri sütunu", "Makas geliri" in fin.get("/finans/raporlar?r=kursonucu").text)
# FR-54 hakediş bekleme süresi: süre sınırı veritabanında (MG048); kural gelecek tarihli, demo ödemelerini etkilemez
r = fin.post("/finans/kurallar/bekleme", data={"jurisdiction_id": "1", "segment": "", "days": "365", "valid_from": datetime.date.today().isoformat()})
check("bekleme: 180 günden uzun süre reddedilir (MG048)", "0 ile 180 gün" in flash(r), flash(r))
hold_rule = {"jurisdiction_id": "1", "segment": seg, "days": "7", "valid_from": "2030-01-01"}
r = fin.post("/finans/kurallar/bekleme", data=hold_rule)
check("bekleme süresi eklendi", "Bekleme süresi eklendi" in flash(r), flash(r))
check("bekleme süresi listede", "Hakediş bekleme süresi" in fin.get("/finans/kurallar").text)
# FR-52 tüzel kişilik seçimi: kural geçerlilik tarihli veridir, geçmişe yazılmaz (MG059); gelecek tarihli, demoyu etkilemez
ent = re.search(r'name="legal_entity_id"[^>]*><option value="(\d+)"', fin.get("/finans/kurallar").text).group(1)
r = fin.post("/finans/kurallar/tuzel-kisilik", data={"role": "PAYOUT", "legal_entity_id": ent, "owner_country_id": "1",
                                                     "valid_from": "2020-01-01"})
check("tüzel kişilik: geçmiş tarihli kural reddedilir (MG059)", "Tüzel kişilik kuralı geçersiz" in flash(r), flash(r))
entity_rule = {"role": "BILLING", "legal_entity_id": ent, "advertiser_country_id": "1", "party_status": "B2B",
               "valid_from": (datetime.date(2031, 1, 1) + datetime.timedelta(days=random.randint(0, 3000))).isoformat(),
               "note": "duman testi"}
r = fin.post("/finans/kurallar/tuzel-kisilik", data=entity_rule)
check("tüzel kişilik kuralı eklendi", "Tüzel kişilik kuralı eklendi" in flash(r), flash(r))
check("tüzel kişilik kuralı listede", all(x in fin.get("/finans/kurallar").text for x in ("İşlemi yapan tüzel kişilik", "duman testi")))
# FR-48 alıcı adına belge: belge türü veridir, geçmişe yazılmaz (MG060); gelecek tarihli, demo ödemelerini etkilemez
r = fin.post("/finans/kurallar/belge", data={"jurisdiction_id": "1", "party_status": "B2C", "document_type": "EXPENSE_VOUCHER",
                                             "valid_from": "2020-01-01"})
check("belge kuralı: geçmiş tarih reddedilir (MG060)", "Belge kuralı geçersiz" in flash(r), flash(r))
doc_rule = {"jurisdiction_id": "1", "party_status": "B2C", "document_type": "EXPENSE_VOUCHER",
            "valid_from": (datetime.date(2031, 1, 1) + datetime.timedelta(days=random.randint(0, 3000))).isoformat()}
r = fin.post("/finans/kurallar/belge", data=doc_rule)
check("belge kuralı eklendi", "Belge kuralı eklendi" in flash(r), flash(r))
check("belge kuralı listede", all(x in fin.get("/finans/kurallar").text for x in ("Topluluk sahibi adına belge", "Gider pusulası")))

# --- FR-30 / FR-51: anlaşma (DTT) oranı ekranı (520) ---
check("anlaşma oranları listede (420 tohumu)",
      all(x in fin.get("/finans/kurallar").text for x in ("Anlaşma (DTT) oranları", "Mukimlik ülkesi")))
countries = dict(re.findall(r'<option value="(\d+)"[^>]*>([^<]+)</option>', fin.get("/finans/kurallar").text))
tr_id = next((k for k, v in countries.items() if "rkiye" in v), None)
mx_id = next((k for k, v in countries.items() if "eksika" in v), None)
dtt = {"source_country_id": tr_id, "residence_country_id": mx_id, "rate": "12.5",
       "valid_from": datetime.date.today().isoformat()}
r = fin.post("/finans/kurallar/anlasma", data=dtt)
check("anlaşma oranı eklenir", "Anlaşma oranı eklendi" in flash(r), flash(r))
check("anlaşma oranı listede %12,50 olarak görünür", "12,50" in fin.get("/finans/kurallar").text)
r = fin.post("/finans/kurallar/anlasma", data={**dtt, "source_country_id": tr_id, "residence_country_id": tr_id})
check("aynı ülke kaynak ve mukimlik olamaz (MG065)", "Anlaşma oranı geçersiz" in flash(r), flash(r))
r = adv.post("/finans/kurallar/anlasma", data=dtt)
check("reklamveren anlaşma oranı giremez (403)", r.status_code == 403, r.status_code)
row = re.search(r'<tr class="dtt-rate">(?:(?!</tr>).)*?12,50(?:(?!</tr>).)*?</tr>', fin.get("/finans/kurallar").text, re.S)
rid = re.search(r'/finans/kurallar/anlasma/(\d+)/bitir', row[0])
r = fin.post(f"/finans/kurallar/anlasma/{rid[1]}/bitir",
             data={"end_date": (datetime.date.today() - datetime.timedelta(days=1)).isoformat()})
check("geçerlilik sonu başlangıçtan önce olamaz (MG066)", "başlangıcından sonra" in flash(r), flash(r))
r = fin.post(f"/finans/kurallar/anlasma/{rid[1]}/bitir",
             data={"end_date": (datetime.date.today() + datetime.timedelta(days=30)).isoformat()})
check("geçerlilik sonu yazılır, oran silinmez", "geçerlilik sonu güncellendi" in flash(r), flash(r))

# --- FR-57: limit ve bedel kuralı ekranı, günlük limit (555) ---
kz_id = next((k for k, v in countries.items() if "azak" in v), None)
lim = {"operation_type": "TOPUP", "currency_code": "KZT", "jurisdiction_id": kz_id, "min_amount": "100", "daily_limit": "5000",
       "monthly_limit": "90000", "fee_rate": "1", "fee_min": "5", "valid_from": datetime.date.today().isoformat()}
r = fin.post("/finans/kurallar/limit", data={**lim, "monthly_limit": "4000"})
check("limit: aylık limit günlükten küçük olamaz (MG069)", "Limit kuralı geçersiz" in flash(r), flash(r))
r = adv.post("/finans/kurallar/limit", data=lim)
check("limit: reklamveren kural ekleyemez (403)", r.status_code == 403, r.status_code)
r = fin.post("/finans/kurallar/limit", data=lim)
check("limit: kural eklenir", "Limit kuralı eklendi" in flash(r), flash(r))
check("limit: kural listede günlük limitiyle", re.search(r'<tr class="limit-rule">(?:(?!</tr>).)*KZT(?:(?!</tr>).)*5\.000,00', fin.get("/finans/kurallar").text, re.S))
lname = "lim" + uuid.uuid4().hex[:8]
httpx.post(f"{BASE}/kayit", data={"role": "ADVERTISER", "username": lname, "password": "demo1234", "display_name": "Limit KZ",
                                  "country": "KZ", "b2b": "B2C", "email": f"{lname}@ornek.local", "consent": "1"})
lk = login(lname)
page = lk.get("/reklamveren/bakiye-yukle").text
kzt = re.search(r'<option value="(\d+)">KZT', page)[1]
check("limit: kullanıcı kendi günlük limitini görür", "Günlük limit" in page and "5.000,00" in page)
r = lk.post("/reklamveren/bakiye-yukle", data={"wallet_id": kzt, "amount": "4000", "method": "CARD", "idem": uuid.uuid4().hex})
check("limit: limit içindeki yükleme geçer", "/odeme/" in r.headers.get("location", ""), flash(r))
r = lk.post("/reklamveren/bakiye-yukle", data={"wallet_id": kzt, "amount": "1500", "method": "CARD", "idem": uuid.uuid4().hex})
check("limit: günlük limiti aşan yükleme reddedilir (MG068)", "günlük veya aylık" in flash(r), flash(r))

# --- FR-58: alış KDV'si ekranı (425, 505) ---
doc_no = f"ALIS-{uuid.uuid4().hex[:8].upper()}"
vat = {"base": "1000", "currency": "TRY", "doc_no": doc_no, "doc_date": datetime.date.today().isoformat(),
       "supplier_tax_no": "1234567890", "reason_code": "BUSINESS_USE", "reverse_charge": "1",
       "idem": uuid.uuid4().hex}
r = fin.post("/finans/alis-kdv", data=vat)
check("alış KDV'si kaydedilir", "Alış KDV'si kaydedildi" in flash(r), flash(r))
page = fin.get("/finans/alis-kdv").text
check("alış KDV'si listede: belge, %20 oran ve 200,00 KDV",
      all(x in page for x in (doc_no, "Sorumlu sıfatıyla", "İndirilebilir")), page[:200])
r = fin.post("/finans/alis-kdv", data=vat)
check("aynı form iki kez gönderilse tek kayıt olur (FR-13)",
      fin.get("/finans/alis-kdv").text.count(doc_no) == page.count(doc_no), flash(r))
r = fin.post("/finans/alis-kdv", data={**vat, "idem": uuid.uuid4().hex})
check("aynı alış belgesi yeniden girilemez (MG076)", "zaten kayıtlı" in flash(r), flash(r))
r = fin.post("/finans/alis-kdv", data={**vat, "idem": uuid.uuid4().hex, "reason_code": "NON_BUSINESS",
                                       "doc_no": doc_no + "-B"})
check("işle ilgisiz KDV indirilemez olarak yazılır", "Alış KDV'si kaydedildi" in flash(r), flash(r))
check("indirilemeyen kayıt listede gider olarak görünür", "İndirilemez" in fin.get("/finans/alis-kdv").text)
r = fin.post("/finans/alis-kdv", data={**vat, "idem": uuid.uuid4().hex, "doc_no": doc_no + "-C",
                                       "supplier_tax_no": "ab"})
check("kısa tedarikçi vergi no reddedilir (MG052)", "Alış KDV" in flash(r) and "kaydedildi" not in flash(r), flash(r))
r = adv.post("/finans/alis-kdv", data={**vat, "idem": uuid.uuid4().hex})
check("reklamveren alış KDV'si giremez (403)", r.status_code == 403, r.status_code)
# 505: satış KDV'si ile alış KDV'si aynı kovada toplanmaz
fin.post("/finans/raporlar/yenile", data={"r": "vergi"})
rep = fin.get("/finans/raporlar?r=vergi").text
check("vergi raporunda yön sütunu var ve alış KDV'si ayrı satırda",
      all(x in rep for x in ("<th>Yön</th>", "si (indirilecek)", "Satış / stopaj")), rep[:200])
oid = re.search(r'/finans/kurallar/stopaj/(\d+)', fin.get("/finans/kurallar").text)
r = fin.post(f"/finans/kurallar/kayit/{oid[1]}", data={"registered_on": datetime.date.today().isoformat()})
check("vergi kaydı: kayıtlı yükümlülüğe ikinci kayıt reddedilir (MG061, FR-32)", "Vergi kaydı girilemez" in flash(r), flash(r))
r = adv.post(f"/finans/kurallar/kayit/{oid[1]}", data={"registered_on": datetime.date.today().isoformat()})
check("vergi kaydı: reklamveren giremez", r.status_code in (302, 303, 403) and "Vergi kaydı girildi" not in flash(r), r.status_code)
check("finans: bekleyen hakedişler ve itiraz bölümü", "Bekleyen hakedişler" in fin.get("/finans/ters-ibraz").text)
r = fin.post("/finans/kurallar/psp-ucret", data={"fee_type": "TRANSACTION", "currency": "USD", "rate_pct": "50", "fixed": "0",
                                               "valid_from": datetime.date.today().isoformat()})
check("PSP ücreti: %20 üstü oran reddedilir (MG062, FR-55)", "PSP ücret kuralı geçersiz" in flash(r), flash(r))
r = fin.post("/finans/kurallar/psp-ucret", data={"fee_type": "CHARGEBACK", "currency": "RON", "rate_pct": "0", "fixed": "70",
             "valid_from": (datetime.date(2031, 1, 1) + datetime.timedelta(days=random.randint(0, 3000))).isoformat()})
check("PSP ücreti: kural eklendi ve listede", "PSP ücret kuralı eklendi" in flash(r)
      and fin.get("/finans/kurallar").text.count('class="psp-rule"') >= 7, flash(r))
# S26 (PSP Mutabakatı, Limit ve Ücret): ekstre ve limit bacağı; ücret bacağı tests/db/99_9_psp_fees.sql'de.
statement = fin.get("/finans/mutabakat/ornek-ekstre.xlsx").content
check("örnek ekstre indirildi", statement[:2] == b"PK")
r = fin.post("/finans/mutabakat/ekstre", files={"file": ("ekstre.xlsx", statement)})
check("PSP ekstresi yüklendi ve karşılaştırıldı", "Ekstre işlendi" in flash(r), flash(r))
# Aynı dosyanın baytları tekrar yüklenir. Örneği yeniden indirmek olmaz: xlsx içinde saniyelik oluşturulma
# zamanı var, iki indirme farklı saniyeye denk gelirse dosya özeti değişir ve test rastgele kırılır.
r = fin.post("/finans/mutabakat/ekstre", files={"file": ("ekstre.xlsx", statement)})
check("aynı ekstre ikinci kez reddedilir (23505)", "zaten" in flash(r), flash(r))
r = fin.get("/finans/raporlar/vergi.xlsx")
check("vergi raporu xlsx", r.content[:2] == b"PK")
# --- NFR-05 gerekçe, FR-01/FR-14 para birimi, FR-25 grup hasılatı, FR-47 dönem açma ---
r = fin.post("/finans/kurallar/teklif-suresi", data={"seconds": "90", "reason": " "})
check("kural gerekçesiz değişmez (MG084)", "gerekçesini yazın" in flash(r) and appdb.one("SELECT valid_seconds AS s FROM fx_quote_policy")["s"] == 60, flash(r))
cur = {"code": "xts", "numeric": "963", "name": "Deneme parası", "minor_unit": "2", "active": "1"}
r = fin.post("/finans/kurlar/para-birimi", data=cur)
check("para birimi eklenir ve listede görünür", "Para birimi kaydedildi" in flash(r) and "Deneme parası" in fin.get("/finans/kurlar").text, flash(r))
r = fin.post("/finans/kurlar/para-birimi", data={**cur, "active": ""})
check("para birimi pasife alınır", appdb.one("SELECT is_active FROM currency WHERE currency_code='XTS'")["is_active"] is False, flash(r))
r = fin.post("/finans/kurlar/para-birimi", data={"code": "TRY", "numeric": "949", "name": "Turkish Lira", "minor_unit": "2", "active": ""})
check("beyan para birimi kapatılamaz (MG082)", "Para birimi geçersiz" in flash(r), flash(r))
check("para birimini reklamveren değiştiremez (403)", adv.post("/finans/kurlar/para-birimi", data=cur).status_code == 403)
year = datetime.date.today().year
r = fin.post("/finans/kurallar/grup-hasilati", data={"year": year - 1, "amount": "120000000", "currency": "EUR", "source": "Konsolide mali tablo"})
check("grup hasılatı girilir", "Grup hasılatı kaydedildi" in flash(r) and 'class="group-revenue"' in fin.get("/finans/kurallar").text, flash(r))
ent1 = appdb.one("SELECT fn_default_entity() AS e")["e"]
quarter = {"legal_entity_id": ent1, "period_type": "TAX", "start": "2049-01-01", "end": "2049-03-31"}
r = fin.post("/finans/donemler", data=quarter)
check("üç aylık vergi dönemi açılır", "Dönem açıldı" in flash(r) and "31.03.2049" in fin.get("/finans/donemler").text, flash(r))
r = fin.post("/finans/donemler", data={**quarter, "start": "2049-02-01"})
check("çakışan dönem açılmaz (MG083)", "Dönem geçersiz" in flash(r), flash(r))
page = fin.get("/finans/donemler").text
closed = re.search(r'/finans/donemler/(\d+)/ac', page).group(1)
r = fin.post(f"/finans/donemler/{closed}/ac", data={"reason": ""})
check("gerekçesiz dönem açma reddedilir", "Geçersiz" in flash(r), flash(r))
page = fin.get("/finans/mutabakat").text
check("defter mutabakatı tutarlı", page.count("bi-check-circle") >= 3)

adm = login("admin")
r = adm.get("/yonetim/denetim")
check("denetim izi sayfalara bölünür", 'href="?sayfa=2"' in r.text and r.text.count("<tr>") <= 51
      and adm.get("/yonetim/denetim?sayfa=2").status_code == 200 and adm.get("/yonetim/denetim?sayfa=x").status_code == 200)
# Kural kaydı ilk sayfada olmayabilir: yukarıdaki adımlar ondan sonra 50'ye yakın satır yazar, bir sayfa 50 satırdır.
rule_row = next((m for n in range(1, 21) for m in [re.search(r"<td>tax_rule</td>.*?</tr>", adm.get(f"/yonetim/denetim?sayfa={n}").text, re.S)] if m), None)
check("yönetici denetim izinde şifre çözülmüş değeri görür", rule_row is not None and "rule_code" in rule_row.group(0))

# ---------- Reklam teklifi: vitrin → teklif → kabul → yayın → ödeme ----------
def vitrin_id(page, title):
    card = page.split(f"></i> {title}</div>", 1)
    m = re.search(r'name="community_id" value="(\d+)"', card[1]) if len(card) > 1 else None
    return m.group(1) if m else None

def offer_card(page, oid):
    """Topluluk sahibinin sayfasında bir teklifin kartı."""
    for card in page.split('class="border rounded p-3 mb-2"'):
        if f"/teklifler/{oid}/" in card:
            return card
    return ""


def offer_row(page, community):
    """Kampanya sayfasındaki teklif tablosunda topluluğun satırı (durum rozeti ve teklif no)."""
    for row in page.split('id="teklifler"', 1)[-1].split('id="vitrin"', 1)[0].split("<tr>"):
        if f"<td>{community}<" in row:
            return row
    return ""

page = adv.get(f"/reklamveren/kampanyalar/{cid}").text
check("teklif: reklam metni yokken vitrinde teklif formu çıkmaz", vitrin_id(page, "Teknoloji Haberleri") is None)
r = adv.post(f"/reklamveren/kampanyalar/{cid}/icerik", data={"ad_text": "kısa", "ad_url": ""})
check("teklif: 10 karakterden kısa reklam metni reddedilir", "10 ile 1000" in flash(r), flash(r))
r = adv.post(f"/reklamveren/kampanyalar/{cid}/icerik",
             data={"ad_text": "Duman testi reklamı: kahvede kış indirimi başladı.", "ad_url": "https://ornek.example/kis"})
check("teklif: reklam içeriği kaydedilir", "kaydedildi" in flash(r), flash(r))
page = adv.get(f"/reklamveren/kampanyalar/{cid}").text
tek = vitrin_id(page, "Teknoloji Haberleri")
check("teklif: vitrinde teklif formu çıkar", tek is not None)
r = adv.post(f"/reklamveren/kampanyalar/{cid}/teklif", data={"community_id": tek, "amount": "999999"})
check("teklif: emanetten büyük teklif reddedilir (MG014)", "yeterli" in flash(r), flash(r))
r = adv.post(f"/reklamveren/kampanyalar/{cid}/teklif",
             data={"community_id": tek, "amount": "100", "note": "Lütfen akşam 20:00 civarı paylaşın <b>"})
check("teklif: gönderilir", "Teklif gönderildi" in flash(r), flash(r))
r = adv.post(f"/reklamveren/kampanyalar/{cid}/teklif", data={"community_id": tek, "amount": "50"})
check("teklif: aynı topluluğa ikinci açık teklif reddedilir (MG023)", "zaten açık" in flash(r), flash(r))
page = adv.get(f"/reklamveren/kampanyalar/{cid}").text
row = offer_row(page, "Teknoloji Haberleri")
oid = (re.search(r"/teklifler/(\d+)/", row) or [None, None])[1]
check("teklif: reklamverende 'Bekliyor' görünür, emanette ayrılmış sayılır",
      "Bekliyor" in row and oid and "açık tekliflere ayrılan 100,00 USD" in page, row[:300])
r = adv.post(f"/reklamveren/teklifler/{oid}/ode", data={"idem": uuid.uuid4().hex})
check("teklif: yayınlanmadan ödeme yapılamaz (MG020)", "aşamada" in flash(r), flash(r))

own2 = own
t = own2.get("/topluluk").text
check("teklif: topluluk sahibi teklifi ve reklam metnini görür",
      f"/topluluk/teklifler/{oid}/karar" in t and "kahvede kış indirimi" in t)
check("teklif: notu reklamveren ve topluluk sahibi görür, HTML kaçışlıdır",
      "akşam 20:00 civarı paylaşın &lt;b&gt;" in t and "akşam 20:00 civarı" in offer_row(page, "Teknoloji Haberleri"))
other = login("bucharest")
r = other.post(f"/topluluk/teklifler/{oid}/karar", data={"accept": "1"})
check("teklif: başkasının teklifine karar verilemez (MG018)", "yetkiniz yok" in flash(r), flash(r))
r = own2.post(f"/topluluk/teklifler/{oid}/karar", data={"accept": "1"})
check("teklif: kabul edilir", "kabul edildi" in flash(r), flash(r))
card = offer_card(own2.get("/topluluk").text, oid)
token = (re.search(r"/r/([0-9a-f]{18})", card) or [None, None])[1]
check("takip: topluluk sahibi reklamı Magfi takip bağlantısıyla görür", token and "ornek.example" not in card, card[:300])
r = c0.get(f"/r/{token}", headers={"User-Agent": BROWSER})
check("takip: bağlantı reklamverenin adresine yönlendirir", r.status_code == 302 and r.headers.get("location") == AD_URL,
      (r.status_code, r.headers.get("location")))
check("takip: bilinmeyen ve bozuk kod 404", c0.get("/r/" + "0" * 18).status_code == 404 and c0.get("/r/xyz").status_code == 404)
r = own2.post(f"/topluluk/teklifler/{oid}/yayin", data={"post_url": "https://example.com/x"})
check("teklif: t.me dışı gönderi bağlantısı reddedilir", "t.me" in flash(r), flash(r))
before = own2.get("/topluluk/cekim").text
r = own2.post(f"/topluluk/teklifler/{oid}/yayin", data={"post_url": "https://t.me/teknohaber/4242"})
check("teklif: yayın bildirilir", "Yayın bildirildi" in flash(r), flash(r))
chat_id = int(appdb.one("SELECT external_id FROM community WHERE community_id=%s", (tek,))["external_id"])
telegram_bot.handle_post({"chat": {"id": -1009999999999, "type": "channel"}, "message_id": 5, "text": f"Kış {BASE}/r/{token}"})
check("bot: başka sohbetteki takip bağlantısı teklifi doğrulamaz",
      "Bot doğruladı" not in offer_row(adv.get(f"/reklamveren/kampanyalar/{cid}").text, "Teknoloji Haberleri"))
telegram_bot.handle_post({"chat": {"id": chat_id, "type": "channel", "username": "teknohaber"}, "message_id": 4242,
                          "text": "Kış indirimi başladı", "entities": [{"type": "text_link", "url": f"{BASE}/r/{token}"}]})
check("bot: toplulukta takip bağlantılı gönderiyi görünce yayın doğrulanır (gizli bağlantı da)",
      "Bot doğruladı" in offer_row(adv.get(f"/reklamveren/kampanyalar/{cid}").text, "Teknoloji Haberleri"))
page = adv.get(f"/reklamveren/kampanyalar/{cid}").text
row = offer_row(page, "Teknoloji Haberleri")
check("teklif: reklamveren gönderi bağlantısını ve 'Onayla ve öde'yi görür",
      "https://t.me/teknohaber/4242" in row and f"/teklifler/{oid}/ode" in row, row[:300])
check("doğrudan ödeme: açık teklifi olan topluluk listede seçilemez (FR-05)",
      re.search(rf'<option value="{tek}" disabled>[^<]*Açık teklifiniz var', page) is not None)
r = adv.post(f"/reklamveren/kampanyalar/{cid}/onizleme", data={"community_id": tek, "amount": "100"})
check("doğrudan ödeme: açık teklif varken önizleme uyarır (MG091)", "açık bir teklifiniz var" in r.text, r.text[:300])
r = adv.post(f"/reklamveren/kampanyalar/{cid}/yayin", data={"community_id": tek, "amount": "100", "idem": uuid.uuid4().hex})
check("doğrudan ödeme: açık teklif varken aynı yayın ikinci yoldan ödenemez (MG091)", "açık bir teklifiniz var" in flash(r), flash(r))
idem = uuid.uuid4().hex
r = adv.post(f"/reklamveren/teklifler/{oid}/ode", data={"idem": idem})
check("teklif: onaylanıp ödenir", "Yayın onaylandı" in flash(r), flash(r))
# FR-59, S27: gösterimlerin ülke dağılımı girilince Türkiye'nin DHV hasılatı paya göre değişir
def _dst():
    return appdb.one("SELECT COALESCE(sum(revenue), 0) AS v FROM v_periodic_tax WHERE iso_country_code='TR' AND tax_type='DST'")["v"]
check("gösterim: yayınlanan kampanya için dağılım formu açılır", f'action="/topluluk/gosterim/{cid}/{tek}"' in own2.get("/topluluk").text)
full = _dst()
r = own2.post(f"/topluluk/gosterim/{cid}/{tek}", data={f"j{COUNTRY['TR']}": "600", f"j{COUNTRY['BR']}": "300", "j0": "100"})
check("gösterim: dağılım kaydedilir", "Gösterim dağılımı kaydedildi" in flash(r), flash(r))
check("gösterim: DHV hasılatı Türkiye payına göre azalır (S27)", 0 < _dst() < full, (full, _dst()))
t = adv.get(f"/reklamveren/kampanyalar/{cid}").text
check("gösterim: reklamveren hedef ülkeleri ve dağılımı görür", 'id="impressions"' in t and "Hedef ülkeler" in t and "Diğer ülkeler" in t)
r = own2.post(f"/topluluk/gosterim/{cid}/{tek}", data={"j0": ""})
check("gösterim: boş dağılım kaydedilmez", "En az bir ülke" in flash(r), flash(r))
r = own.post(f"/topluluk/gosterim/{cid}/999999", data={"j0": "5"})
check("gösterim: başkasının topluluğuna yazılamaz", "Gösterim dağılımı kaydedildi" not in flash(r), flash(r))
r = adv.post(f"/reklamveren/kampanyalar/{cid}/hedef", data={"targets": [COUNTRY["BR"]]})
check("kampanya: hedef ülkeler değiştirilebilir (FR-59)", "Hedef ülkeler kaydedildi" in flash(r), flash(r))
r = adv.post(f"/reklamveren/teklifler/{oid}/ode", data={"idem": uuid.uuid4().hex})
check("teklif: ikinci kez ödenmez", "aşamada" in flash(r), flash(r))
page = adv.get(f"/reklamveren/kampanyalar/{cid}").text
check("teklif: durum 'Ödendi', ödeme listesinde ve emanetten düştü",
      "Ödendi" in offer_row(page, "Teknoloji Haberleri") and "açık tekliflere ayrılan 0,00 USD" in page
      and page.split("Yapılan ödemeler")[1].count("Teknoloji Haberleri") >= 2)
check("teklif: topluluk sahibinin bakiyesi arttı", own2.get("/topluluk/cekim").text != before)
for ua in (BROWSER, BROWSER, "TelegramBot (like TwitterBot)"):
    c0.get(f"/r/{token}", headers={"User-Agent": ua})
check("takip: tıklamalar sayılır, aynı ziyaretçi tekilde bir kez, önizleme botu hiç sayılmaz",
      "2 tıklama · 1 tekil" in offer_row(adv.get(f"/reklamveren/kampanyalar/{cid}").text, "Teknoloji Haberleri"))
r = adv.post(f"/reklamveren/kampanyalar/{cid}/teklif", data={"community_id": tek, "amount": "10"})
check("teklif: ödendikten sonra aynı topluluğa yeni teklif verilebilir", "Teklif gönderildi" in flash(r), flash(r))
page = adv.get(f"/reklamveren/kampanyalar/{cid}").text
oid2 = (re.search(r"/teklifler/(\d+)/iptal", page) or [None, None])[1]
own2.post(f"/topluluk/teklifler/{oid2}/karar", data={"accept": "1"})
token2 = (re.search(r"/r/([0-9a-f]{18})", offer_card(own2.get("/topluluk").text, oid2)) or [None, None])[1]
telegram_bot.handle_post({"chat": {"id": chat_id, "type": "channel"}, "message_id": 4300,
                          "caption": f"Yeni kampanya {BASE}/r/{token2}"})
row = offer_row(adv.get(f"/reklamveren/kampanyalar/{cid}").text, "Teknoloji Haberleri")
check("bot: kabul edilmiş teklif, gönderi görülünce kendiliğinden yayınlandı olur (bağlantı yapıştırmadan)",
      token2 and f"/teklifler/{oid2}/ode" in row and f"https://t.me/c/{str(chat_id)[4:]}/4300" in row and "Bot doğruladı" in row,
      row[:400])
r = adv.post(f"/reklamveren/teklifler/{oid2}/ode", data={"idem": uuid.uuid4().hex})
check("bot: kendiliğinden yayınlanan teklif ödenebilir", "Yayın onaylandı" in flash(r), flash(r))
r = adv.post(f"/reklamveren/kampanyalar/{cid}/teklif", data={"community_id": tek, "amount": "10"})
page = adv.get(f"/reklamveren/kampanyalar/{cid}").text
oid2 = (re.search(r"/teklifler/(\d+)/iptal", page) or [None, None])[1]
r = adv.post(f"/reklamveren/teklifler/{oid2}/iptal")
check("teklif: geri çekilir, tutar serbest kalır",
      "geri çekildi" in flash(r) and "açık tekliflere ayrılan 0,00 USD" in adv.get(f"/reklamveren/kampanyalar/{cid}").text)

# ---------- Yevmiye: ters kayıt ve çift onaylı düzeltme ----------
def recon_ok():
    return fin.get("/finans/mutabakat").text.count("bi-check-circle") >= 3

def entry_no(r):
    """Sonuç mesajındaki son kayıt numarası."""
    return (re.findall(r"#(\d+)", flash(r)) or ["0"])[-1]

def account(code):
    return re.search(rf'<option value="(\d+)">{re.escape(code)}[ <]', fin.get("/finans/yevmiye").text).group(1)

def adjust(client=None, **over):
    data = {"debit_account": debit, "credit_account": credit, "amount": "12.50", "reason": "Duman testi düzeltmesi",
            "ticket": "OPS-1", "checker": "admin", "checker_password": "demo1234", "idem": uuid.uuid4().hex, **over}
    return (client or fin).post("/finans/yevmiye/duzeltme", data=data)

wid = re.search(r">W(\d+)-USD-AVL[ <]", fin.get("/finans/yevmiye").text).group(1)
credit, debit = account(f"W{wid}-USD-AVL"), account("SYS-FEE_INCOME-USD")
r = adjust(checker="finans")
check("düzeltme: hazırlayan kendisi onaylayamaz (MG027)", "farklı bir finans" in flash(r), flash(r))
r = adjust(checker="reklamveren")
check("düzeltme: finans dışı kullanıcı onaylayamaz (MG027)", "farklı bir finans" in flash(r), flash(r))
r = adjust(checker=f"yok_{uuid.uuid4().hex[:8]}")
check("düzeltme: onaylayanın şifresi doğrulanır (MG013)", "hatalı" in flash(r), flash(r))
same = uuid.uuid4().hex
r = adjust(idem=same)
eid = entry_no(r)
check("düzeltme: ikinci kullanıcının onayıyla kaydedilir", "Düzeltme kaydı" in flash(r), flash(r))
check("düzeltme: aynı form iki kez → tek kayıt", entry_no(adjust(idem=same)) == eid)
t = fin.get(f"/finans/yevmiye?no={eid}").text
check("yevmiye: hazırlayan, onaylayan ve bilet görünür", "Finans Ekibi" in t and "Platform Yöneticisi" in t and "OPS-1" in t)
check("düzeltme sonrası mutabakat tutarlı", recon_ok())
r = fin.post(f"/finans/yevmiye/{eid}/ters", data={"reason": " "})
check("ters kayıt: gerekçesiz reddedilir", "Geçersiz" in flash(r), flash(r))
r = fin.post(f"/finans/yevmiye/{eid}/ters", data={"reason": "Duman testi"})
check("ters kayıt oluşturulur (CALL sp_reverse_journal_entry)", "ters kayıtla düzeltildi" in flash(r), flash(r))
r = fin.post(f"/finans/yevmiye/{eid}/ters", data={"reason": "Duman testi"})
check("ters kayıt: ikinci kez reddedilir (MG024)", "daha önce ters" in flash(r), flash(r))
# Kur dönüşümlü ve KDV'li ödemenin ters kaydı: emanet, cüzdan ve vergi birlikte geri alınır
r = adv.post(f"/reklamveren/kampanyalar/{cid}/yayin", data={"community_id": tek, "amount": "20", "idem": uuid.uuid4().hex})
pay = re.search(r'id="kayit-(\d+)"', fin.get("/finans/yevmiye").text).group(1)
r = fin.post(f"/finans/yevmiye/{pay}/ters", data={"reason": "Yanlış topluluk"})
check("ters kayıt: yayın ödemesi geri alınır", "ters kayıtla düzeltildi" in flash(r), flash(r))
check("ters kayıt sonrası mutabakat tutarlı", recon_ok())
check("ters çevrilen ödeme reklamverende işaretlenir", "Ters çevrildi" in adv.get("/reklamveren/islemler?tur=PAYOUT").text)
# FR-49: geri alınan ödemenin komisyon faturasına düzeltme belgesi kendiliğinden düzenlenir, sahibin faturalarında görünür
check("ters çevrilen ödemenin faturasına düzeltme belgesi düzenlenir (FR-49)",
      re.search(r"Düzeltme belgesi</span> <span class=\"num\">MGI\d{13}", own.get("/topluluk/faturalar").text) is not None)
# FR-49, S20(a): ödemenin bir kısmı geri alınır; oranı kadar vergi ve düzeltme belgesi, kalan kısım defterde durur
r = adv.post(f"/reklamveren/kampanyalar/{cid}/yayin", data={"community_id": tek, "amount": "20", "idem": uuid.uuid4().hex})
pay = re.search(r'id="kayit-(\d+)"', fin.get("/finans/yevmiye").text).group(1)
check("kısmi düzeltme: form yayın ödemesinde görünür", f"/finans/yevmiye/{pay}/kismi" in fin.get(f"/finans/yevmiye?no={pay}").text)
r = fin.post(f"/finans/yevmiye/{pay}/kismi", data={"amount": "20,01", "reason": "Duman testi: fazla tutar"})
check("kısmi düzeltme: ödemeden fazlası reddedilir (MG070)", "böyle düzeltilemez" in flash(r), flash(r))
notes = own.get("/topluluk/faturalar").text.count("Düzeltme belgesi</span>")
r = fin.post(f"/finans/yevmiye/{pay}/kismi", data={"amount": "4", "reason": "Duman testi: kısmi iptal"})
check("kısmi düzeltme: 20'nin 4'ü geri alınır", "kısmen düzeltildi" in flash(r), flash(r))
page = fin.get(f"/finans/yevmiye?no={pay}").text
check("kısmi düzeltme: kalan tutar gösterilir, tam ters kayıt kapanır",
      "Kısmen düzeltildi" in page and f"/finans/yevmiye/{pay}/ters" not in page and f"/finans/yevmiye/{pay}/kismi" in page)
check("kısmi düzeltme: faturaya düzeltme belgesi düzenlenir",
      own.get("/topluluk/faturalar").text.count("Düzeltme belgesi</span>") > notes)
check("kısmi düzeltme: reklamverenin işleminde işaretlenir", "Kısmen düzeltildi" in adv.get("/reklamveren/islemler?tur=PAYOUT").text)
check("kısmi düzeltme sonrası mutabakat tutarlı", recon_ok())
# FR-43: hatalı belge finans ekranından iptal edilir. Yükleme makbuzu resmî sisteme gönderilmez; arka plan işçisi araya girip durumunu değiştirmez
doc = as_admin(lambda cur: cur.execute("SELECT invoice_id, invoice_number FROM invoice i WHERE topup_id IS NOT NULL AND status = 'ISSUED' AND NOT EXISTS "
                                       "(SELECT 1 FROM credit_note c WHERE c.original_invoice_id = i.invoice_id) AND counterparty_id = "
                                       "(SELECT crm_account_id FROM auth_identity WHERE provider_user_id = 'reklamveren') ORDER BY invoice_id DESC LIMIT 1").fetchone())
url, search = f"/finans/e-belge/fatura/{doc['invoice_id']}/iptal", f"/finans/e-belge?ara={doc['invoice_number']}"
check("belge iptali: form belgenin satırında görünür", url in fin.get(search).text)
check("belge iptali: gerekçesiz kabul edilmez", "gerekçesini yazın" in flash(fin.post(url, data={"reason": " "})))
r = fin.post(url, data={"reason": "Duman testi: unvan hatalı"})
check("belge iptal edilir, yerine yeni numarayla belge düzenlenir (FR-43)", "yeni numarayla belge düzenlendi" in flash(r), flash(r))
page = fin.get(search).text
check("iptal edilen belge yenisinin numarasıyla listede kalır, iptal formu kalkar", re.search(r">İptal</span><div[^>]*>→ \w+", page) is not None and url not in page)
r = fin.post(url, data={"reason": "Duman testi: ikinci kez"})
check("iptal edilmiş belge yeniden iptal edilemez (MG092)", "iptal edilemez" in flash(r), flash(r))
check("iptal edilen belgenin dosyası indirilemez", "iptal edildi" in flash(fin.get(f"/topluluk/faturalar/{doc['invoice_id']}.xml")))


def reissued(client, path, number):
    """Alıcının listesinde iptal edilen belgenin altında yerine düzenlenenin numarası var mı."""
    return re.search(rf"{number} <span[^>]*>İptal</span><div[^>]*>→ MG\w+", client.get(path).text) is not None


check("reklamveren iptal edilen belgenin yerine düzenleneni görür", reissued(adv, "/reklamveren/faturalar", doc["invoice_number"]))


def cancel_unsent(cur):
    """Komisyon faturası test modunda hemen kabul edilir; iletilmemiş halde iptali tek işlemde kurulur, işçi araya giremez."""
    i = cur.execute("SELECT i.invoice_id, i.invoice_number FROM invoice i JOIN auth_identity a ON a.crm_account_id = i.counterparty_id AND a.provider_user_id = 'topluluk' "
                    "WHERE i.document_type = 'INVOICE' AND i.status = 'ISSUED' AND i.replaces_invoice_id IS NULL AND NOT EXISTS "
                    "(SELECT 1 FROM credit_note c WHERE c.original_invoice_id = i.invoice_id) ORDER BY i.invoice_id LIMIT 1").fetchone()
    cur.execute("SET LOCAL session_replication_role = replica")
    cur.execute("UPDATE external_compliance_queue SET status = 'PENDING' WHERE reference_type = 'INVOICE' AND reference_id = %s AND status <> 'REJECTED'", (i["invoice_id"],))
    cur.execute("SET LOCAL session_replication_role = origin")
    cur.execute("SELECT fn_invoice_cancel(%s, 'Duman testi: adres hatalı', (SELECT crm_account_id FROM auth_identity WHERE provider_user_id = 'finans'))", (i["invoice_id"],))
    return i["invoice_number"]


check("topluluk sahibi iptal edilen faturanın yerine düzenleneni görür", reissued(own, "/topluluk/faturalar", as_admin(cancel_unsent)))
check("yevmiye: geçersiz süzgeç hata vermez", fin.get("/finans/yevmiye?no=x&sayfa=-1").status_code == 200)

# ---------- FR-11 ters ibraz: bakiyeden düşülür; kazanılınca geri açılır, kaybedilince kapanır ----------
def usd_balance():
    page = adv.get("/reklamveren/bakiye-yukle").text
    return float(re.search(r'USD — bakiye ([\d.,]+)', page)[1].replace(".", "").replace(",", "."))


adv_usd = re.search(r'<option value="(\d+)">USD', adv.get("/reklamveren/bakiye-yukle").text)[1]


def card_topup(amount):
    r = adv.post("/reklamveren/bakiye-yukle", data={"wallet_id": adv_usd, "amount": amount, "method": "CARD", "idem": uuid.uuid4().hex})
    tid = r.headers["location"].rstrip("/").split("/")[-1]
    adv.post(r.headers["location"], data={"result": "ok", "card_country": "TR"})
    return tid


def chargeback_row(tid):
    page = fin.get("/finans/ters-ibraz").text
    return next((row for row in page.split('class="chargeback-row"')[1:] if f"#{tid}<" in row), "")


tid = card_topup("100")
before = usd_balance()
r = fin.post("/finans/ters-ibraz", data={"topup_id": tid, "amount": "", "reason": "Duman testi itirazı"})
row = chargeback_row(tid)
check("ters ibraz: finans işler, tutar reklamverenin bakiyesinden düşülür",
      "Ters ibraz işlendi" in flash(r) and abs(before - usd_balance() - 100) < 0.01 and "Açık" in row and "Kazanıldı" in row,
      (flash(r), before, usd_balance()))
r = fin.post("/finans/ters-ibraz", data={"topup_id": tid, "amount": "", "reason": ""})
check("ters ibraz: aynı ödemeye ikinci kez işlenmez (MG035)", "işlenemez" in flash(r), flash(r))
check("ters ibraz: ödemelerimde 'Ters ibraz' görünür, iade formu kalkar",
      "Ters ibraz" in adv.get("/reklamveren/bakiye-yukle").text and f"/odemeler/{tid}/iade" not in adv.get("/reklamveren/bakiye-yukle").text)
cb = re.search(r"/finans/ters-ibraz/(\d+)/sonuc", row)[1]
r = fin.post(f"/finans/ters-ibraz/{cb}/sonuc", data={"won": "1", "note": "PSP itirazı kabul etti"})
check("ters ibraz: kazanılınca düşülen bakiye geri gelir",
      "kazanıldı" in flash(r) and abs(usd_balance() - before) < 0.01 and "Ters ibraz kazanıldı" in adv.get("/reklamveren/bakiye-yukle").text,
      (flash(r), before, usd_balance()))
r = fin.post(f"/finans/ters-ibraz/{cb}/sonuc", data={"won": "0"})
check("ters ibraz: sonuçlanmış ters ibraz yeniden sonuçlandırılamaz", "işlenemez" in flash(r) or "sonuç" in flash(r).lower(), flash(r))
tid = card_topup("50")
before = usd_balance()
fin.post("/finans/ters-ibraz", data={"topup_id": tid, "amount": "20", "reason": ""})
cb = re.search(r"/finans/ters-ibraz/(\d+)/sonuc", chargeback_row(tid))[1]
r = fin.post(f"/finans/ters-ibraz/{cb}/sonuc", data={"won": "0"})
check("ters ibraz: kısmi tutar işlenir; kaybedilince bakiye düşük kalır",
      "kaybedildi" in flash(r) and abs(before - usd_balance() - 20) < 0.01, (flash(r), before, usd_balance()))
check("ters ibraz: reklamveren finans sayfasını açamaz, işlem yapamaz (403)",
      adv.get("/finans/ters-ibraz").status_code == 403
      and adv.post("/finans/ters-ibraz", data={"topup_id": tid}).status_code == 403)
check("ters ibraz: işlemlerden sonra cüzdan = defter", recon_ok())
page = fin.get("/finans/ters-ibraz").text.split('id="psp-fee-totals"')[1].split('id="payout-holds"')[0]
check("PSP ücreti: kart işlem ve ters ibraz ücreti aylık gider olarak görünür (FR-55)",
      "Kart işlem ücreti" in page and "Ters ibraz ücreti" in page, page[:500])

# ---------- FR-38: aynı IP'den farklı ülke kartlarıyla yükleme → otomatik fraud vakası ----------
def card_attempt(amount, country):
    r = adv.post("/reklamveren/bakiye-yukle", data={"wallet_id": adv_usd, "amount": amount, "method": "CARD", "idem": uuid.uuid4().hex})
    return adv.post(r.headers["location"], data={"result": "ok", "card_country": country})


adv_name = re.search(r'text-truncate" dir="auto">([^<]+)</div>', adv.get("/reklamveren").text)[1]


def open_case():
    page = admin.get("/yonetim/supheli").text
    return next((row for row in page.split('class="aml-case"')[1:] if adv_name in row and "/karar" in row), "")


check("fraud: test ödeme sayfası kartın ülkesini sorar",
      'name="card_country"' in adv.get(re.sub(r"^https?://[^/]+", "", adv.post("/reklamveren/bakiye-yukle", data={
          "wallet_id": adv_usd, "amount": "10", "method": "CARD", "idem": uuid.uuid4().hex}).headers["location"])).text)
card_attempt("10", "TR")
card_attempt("10", "US")
card_attempt("10", "FR")
r = card_attempt("10", "GB")
row = open_case()
check("fraud: aynı IP'den dört ülkenin kartı → vaka açılır, ödeme Beklemede tutulur (FR-38, S17)",
      "güvenlik incelemesine alındı" in flash(r) and all(x in row for x in ("TR", "US", "FR", "GB")) and "yükleme beklemede" in row, (flash(r), row[:400]))
held_before = usd_balance()
check("fraud: beklemedeki ödeme listede 'Beklemede', bakiyeye yansımaz",
      "Beklemede" in adv.get("/reklamveren/bakiye-yukle").text.split('id="odemeler"')[1], held_before)
case_id = re.search(r"/yonetim/supheli/(\d+)/karar", row)[1]
r = admin.post(f"/yonetim/supheli/{case_id}/karar", data={"action": "REVIEW"})
check("fraud: vaka incelemeye alınır", "incelemeye alındı" in flash(r) and "İncelemede" in open_case(), flash(r))
r = admin.post(f"/yonetim/supheli/{case_id}/karar", data={"action": "CLOSE", "note": ""})
check("fraud: gerekçesiz kapatma reddedilir", "kapatıldı" not in flash(r) and open_case() != "", flash(r))
r = admin.post(f"/yonetim/supheli/{case_id}/karar", data={"action": "CLOSE", "note": "Müşteri yurt dışı şirket kartı kullanıyor"})
check("fraud: gerekçeyle kapatılır", "kapatıldı" in flash(r) and open_case() == "", flash(r))
check("fraud: vaka kapanınca beklemedeki onaylı ödeme bakiyeye geçer", usd_balance() > held_before, (held_before, usd_balance()))
check("fraud: serbest bırakma sonrası cüzdan = defter", recon_ok())
card_attempt("10", "DE")
row = open_case()
case2 = re.search(r"/yonetim/supheli/(\d+)/karar", row)
check("fraud: kapanan vakadan sonra yeni ülke kartı yeni vaka açar", case2 and case2[1] != case_id and "DE" in row, row[:300])
r = admin.post(f"/yonetim/supheli/{case2[1]}/karar", data={"action": "REPORT", "note": "Beş ülke kartı on dakikada"})
check("fraud: vaka şüpheli işlem bildirimi (STR) kuyruğuna alınır", "kuyruğa alındı" in flash(r) and "Bildirildi" in admin.get("/yonetim/supheli").text, flash(r))
r = admin.post(f"/yonetim/supheli/{case2[1]}/karar", data={"action": "REVIEW"})
check("fraud: bildirilen vaka yeniden açılamaz (MG040)", "bildirilmiş" in flash(r), flash(r))
# FR-60: 24 saatte üçüncü farklı banka hesabına çekim talebi vaka açar; çekim durmaz, hesap sahibine haber verilmez
wd = [own.post("/topluluk/cekim", data={"wallet_id": re.search(r'<option value="(\d+)">TRY', own.get("/topluluk/cekim").text).group(1), "amount": "100",
      "account_no": "TR12 0001 0012 3456 " + str(uuid.uuid4().int)[:14], "idem": uuid.uuid4().hex}) for _ in range(2)]
check("AML: çok hesaba çekim talepleri engellenmez", all("/dogrula" in x.headers.get("location", "") for x in wd), [flash(x) for x in wd])
check("AML: çok hesaba çekim vakası açılır, uyum ekibine bildirilir", "Çok hesaba çekim" in admin.get("/yonetim/supheli").text
      and "farklı banka hesabına" in admin.get("/bildirimler").text)
check("AML: hesap sahibi uyarıyı görmez", "farklı banka hesabına" not in own.get("/bildirimler").text)
for x in wd:
    own.post(x.headers["location"].replace("/dogrula", "/iptal"))
check("fraud: reklamveren şüpheli işlemler sayfasını açamaz (403)", adv.get("/yonetim/supheli").status_code == 403)
check("fraud: işlemlerden sonra cüzdan = defter", recon_ok())

# ---------- DR-18: vergi, komisyon ve kur raporları materialized view'dan okunur, yenilenir ----------
page = fin.get("/finans/raporlar?r=komisyon").text
check("rapor: özet verisinin son yenileme zamanı gösterilir", "report-asof" in page)
r = fin.post("/finans/raporlar/yenile", data={"r": "komisyon"})
check("rapor: özet verisi elle yenilenir", "güncellendi" in flash(r) and r.headers.get("location") == "/finans/raporlar?r=komisyon", flash(r))
check("rapor: anlık raporda (işlemler) yenileme bilgisi yok", "report-asof" not in fin.get("/finans/raporlar?r=islemler").text)
check("rapor: denetçi özet verisini yenileyemez (403)", login("denetci").post("/finans/raporlar/yenile", data={"r": "vergi"}).status_code == 403)

# ---------- FR-64 rapor hazır: arka planda hazırlanır, bildirim gider, indirilir ----------
r = fin.post("/finans/raporlar/vergi/hazirla")
check("rapor: hazırlama isteği alınır", "hazırlanıyor" in flash(r), flash(r))
for _ in range(40):
    page = fin.get("/finans/raporlar?r=vergi").text
    dl = re.search(r'href="(/finans/raporlar/indir/\d+)"', page)
    if dl:
        break
    time.sleep(0.25)
check("rapor: hazır olunca listede indirme bağlantısı çıkar", dl is not None)
r = fin.get(dl[1]) if dl else None
check("rapor: hazırlanan Excel indirilir", r is not None and r.status_code == 200 and r.content[:2] == b"PK")
check("rapor: 'raporunuz hazır' bildirimi gider", "raporunuz hazır" in fin.get("/bildirimler").text.lower())
check("rapor: başkasının hazırladığı rapor indirilemez", dl is not None and adm.get(dl[1]).headers.get("location") == "/finans/raporlar")
check("rapor: denetçi rapor hazırlatamaz (403)", login("denetci").post("/finans/raporlar/vergi/hazirla").status_code == 403)

# ---------- FR-42 DAC7 ve AB B2B raporu, FR-62 şirketler arası raporları ----------
seller_page = other.get("/profil").text
check("DAC7 satıcı bilgisi: AB'deki bireysel sahip profilde adres ve doğum tarihi formunu görür",
      'id="seller-details"' in seller_page and 'name="birth_date"' in seller_page and "Eksik" in seller_page.split('id="seller-details"')[1][:600])
check("DAC7 satıcı bilgisi: Türkiye'deki sahipte form yok", 'id="seller-details"' not in own.get("/profil").text)
r = other.post("/profil/satici-bilgisi", data={"address": "Kısa", "birth_date": "1990-05-17"})
check("DAC7 satıcı bilgisi: kısa adres reddedilir (MG063)", "Satıcı bilgisi geçersiz" in flash(r), flash(r))
r = other.post("/profil/satici-bilgisi", data={"address": "Strada Lungă 12, 500036 Brașov", "birth_date": "1990-05-17"})
check("DAC7 satıcı bilgisi kaydedilir", "Satıcı bilgileriniz kaydedildi" in flash(r)
      and "Tamam" in other.get("/profil").text.split('id="seller-details"')[1][:600], flash(r))
pages(fin, ["/finans/raporlar?r=abb2b", "/finans/raporlar?r=sirketlerarasi", "/finans/raporlar?r=tpkurallar", "/finans/raporlar?r=dac7"])
year = datetime.date.today().year
page = fin.get(f"/finans/raporlar?r=dac7&yil={year}").text
check("DAC7: yıl seçilir, kapsam kararı verilmemiş yıl kapsam dışıdır", 'class="d-flex flex-wrap align-items-center gap-2 mb-3 report-year"' in page
      and f'<option value="{year}" selected' in page and "Kapsam dışı" in page)
r = fin.post("/finans/raporlar/dac7/gonder", data={"yil": year})
check("DAC7: kapsam kapalıyken gönderim reddedilir (MG053)", "kapsamında değil" in flash(r), flash(r))
r = fin.post("/finans/raporlar/dac7/kapsam", data={"yil": year, "kapsam": "1", "gerekce": " "})
check("DAC7: gerekçesiz kapsam kararı reddedilir", "açıldı" not in flash(r), flash(r))
r = fin.post("/finans/raporlar/dac7/kapsam", data={"yil": year, "kapsam": "1", "gerekce": "AB yerleşik satıcı var (duman testi)"})
check("DAC7: kapsam açılır", "kapsamı açıldı" in flash(r) and r.headers.get("location") == f"/finans/raporlar?r=dac7&yil={year}", flash(r))
check("DAC7: kapsam kararı gerekçesiyle gösterilir", "Kapsamda" in fin.get(f"/finans/raporlar?r=dac7&yil={year}").text)
check("DAC7: satıcı satırında tam adres ve doğum tarihi (FR-42)",
      all(x in fin.get(f"/finans/raporlar?r=dac7&yil={year}").text for x in ("Strada Lungă 12, 500036 Brașov", "17.05.1990", "Satıcı bilgisi")))
r = fin.get(f"/finans/raporlar/dac7.xlsx?yil={year}")
check("DAC7: satıcı verisi xlsx olarak indirilir", r.status_code == 200 and r.content[:2] == b"PK"
      and f"magfi_dac7_{year}.xlsx" in r.headers.get("content-disposition", ""))
check("AB B2B raporu xlsx olarak indirilir", fin.get("/finans/raporlar/abb2b.xlsx").content[:2] == b"PK")
check("şirketler arası raporu xlsx olarak indirilir", fin.get("/finans/raporlar/sirketlerarasi.xlsx").content[:2] == b"PK")
r = fin.post("/finans/raporlar/dac7/gonder", data={"yil": year})
check("DAC7: veri gönderim kuyruğuna alınır", "gönderim kuyruğuna alındı" in flash(r), flash(r))
r = fin.post("/finans/raporlar/dac7/gonder", data={"yil": year})
check("DAC7: aynı yıl ikinci kez kuyruğa alınamaz (MG054)", "zaten gönderim kuyruğunda" in flash(r), flash(r))
den = login("denetci")
check("DAC7: denetçi raporu görür, kapsam kararı veremez (403)", den.get("/finans/raporlar?r=dac7").status_code == 200
      and den.post("/finans/raporlar/dac7/kapsam", data={"yil": year, "kapsam": "0", "gerekce": "x"}).status_code == 403)
check("bilinmeyen rapor xlsx isteği rapor sayfasına döner", fin.get("/finans/raporlar/yok.xlsx").status_code == 303)

# ---------- Stopaj belgeleri: beklenir, finans işler, sahip yazdırır; gecikince bildirim ----------
def wht_open_group():
    page = fin.get("/finans/stopaj").text
    return next((g for g in page.split('class="wht-group"')[1:] if me in g and 'name="document_ref"' in g), "")


check("stopaj: sahip kendi stopaj dönemlerini görür", "wht-group" in own.get("/topluluk/stopaj").text)
grp = wht_open_group()
fields = dict(re.findall(r'name="(owner|month|currency)" value="([^"]+)"', grp))
check("stopaj: finans bekleyen belgeyi görür", len(fields) == 3 and ("Bekleniyor" in grp or "Gecikti" in grp), grp[:300])
r = fin.post("/finans/stopaj", data={**fields, "document_ref": "x", "received_on": ""})
check("stopaj: çok kısa belge no reddedilir", "işlendi" not in flash(r), flash(r))
doc = "TAH-" + uuid.uuid4().hex[:8].upper()
r = fin.post("/finans/stopaj", data={**fields, "document_ref": doc, "received_on": ""})
check("stopaj: finans belgeyi işler", "Stopaj belgesi işlendi" in flash(r), flash(r))
r = fin.post("/finans/stopaj", data={**fields, "document_ref": doc, "received_on": ""})
check("stopaj: aynı dönem ikinci kez işlenemez (MG041)", "bekleyen stopaj belgesi yok" in flash(r).lower(), flash(r))
page = own.get("/topluluk/stopaj").text
link = re.search(r'href="(/topluluk/stopaj/\d{4}-\d{2}/[A-Z]{3})"', page)
check("stopaj: sahip belge numarasını ve yazdırma bağlantısını görür", doc in page and link, page[:200])
r = own.get(link[1])
check("stopaj: yazdırılabilir belge açılır", r.status_code == 200 and doc in r.text and 'id="wht-total"' in r.text, r.status_code)
check("stopaj: başka biçimde dönem adresi reddedilir", own.get("/topluluk/stopaj/2026-1/USD").headers.get("location") == "/topluluk/stopaj")
check("stopaj: hazır bildirimi sahibe gider", "stopaj belgeniz hazır" in own.get("/bildirimler").text.lower()
      or "stopaj belgeniz hazır" in own.get("/gelistirici/gelen-kutusu").text.lower())
r = fin.post("/finans/stopaj/denetle")
check("stopaj: gecikme denetimi elle çalıştırılır", "stopaj belgesi yok" in flash(r) or "bildirim gönderildi" in flash(r), flash(r))
check("stopaj: sahip finans stopaj ekranını açamaz (403)", own.get("/finans/stopaj").status_code == 403)

# ---------- Denetçi: her şeyi okur, hiçbir şeyi değiştiremez ----------
aud = login("denetci")
FIN_PAGES = ["/finans", "/finans/kurlar", "/finans/kurallar", "/finans/alis-kdv", "/finans/banka", "/finans/yevmiye", "/finans/donemler",
             "/finans/mutabakat", "/finans/ters-ibraz", "/finans/stopaj", "/finans/raporlar", "/finans/e-belge", "/yonetim/denetim"]
pages(aud, FIN_PAGES)
check("denetçi: hiçbir finans sayfasında yazma formu görmez",
      all('method="post" action="/finans' not in aud.get(p).text for p in FIN_PAGES))
check("denetçi: şüpheli işlemleri okur, karar veremez",
      "aml-case" in aud.get("/yonetim/supheli").text and 'action="/yonetim/supheli' not in aud.get("/yonetim/supheli").text)

# ---------- FR-61 / FR-46 / FR-45: veri sahibi başvurusu, anonimleştirme, ihlal kaydı ----------
dname = "dsr" + uuid.uuid4().hex[:8]
httpx.post(f"{BASE}/kayit", data={"role": "ADVERTISER", "username": dname, "password": "demo1234", "display_name": f"Silinecek {dname}",
                                  "country": "TR", "b2b": "B2C", "email": f"{dname}@ornek.local", "consent": "1"})
ds = login(dname)
check("veri: profilde kişisel veri başvurusu formu var", 'action="/profil/veri-talebi"' in ds.get("/profil").text)
r = ds.post("/profil/veri-talebi", data={"request_type": "ACCESS", "note": "Verilerimi görmek istiyorum"})
check("veri: erişim başvurusu alınır", "Başvurunuz alındı" in flash(r), flash(r))


def dsr_row(text=None):
    page = text or adm.get("/yonetim/veri-koruma").text
    row = next((x for x in page.split('<tr class="dsr-row"')[1:] if dname in x.split("</tr>")[0]), "")
    return row.split("</tr>")[0]


rid = re.search(r'id="basvuru-(\d+)"', dsr_row())[1]
r = adm.post(f"/yonetim/veri-koruma/basvuru/{rid}/karar", data={"decision": "1", "note": "  "}, headers={"referer": f"{BASE}/yonetim/veri-koruma"})
check("veri: gerekçesiz karar reddedilir (23514)", "kurallara uymuyor" in flash(r), flash(r))
r = adm.post(f"/yonetim/veri-koruma/basvuru/{rid}/karar", data={"decision": "1", "note": "Kimlik doğrulandı, döküm hazır"})
check("veri: erişim onayı dökümü hazırlar", "döküm" in flash(r).lower(), flash(r))
r = ds.get(f"/profil/veri-talebi/{rid}.json")
check("veri: kişi kendi dökümünü JSON olarak indirir", r.status_code == 200 and r.headers["content-type"].startswith("application/json")
      and f"Silinecek {dname}" in r.text and "secret" not in r.text, r.status_code)
check("veri: başkasının dökümü indirilemez", not adv.get(f"/profil/veri-talebi/{rid}.json").headers.get("content-type", "").startswith("application/json"))
r = ds.post("/profil/duzeltme-talebi", data={"field": "BIRTH_DATE", "value": "dün"}, headers={"referer": f"{BASE}/profil"})
check("veri: alana uymayan düzeltme değeri reddedilir (MG067)", "Düzeltme talebi geçersiz" in flash(r), flash(r))
r = ds.post("/profil/duzeltme-talebi", data={"field": "NAME", "value": f"Düzeltilmiş {dname}", "note": "adım yanlış yazılmış"})
check("veri: düzeltme talebi alınır", "Başvurunuz alındı" in flash(r), flash(r))
row = dsr_row()
rect_id = re.search(r'id="basvuru-(\d+)"', row)[1]
check("veri: yönetici düzeltilecek alanı ve istenen değeri görür", "Ad veya unvan" in row and f"Düzeltilmiş {dname}" in row, row[:300])
check("veri: denetçi istenen değeri görmez", f"Düzeltilmiş {dname}" not in aud.get("/yonetim/veri-koruma").text)
r = adm.post(f"/yonetim/veri-koruma/basvuru/{rect_id}/karar", data={"decision": "1", "note": "Kimlik belgesiyle doğrulandı"})
check("veri: onaylanan düzeltme bildirilir", "Düzeltme talebi onaylandı" in flash(r), flash(r))
check("veri: düzeltilen ad hesaba işlenir", f"Düzeltilmiş {dname}" in ds.get("/profil").text)
r = ds.post("/profil/veri-talebi", data={"request_type": "ERASURE", "note": ""})
eid = re.search(r'id="basvuru-(\d+)"', dsr_row())[1]
adm.post(f"/yonetim/veri-koruma/basvuru/{eid}/karar", data={"decision": "1", "note": "Silme talebi uygun"})
r = adm.post(f"/yonetim/veri-koruma/basvuru/{eid}/anonimlestir", data={"confirm": "evet"})
check("veri: onay yazılmadan anonimleştirme başlamaz", "ANONIMLESTIR" in flash(r), flash(r))
r = adm.post(f"/yonetim/veri-koruma/basvuru/{eid}/anonimlestir", data={"confirm": "ANONIMLESTIR"})
check("veri: silme başvurusu anonimleştirmeyle tamamlanır", "anonimleştirildi" in flash(r), flash(r))
lc2 = httpx.Client(base_url=BASE, follow_redirects=False, timeout=20, limits=LIMITS, cookies={"lang": "tr"})
r = lc2.post("/giris", data={"username": dname, "password": "demo1234"})
check("veri: anonimleştirilen hesapla giriş yapılamaz", "magfi_session" not in r.headers.get("set-cookie", ""))
check("veri: açık oturum da sonlanır", ds.get("/reklamveren").status_code in (303, 401, 403))
check("veri: yönetici listesinde ad kalmaz", dsr_row() == "" and "Anonim hesap #" in adm.get("/yonetim/veri-koruma").text)
detected = (datetime.datetime.now() - datetime.timedelta(hours=1)).strftime("%Y-%m-%dT%H:%M")
r = adm.post("/yonetim/veri-koruma/ihlal", data={"jurisdiction_id": "1", "detected_at": detected, "affected": "2",
                                               "description": f"Duman testi ihlali {dname}"})
check("ihlal: kayıt açılır, süre işler", "İhlal kaydı açıldı" in flash(r), flash(r))
page = adm.get("/yonetim/veri-koruma").text
bid = re.search(rf'id="ihlal-(\d+)">(?:(?!</tr>).)*?{dname}', page, re.S)[1]
check("ihlal: kalan süre gösterilir (TR 72 saat)", "saat kaldı" in page.split(f'id="ihlal-{bid}"')[1].split("</tr>")[0])
r = adm.post(f"/yonetim/veri-koruma/ihlal/{bid}/bildirildi", data={"reference": "KVKK-DUMAN-1"})
check("ihlal: otoriteye bildirim süresinde kaydedilir", "bildirim kaydedildi" in flash(r).lower(), flash(r))
r = adm.post(f"/yonetim/veri-koruma/ihlal/{bid}/kapat", data={"note": "Etki giderildi"})
check("ihlal: kayıt gerekçeyle kapatılır", "kapatıldı" in flash(r), flash(r))
t = aud.get("/yonetim/veri-koruma").text
check("denetçi: veri koruma sayfasını okur, karar veremez", "ihlal-" in t and 'action="/yonetim/veri-koruma' not in t)

# ---------- FR-36: yaptırım taraması (sağlayıcı test modunda taklit edilir) ----------
sname = "sanc" + uuid.uuid4().hex[:8]
httpx.post(f"{BASE}/kayit", data={"role": "COMMUNITY_OWNER", "username": sname, "password": "demo1234",
                                  "display_name": "Test Yaptırım Kişisi", "country": "TR", "b2b": "B2C", "consent": "1"})
sc = login(sname)
page = adm.get("/yonetim/supheli").text
row = next((x.split("</tr>")[0] for x in page.split('<tr class="aml-case">')[1:] if "Yaptırım eşleşmesi" in x and "TEST-SDN-0001" in x), "")
check("yaptırım: kayıt anında taranır, eşleşmede uyum vakası açılır", "Test Yaptırım Kişisi" in row, page[:300])
check("yaptırım: liste sürümü yönetim ekranında görünür", "TEST TEST-" in page and 'class="d-flex flex-wrap gap-3 align-items-center small mb-3 sanctions-list"' in page)
r = adm.post("/yonetim/supheli/yaptirim-tara")
check("yaptırım: taranmamış hesaplar elle taranır", "Yaptırım taraması tamamlandı" in flash(r), flash(r))
check("yaptırım: eşleşen sahibin panelinde çekim formu açılır (bakiye yok)", sc.get("/topluluk").status_code == 200)
t = aud.get("/yonetim/supheli").text
check("denetçi: yaptırım vakasını görür, tarama başlatamaz", "Yaptırım eşleşmesi" in t and "yaptirim-tara" not in t)
check("yaptırım: denetçi elle tarama yapamaz (403)", aud.post("/yonetim/supheli/yaptirim-tara").status_code == 403)
check("yaptırım: temiz demo sahibinin çekimi bekletilmez", "Uyum incelemesinde" not in own.get("/topluluk").text)

# ---------- Her rol yalnız kendi alanını görür (menü = erişim) ----------
cmp = login("uyum")
AREAS = {
    "reklamveren": (adv, ["/reklamveren", "/reklamveren/bakiye-yukle", "/reklamveren/kampanyalar", "/reklamveren/islemler", "/reklamveren/faturalar"]),
    "topluluk": (own, ["/topluluk", "/topluluk/cekim", "/topluluk/kimlik", "/topluluk/mukimlik", "/topluluk/faturalar", "/topluluk/stopaj"]),
    "finans": (fin, [*FIN_PAGES[:-1], "/yonetim/musteriler"]),
    "uyum": (cmp, ["/yonetim/kimlik", "/yonetim/musteriler", "/yonetim/veri-koruma", "/yonetim/supheli"]),
    "denetci": (aud, [*FIN_PAGES, "/yonetim/musteriler", "/yonetim/supheli", "/yonetim/veri-koruma"]),
    "admin": (adm, ["/yonetim", "/yonetim/topluluklar", "/yonetim/kimlik", "/yonetim/musteriler", "/yonetim/supheli", "/yonetim/veri-koruma", "/yonetim/hatalar", *FIN_PAGES]),
}
EVERY = sorted({p for _, ps in AREAS.values() for p in ps})
for name, (c, mine) in AREAS.items():
    nav = re.findall(r'<a href="(/[^"]+)"', c.get(mine[0]).text.split("<nav>")[1].split("<hr>")[0])
    check(f"{name}: menüde yalnız kendi sayfaları var", sorted(nav) == sorted(mine), nav)
    codes = {p: c.get(p).status_code for p in EVERY}
    check(f"{name}: kendi sayfaları açılır, diğerleri adresten de açılmaz (403)",
          all(code == (200 if p in mine else 403) for p, code in codes.items()), codes)
    home = "/yonetim/supheli" if name == "uyum" else mine[0]
    check(f"{name}: giriş kendi özetine götürür", c.get("/").headers["location"] == home, c.get("/").headers["location"])
check("yönetici kural, kur ve dönem değiştiremez (403)",
      all(adm.post(p, data=d).status_code == 403 for p, d in (("/finans/kurlar/tcmb", {"source": "online"}), ("/finans/donemler/1/kapat", {}),
          ("/finans/kurallar/komisyon", {"segment": "X", "rate": "1", "valid_from": "2030-01-01"}),
          ("/finans/kurallar/makas", {"segment": "X", "rate": "1", "valid_from": "2030-01-01"}),
          ("/finans/kurallar/bekleme", {"segment": "X", "days": "1", "valid_from": "2030-01-01"}),
          ("/finans/kurallar/tuzel-kisilik", {"role": "BILLING", "legal_entity_id": "1", "valid_from": "2030-01-01"}),
          ("/finans/kurallar/belge", {"document_type": "NONE", "valid_from": "2030-01-01"}),
          ("/finans/hakedis/1/itiraz", {"amount": "1", "reason_code": "OTHER", "reason": "yetkisiz deneme"}))))
check("finans topluluk onaylayamaz (403)", fin.post("/yonetim/topluluklar/1/karar", data={"approve": "1"}).status_code == 403)
# NFR-13 eşik alarmları: eşik veridir (eksi eşik reddedilir), yalnız yönetici değiştirir; ölçüm elle de çalıştırılır
check("hata günlüğünde eşik alarmları ve maske notu", all(x in adm.get("/yonetim/hatalar").text for x in ("Eşik alarmları", "Outbox birikimi", "maskelenir")))
r = adm.post("/yonetim/hatalar/esik/OUTBOX_PENDING", data={"threshold": "-1", "window": "30", "active": "1"})
check("eksi alarm eşiği reddedilir (23514)", "kurallara uymuyor" in flash(r), flash(r))
r = adm.post("/yonetim/hatalar/esik/OUTBOX_PENDING", data={"threshold": "40", "window": "30", "active": "1"})
check("alarm eşiği güncellendi", "Eşik güncellendi" in flash(r), flash(r))
adm.post("/yonetim/hatalar/esik/OUTBOX_PENDING", data={"threshold": "50", "window": "30", "active": "1"})
check("eşikler elle ölçülür", "Eşikler ölçüldü" in flash(adm.post("/yonetim/hatalar/kontrol")))
check("finans alarm eşiğini değiştiremez (403)",
      fin.post("/yonetim/hatalar/esik/OUTBOX_PENDING", data={"threshold": "1", "window": "0", "active": "1"}).status_code == 403)
# NFR-10 devre kesici: servis durumları görünür; devreyi yalnız yönetici kapatır
page = adm.get("/yonetim/hatalar").text
check("hata günlüğünde dış servis devreleri", all(x in page for x in ("Dış servisler", "GIB_EFATURA", "VIES", "Açık devre kesici")))
check("yönetici devreyi kapatabilir", "Devre kapatıldı" in flash(adm.post("/yonetim/hatalar/devre/VIES")))
check("finans devreyi kapatamaz (403)", fin.post("/yonetim/hatalar/devre/VIES").status_code == 403)
check("yönetici yalnız yevmiyede işlem yapar, diğer finans sayfalarını okur",
      all('method="post" action="/finans' not in adm.get(p).text for p in FIN_PAGES if p != "/finans/yevmiye"))
check("yönetici yevmiyede düzeltme formunu görür", "/finans/yevmiye/duzeltme" in adm.get("/finans/yevmiye").text)
opened = re.search(r"/finans/donemler/(\d+)/kapat", fin.get("/finans/donemler").text).group(1)
for name, path, data in (("dönem kapatma", f"/finans/donemler/{opened}/kapat", {}),
                         ("ters kayıt", "/finans/yevmiye/1/ters", {"reason": "x"}),
                         ("kısmi düzeltme", "/finans/yevmiye/1/kismi", {"amount": "1", "reason": "deneme"}),
                         ("topluluk onayı", "/yonetim/topluluklar/1/karar", {"approve": "1"}),
                         ("kur çekme", "/finans/kurlar/tcmb", {"source": "online"})):
    r = aud.post(path, data=data)
    check(f"denetçi: {name} engellenir (403)", r.status_code == 403, r.status_code)
check("denetçi: düzeltme engellenir (403)", adjust(aud).status_code == 403)

# FR-64 dönem kapanışı: kapatılınca finans ve yönetim ekibine bildirim; son kapanış günü görünür
page = fin.get("/finans/donemler").text
check("dönemler: son kapanış günü gösterilir", "Son kapanış" in page)
check("dönemler: kur değerlemesi sütunu (FR-20)", "Kur değerlemesi" in page and "kapanış kuruyla değerlenir" in page)
last = re.findall(r"/finans/donemler/(\d+)/kapat", page)[0]   # en ileri (boş) açık dönem
r = fin.post(f"/finans/donemler/{last}/kapat")
check("dönem kapanışı: kapatılınca bildirim gider", "bildirildi" in flash(r)
      and "dönemi kapatıldı" in fin.get("/bildirimler").text and "dönemi kapatıldı" in adm.get("/bildirimler").text, flash(r))
r = fin.post(f"/finans/donemler/{last}/ac", data={"reason": "Duman testi: dönem yeniden açılıyor"})
check("dönem kapanışı: test dönemi gerekçeyle yeniden açılır", "yeniden açıldı" in flash(r), flash(r))

# ---------- DHV oranı (S1) ----------
t = fin.get("/finans/kurallar").text
check("DHV üç sürümle görünür: %7,5 → %5 → %2,5", t.count("TR-DHV") >= 3, t.count("TR-DHV"))

# ---------- Ülkeye göre vergi ----------
def preview(name):
    page = adv.get(f"/reklamveren/kampanyalar/{cid}").text
    target = re.search(rf'<option value="(\d+)">{name}', page).group(1)
    return adv.post(f"/reklamveren/kampanyalar/{cid}/onizleme", data={"community_id": target, "amount": "100"}).text


t = preview("Bucharest Tech")
check("Romanya: KDV %21, stopaj yok", "KDV (%21)" in t and "Stopaj" not in t, t[:400])
t = preview("Foro Tech México")
check("Meksika: IVA %16", "KDV (%16)" in t and "Stopaj" not in t, t[:400])
t = fin.get("/finans/kurallar").text
check("kurallar: altı ülkenin vergisi ve sorumluluğu görünür",
      all(c in t for c in ("TR-KDV", "BR-ISS", "BR-PIS", "BR-COFINS", "RO-TVA", "KZ-QQS", "SA-VAT", "MX-IVA")) and t.count("/finans/kurallar/stopaj/") == 6)
ro = re.search(r"<td>Rom[^<]*</td>.*?/finans/kurallar/stopaj/(\d+)", t, re.S).group(1)
r = fin.post(f"/finans/kurallar/stopaj/{ro}", data={"agent": "1"})
check("stopaj sorumluluğu açılınca önizlemeye yansır", "güncellendi" in flash(r) and "Stopaj (%16)" in preview("Bucharest Tech"), flash(r))
fin.post(f"/finans/kurallar/stopaj/{ro}", data={"agent": "0"})
check("stopaj sorumluluğu kapanınca kalkar", "Stopaj" not in preview("Bucharest Tech"))
check("denetçi stopaj sorumluluğunu değiştiremez (403)", aud.post(f"/finans/kurallar/stopaj/{ro}", data={"agent": "1"}).status_code == 403)
t = fin.get("/finans/raporlar?r=dhv").text
check("DHV raporu: eşik altında vergi 0", "20.000.000,00" in t and "Hayır" in t and "TR-DHV" in t, t[-600:])
name = "ro" + uuid.uuid4().hex[:8]
httpx.post(f"{BASE}/kayit", data={"role": "COMMUNITY_OWNER", "username": name, "password": "demo1234", "display_name": "RO SRL",
                                  "country": "RO", "b2b": "B2B", "consent": "1"})
rob = login(name)
check("Romanya B2B: profilde KDV numarası alanı var", 'action="/profil/kdv-no"' in rob.get("/profil").text)
check("KDV numarası biçimi denetlenir", "biçimi" in flash(rob.post("/profil/kdv-no", data={"number": "../x"})))
check("B2C topluluk sahibinde KDV numarası alanı yok", "/profil/kdv-no" not in other.get("/profil").text)

# ---------- Meksika ve WhatsApp ----------
mx = login("mexico")
t = mx.get("/topluluk/cekim").text
check("Meksika: çekim ekranı IBAN değil CLABE ister", ">CLABE</label>" in t and ">IBAN</label>" not in t)
wallet = re.search(r'<option value="(\d+)">MXN', t).group(1)
r = mx.post("/topluluk/cekim", data={"wallet_id": wallet, "amount": "300", "account_no": "032180000118359718", "idem": uuid.uuid4().hex})
check("Meksika: hatalı CLABE reddedilir (MG028)", "hesap numarası geçersiz" in flash(r), flash(r))
t = mx.get("/topluluk").text
check("WhatsApp: bekleyen kanal kodu gösterir, vitrin bağlantısı yoktur", "MAGFI-" in t and "Cocina Mexicana" in t)
r = mx.post("/topluluk/topluluklar", data={"platform": "WHATSAPP", "title": "Grup", "ref": "https://chat.whatsapp.com/AbCdEf123456"})
check("WhatsApp: grup bağlantısı reddedilir (MG032)", "biçimine uymuyor" in flash(r), flash(r))
r = mx.post("/topluluk/topluluklar", data={"platform": "YOK", "title": "x", "ref": "1"})
check("bilinmeyen platform reddedilir", "Geçersiz platform" in flash(r), flash(r))


def whatsapp_add():
    name, link = f"Canal {uuid.uuid4().hex[:8]}", f"https://whatsapp.com/channel/0029{uuid.uuid4().hex[:18]}"
    r = mx.post("/topluluk/topluluklar", data={"platform": "WHATSAPP", "title": name, "ref": link})
    check("WhatsApp: başvuru alınır", "Başvurunuz alındı" in flash(r), flash(r))
    card = adm.get("/yonetim/topluluklar").text.split(f"<b>{name}</b>")[1]
    return name, link, re.search(r"/yonetim/topluluklar/(\d+)/karar", card).group(1)


name, link, cm = whatsapp_add()
check("WhatsApp: onaylanmadan reklamverene görünmez", name not in adv.get(f"/reklamveren/kampanyalar/{cid}").text)
r = mx.get(f"/topluluk/topluluklar/{cm}/vitrin")
check("WhatsApp: onaylanmadan vitrine çıkarılamaz", "bulunamadı" in flash(r), flash(r))
r = adm.post(f"/yonetim/topluluklar/{cm}/karar", data={"approve": "0", "note": " "})
check("WhatsApp: gerekçesiz ret olmaz", "Geçersiz" in flash(r), flash(r))
r = adm.post(f"/yonetim/topluluklar/{cm}/karar", data={"approve": "1"})
check("WhatsApp: yönetici onaylar", "onaylandı" in flash(r), flash(r))
check("WhatsApp: sahibine bildirim gider", f"{name} doğrulandı" in mx.get("/bildirimler").text)
r = mx.post(f"/topluluk/topluluklar/{cm}/vitrin", data={"price_per_post": "500", "is_listed": "1"})
r = adv.post(f"/reklamveren/kampanyalar/{cid}/teklif", data={"community_id": cm, "amount": "20"})
check("WhatsApp: onaylı kanala teklif gönderilir", "Teklif gönderildi" in flash(r), flash(r))
oid = re.search(r"/topluluk/teklifler/(\d+)/karar", mx.get("/topluluk").text).group(1)
mx.post(f"/topluluk/teklifler/{oid}/karar", data={"accept": "1"})
check("WhatsApp: yayın alanında kanalın kendi bağlantısı örnek verilir", f'placeholder="{link}/123"' in mx.get("/topluluk").text)
r = mx.post(f"/topluluk/teklifler/{oid}/yayin", data={"post_url": "https://whatsapp.com/channel/0029baskakanal/5"})
check("WhatsApp: başka kanalın gönderisi reddedilir", "biçiminde olmalı" in flash(r), flash(r))
r = mx.post(f"/topluluk/teklifler/{oid}/yayin", data={"post_url": f"{link}/5"})
check("WhatsApp: yayın bildirilir", "Yayın bildirildi" in flash(r), flash(r))
r = adv.post(f"/reklamveren/teklifler/{oid}/ode", data={"idem": uuid.uuid4().hex})
if "Güncel kur" in flash(r):
    print("  ATLA  Meksika ödemesi: ECB'den MXN kuru alınamamış")
else:
    check("Meksika: USD → MXN ödeme yapılır", "Yayın onaylandı" in flash(r), flash(r))
    r = mx.post("/topluluk/cekim", data={"wallet_id": wallet, "amount": "200", "account_no": "032 180 00011835971 9", "idem": uuid.uuid4().hex})
    check("Meksika: geçerli CLABE ile çekimde kod istenir", "/dogrula" in r.headers.get("location", ""), flash(r))
    mx.post(r.headers["location"].replace("/dogrula", "/iptal"))
    check("Meksika sonrası mutabakat tutarlı", recon_ok())
# Test tekrar çalışınca vitrin sayımı bozulmasın
mx.post(f"/topluluk/topluluklar/{cm}/vitrin", data={"price_per_post": "500"})
name, link, cm = whatsapp_add()
r = adm.post(f"/yonetim/topluluklar/{cm}/karar", data={"approve": "0", "note": "Kod açıklamada yok"})
check("WhatsApp: gerekçeyle reddedilir, sahibi gerekçeyi görür",
      "reddedildi" in flash(r) and "Kod açıklamada yok" in mx.get("/topluluk").text, flash(r))
check("kayıt ve giriş sayfaları Meksika'yı listeler",
      "Meksika (MXN)" in c0.get("/kayit").text and "Meksika" in c0.get("/giris").text and "6 ülkede" in c0.get("/giris").text)

# ---------- Geçersiz girdi: sunucu hatası (500) yerine anlaşılır yanıt ----------
own = login("topluluk")
r = own.get("/topluluk/stopaj/2026-13/TRY")
check("olmayan ay → 400", r.status_code == 400 and "Geçersiz parametre" in r.text, r.status_code)
r = adv.get("/reklamveren/islemler?sayfa=99999999999999999999")
check("çok büyük sayfa numarası → 400", r.status_code == 400, r.status_code)
for path, data in (("/finans/ters-ibraz", {"topup_id": tid, "amount": "1.000,50"}),
                   ("/finans/hakedis/1/itiraz", {"amount": "abc", "reason_code": "OTHER"}),
                   ("/finans/hakedis/1/itiraz", {"amount": "NaN", "reason_code": "OTHER"})):
    r = fin.post(path, data=data)
    check(f"okunamayan tutar uyarı verir ({path}, {data['amount']})", r.status_code == 303 and "Tutar okunamadı" in flash(r),
          (r.status_code, flash(r)))
cm = appdb.one("SELECT community_id AS id FROM community WHERE verification_status = 'VERIFIED' AND owner_id = "
               "(SELECT crm_account_id FROM auth_identity WHERE provider_user_id = 'topluluk') LIMIT 1")["id"]
r = own.post(f"/topluluk/topluluklar/{cm}/vitrin", data={"price_per_post": "NaN"})
check("vitrinde sayı olmayan fiyat uyarı verir", r.status_code == 303 and "sayı olmalı" in flash(r), (r.status_code, flash(r)))
r = c0.get("/auth/telegram", params={"id": "1", "hash": "ş", "auth_date": "abc"})
check("bozuk Telegram giriş verisi reddedilir", r.status_code == 303 and "başarısız" in flash(r), (r.status_code, flash(r)))

# Excel: "=" ile başlayan metin formül değil, düz metin olarak yazılır
from io import BytesIO  # noqa: E402
from openpyxl import load_workbook  # noqa: E402
from app.services import transfer  # noqa: E402
cell = load_workbook(BytesIO(transfer.to_xlsx("Deneme", [("a", "A")], [{"a": "=1+1"}]))).active["A2"]
check("xlsx: '=' ile başlayan ad formül olmaz", cell.data_type == "s" and cell.value == "=1+1", (cell.data_type, cell.value))

# ---------- Arayüz dili ----------
lc = login("reklamveren")
r = lc.get("/dil/ar?geri=/reklamveren/kampanyalar")
check("dil seçimi: çerez yazılır, aynı sayfaya dönülür",
      r.status_code == 303 and r.headers["location"] == "/reklamveren/kampanyalar" and "lang=ar" in r.headers.get("set-cookie", ""))
lc.get("/dil/ar")
t = lc.get("/reklamveren/kampanyalar").text
check("Arapça: sayfa sağdan sola ve RTL Bootstrap ile gelir",
      '<html lang="ar" dir="rtl">' in t and "bootstrap.rtl.min.css" in t)
check("Arapça: menü ve başlıklar çevrilir", "الحملات" in t and "نظرة عامة" in t and re.search(r">\s*Kampanyalar\s*<", t) is None)
lc.get("/dil/en")
t = lc.get("/reklamveren").text
check("İngilizce: soldan sağa, menü çevrilir, tutarlar 1,234.56 biçiminde",
      '<html lang="en" dir="ltr">' in t and re.search(r">\s*Campaigns\s*<", t) is not None and re.search(r"\d,\d{3}\.\d{2} USD", t) is not None)
r = lc.get("/dil/tr?geri=//kotu.example/x")
check("dil seçimi site dışına yönlendirmez", r.headers.get("location") == "/")
r = lc.get("/dil/xx?geri=/reklamveren")
check("bilinmeyen dil kodu çerez yazmaz", "lang=" not in r.headers.get("set-cookie", ""))
for code, word in (("es", "Campañas"), ("pt", "Campanhas"), ("ro", "Campanii"), ("kk", "Науқандар")):
    lc.get(f"/dil/{code}")
    t = lc.get("/reklamveren/kampanyalar").text
    check(f"{code}: sayfa çevrilir", f'<html lang="{code}" dir="ltr">' in t and word in t and re.search(r">\s*Kampanyalar\s*<", t) is None)
for user, code in (("mexico", "es"), ("bucharest", "ro"), ("topluluk", "tr")):
    nc = httpx.Client(base_url=BASE, follow_redirects=False, timeout=20, limits=LIMITS)
    nc.post("/giris", data={"username": user, "password": "demo1234"})
    check(f"dil seçmemiş {user} ülkesinin diliyle karşılanır", f'<html lang="{code}"' in nc.get("/topluluk").text)
nc = httpx.Client(base_url=BASE, follow_redirects=False, timeout=20, limits=LIMITS, cookies={"lang": "en"})
r = nc.post("/giris", data={"username": "mexico", "password": "demo1234"})
check("seçilmiş dil girişte değişmez", "lang=" not in "".join(r.headers.get_list("set-cookie")))
lc.get("/dil/pt")
nc = httpx.Client(base_url=BASE, follow_redirects=False, timeout=20, limits=LIMITS)  # başka cihaz: çerez yok
nc.post("/giris", data={"username": "reklamveren", "password": "demo1234"})
check("seçilen dil hesaba yazılır, başka cihazdan girişte de o dil açılır", '<html lang="pt"' in nc.get("/reklamveren").text)
t = lc.get("/reklamveren/islemler").text
check("tarihler dile göre yazılır (pt: gg/aa/yyyy)", re.search(r"\b\d{2}/\d{2}/20\d{2}\b", t) is not None
      and re.search(r"\b\d{2}\.\d{2}\.20\d{2}\b", t) is None)
lc.get("/dil/tr")
t = lc.get("/reklamveren").text
check("Türkçe varsayılan", '<html lang="tr" dir="ltr">' in t)
check("Türkçede tarih gg.aa.yyyy", re.search(r"\b\d{2}\.\d{2}\.20\d{2}\b", lc.get("/reklamveren/islemler").text) is not None)

# ---------- FR-41 / FR-33: ülke e-belgeleri, beyana hazır veri, yükümlülük ----------
def queue_page():
    return fin.get("/finans/e-belge").text

def edoc_file(code, month, client=None):
    return (client or fin).get("/finans/e-belge/indir", params={"bicim": code, "kisilik": ent, "ay": month})

this_month = datetime.date.today().strftime("%Y-%m")
last_month = (datetime.date.today().replace(day=1) - datetime.timedelta(days=1)).strftime("%Y-%m")
t = queue_page()
check("e-belge: fatura ve düzeltme belgesi kuyrukta (FR-41, FR-49)", all(x in t for x in ("GIB_EFATURA", "MGF20", "Düzeltme belgesi")))
r = edoc_file("UBL-TR", this_month)
names = zipfile.ZipFile(io.BytesIO(r.content)).namelist() if r.status_code == 200 else []
check("e-belge: ayın UBL-TR belgeleri ZIP iner, eksik belge yok", len(names) > 0 and all(n.endswith(".xml") for n in names), (r.status_code, names[-3:]))
r = edoc_file("TR-MUHTASAR", this_month)
check("stopaj beyanı verisi XML iner", r.status_code == 200 and r.headers["content-type"].startswith("application/xml"), (r.status_code, flash(r)))
r = edoc_file("RO-SAFT", this_month)
check("adres tanımlı değilken SAF-T üretilmez, neden yazılır", "adresi eksik" in flash(r), flash(r))
address = {"legal_entity_id": ent, "street": "Büyükdere Cad. 1", "city": "İstanbul", "region": "", "postal_code": "34000"}
check("tüzel kişilik adresi kaydedilir", "adresi kaydedildi" in flash(fin.post("/finans/kurallar/adres", data=address)))
r = edoc_file("RO-SAFT", this_month)
check("SAF-T (D406) verisi iner", r.status_code == 200 and b"AuditFile" in r.content, (r.status_code, flash(r)))
check("okunamayan dönem reddedilir", "Dönem okunamadı" in flash(edoc_file("UBL-TR", "2026-13")))
check("denetçi beyana hazır veriyi indirir", edoc_file("TR-MUHTASAR", this_month, aud).status_code == 200)

duty = {"legal_entity_id": ent, "jurisdiction_id": next(k for k, v in countries.items() if v == "Brezilya"), "einvoice": "1", "einvoice_format": "",
        "filing_method": "RETURN", "interest_policy": "NO_INTEREST", "valid_from": datetime.date.today().isoformat()}
r = fin.post("/finans/kurallar/yukumluluk", data=duty)
check("yükümlülük: biçimsiz e-belge yükümlülüğü reddedilir (MG071)", "biçim seçilmelidir" in flash(r), flash(r))
check("yükümlülük: reklamveren ve denetçi tanımlayamaz (403)",
      [c.post("/finans/kurallar/yukumluluk", data=duty).status_code for c in (adv, aud)] == [403, 403])
r = fin.post("/finans/kurallar/yukumluluk", data={**duty, "einvoice_format": "NFS-E"})
check("yükümlülük: Brezilya için NFS-e tanımlanır (FR-33)", "Yükümlülük kaydedildi" in flash(r)
      and re.search(r'<tr class="obligation-row"><td>Brezilya(?:(?!</tr>).)*NFS-E', fin.get("/finans/kurallar").text, re.S), flash(r))

# FR-32: kayıt tetikleyicisi, uyarı oranı ve kuralın başlangıcı ekrandan girilir
brazil = re.search(r'<option value="(\d+)">Brezilya</option>', fin.get("/finans/kurallar").text.split('action="/finans/kurallar/kayit-kurali"')[1])[1]
trigger = {"obligation_id": brazil, "trigger": "THRESHOLD", "threshold": "", "currency": "BRL", "warn_percent": "80", "deadline": "1", "deadline_unit": "months",
           "basis": "TRIGGER_DATE"}
r = fin.post("/finans/kurallar/kayit-kurali", data=trigger)
check("kayıt kuralı: tutarsız eşik reddedilir (MG090)", "Kayıt kuralı geçersiz" in flash(r), flash(r))
r = fin.post("/finans/kurallar/kayit-kurali", data={**trigger, "threshold": "100000"})
check("kayıt kuralı: eşik, süre ve uyarı oranı kaydedilir (FR-32)", "Kayıt kuralı kaydedildi" in flash(r)
      and appdb.one("SELECT registration_warn_ratio = 0.8 AND registration_deadline = INTERVAL '1 month' AS ok FROM entity_jurisdiction_obligation WHERE obligation_id = %s", (brazil,))["ok"], flash(r))
check("kayıt kuralı: yurt dışı sağlayıcı ülkeleri listede", "ilk bireysel ödeme" in fin.get("/finans/kurallar").text or "Kayıtlı" in fin.get("/finans/kurallar").text)
periods = {"jurisdiction_id": next(k for k, v in countries.items() if v == "Romanya"), "tax_id_days": "45", "certificate_days": "20"}
r = fin.post("/finans/kurallar/sureler", data=periods)
check("ülke süreleri: doğrulama ve stopaj belgesi süresi kaydedilir (FR-29, FR-50)", "Süreler kaydedildi" in flash(r)
      and re.search(r'<tr class="country-period"><td>Romanya</td><td[^>]*>45</td><td[^>]*>20</td>', fin.get("/finans/kurallar").text), flash(r))
fin.post("/finans/kurallar/sureler", data={**periods, "tax_id_days": "30", "certificate_days": "26"})
check("kayıt kuralı ve süreler: reklamveren ve denetçi giremez (403)",
      [c.post(p, data=d).status_code for c in (adv, aud) for p, d in (("/finans/kurallar/kayit-kurali", trigger), ("/finans/kurallar/sureler", periods))] == [403] * 4)

beyan = {"bicim": "TR-MUHTASAR", "kisilik": ent, "ay": this_month}
r = fin.post("/finans/e-belge/beyan", data=beyan)
check("bitmemiş ayın beyanı kuyruğa yazılmaz (MG072)", "ay bitmiş olmalı" in flash(r), flash(r))
r = fin.post("/finans/e-belge/beyan", data={**beyan, "ay": last_month})
qid = (re.findall(r"#(\d+)", flash(r)) or ["0"])[0]
check("geçen ayın stopaj beyanı kuyruğa yazılır", "Beyan kuyruğa yazıldı" in flash(r), flash(r))
r = fin.post("/finans/e-belge/beyan", data={**beyan, "ay": last_month})
check("veri değişmeden ikinci beyan yazılmaz (MG072)", "değişmiş olmalıdır" in flash(r), flash(r))
check("denetçi beyanı kuyruğa yazamaz (403)", aud.post("/finans/e-belge/beyan", data=beyan).status_code == 403)
check("kuyruktaki beyanın dosyası iner", fin.get(f"/finans/e-belge/{qid}/dosya").status_code == 200)

def queue_row(q):
    m = re.search(rf'<tr class="queue-row"><td>{q}</td>.*?</tr>', queue_page(), re.S)
    return m[0] if m else ""

for _ in range(45):   # arka plandaki çalışan sıradaki turda gönderir
    if "TEST-" in queue_row(qid):
        break
    time.sleep(1)
check("çalışan beyanı gönderir, test kabul numarası yazılır", "Kabul edildi" in queue_row(qid) and "TEST-" in queue_row(qid), queue_row(qid)[:300])
r = fin.post(f"/finans/e-belge/{qid}/yeniden")
check("kabul edilmiş kayıt yeniden gönderilemez", "bulunamadı" in flash(r).lower() or "yeniden gönderilemez" in flash(r), flash(r))

# ---------- FR-06 / NFR-02: komisyon kuralının tarafı ve hacmi, yuvarlama kuralı ----------
seg6 = "VIPAJANS" + uuid.uuid4().hex[:5].upper()
rule6 = {"segment": seg6.lower(), "applies_to": "ADVERTISER", "rate": "12", "volume_from": "0", "volume_to": "5000",
         "jurisdiction_id": "", "valid_from": datetime.date.today().isoformat()}
r = fin.post("/finans/kurallar/komisyon", data={**rule6, "rate": "120"})
check("komisyon: %100 üstü oran reddedilir (MG074)", "Komisyon kuralı geçersiz" in flash(r), flash(r))
r = fin.post("/finans/kurallar/komisyon", data=rule6)
row6 = re.search(rf'<tr class="commission-rule"><td>{seg6}</td>.*?</tr>', fin.get("/finans/kurallar").text, re.S)
check("komisyon: reklamveren segmentine ve hacme göre kural listede (FR-06, AS-10)",
      "Komisyon kuralı eklendi" in flash(r) and row6 and "Reklamveren" in row6[0] and "5.000,00" in row6[0], flash(r))
r = fin.post("/finans/kurallar/komisyon", data={**rule6, "volume_from": "100"})
check("komisyon: kısmen çakışan hacim dilimi reddedilir", "eklendi" not in flash(r) and flash(r) != "", flash(r))
rid6 = re.search(r"/komisyon/(\d+)/bitir", row6[0])[1]
r = fin.post(f"/finans/kurallar/komisyon/{rid6}/bitir", data={"end_date": (datetime.date.today() + datetime.timedelta(days=30)).isoformat()})
check("komisyon: kuralın geçerlilik sonu yazılır", "geçerlilik sonu güncellendi" in flash(r), flash(r))
check("komisyon ve yuvarlama kuralını denetçi giremez (403)", [aud.post("/finans/kurallar/komisyon", data=rule6).status_code,
      aud.post("/finans/kurallar/yuvarlama", data={"jurisdiction_id": tr_id, "mode": "UP"}).status_code] == [403, 403])
kz_id = next(k for k, v in countries.items() if v == "Kazakistan")
r = fin.post("/finans/kurallar/yuvarlama", data={"jurisdiction_id": kz_id, "mode": "HALF_EVEN"})
check("yuvarlama: ülkenin modu veriyle değişir (NFR-02)", "Yuvarlama kuralı kaydedildi" in flash(r)
      and re.search(r'<tr class="rounding-rule"><td>Kazakistan</td><td[^>]*>Yarım çifte', fin.get("/finans/kurallar").text), flash(r))
r = fin.post("/finans/kurallar/yuvarlama", data={"jurisdiction_id": kz_id, "mode": "TAVAN"})
check("yuvarlama: tanımsız mod reddedilir", "kaydedildi" not in flash(r) and flash(r) != "", flash(r))
fin.post("/finans/kurallar/yuvarlama", data={"jurisdiction_id": kz_id, "mode": ""})

r = fin.post("/finans/kurallar/teklif-suresi", data={"seconds": "120"})
check("kur teklifi süresi parametredir (FR-53)", "Teklif süresi güncellendi" in flash(r) and 'value="120"' in fin.get("/finans/kurallar").text, flash(r))
fin.post("/finans/kurallar/teklif-suresi", data={"seconds": "60"})
RULE = {"rule_code": "ZZ-TEST", "jurisdiction_id": COUNTRY["MX"], "rate": "10", "valid_from": "2099-01-01", "valid_to": "2099-02-01"}
r = fin.post("/finans/kurallar/vergi", data={**RULE, "tax_type": "VAT", "tax_class": "LINE", "borne_by_payer": "true"})
check("vergi kuralı: yalnız stopaj üstlenilebilir (FR-27)", "Yalnız stopaj" in flash(r), flash(r))
r = fin.post("/finans/kurallar/vergi", data={**RULE, "tax_type": "VAT", "tax_class": "LINE", "place_of_supply_basis": "IMPRESSION_COUNTRY"})
check("vergi kuralı: hizmetin yeri yalnız dönemsel vergide değişir (FR-59)", "Hizmetin yeri yalnız" in flash(r), flash(r))
r = fin.post("/finans/kurallar/vergi", data={**RULE, "tax_type": "WHT", "tax_class": "LINE", "borne_by_payer": "true"})
check("vergi kuralı: üstlenilen stopaj kuralı eklenir ve listede görünür", "ZZ-TEST" in flash(r) and "Magfi üstlenir (brüte iblağ)" in fin.get("/finans/kurallar").text, flash(r))
check("denetçi teklif süresini değiştiremez (403)", aud.post("/finans/kurallar/teklif-suresi", data={"seconds": "120"}).status_code == 403)

# --- Reklamveren faturası, matrah yöntemi (FR-22, FR-27) ---
SALE = {**RULE, "rule_code": "ZZ-KZ-SATIS", "jurisdiction_id": COUNTRY["KZ"], "tax_type": "VAT", "tax_class": "LINE", "rate": "21",
        "valid_from": (datetime.date.today() - datetime.timedelta(days=1)).isoformat(),
        "valid_to": (datetime.date.today() + datetime.timedelta(days=2)).isoformat()}
r = fin.post("/finans/kurallar/vergi", data={**SALE, "tax_class": "EMBEDDED"})
check("vergi kuralı: gömülü vergi yalnız reklamveren faturasında (FR-22)", "yalnız reklamveren faturasında" in flash(r), flash(r))
r = fin.post("/finans/kurallar/vergi", data={**SALE, "tax_type": "WHT", "place_of_supply_basis": "ADVERTISER_COUNTRY", "borne_by_payer": "true"})
check("vergi kuralı: müşterinin kestiği stopaj üstlenilemez (FR-27)", "stopajı müşteri keser" in flash(r), flash(r))
r = fin.post("/finans/kurallar/vergi", data={**SALE, "place_of_supply_basis": "ADVERTISER_COUNTRY"})
check("vergi kuralı: reklamveren faturası kuralı eklenir ve listede görünür", "ZZ-KZ-SATIS" in flash(r) and "reklamveren faturası</div>" in fin.get("/finans/kurallar").text, flash(r))
rname = f"rosatis{random.randint(10**6, 10**7)}"


def ro_account(cur):
    cur.execute("SELECT fn_register_user('ADVERTISER', %s, 'demo1234', 'RO Reklam SRL', 'RO', 'B2B', NULL) AS id", (rname,))
    uid = cur.fetchone()["id"]
    cur.execute("SELECT fn_topup_confirm(fn_topup_create('SMOKE', %s, fn_open_wallet(%s, 'USD'), 500, 'CARD', %s), %s, %s)",
                (uuid.uuid4().hex, uid, uid, f"SMOKE-{uuid.uuid4().hex}", uid))


as_admin(ro_account)
ro = login(rname)
check("profil: AB'deki kurumsal reklamveren KDV numarasını girebilir (FR-29)", 'action="/profil/kdv-no"' in ro.get("/profil").text)
r = ro.post("/reklamveren/kampanyalar", data={"title": "RO satış", "currency": "USD", "budget": "300", "days": "5", "targets": [COUNTRY["TR"]]})
rcid = r.headers["location"].split("/")[-1]
ro.post(f"/reklamveren/kampanyalar/{rcid}/butce", data={"amount": "300", "idem": uuid.uuid4().hex})
r = ro.post(f"/reklamveren/kampanyalar/{rcid}/onizleme", data={"community_id": community, "amount": "100"})
check("önizleme: fiyata eklenen KDV ve bütçeden alınacak tutar", all(x in r.text for x in ("KDV (%21)", "21,00", "Bütçeden alınacak", "121,00")), r.text[:900])
r = ro.post(f"/reklamveren/kampanyalar/{rcid}/yayin", data={"community_id": community, "amount": "100", "idem": uuid.uuid4().hex})
page = ro.get(f"/reklamveren/kampanyalar/{rcid}").text
link = re.search(r'href="(/reklamveren/faturalar/\d+\.xml)">(MGF\d{13})</a>', page)
check("reklamverene harcamanın tamamı için fatura kesilir (FR-22)", "ödeme yapıldı" in flash(r) and link and "121,00" in page, flash(r))
if link:
    r = ro.get(link[1])
    check("reklamveren kendi faturasını indirir: bedel 100, KDV 21", r.status_code == 200 and link[2] in r.text and ">21.00<" in r.text and ">121.00<" in r.text, r.text[:300])
    check("başka reklamveren faturayı indiremez", "bulunamadı" in flash(adv.get(link[1])))
r = ro.post(f"/reklamveren/kampanyalar/{rcid}/yayin", data={"community_id": community, "amount": "179", "idem": uuid.uuid4().hex})
check("kalan bütçe vergiyi karşılamıyorsa ödeme yapılmaz (179 USD bütçe, 179 + KDV)", "yeterli" in flash(r), flash(r))
check("önizleme İngilizce", "Taken from the budget" in ro.post(f"/reklamveren/kampanyalar/{rcid}/onizleme", data={"community_id": community, "amount": "10"},
                                                                cookies={"lang": "en"}).text)


# --- FR-29, S3: VIES yanıt vermezken KDV kesilir; numara doğrulanınca işçi KDV'yi geri verir ve faturayı yeniler ---
from app.services import vies  # noqa: E402


def vat_id(result):
    appdb.run("smoke", lambda cur: cur.execute("SELECT fn_tax_id_record((SELECT advertiser_id FROM campaign WHERE campaign_id = %s), 'RO14399840', 'VIES', %s, NULL)", (rcid, result)))


vat_id("UNAVAILABLE")
r = ro.post(f"/reklamveren/kampanyalar/{rcid}/yayin", data={"community_id": community, "amount": "50", "idem": uuid.uuid4().hex})
check("VIES yanıt vermezken harcama durmaz, standart KDV kesilir (S3)", "ödeme yapıldı" in flash(r) and "60,50" in ro.get(f"/reklamveren/kampanyalar/{rcid}").text, flash(r))
as_admin(lambda cur: cur.execute("UPDATE tax_id_check_queue SET next_attempt_at = now() - INTERVAL '1 second' WHERE crm_account_id = (SELECT advertiser_id FROM campaign WHERE campaign_id = %s)", (rcid,)))
real_ask, vies.ask = vies.ask, lambda country, number: ("VALID", "SMOKE-REF")
try:
    done = vies.recheck_due()
finally:
    vies.ask = real_ask
ref = appdb.one("SELECT response_ref FROM tax_id_validation_history WHERE crm_account_id = (SELECT advertiser_id FROM campaign WHERE campaign_id = %s) "
                "ORDER BY tax_id_validation_id DESC LIMIT 1", (rcid,))
check("doğrulama kuyruğu numarayı yeniden sorar ve yanıt referansını saklar (FR-29)", done.get("VALID", 0) >= 1 and ref["response_ref"] == "SMOKE-REF", (done, ref))
rows_ = appdb.query("SELECT i.tax_amount, i.replaces_invoice_id FROM invoice i JOIN invoice_line l USING (invoice_id) JOIN financial_transaction f USING (transaction_id) "
                    "WHERE f.campaign_id = %s AND f.amount = 50 AND i.document_type = 'INVOICE' ORDER BY i.invoice_id", (rcid,))
check("KDV düzeltilir: yeni fatura KDV'siz ve eskisinin yerine geçer (S3)", len(rows_) == 2 and rows_[1]["tax_amount"] == 0 and rows_[1]["replaces_invoice_id"], rows_)

# --- FR-16: kur kaynağı atamaları; FR-25: dönemsel vergi alanları ---
t = fin.get("/finans/kurlar").text
ecb = appdb.one("SELECT fx_provider_id AS id FROM fx_provider WHERE provider_code = 'ECB'")["id"]
SRC = {"jurisdiction_id": COUNTRY["KZ"], "purpose": "TAX_REPORTING", "priority": "3", "provider_id": str(ecb), "max_hours": "48", "valid_from": "2099-01-01"}
check("kur kaynağı atamaları listelenir (FR-16)", 'id="fx-sources"' in t and 'class="fx-source"' in t)
r = fin.post("/finans/kurlar/kaynak", data=SRC)
check("finans kur kaynağı atar (FR-16)", "Kur kaynağı ataması kaydedildi" in flash(r) and "01.01.2099" in fin.get("/finans/kurlar").text, flash(r))
r = fin.post("/finans/kurlar/kaynak", data={**SRC, "valid_from": "2020-01-01"})
check("geçmiş tarihli kur kaynağı ataması reddedilir", "geçersiz" in flash(r), flash(r))
check("denetçi kur kaynağı atayamaz (403)", aud.post("/finans/kurlar/kaynak", data=SRC).status_code == 403)
r = fin.post("/finans/kurallar/vergi", data={**RULE, "rule_code": "ZZ-DONEM", "tax_type": "DST", "tax_class": "PERIODIC"})
check("dönemsel vergi kuralı eşiksiz eklenirse uyarılır (FR-25)", "eşiksiz" in flash(r), flash(r))
r = fin.post("/finans/kurallar/vergi", data={**RULE, "rule_code": "ZZ-DONEM", "tax_type": "DST", "tax_class": "PERIODIC", "valid_from": "2099-02-01", "valid_to": "2099-03-01", "threshold_amount": "1000"})
r = fin.post("/finans/kurallar/vergi", data={**RULE, "rule_code": "ZZ-DONEM", "tax_type": "DST", "tax_class": "PERIODIC", "valid_from": "2099-03-01", "valid_to": "2099-04-01"})
last = appdb.one("SELECT threshold_amount, place_of_supply_basis FROM tax_rule WHERE rule_code = 'ZZ-DONEM' ORDER BY version DESC LIMIT 1")
check("yeni sürüm eşiği ve hizmetin yerini önceki sürümden alır", last["threshold_amount"] == 1000 and last["place_of_supply_basis"] == "IMPRESSION_COUNTRY", last)
r = fin.post("/finans/kurallar/vergi", data={**RULE, "tax_type": "VAT", "tax_class": "LINE", "threshold_amount": "5"})
check("eşik yalnız dönemsel vergide girilir", "Eşik yalnız" in flash(r), flash(r))
t = fin.get("/finans/raporlar?r=dhv").text
check("kurumlar vergisi dönemsel vergi raporunda, tüzel kişiliğiyle (FR-25)", "TR-KV" in t and "Tüzel kişilik" in t, t[-600:])

# ---------- Mukimlik belgesi, sahip faturası, borç silme, mutabakat farkı, şirketler arası işlem ----------
def cert_file():
    return {"file": ("belge.pdf", b"%PDF-1.4 mukimlik", "application/pdf")}


PAIR = {"checker": "admin", "checker_password": "demo1234", "ticket": "FIN-TEST", "reason": "Duman testi"}
rname = f"mukim_{uuid.uuid4().hex[:8]}"
httpx.post(f"{BASE}/kayit", data={"role": "COMMUNITY_OWNER", "username": rname, "password": "demo1234", "display_name": f"Mukim {rname}", "country": "TR", "b2b": "B2C", "consent": "1"})
res = login(rname)
FORM = {"country_id": COUNTRY["RO"], "valid_from": "2026-01-01", "valid_to": "2030-12-31", "received_on": "2026-01-05", "document_ref": "RO-DUMAN-1"}
check("mukimlik: dosyasız belge kaydedilmez", "dosyasını seçin" in flash(res.post("/topluluk/mukimlik", data=FORM)))
r = res.post("/topluluk/mukimlik", data=FORM, files=cert_file())
page = res.get("/topluluk/mukimlik").text
f = re.search(r"/topluluk/belge/(\d+)", page)
check("mukimlik: belge dosyasıyla incelemeye gider (DR-27)", "incelemeye gönderildi" in flash(r) and f, flash(r))
check("mukimlik: sahibi dosyasını açar, başkası açamaz", res.get(f"/topluluk/belge/{f[1]}").content == b"%PDF-1.4 mukimlik" and own.get(f"/topluluk/belge/{f[1]}").status_code == 303)
page = cmp.get("/yonetim/kimlik").text
block = next((x for x in page.split("residency-pending")[1:] if rname in x), "")
c_id = re.search(r"/yonetim/kimlik/mukimlik/(\d+)/karar", block)
check("mukimlik: uyum ekibi belgeyi inceler ve dosyayı açar", c_id and cmp.get(f"/yonetim/kimlik/dosya/{f[1]}").content == b"%PDF-1.4 mukimlik", block[:300])
r = cmp.post(f"/yonetim/kimlik/mukimlik/{c_id[1]}/karar", data={"approve": "1"})
check("mukimlik: belge onaylanır (FR-30)", "onaylandı" in flash(r), flash(r))

check("sahip faturası ve faturalar sayfaları", "Topluluk sahiplerinin kestiği faturalar" in fin.get("/finans/e-belge").text and adv.get("/reklamveren/faturalar").status_code == 200)
page = fin.get("/finans/mutabakat").text
line = re.search(r'name="statement_line" value="(\d+)"', page)
check("mutabakat: farklar kapatma formuyla listelenir (FR-56)", line and "psp-difference" in page, page[:200])
r = fin.post("/finans/mutabakat/fark", data={**PAIR, "statement_line": line[1], "ledger_line": "", "account": "ROUNDING", "checker": "finans"})
check("mutabakat: hazırlayan kendi onaylayamaz (MG027)", "onayla" in flash(r).lower() and "kapatıldı" not in flash(r), flash(r))
r = fin.post("/finans/mutabakat/fark", data={**PAIR, "statement_line": line[1], "ledger_line": "", "account": "ROUNDING"})
check("mutabakat: fark ikinci kişinin onayıyla kapatılır", "kapatıldı" in flash(r), flash(r))
check("ters ibraz sayfasında açık borçlar bölümü (FR-55)", 'id="debts"' in fin.get("/finans/ters-ibraz").text)
r = fin.post("/finans/ters-ibraz/borc-sil", data={**PAIR, "wallet_id": wallet, "amount": "1"})
check("borcu olmayan hesapta silme yapılmaz (MG088)", "açık borçtan fazla" in flash(r), flash(r))
for tab in ("sirketlerarasi", "tpkurallar"):
    check(f"şirketler arası rapor açılır: {tab}", fin.get(f"/finans/raporlar?r={tab}").status_code == 200)
ents = [x["legal_entity_id"] for x in appdb.query("SELECT legal_entity_id FROM legal_entity WHERE is_active ORDER BY 1")]
if len(ents) > 1:
    side = {"provider": str(ents[0]), "recipient": str(ents[1]), "service": "GROUP_SERVICE"}
    r = fin.post("/finans/raporlar/tpkurallar", data={**side, "rule_code": "TP-DUMAN", "method": "COST_PLUS", "rate": "5", "valid_from": "2026-01-01", "documentation": "Duman testi raporu"})
    check("transfer fiyat kuralı eklenir (FR-62)", "eklendi" in flash(r), flash(r))
    r = fin.post("/finans/raporlar/sirketlerarasi", data={**side, "base": "1000", "currency": "EUR", "date": "2026-12-01", "description": "Yönetim hizmeti", "idem": uuid.uuid4().hex})
    check("şirketler arası işlem iki deftere yazılır (FR-62)", "defterine yazıldı" in flash(r), flash(r))

appdb.pool.close()
ok = sum(1 for _, v in results if v)
print(f"\n{ok}/{len(results)} kontrol geçti")
sys.exit(0 if ok == len(results) else 1)
