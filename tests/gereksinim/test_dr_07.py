"""DR-07 [M] Çift taraflı kayıt

Hareketler journal_entry ve ledger_line'dadır; her para biriminde borç = alacak; dönüşüm FX_CLEARING'den geçer, kur farkı ve makas ayrı satırdır; düzeltme ters kayıttır.

Kullanım:  python tests/gereksinim/test_dr_07.py
"""
from ortak import main, test


@test("satır yalnız borç ya da yalnız alacak taşır")
def _(db):
    db.has("ledger_line", "journal_entry_id", "account_id", "currency_code", "debit", "credit")
    db.credit(db.advertiser(), 10)
    assert not db.rows("SELECT 1 FROM ledger_line WHERE (debit > 0) = (credit > 0)")
    e = db.val("SELECT max(journal_entry_id) FROM journal_entry")
    for d, k in ((5, 5), (0, 0), (-1, 0)):
        db.fails("23514", "INSERT INTO ledger_line (posted_at, journal_entry_id, line_no, account_id, currency_code, debit, credit) "
                          "VALUES (now(), %s, 99, fn_sys_account('CASH', 'USD'), 'USD', %s, %s)", e, d, k)


@test("makaslı dönüşümde makas ayrı satır, her para biriminde borç = alacak")
def _(db):
    db.rate("USD", "TRY", 40)
    db.run("SELECT fn_fx_spread_rule_set(%s, NULL, 0.005, current_date, %s)", db.country("TR"), db.finance)
    t = db.pay(db.campaign(db.advertiser(), 100), db.community(db.owner(), "TRY"), 100)
    rows = db.rows("SELECT a.account_type t, l.currency_code c, l.debit d, l.credit k FROM journal_entry j JOIN ledger_line l USING (journal_entry_id) "
                   "JOIN account a USING (account_id) WHERE source_transaction_id = %s", t)
    for cur in ("USD", "TRY"):
        assert sum(r["d"] - r["k"] for r in rows if r["c"] == cur) == 0, (cur, rows)
        assert any(r["t"] == "FX_CLEARING" and r["c"] == cur for r in rows), cur
    assert [r["k"] for r in rows if r["t"] == "FX_SPREAD_INCOME"] == [16], rows


@test("ters kayıt orijinale referans vermek zorunda (23514)")
def _(db):
    assert db.references("journal_entry", "journal_entry")
    db.fails("23514", "INSERT INTO journal_entry (legal_entity_id, entry_date, entry_type) VALUES (%s, current_date, 'REVERSAL')", db.entity)


if __name__ == "__main__":
    main("DR-07")
