"""FR-24 [M] Vergi tarihi ve saat dilimi

Zaman UTC saklanır; tax point ve dönem yargı alanının yerel saatine göre belirlenir; tax point kuralı (ödeme, ifa, fatura) veridir.

Kullanım:  python tests/gereksinim/test_fr_24.py
"""
from ortak import main, test


@test("S1: 31.12.2025 20:30 UTC İstanbul'da 2025, 21:30 UTC 2026 yılına düşer")
def _(db):
    local = "SELECT (%s::timestamptz AT TIME ZONE j.time_zone)::date FROM jurisdiction j WHERE jurisdiction_id = %s"
    tr = db.country("TR")
    assert [db.val(local, t, tr).isoformat() for t in ("2025-12-31 20:30+00", "2025-12-31 21:30+00")] == ["2025-12-31", "2026-01-01"]


@test("işlemin vergi tarihi ülkenin yerel günüdür")
def _(db):
    db.registered("KZ")
    for iso, cur in (("KZ", "KZT"), ("BR", "BRL")):
        t = db.pay(db.campaign(db.advertiser(), 1000, cur), db.community(db.owner(iso), cur, iso), 1000)
        r = db.row("SELECT l.tax_point_date d, (l.transaction_occurred_at AT TIME ZONE j.time_zone)::date e FROM tax_line l "
                   "JOIN jurisdiction j USING (jurisdiction_id) WHERE transaction_id = %s LIMIT 1", t)
        assert r and r["d"] == r["e"], (iso, r)


@test("tax point kuralı veridir: ödeme, hizmetin ifası, fatura tarihi")
def _(db):
    days = ("2026-03-01", "2026-02-10", "2026-04-05")
    for basis, want in zip(("PAYMENT", "SERVICE", "INVOICE"), days):
        assert db.val("SELECT fn_tax_point(%s, %s, %s, %s)", basis, *days).isoformat() == want
    db.has("tax_rule", "tax_point_basis")


@test("zaman damgaları saat dilimlidir (timestamptz)")
def _(db):
    bad = db.rows("SELECT table_name, column_name FROM information_schema.columns WHERE table_schema = 'magfi' AND data_type = 'timestamp without time zone'")
    assert not bad, bad


if __name__ == "__main__":
    main("FR-24")
