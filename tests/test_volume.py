"""S19 (Performans ve Raporlama Yükü) süre bacağı.

NFR-08, NFR-09: büyük defter hacminde kritik işlem ve rapor süreleri (p95), hacim artınca süre büyümesi.

Demo veritabanının bir kopyası (magfi_hacim_<süreç no>) açılır; kopyaya 24 aya yayılmış sentetik ama dengeli geçmiş
yüklenir (yevmiye kaydı başına iki defter satırı, sentetik kasa hesapları arasında; işlem tablosuna da satır). Her hacim
adımında ölçülür:
    · kritik işlemler: bakiye yükleme (oluştur + PSP onayı), harcama (kampanya emaneti + yayın ödemesi), çekim talebi
      — her biri uygulamanın yazma ayarlarıyla (app/db.py WRITE_SETTINGS) bir transaction içinde çalışır ve geri alınır
      (demo bakiyeleri tükenmesin); süre veritabanı işidir
    · standart raporlar: Finans › Raporlar'daki bütün raporların ekran sorgusu (en çok SCREEN_ROWS satır); raporun
      tamamı "Hazırla ve bildir" ile arka planda üretilir, süresi bilgi olarak yazılır
Hedefler: kritik işlem p95 ≤ 3 sn, rapor ekranı ≤ 30 sn (NFR-08); hacim k katına çıkınca p95 k kattan çok daha az büyür
(NFR-09: aynı kod, bölümleme ve indeksle). Sonunda kopya silinir. Demo veritabanına bağlı sunucu kapalı olmalıdır
(kopya şablondan açılır).

    python tests/test_volume.py                       # 100 bin ve 1 milyon defter satırı (10 kat)
    python tests/test_volume.py --steps 1000000,10000000,50000000   # yeterli disk olan makinede referans yük
"""
import argparse
import datetime as dt
import os
import shutil
import statistics
import sys
import time
import uuid

import psycopg
from psycopg import sql

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, ROOT)
sys.path.insert(0, os.path.join(ROOT, "scripts"))
import pg_backup as pg  # noqa: E402
from app.config import settings  # noqa: E402
from app.db import WRITE_SETTINGS  # noqa: E402
from app.routes.finance import REPORTS, SCREEN_ROWS, YEAR_REPORTS  # noqa: E402

ap = argparse.ArgumentParser()
ap.add_argument("--steps", default="100000,1000000", help="defter satırı sayıları, virgülle (artan)")
ap.add_argument("--repeat", type=int, default=30, help="her kritik işlem kaç kez ölçülür")
ap.add_argument("--keep", action="store_true", help="kopya veritabanını silme")
args = ap.parse_args()
STEPS = [int(x) for x in args.steps.split(",")]
DB = f"magfi_hacim_{os.getpid()}"
REFERENCE = 50_000_000    # NFR-08 referans yükü (defter satırı)
PROJECTABLE = 1_000_000   # izdüşüm ancak bu kadar satırdan sonra anlamlı (altında sabit sorgu maliyeti baskın)
BYTES_PER_LINE = 700          # satır + indeks + WAL için kaba üst sınır (ölçülen ~450)
ok = total = 0


def check(name, cond, detail=""):
    global ok, total
    total += 1
    ok += bool(cond)
    print(f"  {'OK   ' if cond else 'HATA '} {name}{'' if cond else f'  → {detail}'}", flush=True)


def p95(xs):
    xs = sorted(xs)
    return xs[max(0, int(round(0.95 * len(xs))) - 1)]


free = shutil.disk_usage(ROOT).free
need = STEPS[-1] * BYTES_PER_LINE * 1.5 + 300e6
if free < need:
    sys.exit(f"Disk yetmez: {free / 1e9:.1f} GB boş, {need / 1e9:.1f} GB gerekir. --steps ile daha küçük hacim verin.")

with pg.connect("postgres", autocommit=True) as c:
    c.execute(sql.SQL("CREATE DATABASE {} TEMPLATE {}").format(sql.Identifier(DB), sql.Identifier(settings.db_name)))


def conn():
    c = psycopg.connect(host=settings.db_host, port=settings.db_port, dbname=DB, user=settings.db_admin_user,
                        password=settings.db_admin_password)
    c.execute("SELECT set_config('search_path', 'magfi, public', false), set_config('magfi.audit_key', %s, false), "
              "set_config('magfi.data_key', %s, false)", (settings.audit_key, settings.data_key))
    c.commit()
    return c


