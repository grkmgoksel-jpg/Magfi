"""FR-07 [M] Tek para biriminde çekim

Sahip farklı para birimlerindeki kazançlarını seçtiği tek para biriminde çeker; her bacak ayrı dönüşüm kaydıdır.

Kullanım:  python tests/gereksinim/test_fr_07.py
"""
from ortak import main, test


@test("USD ve EUR kazancı TRY olarak çekilir; iki bacak iki ayrı kur kaydıyla")
def _(db):
    o = db.owner()
    legs = {"USD": (100, 40, 4000), "EUR": (50, 45, 2250)}
    used = set()
    for cur, (amount, rate, target) in legs.items():
        fx = db.rate(cur, "TRY", rate)
        db.credit(o, amount, cur)
        w = db.withdraw(o, amount, cur)
        assert db.val("SELECT fn_withdrawal_set_target(%s, 'TRY', %s)", w, o) == target
        t = db.complete(w, o)
        r = db.row("SELECT * FROM financial_transaction WHERE transaction_id = %s", t)
        assert (r["amount"], r["currency_code"], r["amount_local"], r["local_currency_code"], r["fx_rate_id"]) == (amount, cur, target, "TRY", fx), r
        used.add(r["fx_rate_id"])
        assert db.balance(o, cur) == (0, 0, 0)
    assert len(used) == 2
    db.reconciled()


@test("başkasının çekiminin para birimi değiştirilemez (MG018)")
def _(db):
    o = db.owner()
    db.rate("USD", "TRY", 40)
    db.credit(o, 10)
    db.fails("MG018", "SELECT fn_withdrawal_set_target(%s, 'TRY', %s)", db.withdraw(o, 10), db.owner())


if __name__ == "__main__":
    main("FR-07")
