"""NFR-12: WAL arşivi ile zamana dönük kurtarma (PITR), RPO ve RTO ölçümü.

Geçici bir PostgreSQL kümesi açılır (initdb, ayrı port, WAL arşivi açık), demo veritabanının yedeği (backup_db.py) bu kümeye
yüklenir, temel yedek (pg_basebackup) alınır, ardından işlemler yapılır:
    · "korunacak" işlemler → hedef an → "hatalı" işlem (ör. yanlışlıkla silinen kayıt)
Küme kapatılıp silinir (felaket), temel yedek + WAL arşivinden hedef ana dönülür. Beklenen:
    · korunacak işlemler var, hatalı işlem yok; DR-09 defter mutabakatı 0 satır
    · RPO: son onaylanan işlemin WAL'i archive_timeout içinde arşive geçer (≤ 5 dakika)
    · RTO: kurtarma süresi ≤ 1 saat
Sunucu gerekmez; kaynak demo veritabanı yalnız okunur. PostgreSQL araçları PATH, PGBIN ya da Windows'ta
C:\\Program Files\\PostgreSQL\\*\\bin'den bulunur.
    python tests/test_pitr.py
"""
import datetime as dt
import os
import pathlib
import shutil
import subprocess
import sys
import tempfile
import time

import psycopg

ROOT = pathlib.Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "scripts"))
import backup_db  # noqa: E402
import pg_backup as pg  # noqa: E402

PORT = int(os.getenv("PITR_PORT", "5547"))
ARCHIVE_TIMEOUT = 15          # test için kısa; üretimde 60 sn önerilir
RPO_LIMIT, RTO_LIMIT = 300, 3600
ok = total = 0


def check(name, cond, detail=""):
    global ok, total
    total += 1
    ok += bool(cond)
    print(f"  {'OK   ' if cond else 'HATA '} {name}{'' if cond else f'  → {detail}'}")


def tool(name):
    return pg.pg_command(name, [])[0][0]


def sh(*cmd, **kw):
    kw.setdefault("timeout", 600)   # takılan araç testi sonsuza dek bekletmesin
    p = subprocess.run([str(c) for c in cmd], capture_output=True, text=True, encoding="utf-8", errors="replace", **kw)
    if p.returncode:
        raise RuntimeError(f"{pathlib.Path(str(cmd[0])).name}: {(p.stderr or p.stdout).strip()[-1500:]}")
    return p.stdout


def start(datadir, log):
    """pg_ctl start: sunucu süreci çıktı borularını devralır; yakalanırsa (Windows) çağrı hiç dönmez. Çıktı günlük dosyasına gider."""
    p = subprocess.run([tool("pg_ctl"), "-D", str(datadir), "-l", str(log), "-w", "-t", "600", "start"],
                       stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=660)
    if p.returncode:
        raise RuntimeError(f"pg_ctl start başarısız: {pathlib.Path(log).read_text(encoding='utf-8', errors='replace')[-1500:]}")


def conn(db="postgres", **kw):
    return psycopg.connect(host="localhost", port=PORT, dbname=db, user="postgres", connect_timeout=10, **kw)


def wait_ready(timeout=120):
    end = time.time() + timeout
    while time.time() < end:
        try:
            with conn(autocommit=True) as c:
                if not c.execute("SELECT pg_is_in_recovery()").fetchone()[0]:
                    return True
        except psycopg.OperationalError:
            pass
        time.sleep(1)
    return False


def q(path):
    return str(path).replace("\\", "/")


