"""FR-57 [S] Limit ve ücret yönetimi

Asgari/azami tutar, günlük/aylık limit ve ücret ülke, segment ve para birimi bazında geçerlilik tarihlidir; uygulanan kural sürümü işleme yazılır.

Kullanım:  python tests/gereksinim/test_fr_57.py
"""
from ortak import IBAN, key, main, test


SET = "SELECT fn_limit_rule_set(%s, %s, %s, 'USD', %s, %s, %s, %s, %s, %s, fn_entity_today(fn_default_entity()), %s)"


def create(db, adv, amount):
    return ("SELECT fn_topup_create('TEST', %s, %s, %s, 'CARD', %s)", key(), db.wallet(adv), amount, adv)


@test("asgari, azami ve günlük limit uygulanır; tam sınır kabul edilir")
def _(db):
    db.run(SET, "TOPUP", None, None, 10, 200, 300, 500, 0, 0, db.finance)
    adv = db.advertiser()
    for amount in (9, 201):
        db.fails("MG006", *create(db, adv, amount))
    db.run(*create(db, adv, 200))
    db.fails("MG068", *create(db, adv, "100.01"))
    db.run(*create(db, adv, 100))


@test("ücret hesaplanır, kural sürümü işlemde: 200 × %2 = 4")
def _(db):
    rule = db.val(SET, "TOPUP", None, None, 1, None, None, None, 0.02, 1, db.finance)
    r = db.row("SELECT * FROM topup WHERE topup_id = %s", db.topup(db.advertiser(), 200))
    assert (r["fee_amount"], r["limit_fee_rule_id"]) == (4, rule), r


@test("çekimde de limit ve ücret uygulanır")
def _(db):
    db.run(SET, "WITHDRAWAL", None, None, 20, 80, None, None, 0, 3, db.finance)
    o = db.owner()
    db.credit(o, 100)
    db.fails("MG006", "SELECT fn_withdrawal_request('TEST', %s, %s, 10, %s, %s)", key(), db.wallet(o), IBAN, o)
    assert db.val("SELECT fee_amount FROM withdrawal WHERE withdrawal_id = %s", db.withdraw(o, 50)) == 3


@test("ülke kuralı yalnız o ülkede, segment kuralı yalnız o segmentte geçerlidir; yetkisiz eklenemez")
def _(db):
    gen = db.val(SET, "TOPUP", None, None, 10, 1000, None, None, 0, 0, db.finance)
    ro = db.val(SET, "TOPUP", db.country("RO"), None, 1, 2, None, None, 0, 0, db.finance)
    vip = db.val(SET, "TOPUP", None, "VIP", 1, 9000, None, None, 0, 0, db.finance)
    pick = "SELECT limit_fee_rule_id FROM fn_limit_rule('TOPUP', %s, %s, 'USD')"
    assert [db.val(pick, db.country(c), s) for c, s in (("TR", "STANDARD"), ("RO", "STANDARD"), ("TR", "VIP"))] == [gen, ro, vip]
    db.fails("42501", SET, "TOPUP", None, None, 1, 2, None, None, 0, 0, db.advertiser())


if __name__ == "__main__":
    main("FR-57")
