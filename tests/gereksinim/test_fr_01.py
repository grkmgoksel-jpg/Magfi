"""FR-01 [M] Bütçe yükleme

Reklamveren, sistemde aktif tanımlı her para biriminde bakiye yükleyebilir.

Kullanım:  python tests/gereksinim/test_fr_01.py
"""
from ortak import key, main, test


@test("aktif para birimlerinin hepsinde yükleme yapılır ve cüzdana geçer")
def _(db):
    adv = db.advertiser()
    currencies = [r["currency_code"] for r in db.rows("SELECT currency_code FROM currency WHERE is_active ORDER BY 1")]
    assert {"TRY", "BRL", "RON", "KZT", "SAR", "USD", "EUR"} <= set(currencies)
    for cur in currencies:
        fee = db.val("SELECT fee_amount FROM topup WHERE topup_id = %s", db.topup(adv, 500, cur))
        assert db.balance(adv, cur) == (500 - fee, 0, 0), (cur, db.balance(adv, cur))
    db.reconciled()


@test("onaylanmamış yükleme bakiyeye yansımaz")
def _(db):
    adv = db.advertiser()
    db.pending_topup(adv, 100)
    assert db.balance(adv) == (0, 0, 0)


@test("sıfır tutar ve başkasının cüzdanı reddedilir")
def _(db):
    adv, other = db.advertiser(), db.advertiser()
    w = db.wallet(adv)
    db.fails("22023", "SELECT fn_topup_create('TEST', %s, %s, 0, 'CARD', %s)", key(), w, adv)
    db.fails("MG018", "SELECT fn_topup_create('TEST', %s, %s, 10, 'CARD', %s)", key(), w, other)


@test("pasif para biriminde yükleme, kampanya ve topluluk açılmaz (MG081); var olan bakiye çekilebilir")
def _(db):
    adv, o = db.advertiser(), db.owner()
    w = db.wallet(adv, "CHF")
    db.credit(o, 100, "CHF")
    db.run("UPDATE currency SET is_active = FALSE WHERE currency_code = 'CHF'")
    db.fails("MG081", "SELECT fn_topup_create('TEST', %s, %s, 100, 'CARD', %s)", key(), w, adv)
    db.fails("MG081", "SELECT fn_campaign_create(%s, 'Test', 'CHF', 100, now(), now() + interval '5 days')", adv)
    db.fails("MG081", "INSERT INTO community (owner_id, external_id, title, country_id, currency_code) VALUES (%s, '-1009', 'Test', %s, 'CHF')", o, db.country("TR"))
    assert db.withdraw(o, 40, "CHF"), "eski bakiye çekilemiyor"


if __name__ == "__main__":
    main("FR-01")
