"""Yedeği BOŞ bir veritabanına geri yükler ve doğrular (NFR-12, S28(d)).

Kullanım:
    python scripts/restore_db.py yedekler/magfi_....dump --target magfi_deneme
    python scripts/restore_db.py yedekler/magfi_....dump --target magfi_deneme --docker magfi-db-1

Hedef yoksa oluşturulur; içinde tablo varsa DOKUNULMAZ, betik durur. Doğrulama:
    1. dosyanın SHA-256 özeti yedek alınırkenki ile aynı,
    2. her tablonun satır sayısı yedek anındakiyle aynı,
    3. DR-09 defter mutabakatı 0 satır (cüzdan, emanet, yevmiye dengesi); --strict ile outbox ve PSP de 0 olmalı,
    4. toplam süre RTO hedefinin (varsayılan 60 dakika) içinde.
Biri tutmazsa çıkış kodu 1'dir.
"""
import argparse
import json
import pathlib
import time

import pg_backup as pg
from pg_backup import settings
from psycopg import sql


def prepare_target(target):
    """Rolleri ve boş hedef veritabanını hazırlar (roller pg_dump yedeğine girmez)."""
    with pg.connect("postgres", autocommit=True) as conn:
        for role in ("magfi_app", "magfi_reporting", "magfi_auditor"):
            if not conn.execute("SELECT 1 FROM pg_roles WHERE rolname = %s", (role,)).fetchone():
                conn.execute(sql.SQL("CREATE ROLE {} NOLOGIN").format(sql.Identifier(role)))
        user = sql.Identifier(settings.app_db_user)
        if not conn.execute("SELECT 1 FROM pg_roles WHERE rolname = %s", (settings.app_db_user,)).fetchone():
            conn.execute(sql.SQL("CREATE ROLE {} LOGIN PASSWORD {} IN ROLE magfi_app").format(
                user, sql.Literal(settings.app_db_password)))
            conn.execute(sql.SQL("ALTER ROLE {} SET search_path = magfi, public").format(user))
        if not conn.execute("SELECT 1 FROM pg_database WHERE datname = %s", (target,)).fetchone():
            conn.execute(sql.SQL("CREATE DATABASE {} TEMPLATE template0 ENCODING 'UTF8'").format(sql.Identifier(target)))
            return
    with pg.connect(target) as conn:
        n = conn.execute("SELECT count(*) FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace WHERE c.relkind IN ('r', 'p') "
                         "AND n.nspname <> 'information_schema' AND n.nspname NOT LIKE 'pg\\_%'").fetchone()[0]
    if n:
        raise RuntimeError(f"'{target}' boş değil ({n} tablo). Üzerine yazılmaz; boş ya da yeni bir veritabanı adı verin.")


def verify(target, info, strict=False):
    """Geri yüklenen veritabanını yedek özetiyle karşılaştırır; sorunların listesini döndürür (boşsa başarılı)."""
    with pg.connect(target) as conn:
        tables, recon = pg.table_counts(conn), pg.recon_counts(conn)
    problems = [f"{t}: yedekte {info['tables'].get(t)}, geri yüklenende {tables.get(t)} satır"
                for t in sorted(info["tables"].keys() | tables.keys()) if info["tables"].get(t) != tables.get(t)]
    for view, n in recon.items():
        print(f"  {view}: {n} satır")
        if n and (strict or view in pg.RECON_LEDGER):
            problems.append(f"mutabakat {view}: {n} satır (0 olmalı)")
        elif n:
            print(f"    ! açık iş kalemi; yedek anında {info['recon'].get(view)} satırdı")
    return problems


def restore(dump, target, docker=None, strict=False, rto_minutes=60.0, jobs=4):
    """Geri yükler ve doğrular; geçen süreyi (sn) döndürür. Doğrulama tutmazsa RuntimeError."""
    dump, start = pathlib.Path(dump), time.monotonic()
    summary = dump.with_suffix(".json")
    if not dump.is_file() or not summary.is_file():
        raise RuntimeError(f"Yedek ya da özeti bulunamadı: {dump} / {summary.name}")
    info = json.loads(summary.read_text(encoding="utf-8"))
    if pg.sha256(dump) != info["sha256"]:
        raise RuntimeError("Yedek dosyası bozuk: SHA-256 özeti yedek alınırkenki ile aynı değil.")
    prepare_target(target)
    args = ["--exit-on-error", "--no-owner", "-d", target]
    if docker:   # dosya kapsayıcıya standart girdiden verilir; paralel yükleme dosya yolu ister
        cmd, env = pg.pg_command("pg_restore", args, docker)
        with open(dump, "rb") as f:
            pg.run(cmd, env, stdin=f)
    else:
        cmd, env = pg.pg_command("pg_restore", [*args, "-j", str(jobs), str(dump)])
        pg.run(cmd, env)
    with pg.connect(target, autocommit=True) as conn:
        conn.execute("ANALYZE")   # yedekte istatistik yoktur; ilk sorgular yavaş kalmasın
    problems = verify(target, info, strict)
    seconds = time.monotonic() - start
    if seconds > rto_minutes * 60:
        problems.append(f"süre {seconds:.1f} sn, RTO hedefi {rto_minutes * 60:.0f} sn aşıldı")
    if problems:
        raise RuntimeError("Geri yükleme DOĞRULANMADI:\n  " + "\n  ".join(problems))
    print(f"Geri yükleme doğrulandı: '{target}', {len(info['tables'])} tablo, {sum(info['tables'].values())} satır, "
          f"{seconds:.1f} sn (RTO hedefi {rto_minutes:g} dk)")
    return seconds


if __name__ == "__main__":
    ap = argparse.ArgumentParser(description="Yedeği boş bir veritabanına geri yükler ve doğrular (NFR-12)")
    ap.add_argument("dump", help="backup_db.py'nin ürettiği .dump dosyası (.json özeti yanında olmalı)")
    ap.add_argument("--target", required=True, help="hedef veritabanı (yoksa oluşturulur, doluysa reddedilir)")
    ap.add_argument("--docker", metavar="KAPSAYICI", help="pg_restore'u bu Docker kapsayıcısının içinde çalıştır")
    ap.add_argument("--strict", action="store_true", help="outbox ve PSP mutabakatı da 0 satır olmalı")
    ap.add_argument("--rto-minutes", type=float, default=60.0, help="RTO hedefi, dakika (varsayılan 60)")
    a = ap.parse_args()
    try:
        restore(a.dump, a.target, a.docker, a.strict, a.rto_minutes)
    except RuntimeError as e:
        raise SystemExit(str(e))
