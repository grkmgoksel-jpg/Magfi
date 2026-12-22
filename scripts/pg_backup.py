"""Yedekleme ve geri yükleme betiklerinin ortak kısmı (NFR-12): pg araçlarını bulma, satır sayımı, DR-09 mutabakatı.

pg_dump / pg_restore iki yoldan çalışır:
    · bilgisayardaki PostgreSQL araçları (PATH, PGBIN ya da Windows'ta C:\\Program Files\\PostgreSQL\\*\\bin),
    · --docker KAPSAYICI: araçlar veritabanı kapsayıcısının içinde çalışır; bilgisayara PostgreSQL kurmak gerekmez.
"""
import glob
import hashlib
import os
import pathlib
import shutil
import subprocess
import sys

import psycopg
from psycopg import sql

ROOT = pathlib.Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT))
from app.config import settings  # noqa: E402

for _s in (sys.stdout, sys.stderr):   # Windows konsolunda Türkçe karakterler çökme yaratmasın
    if hasattr(_s, "reconfigure"):
        _s.reconfigure(encoding="utf-8", errors="replace")

# DR-09 mutabakat görünümleri. LEDGER: her an 0 olmalı. OPEN: açık iş kalemleri; canlı sistemde satır olabilir
# (ör. 24 saatten eski bekleyen outbox kaydı, eşleşmemiş PSP satırı), geri yüklemenin hatası sayılmaz.
RECON_LEDGER = ("v_recon_wallet_ledger", "v_recon_escrow", "v_recon_journal_balance")
RECON_OPEN = ("v_recon_outbox", "v_recon_psp")


def connect(dbname, **kw):
    """Yönetici bağlantısı."""
    return psycopg.connect(host=settings.db_host, port=settings.db_port, dbname=dbname, user=settings.db_admin_user,
                           password=settings.db_admin_password, connect_timeout=10, **kw)


def pg_command(tool, args, docker=None):
    """pg_dump/pg_restore komutunu ve ortamını hazırlar. Parola komut satırına yazılmaz (süreç listesinde görünmesin)."""
    env = {**os.environ, "PGPASSWORD": settings.db_admin_password}
    if docker:   # kapsayıcının içinden sunucu her zaman localhost:5432'dedir
        return ["docker", "exec", "-i", "-e", "PGPASSWORD", docker, tool, "-h", "localhost", "-p", "5432",
                "-U", settings.db_admin_user, *args], env
    exe = tool + (".exe" if os.name == "nt" else "")
    found = shutil.which(tool)
    if os.getenv("PGBIN"):
        found = shutil.which(exe, path=os.environ["PGBIN"]) or found
    if not found and os.name == "nt":
        hits = glob.glob(rf"C:\Program Files\PostgreSQL\*\bin\{exe}")
        found = max(hits, key=lambda p: int("".join(filter(str.isdigit, pathlib.Path(p).parts[-3])) or 0)) if hits else None
    if not found:
        sys.exit(f"{tool} bulunamadı. PostgreSQL araçlarını kurun, PGBIN ile klasörünü verin ya da --docker KAPSAYICI kullanın.")
    return [found, "-h", settings.db_host, "-p", str(settings.db_port), "-U", settings.db_admin_user, *args], env


def run(cmd, env, **kw):
    """Komutu çalıştırır; başarısızsa aracın hata çıktısıyla durur."""
    p = subprocess.run(cmd, env=env, stderr=subprocess.PIPE, **kw)
    if p.returncode:
        raise RuntimeError(f"{pathlib.Path(cmd[0]).name} başarısız ({p.returncode}):\n"
                           + p.stderr.decode("utf-8", errors="replace").strip()[-2000:])


def table_counts(conn):
    """magfi şemasındaki her tablonun satır sayısı (bölümlü tablolar bütün olarak)."""
    names = [r[0] for r in conn.execute(
        "SELECT relname FROM pg_class WHERE relnamespace = to_regnamespace('magfi') AND relkind IN ('r', 'p') "
        "AND NOT relispartition ORDER BY relname").fetchall()]
    return {n: conn.execute(sql.SQL("SELECT count(*) FROM magfi.{}").format(sql.Identifier(n))).fetchone()[0] for n in names}


def recon_counts(conn):
    """DR-09 mutabakat görünümlerinin döndürdüğü satır sayıları."""
    return {v: conn.execute(sql.SQL("SELECT count(*) FROM magfi.{}").format(sql.Identifier(v))).fetchone()[0]
            for v in RECON_LEDGER + RECON_OPEN}


def sha256(path):
    with open(path, "rb") as f:
        return hashlib.file_digest(f, "sha256").hexdigest()
