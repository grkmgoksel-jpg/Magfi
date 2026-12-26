"""pgbench ile eşzamanlı harcama yükü: p95 ≤ 3 sn (NFR-08), çifte harcama yok, mutabakat 0 satır (NFR-03, S9).

Kullanım:  python tests/test_pgbench.py [--clients 20] [--rate 100] [--seconds 10]
Önkoşul:   python scripts/setup_db.py; pgbench PATH'te ya da PGBIN klasöründe.
Veritabanının geçici kopyasında çalışır, kopya sonunda silinir. Yükten önce ANALYZE çalışır: sonuç, otomatik istatistik güncellemesinin
o an gelip gelmediğine bağlı kalmaz. Bağlantı ayarları uygulamanınkiyle aynıdır (app/db.py): SERIALIZABLE, genel plan, yazmada tam tablo
taraması yok (WRITE_SETTINGS), çakışmada en çok 3 deneme (NFR-14), DB_POOL_MAX kadar (20) bağlantı. --rate 0 hızı sınırlamaz: bağlantılar hiç
beklemeden harcama yapar, 3 denemede de çakışan işlem oranı yükselir (kullanıcı "tekrar deneyin" mesajı görür), kayıtlar yine doğru kalır.
İlk 3 saniye ısınmadır: yeni bağlantının ilk harcaması planlar hazırlanırken yüzlerce ms sürer, 20'si aynı anda başlar ve pgbench,
uygulamadan farklı olarak, yeniden denemeden önce beklemez. Süre ve çakışma oranı ısınmadan sonra ölçülür; kayıtların doğruluğu
ısınma dahil bütün işlemlerde denetlenir.
"""
import argparse
import os
import pathlib
import re
import shutil
import subprocess
import sys
import tempfile

HERE = pathlib.Path(__file__).resolve().parent
sys.path.insert(0, str(HERE / "gereksinim"))
from ortak import app_copy, settings  # noqa: E402

ap = argparse.ArgumentParser()
ap.add_argument("--clients", type=int, default=20)
ap.add_argument("--rate", type=int, default=100, help="saniyedeki harcama; 0: sınırsız")
ap.add_argument("--seconds", type=int, default=10)
ap.add_argument("--wallets", type=int, default=100)
args = ap.parse_args()
P95_MS = 3000
START = 1000
WARMUP = 3

exe = shutil.which("pgbench", path=os.environ.get("PGBIN")) or shutil.which("pgbench")
if not exe:
    sys.exit("pgbench bulunamadı: PGBIN ile PostgreSQL bin klasörünü verin")

with app_copy() as (db, appdb), tempfile.TemporaryDirectory() as tmp:
    db.run("CREATE TABLE pgbench_spend (id SERIAL PRIMARY KEY, wallet_id BIGINT, campaign_id BIGINT, actor_id BIGINT)")
    for _ in range(args.wallets):
        adv = db.advertiser()
        camp = db.campaign(adv, 1)
        db.run("INSERT INTO pgbench_spend (wallet_id, campaign_id, actor_id) VALUES (%s, %s, %s)", db.credit(adv, START), camp, adv)
    total = "SELECT sum(w.available_balance) FROM wallet w JOIN pgbench_spend s USING (wallet_id)"
    before = db.val(total)
    db.run("ANALYZE")
    db.conn.commit()
    env = {**os.environ, "PGPASSWORD": settings.db_admin_password,
           "PGOPTIONS": f"-c search_path=magfi,public -c magfi.audit_key={settings.audit_key} -c magfi.data_key={settings.data_key} "
                        f"-c default_transaction_isolation=serializable -c plan_cache_mode={appdb.PLAN_CACHE_MODE} "
                        + " ".join(f"-c {k}={v}" for k, v in appdb.WRITE_SETTINGS.items())}
    r = subprocess.run([exe, "-n", "-h", settings.db_host, "-p", str(settings.db_port), "-U", settings.db_admin_user, "-c", str(args.clients),
                        "-j", "4", "-T", str(WARMUP + args.seconds), "-D", f"n={args.wallets}", "--max-tries=3", "-M", "prepared", "-l", "--log-prefix=islem",
                        *(["-R", str(args.rate)] if args.rate else []), "-f", str(HERE / "pgbench" / "harcama.sql"), settings.db_name],
                       capture_output=True, text=True, encoding="utf-8", errors="replace", env=env, cwd=tmp)
    print(r.stdout, r.stderr[-1500:] if r.returncode else "")
    # günlük satırı: istemci, işlem no, süre (µs; başarısızsa "failed"), betik no, bittiği an (sn), ...
    rows = [line.split() for f in pathlib.Path(tmp).glob("islem.*") for line in f.read_text().splitlines()]
    first = min((int(x[4]) for x in rows), default=0)
    load = [x for x in rows if int(x[4]) - first >= WARMUP]
    done = sorted(int(x[2]) / 1000 for x in load if x[2].isdigit())
    lost = len(load) - len(done)
    succeeded = sum(x[2].isdigit() for x in rows)
    print(f"  ısınma ({WARMUP} sn): {len(rows) - len(load)} işlem, 3 denemede de çakışan {len(rows) - succeeded - lost}")
    db.conn.rollback()
    spent = db.val("SELECT count(*) FROM idempotency_key WHERE source_system = 'PGBENCH'")
    p95 = done[int(len(done) * 0.95)] if done else float("inf")
    checks = [
        ("pgbench hatasız biter", r.returncode == 0),
        (f"p95 {p95:.0f} ms ≤ {P95_MS} ms ({len(done)} işlem, {args.clients} eşzamanlı istemci)", p95 <= P95_MS),
        (f"3 denemede de çakışan işlem %5'in altında ({lost})", lost <= 0.05 * max(len(load), 1)),
        ("başarılı her işlem tam bir harcama kaydıdır", spent == succeeded),
        ("bakiyeler tam harcanan kadar azalır", before - db.val(total) == spent * db.val("SELECT 0.01")),
        ("mutabakat 0 satır", not db.val("SELECT (SELECT count(*) FROM v_recon_wallet_ledger) + (SELECT count(*) FROM v_recon_escrow) + (SELECT count(*) FROM v_recon_journal_balance)")),
    ]
bad = [t for t, ok in checks if not ok]
print("\n".join(f"  {'HATA' if t in bad else 'OK  '}  {t}" for t, _ in checks))
print(f"\n{len(checks) - len(bad)}/{len(checks)} kontrol geçti")
sys.exit(1 if bad else 0)
