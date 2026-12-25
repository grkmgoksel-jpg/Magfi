"""NFR-06 [M] Veri koruma ve veri ikameti

Her kullanıcının veri ikamet bölgesi bellidir; yerelleştirme kısıtı olan veri (KZ kişisel veri, SA e-fatura arşivi) ilgili bölge düğümünde tutulabilir.

Kullanım:  python tests/gereksinim/test_nfr_06.py
"""
import contextlib
import io
import os
import sys

from ortak import app_copy, connect, main, ROOT, settings, test


@test("ikamet bölgesi ülkeden gelir ve hesapta, cüzdanda, belgede saklanır")
def _(db):
    for iso, region in (("TR", "TR"), ("BR", "BR"), ("RO", "EU"), ("KZ", "KZ"), ("SA", "SA")):
        a = db.advertiser(iso)
        assert db.val("SELECT residency_region FROM crm_account WHERE crm_account_id = %s", a) == region, iso
        assert db.val("SELECT residency_region FROM wallet WHERE wallet_id = %s", db.wallet(a)) == region, iso
    db.has("invoice", "residency_region")
    db.has("external_compliance_queue", "residency_region")


@test("kişisel veri taşıyan bütün şifreli sütunlar bölge yönlendirmesine kayıtlı")
def _(db):
    out = db.rows("SELECT c.table_name, c.column_name FROM information_schema.columns c JOIN pg_class k ON k.oid = c.table_name::regclass "
                  "WHERE c.table_schema = 'magfi' AND c.data_type = 'bytea' AND c.column_name LIKE '%%\\_enc' AND NOT k.relispartition AND %s "
                  "AND NOT EXISTS (SELECT 1 FROM pii_column p WHERE p.table_name = c.table_name AND p.column_name = c.column_name)", True)
    # denetim izi ve yük anahtarı kişisel verinin kendisi değildir
    assert {r["table_name"] for r in out} <= {"audit_log", "outbox_payload_key"}, out


@test("Kazakistan düğümü bağlanınca kişisel veri merkezde değil düğümdedir; Türkiye verisi merkezde kalır")
def _():
    sys.path.insert(0, str(ROOT / "scripts"))
    import region_node
    node = f"magfi_g_dugum_{os.getpid()}"
    try:
        with app_copy() as (db, _appdb):
            db.conn.commit()
            with contextlib.redirect_stdout(io.StringIO()):
                region_node.main(["--region", "KZ", "--db", settings.db_name, "--node-db", node, "--actor", str(db.admin)])
            stored = {}
            for iso in ("KZ", "TR"):
                a = db.owner(iso, email=True)
                stored[iso] = bytes(db.val("SELECT address_enc FROM contact_point WHERE crm_account_id = %s", a))
                assert "@test.local" in db.val("SELECT fn_contact_address(contact_point_id) FROM contact_point WHERE crm_account_id = %s", a), iso
            db.conn.commit()
            assert stored["KZ"].startswith(b"MGNODE|") and not stored["TR"].startswith(b"MGNODE|"), stored
            with connect(node) as n:
                assert n.execute("SELECT count(*) AS n FROM regional_vault").fetchone()["n"] >= 1
    finally:
        with connect("postgres", autocommit=True) as c:
            c.execute(f'DROP DATABASE IF EXISTS "{node}" WITH (FORCE)')


if __name__ == "__main__":
    main("NFR-06")
