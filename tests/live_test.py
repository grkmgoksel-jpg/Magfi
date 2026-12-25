"""Canlı kullanım uçtan uca: sunucuyu LIVE_MODE=1 ile kendisi açar; havale, banka ödeme emri, iade ve e-belge sonucunu dener.

Demo verili veritabanı gerekir (scripts/setup_db.py --demo). Aynı veritabanında başka Magfi sunucusu çalışmamalıdır:
test modundaki bir sunucunun işçisi e-belgeleri kendiliğinden kabul eder.
Kullanım:  python tests/live_test.py [port]
"""
import io
import json
import os
import pathlib
import re
import subprocess
import sys
import tempfile
import time
import urllib.parse
import uuid
import xml.etree.ElementTree as ET

import httpx
from openpyxl import Workbook, load_workbook

for _s in (sys.stdout, sys.stderr):
    if hasattr(_s, "reconfigure"):
        _s.reconfigure(encoding="utf-8", errors="replace")
ROOT = pathlib.Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT))
PORT = sys.argv[1] if len(sys.argv) > 1 else "8017"
BASE = f"http://127.0.0.1:{PORT}"
# Dışarı mesaj gitmesin, ağ gerekmesin
os.environ.update(LIVE_MODE="1", DEV_MODE="1", SANCTIONS_SOURCE="test", FX_AUTO_FETCH="0", TELEGRAM_BOT_TOKEN="", SMTP_HOST="", PYTHONUNBUFFERED="1")
from app import db  # noqa: E402

results = []
XLSX = "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet"


def check(name, cond, info=""):
    results.append(bool(cond))
    print(("  OK  " if cond else "  HATA") + f"  {name}" + (f"  [{info}]" if info and not cond else ""))


def flash(r):
    raw = next((c.split("=", 1)[1].split(";")[0] for c in r.headers.get_list("set-cookie") if c.startswith("flash=")), None)
    return json.loads(urllib.parse.unquote(raw.strip('"')))[1] if raw else ""


def login(user):
    c = httpx.Client(base_url=BASE, timeout=20, cookies={"lang": "tr"}, limits=httpx.Limits(keepalive_expiry=2))
    r = c.post("/giris", data={"username": user, "password": "demo1234"})
    check(f"{user} giriş", r.status_code == 303 and "magfi_session" in r.headers.get("set-cookie", ""), r.text[:200])
    return c


def one(sql, *a):
    return db.one(sql, a or None)


