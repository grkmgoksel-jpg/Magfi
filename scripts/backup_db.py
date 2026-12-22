"""Veritabanının mantıksal yedeğini alır (NFR-12).

Kullanım:
    python scripts/backup_db.py                             # yedekler/magfi_<tarih>.dump + .json
    python scripts/backup_db.py --out D:/yedek              # başka klasöre
    python scripts/backup_db.py --docker magfi-db-1         # pg_dump kapsayıcının içinde çalışır

Yedeğin yanına bir özet (.json) yazılır: SHA-256, satır sayıları ve mutabakat sonucu. Sayılar pg_dump ile AYNI anlık
görüntüden (snapshot) okunur; uygulama açıkken alınan yedekte de tutarlıdır ve geri yüklemede karşılaştırılır.
Yedekte şifreli alanlar şifreli kalır: MAGFI_DATA_KEY ve MAGFI_AUDIT_KEY yedeğe GİRMEZ, ayrıca saklanmalıdır.
"""
import argparse
import datetime as dt
import json
import pathlib
import time

import pg_backup as pg
from pg_backup import settings


def backup(out_dir, docker=None):
    """Yedek alır, yedek dosyasının yolunu döndürür."""
    out_dir = pathlib.Path(out_dir)
    out_dir.mkdir(parents=True, exist_ok=True)
    now = dt.datetime.now(dt.timezone.utc)
    path = out_dir / f"{settings.db_name}_{now:%Y%m%dT%H%M%SZ}.dump"
    part = path.with_suffix(".part")   # yarım kalan yedek .dump adıyla görünmesin
    start = time.monotonic()
    try:
        with pg.connect(settings.db_name) as conn:
            conn.execute("SET TRANSACTION ISOLATION LEVEL REPEATABLE READ, READ ONLY")
            snapshot = conn.execute("SELECT pg_export_snapshot()").fetchone()[0]
            cmd, env = pg.pg_command("pg_dump", ["-Fc", f"--snapshot={snapshot}", "-d", settings.db_name], docker)
            with open(part, "wb") as f:
                pg.run(cmd, env, stdout=f)
            info = {"database": settings.db_name, "created_at": now.isoformat(timespec="seconds"),
                    "server_version": conn.execute("SHOW server_version").fetchone()[0],
                    "sha256": pg.sha256(part), "tables": pg.table_counts(conn), "recon": pg.recon_counts(conn)}
        part.replace(path)
    finally:
        part.unlink(missing_ok=True)
    path.with_suffix(".json").write_text(json.dumps(info, ensure_ascii=False, indent=2), encoding="utf-8")
    print(f"Yedek alındı: {path} ({path.stat().st_size / 1e6:.1f} MB, {sum(info['tables'].values())} satır, "
          f"{time.monotonic() - start:.1f} sn)")
    return path


if __name__ == "__main__":
    ap = argparse.ArgumentParser(description="Veritabanı yedeği alır (NFR-12)")
    ap.add_argument("--out", default=str(pg.ROOT / "yedekler"), help="yedek klasörü (varsayılan: yedekler/)")
    ap.add_argument("--docker", metavar="KAPSAYICI", help="pg_dump'ı bu Docker kapsayıcısının içinde çalıştır")
    a = ap.parse_args()
    try:
        backup(a.out, a.docker)
    except RuntimeError as e:
        raise SystemExit(str(e))
