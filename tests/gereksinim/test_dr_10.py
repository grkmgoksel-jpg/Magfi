"""DR-10 [M] Kesin veri tipleri

Tutar NUMERIC(19,4), kur NUMERIC(20,10), oran NUMERIC(9,6); finansal sütunlarda FLOAT ve REAL yoktur.

Kullanım:  python tests/gereksinim/test_dr_10.py
"""
from ortak import gap, main, test


COLUMNS = ("SELECT k.relname t, a.attname c, format_type(a.atttypid, a.atttypmod) f FROM pg_class k JOIN pg_attribute a ON a.attrelid = k.oid AND a.attnum > 0 "
           "WHERE k.relnamespace = 'magfi'::regnamespace AND k.relkind IN ('r', 'p') AND NOT k.relispartition AND NOT a.attisdropped")


@test("S12: katalogda FLOAT/REAL sütun 0 satır")
def _(db):
    bad = db.rows(COLUMNS + " AND a.atttypid IN ('real'::regtype, 'float8'::regtype, 'money'::regtype)")
    assert not bad, bad


@test("defter, işlem, vergi, cüzdan ve fatura tutarları NUMERIC(19,4)")
def _(db):
    tables = ("ledger_line", "financial_transaction", "tax_line", "wallet", "invoice", "topup", "withdrawal", "escrow_account", "campaign")
    rows = [r for r in db.rows(COLUMNS + " AND a.atttypid = 'numeric'::regtype") if r["t"] in tables and "rate" not in r["c"] and r["c"] != "target_amount"]
    assert len(rows) > 20 and all(r["f"] == "numeric(19,4)" for r in rows), [r for r in rows if r["f"] != "numeric(19,4)"]


@gap("ters ibraz, KYC eşiği, stopaj belgesi ve çekimin karşı tutarı NUMERIC(20,4); rapordaki tür NUMERIC(19,4)")
def _(db):
    bad = [f"{r['t']}.{r['c']}" for r in db.rows(COLUMNS + " AND a.atttypid = 'numeric'::regtype") if r["f"] == "numeric(20,4)"]
    assert not bad, bad


@test("kur NUMERIC(20,10), vergi ve komisyon oranı NUMERIC(9,6)")
def _(db):
    f = {(r["t"], r["c"]): r["f"] for r in db.rows(COLUMNS)}
    assert f["fx_rate", "rate"] == "numeric(20,10)"
    for t, c in (("tax_rule", "rate"), ("tax_line", "rate"), ("commission_rule", "rate"), ("financial_transaction", "commission_rate"), ("fx_spread_rule", "rate")):
        assert f[t, c] == "numeric(9,6)", (t, c, f[t, c])


if __name__ == "__main__":
    main("DR-10")
