"""NFR-12 [S] Erişilebilirlik, yedekleme ve felaket kurtarma

Hedefler (öneri: RPO ≤ 5 dk, RTO ≤ 1 sa) parametredir; yedek geri yüklenerek denenir ve mutabakat sorguları 0 satır döner. RPO ölçümü (WAL arşivi) tests/test_pitr.py içindedir.

Kullanım:  python tests/gereksinim/test_nfr_12.py
"""
import contextlib
import io
import os
import sys
import tempfile

from ortak import app_copy, connect, main, ROOT, test


@test("dolu veritabanının yedeği boş veritabanına geri yüklenir; satırlar aynı, mutabakat 0 satır, süre RTO içinde")
def _():
    sys.path.insert(0, str(ROOT / "scripts"))
    import backup_db
    import restore_db
    docker, target = os.getenv("BACKUP_DOCKER") or None, f"magfi_g_geri_{os.getpid()}"
    try:
        with app_copy() as (db, _appdb), tempfile.TemporaryDirectory() as tmp, contextlib.redirect_stdout(io.StringIO()):
            o = db.owner()
            db.pay(db.campaign(db.advertiser(), 100), db.community(o), 100)
            db.conn.commit()
            dump = backup_db.backup(tmp, docker)
            # restore(): özet, satır sayısı ve DR-09 mutabakatı tutmazsa RuntimeError verir
            assert restore_db.restore(dump, target, docker, strict=True, rto_minutes=60) < 3600
            with connect(target) as c:
                r = c.execute("SELECT available_balance AS b FROM magfi.wallet WHERE crm_account_id = %s AND currency_code = 'USD'", (o,)).fetchone()
            assert r["b"] == 80, r
    finally:
        with connect("postgres", autocommit=True) as c:
            c.execute(f'DROP DATABASE IF EXISTS "{target}" WITH (FORCE)')


if __name__ == "__main__":
    main("NFR-12")