def run():
    adv, own, fin, aud, adm = (login(u) for u in ("reklamveren", "topluluk", "finans", "denetci", "admin"))
    tag = uuid.uuid4().hex[:8].upper()

    # ---------- Şirket hesabı ----------
    acc = {"currency": "USD", "bank_name": "Örnek Banka", "account_no": "TR33 0006 1005 1978 6457 8413 26", "bic": "TGBATRIS"}
    check("bozuk IBAN reddedilir (MG078)", "geçersiz" in flash(fin.post("/finans/banka/hesap", data={**acc, "account_no": "TR330006100519786457841327"})))
    check("yönetici ve denetçi hesap tanımlayamaz (403)", {c.post("/finans/banka/hesap", data=acc).status_code for c in (adm, aud)} == {403})
    for cur in ("USD", "TRY"):
        fin.post("/finans/banka/hesap", data={**acc, "currency": cur})
    check("hesap ekranda görünür", "TR330006100519786457841326" in fin.get("/finans/banka").text)
    check("denetçi banka sayfasını görür, işlem formu görmez", aud.get("/finans/banka").status_code == 200 and "Hesabı kaydet" not in aud.get("/finans/banka").text)
    check("reklamveren banka sayfasını açamaz (403)", adv.get("/finans/banka").status_code == 403)

    # ---------- Havale ile yükleme ----------
    page = adv.get("/reklamveren/bakiye-yukle").text
    wallet = re.search(r'<option value="(\d+)">USD', page)[1]
    check("canlıda kart seçeneği yok", 'value="CARD"' not in page)
    base = {"wallet_id": wallet, "amount": "250", "method": "BANK_TRANSFER"}
    check("canlıda kart isteği reddedilir", "Kart ödemesi" in flash(adv.post("/reklamveren/bakiye-yukle", data={**base, "method": "CARD", "idem": uuid.uuid4().hex})))

    def topup():
        loc = adv.post("/reklamveren/bakiye-yukle", data={**base, "idem": uuid.uuid4().hex}).headers["location"]
        return int(loc.rsplit("/", 1)[1]), loc, re.search(r"MGF\d{10}", adv.get(loc).text)[0]

    def balance():
        return one("SELECT available_balance AS b FROM wallet WHERE wallet_id = %s", int(wallet))["b"]

    def status(t):
        return one("SELECT status FROM topup WHERE topup_id = %s", t)["status"]
    (t1, loc, code1), (t2, _, code2), (t3, _, _) = topup(), topup(), topup()
    before = balance()
    r = adv.post(loc, data={"result": "ok", "card_country": "TR"})
    check("reklamveren kendi ödemesini onaylayamaz", "yalnız finans" in flash(r) and status(t1) == "PENDING" and balance() == before, flash(r))
    check("havale bilgileri: hesap ve kod görünür", "TR330006100519786457841326" in adv.get(loc).text and code1 != code2)
    r = fin.post(f"/finans/banka/havale/{t1}/onayla", data={"amount": "249", "currency": "USD", "reference": f"D1-{tag}"})
    check("tutar tutmazsa onaylanmaz (MG079)", "eşleşmiyor" in flash(r) and status(t1) == "PENDING", flash(r))
    r = fin.post(f"/finans/banka/havale/{t1}/onayla", data={"amount": "250,00", "currency": "USD", "reference": f"D1-{tag}"})
    fee = one("SELECT fee_amount AS f FROM topup WHERE topup_id = %s", t1)["f"]
    check("finans onayıyla bakiye yüklenir", status(t1) == "CONFIRMED" and balance() == before + 250 - fee, flash(r))
    ws = (wb := Workbook()).active
    for row in (["psp_reference", "amount", "currency", "value_date", "description"],
                [f"D2-{tag}", "250,00", "USD", "2026-12-25", f"kuzey kahve {code2[:7]} {code2[7:]}"], [f"D3-{tag}", 40, "USD", "2026-12-25", "kodsuz havale"],
                [f"D4-{tag}", -10, "USD", "2026-12-25", "masraf"], [f"D2-{tag}", 250, "USD", "2026-12-25", code2]):
        ws.append(row)
    wb.save(buf := io.BytesIO())
    r = fin.post("/finans/banka/ekstre", files={"file": ("ekstre.xlsx", buf.getvalue(), XLSX)})
    msgs = re.findall(r'class="statement-row".*?<span class="small">([^<]*)', r.text, re.S)
    check("ekstre: kodlu havale onaylanır, kodsuz ve giden satır atlanır, mükerrer yüklenmez", status(t2) == "CONFIRMED" and len(msgs) == 4 and msgs[0] == "Onaylandı"
          and "kodu yok" in msgs[1] and "Giden" in msgs[2] and "Daha önce" in msgs[3] and balance() == before + 2 * (250 - fee), msgs)
    fin.post(f"/finans/banka/havale/{t3}/reddet", data={"reason": "Havale gelmedi"})
    check("reddedilen havale Başarısız olur, reklamverene gerekçeyle bildirilir", status(t3) == "FAILED" and "Havale gelmedi" in adv.get("/bildirimler").text)

    # ---------- İade: ödeme emri ----------
    r = adv.post(f"/reklamveren/odemeler/{t1}/iade", data={"amount": "50", "reason": "canlı test", "idem": uuid.uuid4().hex})
    o = one("SELECT * FROM bank_order WHERE topup_id = %s", t1)
    check("iade ödeme emri olur, 'gönderildi' denmez", o and o["status"] == "READY" and "banka transferiyle" in flash(r), flash(r))
    fin.post(f"/finans/banka/emir/{o['bank_order_id']}", data={"result": "paid", "reference": f"G1-{tag}"})
    check("iade ödenince kullanıcıya bildirilir", one("SELECT count(*) AS n FROM notification WHERE related_type = 'TOPUP' AND related_id = %s AND template_code = 'REFUND_COMPLETED'", t1)["n"] == 1)

    # ---------- Çekim: dosya, sonuç ----------
    page = own.get("/topluluk/cekim").text
    ow = int(re.search(r'<option value="(\d+)">TRY', page)[1])
    start = one("SELECT available_balance AS b FROM wallet WHERE wallet_id = %s", ow)["b"]
    iban, wids = "TR330006100519786457841326", []
    for _ in range(2):
        r = own.post("/topluluk/cekim", data={"wallet_id": ow, "amount": "100", "account_no": iban, "idem": uuid.uuid4().hex})
        if "/dogrula" in r.headers.get("location", ""):
            code = re.search(r"doğrulama kodunuz: (\d{6})", own.get("/gelistirici/gelen-kutusu").text)[1]
            r = own.post(r.headers["location"], data={"code": code})
        wids.append(one("SELECT max(withdrawal_id) AS w FROM withdrawal WHERE wallet_id = %s", ow)["w"])
    st = [one("SELECT status FROM withdrawal WHERE withdrawal_id = %s", w)["status"] for w in wids]
    check("çekim ödeme sırasına alınır, tamamlandı denmez", st == ["PROCESSING"] * 2 and "ödeme sırasına" in flash(r), (st, flash(r)))
    r = fin.post("/finans/banka/odeme-dosyasi", data={"currency": "TRY"})
    batch = one("SELECT max(batch_no) AS b FROM bank_order")["b"]
    x = fin.get(f"/finans/banka/odeme-dosyasi/{batch}.xml")
    ns = {"p": "urn:iso:std:iso:20022:tech:xsd:pain.001.001.03"}
    doc = ET.fromstring(x.content)
    refs = [e.text for e in doc.findall(".//p:EndToEndId", ns)]
    check("ödeme dosyası (pain.001): çekimler, hesap ve toplam", all(f"MGF-C{w}" in refs for w in wids) and iban in x.text
          and int(doc.findtext(".//p:NbOfTxs", None, ns)) == len(refs), refs)
    sheet = load_workbook(io.BytesIO(fin.get(f"/finans/banka/odeme-dosyasi/{batch}.xlsx").content)).active
    check("ödeme dosyası Excel olarak da iner", sheet.max_row == len(refs) + 1)
    check("hesap numaralı dosyayı yalnız finans indirir (403)", {c.get(f"/finans/banka/odeme-dosyasi/{batch}.xml").status_code for c in (aud, adm, own)} == {403})
    check("aynı çekim ikinci dosyaya girmez (MG080)", "uygun durumda değil" in flash(fin.post("/finans/banka/odeme-dosyasi", data={"currency": "TRY"})))
    ids = [one("SELECT bank_order_id AS i FROM bank_order WHERE withdrawal_id = %s", w)["i"] for w in wids]
    check("sonucu denetçi işleyemez (403)", aud.post(f"/finans/banka/emir/{ids[0]}", data={"result": "paid", "reference": "X"}).status_code == 403)
    fin.post(f"/finans/banka/emir/{ids[0]}", data={"result": "paid", "reference": f"E1-{tag}"})
    fin.post(f"/finans/banka/emir/{ids[1]}", data={"result": "failed", "reason": "Hesap kapalı"})
    st = [one("SELECT status FROM withdrawal WHERE withdrawal_id = %s", w)["status"] for w in wids]
    end = one("SELECT available_balance AS b, held_balance AS h FROM wallet WHERE wallet_id = %s", ow)
    check("ödenen çekim tamamlanır, ödenemeyen bakiyeye döner", st == ["COMPLETED", "FAILED"] and end["b"] == start - 100, (st, start, end))

    # ---------- e-Belge ----------
    q = None
    for _ in range(40):   # işçi 3 saniyede bir çalışır
        q = one("SELECT queue_id FROM external_compliance_queue WHERE status = 'PENDING' AND prepared_at IS NOT NULL ORDER BY 1 LIMIT 1")
        if q:
            break
        time.sleep(0.5)
    check("e-belge üretilir ve 'dosya hazır' olur; kendiliğinden kabul edilmez", q and "Dosya hazır" in fin.get("/finans/e-belge").text)
    if q:
        url = f"/finans/e-belge/{q['queue_id']}"
        check("hazır belgenin dosyası iner", fin.get(url + "/dosya").status_code == 200)
        fin.post(url + "/sonuc", data={"result": "ok", "value": f"GIB-{tag}"})
        r = one("SELECT status, external_ref FROM external_compliance_queue WHERE queue_id = %s", q["queue_id"])
        check("otoritenin numarası girilince kabul edilir", (r["status"], r["external_ref"]) == ("ACCEPTED", f"GIB-{tag}"), r)
    check("hiçbir kayıt sahte TEST- numarası almaz", one("SELECT count(*) AS n FROM external_compliance_queue WHERE external_ref LIKE 'TEST-%%' AND updated_at > now() - INTERVAL '10 minutes'"
                                                       )["n"] == 0)
    for c, paths in ((fin, ("/finans", "/finans/banka", "/finans/kurlar", "/finans/e-belge", "/finans/mutabakat")), (adv, ("/reklamveren/bakiye-yukle",)), (adm, ("/yonetim/supheli",))):
        for p in paths:
            r = c.get(p)
            check(f"GET {p}", r.status_code == 200 and "Test modu" not in r.text, r.status_code)
    check("mutabakat: cüzdan, emanet ve yevmiye 0 sapma", sum(one(f"SELECT count(*) AS n FROM {v}")["n"] for v in ("v_recon_wallet_ledger", "v_recon_escrow", "v_recon_journal_balance")) == 0)


log = tempfile.TemporaryFile()
server = subprocess.Popen([sys.executable, "-m", "uvicorn", "app.main:app", "--port", PORT, "--timeout-keep-alive", "15"], cwd=ROOT, stdout=log, stderr=log)
try:
    for _ in range(60):
        try:
            if httpx.get(BASE + "/giris", timeout=2).status_code == 200:
                break
        except httpx.HTTPError:
            time.sleep(0.5)
    db.pool.open()
    run()
finally:
    server.terminate()
    server.wait(15)
    db.pool.close()
    if not results or not all(results):
        log.seek(0)
        print(log.read().decode("utf-8", "replace")[-3000:])
print(f"\n{sum(results)}/{len(results)} kontrol geçti")
sys.exit(0 if results and all(results) else 1)
