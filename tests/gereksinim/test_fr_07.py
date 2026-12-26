"""FR-07 [M] Tek para biriminde çekim

Sahip farklı para birimlerindeki kazançlarını seçtiği tek para biriminde çeker; her bacak ayrı dönüşüm kaydıdır.

Kullanım:  python tests/gereksinim/test_fr_07.py
"""
from decimal import Decimal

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


@test("S6: beş para birimindeki kazanç USD olarak çekilir: 25,00 + 90,91 + 68,18 + 100,00 + 106,67 = 390,76 USD, beş kur kaydı")
def _(db):
    o, got, used = db.owner(), [], set()
    for amount, cur, per_usd in ((1000, "TRY", "40"), (500, "BRL", "5.5"), (300, "RON", "4.4"), (50000, "KZT", "500"), (400, "SAR", "3.75")):
        db.rate(cur, "USD", (Decimal(1) / Decimal(per_usd)).quantize(Decimal("0.0000000001")))
        db.credit(o, amount, cur)
        w = db.withdraw(o, amount, cur)
        db.run("SELECT fn_withdrawal_set_target(%s, 'USD', %s)", w, o)
        r = db.row("SELECT * FROM financial_transaction WHERE transaction_id = %s", db.complete(w, o))
        assert (r["amount"], r["currency_code"], r["local_currency_code"]) == (amount, cur, "USD"), r
        got.append(r["amount_local"])
        used.add(r["fx_rate_id"])
    assert got == [Decimal(x) for x in ("25.00", "90.91", "68.18", "100.00", "106.67")] and sum(got) == Decimal("390.76"), got
    assert len(used) == 5 and None not in used, used
    db.reconciled()


if __name__ == "__main__":
    main("FR-07")
