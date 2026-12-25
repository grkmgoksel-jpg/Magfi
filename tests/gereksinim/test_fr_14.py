"""FR-14 [M] Para birimi yönetimi

Para birimleri ISO 4217 kodu ve ondalık basamakla tutulur; yeni ekleme ya da pasife alma geçmişi bozmaz.

Kullanım:  python tests/gereksinim/test_fr_14.py
"""
from ortak import gap, main, source, test


@test("ISO 4217 harf ve sayı kodu, ondalık basamak: JPY 0, USD 2, KWD 3")
def _(db):
    got = {r["currency_code"]: (r["numeric_code"], r["minor_unit"]) for r in db.rows("SELECT * FROM currency")}
    assert got["JPY"] == ("392", 0) and got["USD"] == ("840", 2) and got["KWD"] == ("414", 3)
    db.fails("23514", "INSERT INTO currency (currency_code, numeric_code, name, minor_unit) VALUES ('usd', '999', 'x', 2)")


@test("yeni para birimi yalnız veriyle eklenir ve hemen kullanılır")
def _(db):
    db.run("INSERT INTO currency (currency_code, numeric_code, name, minor_unit) VALUES ('EGP', '818', 'Mısır lirası', 2)")
    adv = db.advertiser()
    db.topup(adv, 100, "EGP")
    assert db.balance(adv, "EGP") == (100, 0, 0)


@test("pasife alma geçmiş kayıtları ve bakiyeyi bozmaz; işlem görmüş para birimi silinemez")
def _(db):
    adv = db.advertiser()
    t = db.topup(adv, 100, "CHF")
    db.run("UPDATE currency SET is_active = FALSE WHERE currency_code = 'CHF'")
    assert db.balance(adv, "CHF") == (100, 0, 0) and db.val("SELECT status FROM topup WHERE topup_id = %s", t) == "CONFIRMED"
    db.fails("23503", "DELETE FROM currency WHERE currency_code = 'CHF'")
    db.reconciled()


@gap("para birimi ekleme ve pasife alma için ekran ya da yetkili fonksiyon yok")
def _():
    code = source("app/**/*.py", "db/migrations/[1-9]*.sql")
    assert "INSERT INTO currency (" in code.replace("INSERT INTO magfi.currency", "INSERT INTO currency") and "UPDATE currency" in code \
        and "fn_currency" in code, "para birimi yönetimi yok"


if __name__ == "__main__":
    main("FR-14")
