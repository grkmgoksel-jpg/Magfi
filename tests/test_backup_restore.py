"""NFR-12, S28(d): yedek alınır, boş veritabanına geri yüklenir; mutabakat 0 satır, süre RTO içinde.

Demo verisi yüklü, henüz işlem yapılmamış veritabanıyla çalışır (sunucu gerekmez):
    python tests/test_backup_restore.py
    BACKUP_DOCKER=pg python tests/test_backup_restore.py     # pg araçları kapsayıcının içinde
Kaynak veritabanı yalnız okunur. Geçici veritabanları magfi_geri_<süreç no>_* adıyla açılır ve sonunda silinir.
"""
import json
import os
import pathlib
import sys
import tempfile

import psycopg
from psycopg import sql

ROOT = pathlib.Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "scripts"))
import backup_db  # noqa: E402
import pg_backup as pg  # noqa: E402
import restore_db  # noqa: E402
from pg_backup import settings  # noqa: E402

DOCKER = os.getenv("BACKUP_DOCKER") or None
A, B = (f"magfi_geri_{os.getpid()}_{x}" for x in "ab")
ok = total = 0


def check(name, cond, detail=""):
    global ok, total
    total += 1
    ok += bool(cond)
    print(f"  {'OK   ' if cond else 'HATA '} {name}{'' if cond else f'  → {detail}'}")


def fails(fn, needle):
    """fn beklenen mesajla RuntimeError veriyor mu?"""
    try:
        fn()
    except RuntimeError as e:
        return needle in str(e)
    return False


try:
    with tempfile.TemporaryDirectory() as tmp:
        dump = backup_db.backup(tmp, DOCKER)
        info = json.loads(dump.with_suffix(".json").read_text(encoding="utf-8"))
        check("yedek dolu bir veritabanından alındı (boş veride mutabakat zaten 0 olurdu)",
              info["tables"]["ledger_line"] > 0 and info["tables"]["wallet"] > 0, info["tables"])

        try:
            seconds = restore_db.restore(dump, A, DOCKER, strict=True)
            check(f"S28(d) geri yükleme RTO içinde ({seconds:.1f} sn), satırlar aynı, DR-09 mutabakatı 0 satır", True)
        except RuntimeError as e:
            check("S28(d) geri yükleme", False, e)

        with psycopg.connect(host=settings.db_host, port=settings.db_port, dbname=A, user=settings.app_db_user,
                             password=settings.app_db_password) as c:
            check("uygulama kullanıcısı geri yüklenen veritabanına bağlanır ve okur",
                  c.execute("SELECT count(*) FROM wallet").fetchone()[0] == info["tables"]["wallet"])
            try:
                c.execute("UPDATE ledger_line SET debit = debit")
                denied = False
            except psycopg.errors.InsufficientPrivilege:
                denied = True
            check("yetkiler de geri geldi: uygulama defteri değiştiremez", denied)
        with pg.connect(A) as c:
            c.execute("SELECT set_config('magfi.data_key', %s, false)", (settings.data_key,))
            row = c.execute("SELECT pgp_sym_decrypt(address_enc, %s) FROM magfi.contact_point LIMIT 1", (settings.data_key,)).fetchone()
            check("şifreli alan aynı anahtarla açılır", row and row[0])

        check("dolu hedefin üzerine yazılmaz", fails(lambda: restore_db.restore(dump, A, DOCKER), "boş değil"))

        # Denetim gerçekten yakalıyor mu: geri yüklenen kopyada bakiye bozulur, satır silinir
        with pg.connect(A) as c:
            c.execute("UPDATE magfi.wallet SET available_balance = available_balance + 1 "
                      "WHERE wallet_id = (SELECT min(wallet_id) FROM magfi.wallet)")
        check("bozulan bakiye mutabakatta yakalanır", any("v_recon_wallet_ledger" in p for p in restore_db.verify(A, info)))
        lost = {**info, "tables": {**info["tables"], "ledger_line": info["tables"]["ledger_line"] + 1}}
        check("eksik satır yakalanır", any(p.startswith("ledger_line:") for p in restore_db.verify(A, lost)))

        check("RTO aşılırsa başarısız sayılır", fails(lambda: restore_db.restore(dump, B, DOCKER, rto_minutes=0), "RTO"))
        with open(dump, "r+b") as f:
            f.seek(-1, os.SEEK_END)
            last = f.read(1)
            f.seek(-1, os.SEEK_END)
            f.write(bytes([last[0] ^ 1]))
        check("bozuk yedek dosyası reddedilir", fails(lambda: restore_db.restore(dump, B, DOCKER), "SHA-256"))
finally:
    with pg.connect("postgres", autocommit=True) as c:
        for name in (A, B):
            c.execute(sql.SQL("DROP DATABASE IF EXISTS {} WITH (FORCE)").format(sql.Identifier(name)))

print(f"\n{ok}/{total} kontrol geçti")
sys.exit(0 if ok == total else 1)
