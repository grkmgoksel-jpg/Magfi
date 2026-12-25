"""FR-01 [M] Bütçe yükleme

Reklamveren, sistemde aktif tanımlı her para biriminde bakiye yükleyebilir.

Kullanım:  python tests/gereksinim/test_fr_01.py
"""
from ortak import gap, key, main, test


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


@gap("pasife alınan para biriminde yükleme reddedilmiyor")
def _(db):
    adv = db.advertiser()
    w = db.wallet(adv, "CHF")
    db.run("UPDATE currency SET is_active = FALSE WHERE currency_code = 'CHF'")
    before = db.val("SELECT count(*) FROM topup")
    try:
        with db.conn.transaction():
            db.run("SELECT fn_topup_create('TEST', %s, %s, 100, 'CARD', %s)", key(), w, adv)
    except Exception:  # noqa: BLE001  hangi kodla reddedildiği burada önemli değil
        pass
    assert db.val("SELECT count(*) FROM topup") == before, "pasif para biriminde yükleme açıldı"


if __name__ == "__main__":
    main("FR-01")