def load_to(c, target):
    """Defter satırı sayısını target'a çıkarır (2 satırlık dengeli kayıtlar, 24 aya yayılı, 2.000 sentetik hesap)."""
    have = c.execute("SELECT count(*) FROM ledger_line").fetchone()[0]
    entries = max(0, (target - have) // 2)
    if not entries:
        return
    t0 = time.time()
    c.execute("SET session_replication_role = replica")   # yükleme hızlansın; denge aşağıda mutabakatla doğrulanır
    c.execute("""INSERT INTO account (account_code, account_type, normal_side, owner_legal_entity_id, currency_code)
                 SELECT 'HACIM-' || n, 'CASH', 'DEBIT', fn_default_entity(), 'USD' FROM generate_series(1, 2000) n
                 ON CONFLICT (account_code) DO NOTHING""")
    lo, hi = c.execute("SELECT min(account_id), max(account_id) FROM account WHERE account_code LIKE 'HACIM-%'").fetchone()
    batch = 100_000
    c.execute("SELECT setseed(0.42)")   # NFR-11: her çalıştırmada aynı tutar ve hesap dağılımı
    for start in range(0, entries, batch):
        n = min(batch, entries - start)
        c.execute("""
            WITH src AS (
                SELECT g, timestamptz '2025-01-01 00:00+00' + (random() * (now() - timestamptz '2025-01-01 00:00+00')) AS at
                  FROM generate_series(1, %(n)s) g),
            je AS (
                INSERT INTO journal_entry (legal_entity_id, entry_date, entry_type, description, posted_at)
                SELECT fn_default_entity(), at::date, 'FEE', 'hacim testi', at FROM src
                RETURNING journal_entry_id, posted_at),
            amt AS (
                SELECT journal_entry_id, posted_at, round((random() * 900 + 1)::numeric, 2) AS a,
                       %(lo)s + floor(random() * (%(hi)s - %(lo)s + 1))::bigint AS d,
                       %(lo)s + floor(random() * (%(hi)s - %(lo)s + 1))::bigint AS k FROM je)
            INSERT INTO ledger_line (posted_at, journal_entry_id, line_no, account_id, currency_code, debit, credit)
            SELECT posted_at, journal_entry_id, 1, d, 'USD', a, 0 FROM amt
            UNION ALL
            SELECT posted_at, journal_entry_id, 2, k, 'USD', 0, a FROM amt""", {"n": n, "lo": lo, "hi": hi})
        c.execute("""INSERT INTO financial_transaction (occurred_at, transaction_type, amount, currency_code, status)
                     SELECT timestamptz '2025-01-01 00:00+00' + (random() * (now() - timestamptz '2025-01-01 00:00+00')),
                            'FEE', round((random() * 900 + 1)::numeric, 2), 'USD', 'POSTED'
                       FROM generate_series(1, %s)""", (n // 2,))
        c.commit()
    c.execute("SET session_replication_role = origin")
    c.execute("ANALYZE")
    c.commit()
    print(f"  · {entries * 2:,} defter satırı yüklendi ({time.time() - t0:.0f} sn)", flush=True)


def ids(c):
    one = lambda q, *a: c.execute(q, a).fetchone()[0]   # noqa: E731
    adv = one("SELECT crm_account_id FROM auth_identity WHERE provider_user_id = 'reklamveren'")
    own = one("SELECT crm_account_id FROM auth_identity WHERE provider_user_id = 'topluluk'")
    return {
        "adv": adv, "own": own,
        "adv_usd": one("SELECT wallet_id FROM wallet WHERE crm_account_id = %s AND currency_code = 'USD'", adv),
        "own_try": one("SELECT wallet_id FROM wallet WHERE crm_account_id = %s AND currency_code = 'TRY'", own),
        "camp": one("SELECT campaign_id FROM campaign WHERE advertiser_id = %s AND status = 'ACTIVE' ORDER BY campaign_id LIMIT 1", adv),
        "cm": one("SELECT community_id FROM community WHERE title = 'Teknoloji Haberleri'"),
    }


def timed(c, fn):
    t0 = time.perf_counter()
    try:
        fn()
    finally:
        c.rollback()
    return time.perf_counter() - t0


def timed_write(c, fn):
    c.execute("SELECT " + ", ".join(f"set_config('{name}', '{value}', true)" for name, value in WRITE_SETTINGS.items()))
    return timed(c, fn)


def measure(c, k):
    x = ids(c)
    key = lambda: uuid.uuid4().hex   # noqa: E731
    ops = {
        "bakiye yükleme": lambda: c.execute(
            "SELECT fn_topup_confirm(fn_topup_create('HACIM', %s, %s, 100, 'CARD', %s), %s, %s)",
            (key(), x["adv_usd"], x["adv"], "PSP-H" + key()[:8], x["adv"])),
        "harcama (emanet + yayın ödemesi)": lambda: (
            c.execute("SELECT fn_campaign_fund('HACIM', %s, %s, 5, %s)", (key(), x["camp"], x["adv"])),
            c.execute("SELECT fn_campaign_payout('HACIM', %s, %s, %s, 2, %s)", (key(), x["camp"], x["cm"], x["adv"]))),
        "çekim talebi": lambda: c.execute(
            "SELECT fn_withdrawal_request('HACIM', %s, %s, 100, 'TR33 0006 1005 1978 6457 8413 26', %s)",
            (key(), x["own_try"], x["own"])),
    }
    res = {}
    for name, fn in ops.items():
        timed_write(c, fn)   # ısınma
        res[name] = p95([timed_write(c, fn) for _ in range(args.repeat)])
    year = dt.date.today().year
    for code, (title, q, *_rest) in REPORTS.items():
        params = {"yil": year} if code in YEAR_REPORTS else {}
        runs = []
        for _ in range(3):
            t0 = time.perf_counter()
            c.execute(q + " LIMIT %(lim)s", {**params, "lim": SCREEN_ROWS + 1}).fetchall()
            runs.append(time.perf_counter() - t0)
            c.rollback()
        res[f"rapor: {title}"] = max(runs)
        t0 = time.perf_counter()
        c.execute(q, params or None).fetchall()
        res[f"arka plan: {title}"] = time.perf_counter() - t0
        c.rollback()
    return res


results = {}
try:
    with conn() as c:
        for target in STEPS:
            print(f"\n{target:,} defter satırı", flush=True)
            load_to(c, target)
            lines = c.execute("SELECT count(*) FROM ledger_line").fetchone()[0]
            recon = {v: c.execute(f"SELECT count(*) FROM {v}").fetchone()[0] for v in pg.RECON_LEDGER}
            c.rollback()
            check(f"{lines:,} satırlık defterde DR-09 defter mutabakatı 0 satır", not any(recon.values()), recon)
            results[target] = measure(c, target)
            crit = {k: v for k, v in results[target].items() if not k.startswith(("rapor", "arka plan"))}
            reps = {k: v for k, v in results[target].items() if k.startswith("rapor")}
            bg = {k: v for k, v in results[target].items() if k.startswith("arka plan")}
            for name, v in crit.items():
                check(f"{name}: p95 {v * 1000:.0f} ms (hedef ≤ 3 sn)", v <= 3, v)
            worst = max(reps, key=reps.get)
            check(f"{len(reps)} standart rapor, en yavaşı {worst[7:]} {reps[worst] * 1000:.0f} ms (hedef ≤ 30 sn)",
                  reps[worst] <= 30, reps)
            slow = max(bg, key=bg.get)
            print(f"  · arka planda tam rapor: en yavaşı {slow[11:]} {bg[slow]:.1f} sn (bilgi; sayfayı tutmaz)")
        if len(STEPS) > 1:
            first, last = STEPS[0], STEPS[-1]
            k = last / first
            for name in results[last]:
                if name.startswith(("rapor", "arka plan")):
                    continue
                g = results[last][name] / max(results[first][name], 1e-4)
                check(f"NFR-09 {name}: hacim {k:.0f} kat, p95 {g:.2f} kat (doğrusal büyüme {k:.0f} kat olurdu)", g < k / 2, g)
            rg = max(results[last][n] for n in results[last] if n.startswith("rapor")) / \
                max(max(results[first][n] for n in results[first] if n.startswith("rapor")), 1e-4)
            # Özet raporlar (DHV, vergi) bütün geçmişi toplar, hacimle büyür: ölçülen süre 50 milyon satıra doğrusal
            # büyütülür ve yine hedefin içinde kalmalıdır (bölüm budaması ve özet tablolar bunu ancak iyileştirir).
            # İzdüşüm yalnız yeterince büyük bir tabandan kontrol edilir: 200 bin satırda çarpan 250'dir, orada sabit
            # sorgu maliyeti baskın olduğu için birkaç milisaniyelik sapma sonucu saniyelerce kaydırır (CI'da yanıltıcı).
            worst = max(results[last][n] for n in results[last] if n.startswith("rapor"))
            proj = worst * REFERENCE / last
            label = (f"NFR-09 rapor ekranı: hacim {k:.0f} kat, en yavaşı {rg:.1f} kat; {REFERENCE // 1_000_000} milyon "
                     f"satıra doğrusal büyütülünce {proj:.1f} sn (hedef ≤ 30 sn)")
            if last >= PROJECTABLE:
                check(label, proj <= 30, proj)
            else:
                print(f"  · {label} — bilgi: taban {last:,} satır, {PROJECTABLE:,} altında izdüşüm kontrol edilmez",
                      flush=True)
            bgw = max(results[last][n] for n in results[last] if n.startswith("arka plan"))
            print(f"  · arka planda tam rapor {REFERENCE // 1_000_000} milyon satırda ≈ {bgw * REFERENCE / last:.0f} sn (bilgi)")
finally:
    if not args.keep:
        with pg.connect("postgres", autocommit=True) as c:
            c.execute(sql.SQL("DROP DATABASE IF EXISTS {} WITH (FORCE)").format(sql.Identifier(DB)))

print(f"\n{ok}/{total} kontrol geçti")
sys.exit(0 if ok == total else 1)
