"""Bölge düğümü kurar ve bağlar (NFR-06, DR-22; migration 500).

Bölge düğümü, yerelleştirme kısıtı olan bölgenin kişisel verisini tutan ayrı bir PostgreSQL veritabanıdır (üretimde o
bölgedeki ayrı bir sunucu). Düğümde tek tablo vardır: regional_vault (vault_id, value, stored_at). Değerler merkezde
olduğu gibi şifrelidir (MAGFI_DATA_KEY); düğüm satırın kime ait olduğunu bilmez, merkez yalnız işareti tutar.

    python scripts/region_node.py --region KZ                     # bu sunucuda magfi_bolge_kz açılır ve bağlanır
    python scripts/region_node.py --region SA --tables external_compliance_queue
    python scripts/region_node.py --region KZ --node-host kz-db.ornek --node-port 5432 --node-db magfi_kz \\
                                  --node-user magfi_kz --no-create   # düğüm başka sunucuda, önceden açılmış

Varsayılan kapsam: Kazakistan'da bütün kişisel veri tabloları, Suudi Arabistan'da e-belge/bildirim yükleri (e-fatura
arşivi), başka bölgede bütün kişisel veri tabloları. Bağlanınca bölgenin mevcut verisi düğüme taşınır.
Düğüm parolası NODE_PASSWORD ortam değişkeninden okunur (verilmezse merkezin yönetici parolası).
"""
import argparse
import os
import sys

from psycopg import sql

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, ROOT)
sys.path.insert(0, os.path.join(ROOT, "scripts"))
import pg_backup as pg  # noqa: E402
from app.config import settings  # noqa: E402

for _s in (sys.stdout, sys.stderr):
    if hasattr(_s, "reconfigure"):
        _s.reconfigure(encoding="utf-8", errors="replace")

DEFAULT_SCOPE = {"SA": ["external_compliance_queue"]}
VAULT_DDL = """CREATE TABLE IF NOT EXISTS public.regional_vault (
    vault_id   UUID        PRIMARY KEY,
    value      BYTEA       NOT NULL,
    stored_at  TIMESTAMPTZ NOT NULL DEFAULT now())"""


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--region", required=True, help="data_region kodu, ör. KZ")
    ap.add_argument("--db", default=settings.db_name, help="merkez veritabanı")
    ap.add_argument("--node-db", help="düğüm veritabanı (varsayılan magfi_bolge_<bölge>)")
    ap.add_argument("--node-host", default="localhost", help="düğümün adresi, merkez sunucunun gözünden")
    ap.add_argument("--node-port", type=int, help="varsayılan: merkez sunucunun kendi portu")
    ap.add_argument("--node-user", default=settings.db_admin_user)
    ap.add_argument("--tables", help="kapsam, virgülle (pii_column tabloları)")
    ap.add_argument("--no-create", action="store_true", help="düğüm veritabanı önceden açılmış; yalnız bağla")
    ap.add_argument("--actor", type=int, help="bağlayan platform yöneticisi (varsayılan: ilk PLATFORM_ADMIN)")
    a = ap.parse_args(argv)
    region = a.region.upper()
    node_db = a.node_db or f"magfi_bolge_{region.lower()}"
    password = os.environ.get("NODE_PASSWORD", settings.db_admin_password)

    with pg.connect(a.db, autocommit=True) as c:
        c.execute("SET search_path = magfi, public")
        port = a.node_port or int(c.execute("SHOW port").fetchone()[0])
        if a.tables:
            tables = [t.strip() for t in a.tables.split(",") if t.strip()]
        else:
            tables = DEFAULT_SCOPE.get(region) or [r[0] for r in c.execute("SELECT DISTINCT table_name FROM pii_column ORDER BY 1")]
        actor = a.actor or c.execute("SELECT min(crm_account_id) FROM crm_account WHERE role = 'PLATFORM_ADMIN'").fetchone()[0]

    if not a.no_create:
        with pg.connect("postgres", autocommit=True) as c:
            if not c.execute("SELECT 1 FROM pg_database WHERE datname = %s", (node_db,)).fetchone():
                c.execute(sql.SQL("CREATE DATABASE {}").format(sql.Identifier(node_db)))
        with pg.connect(node_db, autocommit=True) as c:
            c.execute(VAULT_DDL)

    with pg.connect(a.db) as c:
        c.execute("SELECT set_config('search_path', 'magfi, public', true), set_config('magfi.audit_key', %s, true), "
                  "set_config('magfi.data_key', %s, true), set_config('magfi.actor_id', %s, true)",
                  (settings.audit_key, settings.data_key, str(actor)))
        moved = c.execute("SELECT fn_region_node_attach(%s, %s, %s, %s, %s, %s, %s, %s)",
                          (region, a.node_host, port, node_db, a.node_user, password, tables, actor)).fetchone()[0]
        c.commit()
    print(f"{region} bölge düğümü bağlandı: {node_db} ({a.node_host}:{port}); kapsam {', '.join(tables)}; "
          f"{moved} satırın kişisel verisi düğüme taşındı.")
    return node_db


if __name__ == "__main__":
    main()
