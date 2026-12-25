"""DR-17 [S] Bölümlendirme

Defter, işlem ve vergi satırı aylık range bölümlüdür; bölüm anahtarı birincil anahtarda ve bu tablolara verilen yabancı anahtarlardadır.

Kullanım:  python tests/gereksinim/test_dr_17.py
"""
import inspect

from ortak import main, test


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


@test("sonraki ayların bölümleri kendiliğinden açılır; varsayılan bölümde kaydı olan ay atlanır")
def _(db):
    from app.services import reminders
    db.run("SELECT fn_create_partitions(60)")
    m = db.val("SELECT to_char(date_trunc('month', current_date) + interval '60 months', 'YYYYMM')")
    for t in ("financial_transaction", "ledger_line", "tax_line"):
        assert db.val("SELECT count(*) FROM pg_inherits WHERE inhrelid = to_regclass(%s) AND inhparent = %s::regclass", f"{t}_{m}", t) == 1, (t, m)
    assert db.val("SELECT fn_create_partitions(60)") == 0
    assert "fn_create_partitions" in inspect.getsource(reminders.run_now), "zamanlanmış iş yok"


if __name__ == "__main__":
    main("DR-17")
