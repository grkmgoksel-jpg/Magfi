"""pgTAP testleri (tests/pgtap/*.sql): şema ve v3.0'da veritabanında denenen senaryolar (S7, S9, S10, S21, S30–S32).

Kullanım:  python tests/test_pgtap.py
Önkoşul:   demo verisi olmayan bir veritabanı (python scripts/setup_db.py) ve sunucuda pgTAP: Debian/Ubuntu
           postgresql-16-pgtap paketi. Kurulu değilse PGTAP_SQL ile pgtap.sql dosyasının yolu verilebilir.
Veritabanının geçici kopyasında çalışır, kopya sonunda silinir.
"""
import os
import pathlib
import re
import sys
import uuid

import psycopg
from psycopg import sql

HERE = pathlib.Path(__file__).resolve().parent
sys.path.insert(0, str(HERE.parent))
from app.config import settings  # noqa: E402

for _s in (sys.stdout, sys.stderr):
    if hasattr(_s, "reconfigure"):
        _s.reconfigure(encoding="utf-8", errors="replace")


def connect(name):
    return psycopg.connect(host=settings.db_host, port=settings.db_port, dbname=name, user=settings.db_admin_user,
                           password=settings.db_admin_password, autocommit=True)


def main():
    name, ok, bad = f"magfi_tap_{uuid.uuid4().hex[:8]}", 0, 0
    with connect("postgres") as admin:
        admin.execute(sql.SQL("CREATE DATABASE {} TEMPLATE {}").format(sql.Identifier(name), sql.Identifier(settings.db_name)))
        try:
            with connect(name) as c:
                c.execute("CREATE SCHEMA tap; SET search_path = tap, public")
                script = os.environ.get("PGTAP_SQL")
                try:
                    c.execute(pathlib.Path(script).read_text(encoding="utf-8") if script else "CREATE EXTENSION pgtap SCHEMA tap")
                except psycopg.errors.FeatureNotSupported:
                    sys.exit("pgTAP sunucuda kurulu değil: postgresql-16-pgtap paketini kurun ya da PGTAP_SQL ile pgtap.sql yolunu verin")
                c.execute((HERE / "db" / "00_fixture.sql").read_text(encoding="utf-8"))
                c.execute("SELECT set_config('search_path', 'magfi, public, tap', false), set_config('magfi.data_key', %s, false), "
                          "set_config('magfi.audit_key', %s, false)", (settings.data_key, settings.audit_key))
                for f in sorted((HERE / "pgtap").glob("*.sql")):
                    print(f.name)
                    cur = c.execute(f.read_text(encoding="utf-8"))
                    lines = []
                    while True:
                        if cur.description:
                            lines += [str(r[0]) for r in cur.fetchall()]
                        if not cur.nextset():
                            break
                    out = "\n".join(lines)
                    print(out)
                    ok += len(re.findall(r"^ok \d+", out, re.M))
                    # finish() plan ile koşan sayı tutmazsa "# Looks like" yazar
                    bad += len(re.findall(r"^not ok \d+|^# Looks like", out, re.M))
        finally:
            admin.execute(sql.SQL("DROP DATABASE {} WITH (FORCE)").format(sql.Identifier(name)))
    print(f"\npgTAP: {ok} geçti, {bad} hata")
    sys.exit(1 if bad or not ok else 0)


if __name__ == "__main__":
    main()
