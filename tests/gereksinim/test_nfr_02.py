"""NFR-02 [M] Sayısal doğruluk ve yuvarlama

Tutar kesin ondalıktır; yalnız kayda yazılırken para biriminin basamağına ve tanımlı moda göre yuvarlanır; kalan kuruş tanımlı hesaba gider; vergi yuvarlama düzeyi veridir.

Kullanım:  python tests/gereksinim/test_nfr_02.py
"""
from decimal import Decimal as D

from ortak import main, test


@test("yuvarlama para biriminin basamağına göre: USD 2, JPY 0, KWD 3; varsayılan yarım yukarı")
def _(db):
    r = lambda a, c: db.val("SELECT fn_round_money(%s::numeric, %s)", a, c)
    assert (r("0.125", "USD"), r("-0.125", "USD"), r("2.5", "JPY"), r("1.2345", "KWD")) == (D("0.13"), D("-0.13"), 3, D("1.235"))


@test("yuvarlama modu ülkeye göre veridir; alt yargı alanı üstten alır")
def _(db):
    br = db.country("BR")
    db.run("SELECT fn_rounding_mode_set(%s, 'HALF_EVEN', %s)", br, db.finance)
    st = db.val("INSERT INTO jurisdiction (parent_jurisdiction_id, level, iso_country_code, subdivision_code, name, reporting_currency, time_zone, residency_region) "
                "VALUES (%s, 'STATE', 'BR', 'T-ST', 'Eyalet', 'BRL', 'America/Sao_Paulo', 'BR') RETURNING jurisdiction_id", br)
    for j in (br, st):
        assert db.val("SELECT fn_round_money(0.125, 'USD', %s)", j) == D("0.12") and db.val("SELECT fn_round_money(0.135, 'USD', %s)", j) == D("0.14")


@test("küsuratlı 30 harcamada her yevmiye kaydı kuruşu kuruşuna dengeli, paylar toplamı harcamaya eşit")
def _(db):
    m = db.community(db.owner("BR", rate="0.137"), "BRL", "BR")
    c = db.campaign(db.advertiser(), 5000, "BRL")
    total = D(0)
    for i in range(30):
        amount = D("33.33") + D(i) * D("1.07")
        db.pay(c, m, amount)
        total += amount
    assert db.val("SELECT balance FROM escrow_account WHERE campaign_id = %s", c) == 5000 - total
    db.reconciled()


@test("vergi yuvarlamasının düzeyi kuralda veridir (LINE / INVOICE); kalan kuruş ROUNDING hesabına yazılır")
def _(db):
    m = db.community(db.owner("BR"), "BRL", "BR")
    c = db.campaign(db.advertiser(), 5000, "BRL")
    differs = moved = False
    for amount in ("33.33", "47.11", "61.07", "12.34", "88.88", "19.99"):
        got = []
        for level in ("LINE", "INVOICE"):
            db.run("UPDATE tax_rule SET rounding_level = %s WHERE jurisdiction_id = %s", level, db.country("BR"))
            got.append(db.val("SELECT tax FROM fn_payout_quote(%s, %s, %s)", c, m, amount))
            moved = moved or db.account_sum(db.pay(c, m, amount), "ROUNDING") != 0
        differs = differs or got[0] != got[1]
    assert differs and moved, (differs, moved)
    db.fails("23514", "UPDATE tax_rule SET rounding_level = 'KEYFI'")
    db.reconciled()


if __name__ == "__main__":
    main("NFR-02")
