"""FR-13 [M] Tekrarlanan işlem koruması (idempotency)

Aynı anahtarla gelen ikinci istek yeni kayıt oluşturmaz, ilk işlemin sonucunu döndürür.

Kullanım:  python tests/gereksinim/test_fr_13.py
"""
from ortak import IBAN, key, main, test


@test("yükleme, harcama ve çekim aynı anahtarla tekrarlanınca ilk sonuç döner, para bir kez hareket eder")
def _(db):
    adv, o = db.advertiser(), db.owner()
    k = key()
    a, b = (db.val("SELECT fn_topup_create('TEST', %s, %s, 100, 'CARD', %s)", k, db.wallet(adv), adv) for _ in range(2))
    assert a == b
    c, m, k = db.campaign(adv, 100), db.community(o), key()
    a, b = (db.val("SELECT fn_campaign_payout('TEST', %s, %s, %s, 50, %s)", k, c, m, adv) for _ in range(2))
    assert a == b and db.balance(o) == (40, 0, 0)
    k = key()
    a, b = (db.val("SELECT fn_withdrawal_request('TEST', %s, %s, 10, %s, %s)", k, db.wallet(o), IBAN, o) for _ in range(2))
    assert a == b and db.balance(o) == (30, 10, 0)


@test("aynı anahtar farklı içerikle gelirse reddedilir (MG010)")
def _(db):
    adv, k = db.advertiser(), key()
    db.run("SELECT fn_topup_create('TEST', %s, %s, 100, 'CARD', %s)", k, db.wallet(adv), adv)
    db.fails("MG010", "SELECT fn_topup_create('TEST', %s, %s, 999, 'CARD', %s)", k, db.wallet(adv), adv)


if __name__ == "__main__":
    main("FR-13")
