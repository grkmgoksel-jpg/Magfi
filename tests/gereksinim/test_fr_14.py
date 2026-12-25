"""FR-14 [M] Para birimi yönetimi

Para birimleri ISO 4217 kodu ve ondalık basamakla tutulur; yeni ekleme ya da pasife alma geçmişi bozmaz.

Kullanım:  python tests/gereksinim/test_fr_14.py
"""
from ortak import main, source, test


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


@test("para birimi veriyle eklenir ve pasife alınır; kuralları veritabanı denetler (MG082)")
def _(db):
    sql = "SELECT fn_currency_set(%s::text, %s::text, %s::text, %s::int, %s::boolean, %s::bigint)"
    db.run(sql, "xts", "963", "Deneme parası", 3, True, db.finance)
    r = db.row("SELECT * FROM currency WHERE currency_code = 'XTS'")
    assert (r["numeric_code"].strip(), r["minor_unit"], r["is_active"]) == ("963", 3, True), r
    db.run(sql, "XTS", "963", "Deneme parası", 3, False, db.finance)
    assert db.val("SELECT is_active FROM currency WHERE currency_code = 'XTS'") is False
    db.wallet(db.advertiser(), "USD")
    db.fails("MG082", sql, "USD", "840", "US Dollar", 3, True, db.finance)       # kullanılmış para biriminin basamağı
    db.fails("MG082", sql, "TRY", "949", "Turkish Lira", 2, False, db.finance)   # beyan para birimi kapatılamaz
    db.fails("MG082", sql, "XT", "963", "Deneme", 2, True, db.finance)
    db.fails("42501", sql, "XTS", "963", "Deneme", 3, True, db.advertiser())
    assert "fn_currency_set" in source("app/routes/*.py"), "ekran yok"


if __name__ == "__main__":
    main("FR-14")