tmp = pathlib.Path(tempfile.mkdtemp(prefix="magfi_pitr_"))
data, base, restored, archive = (tmp / x for x in ("data", "base", "restored", "wal"))
started = []
try:
    sh(tool("initdb"), "-D", data, "-U", "postgres", "--auth=trust", "-E", "UTF8", "--locale=C", "--no-instructions")
    py = q(sys.executable)
    helper = q(ROOT / "scripts" / "wal_archive.py")
    with open(data / "postgresql.conf", "a", encoding="utf-8") as f:
        f.write(f"\nport = {PORT}\nlisten_addresses = 'localhost'\nwal_level = replica\narchive_mode = on\n"
                f"archive_timeout = {ARCHIVE_TIMEOUT}\nmax_wal_senders = 3\n"
                f"archive_command = '\"{py}\" \"{helper}\" push \"%p\" \"{q(archive)}/%f\"'\n")
    start(data, tmp / "data.log"); started.append(data)
    check("WAL arşivi açık geçici küme başladı", wait_ready())

    # Demo veritabanını geçici kümeye taşı: roller + yedek (backup_db.py ile alınan, SHA-256 doğrulanan dosya)
    dump = backup_db.backup(str(tmp), None)
    roles = sh(tool("pg_dumpall"), "-h", pg.settings.db_host, "-p", pg.settings.db_port, "-U", pg.settings.db_admin_user,
               "--roles-only", env={**os.environ, "PGPASSWORD": pg.settings.db_admin_password})
    with conn(autocommit=True) as c:
        for line in roles.splitlines():
            if line.startswith(("CREATE ROLE", "ALTER ROLE")) and " postgres" not in line.split(";")[0][:30]:
                try:
                    c.execute(line)
                except psycopg.Error:
                    pass
        c.execute("CREATE DATABASE magfi")
    sh(tool("pg_restore"), "-h", "localhost", "-p", PORT, "-U", "postgres", "-d", "magfi", "--no-owner", "--exit-on-error", dump)
    with conn("magfi") as c:
        check("demo verisi geçici kümeye yüklendi", c.execute("SELECT count(*) FROM magfi.ledger_line").fetchone()[0] > 0)

    sh(tool("pg_basebackup"), "-h", "localhost", "-p", PORT, "-U", "postgres", "-D", base, "-X", "none", "-c", "fast")
    check("temel yedek alındı (pg_basebackup)", (base / "PG_VERSION").exists())

    # İşlemler: korunacak iki kayıt, hedef an, sonra hatalı silme
    with conn("magfi", autocommit=True) as c:
        c.execute("CREATE TABLE public.pitr_probe (n INT PRIMARY KEY, note TEXT, at TIMESTAMPTZ DEFAULT clock_timestamp())")
        c.execute("INSERT INTO public.pitr_probe (n, note) VALUES (1, 'yükleme'), (2, 'çekim')")
        n_ledger = c.execute("SELECT count(*) FROM magfi.ledger_line").fetchone()[0]
        time.sleep(1.5)
        target = c.execute("SELECT clock_timestamp()").fetchone()[0]
        time.sleep(1.5)
        c.execute("DELETE FROM public.pitr_probe WHERE n = 2")                      # hatalı işlem
        c.execute("INSERT INTO public.pitr_probe (n, note) VALUES (3, 'hedef andan sonra')")
        committed = c.execute("SELECT clock_timestamp()").fetchone()[0]
        lsn = c.execute("SELECT pg_walfile_name(pg_current_wal_lsn())").fetchone()[0]
        # RPO: elle WAL değiştirmeden, son işlemin WAL dosyası archive_timeout ile arşive geçmeli
        archived_at = None
        end = time.time() + RPO_LIMIT
        while time.time() < end:
            if (archive / lsn).exists():
                archived_at = dt.datetime.now(dt.timezone.utc)
                break
            time.sleep(0.5)
    rpo = (archived_at - committed).total_seconds() if archived_at else None
    check(f"RPO: son işlemin WAL'i {rpo:.0f} sn içinde arşive geçti (archive_timeout {ARCHIVE_TIMEOUT} sn; hedef ≤ 5 dk)"
          if rpo is not None else "RPO: son işlemin WAL'i arşive geçti", rpo is not None and rpo <= RPO_LIMIT, rpo)

    # Felaket: küme kapanır ve veri klasörü silinir
    subprocess.run([tool("pg_ctl"), "-D", str(data), "-m", "immediate", "-w", "stop"], stdin=subprocess.DEVNULL,
                   stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=120); started.remove(data)
    shutil.rmtree(data)

    # Kurtarma: temel yedek + WAL arşivi, hedef ana kadar
    t0 = time.time()
    shutil.copytree(base, restored)
    (restored / "recovery.signal").write_text("", encoding="utf-8")
    with open(restored / "postgresql.conf", "a", encoding="utf-8") as f:
        f.write(f"\narchive_mode = off\nrestore_command = '\"{py}\" \"{helper}\" pull \"{q(archive)}/%f\" \"%p\"'\n"
                f"recovery_target_time = '{target.isoformat()}'\nrecovery_target_action = 'promote'\n")
    start(restored, tmp / "restored.log"); started.append(restored)
    ready = wait_ready(RTO_LIMIT)
    rto = time.time() - t0
    check(f"RTO: kurtarma {rto:.1f} sn sürdü (hedef ≤ 1 saat)", ready and rto <= RTO_LIMIT, rto)

    with conn("magfi") as c:
        rows = [r[0] for r in c.execute("SELECT n FROM public.pitr_probe ORDER BY n").fetchall()]
        check("hedef andan önceki işlemler geri geldi, hatalı silme ve sonraki işlem yok", rows == [1, 2], rows)
        check("defter satırları eksiksiz", c.execute("SELECT count(*) FROM magfi.ledger_line").fetchone()[0] == n_ledger)
        recon = {v: c.execute(f"SELECT count(*) FROM magfi.{v}").fetchone()[0] for v in pg.RECON_LEDGER}
        check("kurtarma sonrası DR-09 defter mutabakatı 0 satır", not any(recon.values()), recon)
finally:
    for d in started:
        subprocess.run([tool("pg_ctl"), "-D", str(d), "-m", "fast", "-w", "stop"], stdin=subprocess.DEVNULL,
                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=120)
    shutil.rmtree(tmp, ignore_errors=True)

print(f"\n{ok}/{total} kontrol geçti")
sys.exit(0 if ok == total else 1)
