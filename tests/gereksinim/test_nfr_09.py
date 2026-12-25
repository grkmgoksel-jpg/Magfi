"""NFR-09 [S] Ölçeklenebilirlik

Hacim 10 katına çıkınca hedefler, uygulama kodu değişmeden bölümlendirme ve indeksle korunur. 10 kat hacim ölçümü tests/test_volume.py içindedir.

Kullanım:  python tests/gereksinim/test_nfr_09.py
"""
import json

from ortak import main, source, test


def plan(db, sql, *params):
    return json.dumps(db.row("EXPLAIN (FORMAT JSON) " + sql, *params)["QUERY PLAN"])


@test("ay süzgeci yalnız o ayın bölümünü okur")
def _(db):
    for table, col in (("ledger_line", "posted_at"), ("financial_transaction", "occurred_at"), ("tax_line", "transaction_occurred_at")):
        p = plan(db, f"SELECT * FROM {table} WHERE {col} >= '2026-12-01 00:00+00' AND {col} < '2026-12-31 00:00+00'")
        assert f"{table}_202612" in p and f"{table}_202611" not in p and f"{table}_202701" not in p, table


@test("hesap hareketi, işlem ve kampanya sorguları indeksle çalışır")
def _(db):
    db.run("SET LOCAL enable_seqscan = off")
    for sql in ("SELECT * FROM ledger_line WHERE account_id = 1", "SELECT * FROM ledger_line WHERE journal_entry_id = 1",
                "SELECT * FROM financial_transaction WHERE campaign_id = 1", "SELECT * FROM tax_line WHERE transaction_id = 1"):
        assert "Seq Scan" not in plan(db, sql), sql


@test("bölüm adı uygulama kodunda geçmez: yeni bölüm kod değişikliği istemez")
def _():
    code = source("app/**/*.py")
    assert not any(f"{t}_20" in code for t in ("ledger_line", "financial_transaction", "tax_line"))


if __name__ == "__main__":
    main("NFR-09")
