"""Veritabanını kurar: migration'ları sırayla uygular, uygulama kullanıcısını açar, istenirse demo verisini yükler.

Kullanım:
    python scripts/setup_db.py            # migration'lar + uygulama kullanıcısı
    python scripts/setup_db.py --demo     # + demo verisi
    python scripts/setup_db.py --reset --demo   # şemayı silip baştan kurar (DİKKAT)
"""
import argparse
import hashlib
import os
import pathlib
import sys

import psycopg
from psycopg import sql

ROOT = pathlib.Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT))
from app.config import settings  # noqa: E402
from app.services import fx_auto, transfer  # noqa: E402
from psycopg.rows import dict_row  # noqa: E402

# Windows konsolu/borusu varsayılan olarak cp1252/cp1254 kullanır; '→' gibi karakterler çökme yaratmasın.
for _s in (sys.stdout, sys.stderr):
    if hasattr(_s, "reconfigure"):
        _s.reconfigure(encoding="utf-8", errors="replace")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--demo", action="store_true", help="demo verisini yükle")
    ap.add_argument("--reset", action="store_true", help="magfi şemasını silip yeniden kur")
    ap.add_argument("--tcmb-xml", metavar="DOSYA",
                    help="internetsiz ortam (ör. CI) için: kurları TCMB'den çekmek yerine bu TCMB bülteni dosyasından al")
    args = ap.parse_args()

    import time
    for i in range(30):   # Docker'da veritabanının açılmasını bekle
        try:
            psycopg.connect(settings.admin_dsn, connect_timeout=3).close()
            break
        except psycopg.OperationalError:
            print("veritabanı bekleniyor…")
            time.sleep(2)
    with psycopg.connect(settings.admin_dsn, autocommit=True) as conn:
        cur = conn.cursor()
        cur.execute("SELECT set_config('magfi.audit_key', %s, false), set_config('magfi.data_key', %s, false)",
                    (settings.audit_key, settings.data_key))
        if args.reset:
            print("! magfi şeması siliniyor")
            # Bölümler tek tek silinir: hepsi bir arada silinirse PostgreSQL'in kilit sınırı (max_locks_per_transaction) aşılabilir.
            cur.execute("SELECT c.relname FROM pg_class c WHERE c.relnamespace = to_regnamespace('magfi') AND c.relispartition "
                        "AND c.relkind = 'r'")
            for (name,) in cur.fetchall():
                cur.execute(sql.SQL("DROP TABLE IF EXISTS magfi.{} CASCADE").format(sql.Identifier(name)))
            cur.execute("DROP SCHEMA IF EXISTS magfi CASCADE")
            cur.execute("DROP TABLE IF EXISTS public.schema_migrations")
        cur.execute("CREATE TABLE IF NOT EXISTS public.schema_migrations (name TEXT PRIMARY KEY, applied_at TIMESTAMPTZ DEFAULT now())")
        cur.execute("SELECT name FROM public.schema_migrations")
        done = {r[0] for r in cur.fetchall()}
        for f in sorted((ROOT / "db" / "migrations").glob("*.sql")):
            if f.name in done:
                continue
            print(f"→ {f.name}")
            with conn.transaction():
                cur.execute(f.read_text(encoding="utf-8"))
                cur.execute("SET search_path = public")
                cur.execute("INSERT INTO public.schema_migrations (name) VALUES (%s)", (f.name,))

        # Uygulamanın bağlandığı kısıtlı kullanıcı (NFR-04): magfi_app rolünün üyesi
        cur.execute("SELECT 1 FROM pg_roles WHERE rolname = %s", (settings.app_db_user,))
        if cur.fetchone() is None:
            cur.execute(sql.SQL("CREATE ROLE {} LOGIN PASSWORD {} IN ROLE magfi_app").format(
                sql.Identifier(settings.app_db_user), sql.Literal(settings.app_db_password)))
            print(f"→ uygulama kullanıcısı oluşturuldu: {settings.app_db_user}")
        cur.execute(sql.SQL("ALTER ROLE {} SET search_path = magfi, public").format(sql.Identifier(settings.app_db_user)))

        if args.demo:
            cur.execute("SELECT count(*) FROM magfi.crm_account")
            if cur.fetchone()[0] > 0:
                print("Demo verisi zaten yüklü, atlandı. Baştan kurmak için: --reset --demo")
            else:
                # Örnek işlemler kur dönüşümü yapar; kurlar sahte değil, doğrudan TCMB'den gelir.
                print("→ TCMB kurları")
                try:
                    xml = pathlib.Path(args.tcmb_xml).read_bytes() if args.tcmb_xml else transfer.fetch_tcmb()
                except Exception as e:  # noqa: BLE001
                    sys.exit(f"TCMB'ye ulaşılamadı ({e}). Demo verisi gerçek kurlarla kurulur; internet bağlantısını "
                             "kontrol edip tekrar deneyin.")
                print("→ demo verisi")
                with conn.transaction():
                    # Uygulama açıksa otomatik kur çekimi aynı bülteni bizden önce yüklemiş olabilir; o zaman atla.
                    cur.execute("INSERT INTO magfi.data_exchange_job (direction, job_type, file_format, file_name, file_hash) "
                                "VALUES ('IMPORT','FX_RATES_TCMB','XML','tcmb_kurulum.xml', %s) "
                                "ON CONFLICT DO NOTHING RETURNING data_exchange_job_id", (hashlib.sha256(xml).hexdigest(),))
                    job = cur.fetchone()
                    if job:
                        cur.execute("SELECT magfi.fn_import_tcmb_xml(%s, %s::xml)",
                                    (job[0], xml.decode("utf-8", errors="replace")))
                    else:
                        print("  (bu TCMB bülteni zaten yüklü, atlandı)")
                    # TCMB'de olmayan para birimleri (ör. BRL) için ECB; demo işlemleri bunlara bağlı değil
                    try:
                        with conn.transaction():
                            print("→ ECB kurları:", fx_auto.import_ecb(conn.cursor(row_factory=dict_row)) or "gerek yok")
                    except Exception as e:  # noqa: BLE001
                        print(f"! ECB kurları alınamadı ({e}); uygulama açılınca yeniden denenecek.")
                    cur.execute((ROOT / "db" / "seed" / "demo.sql").read_text(encoding="utf-8"))
    print("Veritabanı hazır.")


if __name__ == "__main__":
    main()
