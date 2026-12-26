"""FR-03 [M] Çoklu topluluk yönetimi

Topluluk sahibi farklı para birimlerinde birden fazla topluluğa sahip olabilir.

Kullanım:  python tests/gereksinim/test_fr_03.py
"""
from ortak import key, main, test


@test("aynı sahip üç para biriminde üç topluluk açar, her birinin kazancı kendi cüzdanına gider")
def _(db):
    o, adv = db.owner(), db.advertiser()
    for cur in ("USD", "EUR", "TRY"):
        db.pay(db.campaign(adv, 100, cur), db.community(o, cur), 100)
        assert db.balance(o, cur) == (80, 0, 0), (cur, db.balance(o, cur))
    assert db.val("SELECT count(DISTINCT currency_code) FROM community WHERE owner_id = %s", o) == 3


@test("sahip ikinci topluluğunu uygulamadan başvuruyla ekler, yönetici onaylayınca etkinleşir")
def _(db):
    o = db.owner()
    db.community(o)
    ref = f"https://whatsapp.com/channel/{key()}"
    c = db.val("SELECT fn_community_add('WHATSAPP', %s, 'İkinci kanal', %s)", ref, o)
    assert db.row("SELECT owner_id, is_active, verification_status s FROM community WHERE community_id = %s", c) == \
        {"owner_id": o, "is_active": False, "s": "PENDING"}
    db.run("SELECT fn_community_review(%s, TRUE, 'Sahiplik doğrulandı', %s)", c, db.admin)
    assert db.val("SELECT is_active FROM community WHERE community_id = %s", c)


@test("aynı topluluk ikinci kez kaydedilmez (MG030)")
def _(db):
    ref = f"https://whatsapp.com/channel/{key()}"
    o = db.owner()
    db.run("SELECT fn_community_add('WHATSAPP', %s, 'Kanal', %s)", ref, o)
    db.fails("MG030", "SELECT fn_community_add('WHATSAPP', %s, 'Kanal', %s)", ref, o)


@test("sahip topluluğun para birimini kendisi seçer; seçmezse ülkenin para birimi, kapalı para birimi reddedilir (MGI02)")
def _(db):
    o = db.owner("TR")
    sql = "SELECT fn_community_add('WHATSAPP', %s, 'Kanal', %s, %s::char(3))"
    link = lambda: f"https://whatsapp.com/channel/{key()}"  # noqa: E731
    got = [db.val("SELECT currency_code FROM community WHERE community_id = %s", db.val(sql, link(), o, c)) for c in ("USD", "EUR", None)]
    assert got == ["USD", "EUR", "TRY"], got
    db.run("UPDATE currency SET is_active = FALSE WHERE currency_code = 'JPY'")
    db.fails("MGI02", sql, link(), o, "JPY")
    db.fails("MGI02", sql, link(), o, "ZZZ")


if __name__ == "__main__":
    main("FR-03")
