"""DR-17 [S] Bölümlendirme

Defter, işlem ve vergi satırı aylık range bölümlüdür; bölüm anahtarı birincil anahtarda ve bu tablolara verilen yabancı anahtarlardadır.

Kullanım:  python tests/gereksinim/test_dr_17.py
"""
from ortak import gap, main, source, test


KEYS = {"ledger_line": "posted_at", "financial_transaction": "occurred_at", "tax_line": "transaction_occurred_at"}


@test("üç tablo aylık bölümlü ve bölüm anahtarı birincil anahtarda")
def _(db):
    for t, col in KEYS.items():
        assert db.val("SELECT pg_get_partkeydef(%s::regclass)", t) == f"RANGE ({col})"
        assert col in db.val("SELECT pg_get_constraintdef(oid) FROM pg_constraint WHERE conrelid = %s::regclass AND contype = 'p'", t), t
        bound = db.val("SELECT pg_get_expr(relpartbound, oid) FROM pg_class WHERE oid = %s::regclass", f"{t}_202612")
        assert "2026-12-01" in bound and "2027-01-01" in bound, bound


@test("bölümlü tablolara verilen yabancı anahtarlar bileşiktir")
def _(db):
    single = db.rows("SELECT conrelid::regclass::text t, confrelid::regclass::text f FROM pg_constraint WHERE contype = 'f' AND conparentid = 0 "
                     "AND confrelid IN ('ledger_line'::regclass, 'financial_transaction'::regclass, 'tax_line'::regclass) AND array_length(conkey, 1) < 2")
    assert not single, single


@test("kayıt kendi ayının bölümüne düşer")
def _(db):
    db.credit(db.advertiser(), 10)
    r = db.row("SELECT tableoid::regclass::text t, to_char(posted_at AT TIME ZONE 'UTC', 'YYYYMM') m FROM ledger_line ORDER BY ledger_line_id DESC LIMIT 1")
    assert r["t"].endswith(r["m"]), r


@gap("Ocak 2028'den sonrası için bölüm açan iş ya da fonksiyon yok; kayıtlar varsayılan bölüme düşer")
def _():
    code = source("app/**/*.py") + source("db/migrations/*.sql")
    assert "fn_create_partitions" in code or "PARTITION OF" in source("app/**/*.py", "scripts/*.py"), "bölümler yalnız kurulumda sabit aralık için açılıyor"


if __name__ == "__main__":
    main("DR-17")
