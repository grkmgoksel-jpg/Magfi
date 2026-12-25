"""NFR-01 [M] Uçtan uca izlenebilirlik

Her cüzdan bakiyesi defterden yeniden hesaplanır; her defter satırı kaynak işleme, kullanılan kura ve ilgili vergi kuralına referans verir.

Kullanım:  python tests/gereksinim/test_nfr_01.py
"""
from ortak import main, test


def spend(db):
    db.obligation("TR", is_withholding_agent=True)
    db.rate("USD", "TRY", 40)
    o = db.owner(status="B2C")
    return o, db.pay(db.campaign(db.advertiser(), 100), db.community(o, "TRY"), 100)


LINES = ("SELECT a.account_type t, l.fx_rate_id, l.tax_rule_id, j.source_transaction_id FROM journal_entry j JOIN ledger_line l USING (journal_entry_id) "
         "JOIN account a USING (account_id) WHERE j.source_transaction_id = %s")


@test("cüzdanın üç bileşeni de defter toplamından aynen çıkar")
def _(db):
    o, _t = spend(db)
    db.withdraw(o, 1000, "TRY")
    w = db.row("SELECT * FROM wallet WHERE wallet_id = %s", db.wallet(o, "TRY"))
    for part, sign in (("available", 1), ("held", 1), ("receivable", -1)):
        total = db.val("SELECT COALESCE(sum(credit - debit), 0) FROM ledger_line WHERE account_id = %s", w[f"{part}_account_id"])
        assert total * sign == w[f"{part}_balance"], (part, total, w)
    db.reconciled()


@test("harcamanın her satırı kaynak işleme bağlıdır; dönüşüm satırları kur kaydını taşır")
def _(db):
    _o, t = spend(db)
    rows = db.rows(LINES, t)
    assert rows and all(r["source_transaction_id"] == t for r in rows)
    fx = [r for r in rows if r["t"] == "FX_CLEARING"]
    assert len(fx) == 2 and all(r["fx_rate_id"] for r in fx), fx


@test("vergi satırı ve vergi borcu satırı uygulanan kurala bağlıdır")
def _(db):
    _o, t = spend(db)
    tax = [r for r in db.rows(LINES, t) if r["t"] == "TAX_PAYABLE"]
    rules = {r["tax_rule_id"] for r in db.rows("SELECT tax_rule_id FROM tax_line WHERE transaction_id = %s", t)}
    assert tax and all(r["tax_rule_id"] in rules for r in tax), (tax, rules)


if __name__ == "__main__":
    main("NFR-01")
