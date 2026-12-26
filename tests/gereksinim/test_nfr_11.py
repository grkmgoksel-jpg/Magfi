"""NFR-11 [S] Test edilebilirlik

Senaryolar deterministik sentetik veriyle tekrarlanabilir; vergi, kur ve komisyon fonksiyonları elle hesaplanmış küçük örneklerle doğrulanır.

Kullanım:  python tests/gereksinim/test_nfr_11.py
"""
import re
from decimal import Decimal as D

from ortak import main, source, test


import psycopg


def scenario(db):
    db.obligation("TR", is_withholding_agent=True)
    db.rate("USD", "TRY", "41.2345")
    o = db.owner(status="B2C")
    t = db.pay(db.campaign(db.advertiser(), 500), db.community(o, "TRY"), "333.33")
    return db.balance(o, "TRY"), db.rows("SELECT a.account_type t, l.currency_code c, l.debit d, l.credit k FROM journal_entry j JOIN ledger_line l USING "
                                         "(journal_entry_id) JOIN account a USING (account_id) WHERE source_transaction_id = %s ORDER BY 1, 2, 3, 4", t)


@test("aynı senaryo iki kez çalışınca aynı bakiyeyi ve aynı defter satırlarını verir")
def _(db):
    got = []
    for _i in range(2):
        try:
            with db.conn.transaction():
                got.append(scenario(db))
                raise psycopg.errors.RaiseException("geri al")
        except psycopg.errors.RaiseException:
            pass
    assert got[0] == got[1] and got[0][1], got


@test("demo verisi rastgele değer üretmez")
def _():
    sql = source("db/seed/*.sql").lower()
    assert "random()" not in sql, "tohumda random() var"


@test("elle hesap: 333,33 USD; komisyon 66,67; pay 266,66; stopaj 40,00; 226,66 × 41,2345 = 9.346,21 TRY")
def _(db):
    assert scenario(db)[0][0] == D("9346.21"), scenario(db)[0]


@test("hacim ve yük testleri sabit tohumla üretir")
def _():
    assert "setseed(" in source("tests/test_volume.py")
    load = source("tests/load_test.py")
    assert "random.Random(" in load and not re.findall(r"\brandom\.(?:random|randint|choice|uniform)\(", load)


if __name__ == "__main__":
    main("NFR-11")
