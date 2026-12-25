"""FR-21 [M] Vergi bağlantı noktalarının kaydı

İşlem; iki tarafın ülkesi ve statüsünü, tüzel kişiliği, hizmetin yerini ve tax point tarihini saklar.

Kullanım:  python tests/gereksinim/test_fr_21.py
"""
from ortak import main, test


@test("Romanyalı B2B reklamveren + Türkiye'deki bireysel sahip: bütün bağlantı noktaları kayıtlı")
def _(db):
    adv, o = db.advertiser("RO", "B2B"), db.owner(status="B2C")
    t = db.pay(db.campaign(adv, 100), db.community(o), 100)
    r = db.row("SELECT * FROM financial_transaction WHERE transaction_id = %s", t)
    assert (r["advertiser_country_id"], r["advertiser_status"]) == (db.country("RO"), "B2B"), r
    assert (r["owner_country_id"], r["owner_status"]) == (db.country("TR"), "B2C"), r
    assert (r["billing_entity_id"], r["payout_entity_id"]) == (db.entity, db.entity), r
    assert r["place_of_supply_id"] and r["tax_point_date"] == db.val("SELECT fn_jurisdiction_today(%s)", db.country("TR")), r


@test("sonradan değişen profil geçmiş işlemin bağlantı noktasını değiştirmez")
def _(db):
    adv = db.advertiser("RO", "B2B")
    t = db.pay(db.campaign(adv, 100), db.community(db.owner()), 100)
    db.run("UPDATE crm_account SET b2b_status = 'B2C', country_id = %s WHERE crm_account_id = %s", db.country("TR"), adv)
    r = db.row("SELECT advertiser_status, advertiser_country_id FROM financial_transaction WHERE transaction_id = %s", t)
    assert (r["advertiser_status"], r["advertiser_country_id"]) == ("B2B", db.country("RO")), r


if __name__ == "__main__":
    main("FR-21")
