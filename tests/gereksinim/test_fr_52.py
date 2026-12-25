"""FR-52 [M] İşlemi yapan tüzel kişilik seçim kuralı

Fatura ve ödeme için tüzel kişilik ayrı ayrı, ülke/para birimi/hizmet türüne göre geçerlilik tarihli kuralla seçilir; kişilik ve kural sürümü işleme yazılır.

Kullanım:  python tests/gereksinim/test_fr_52.py
"""
import datetime

from ortak import key, main, test


def second_entity(db):
    ro = db.country("RO")
    e = db.val("INSERT INTO legal_entity (legal_name, tax_number, registration_country_id, functional_currency) "
               "VALUES ('Magfi Romania', %s, %s, 'RON') RETURNING legal_entity_id", key(), ro)
    db.series(entity=e, iso="RO")
    return e


SET = "SELECT fn_entity_rule_set(%s, %s, %s, %s, NULL, NULL, %s, %s, %s, 'test kuralı')"


@test("S22: TR reklamverene faturayı E2 keser, TR bireysel sahibe E1 öder; ikisi ve kural sürümleri işlemde")
def _(db):
    e2, tr = second_entity(db), db.country("TR")
    today = db.val("SELECT fn_entity_today(%s)", db.entity)
    bill = db.val(SET, "BILLING", tr, None, None, e2, today, db.finance)
    pay = db.val(SET, "PAYOUT", None, tr, "B2C", db.entity, today, db.finance)
    t = db.pay(db.campaign(db.advertiser(), 100), db.community(db.owner(status="B2C")), 100)
    r = db.row("SELECT billing_entity_id, billing_rule_id, payout_entity_id, payout_rule_id FROM financial_transaction WHERE transaction_id = %s", t)
    assert tuple(r.values()) == (e2, bill, db.entity, pay), r
    i = db.row("SELECT i.legal_entity_id FROM invoice i JOIN invoice_line USING (invoice_id) WHERE transaction_id = %s AND direction = 'ISSUED_BY_MAGFI'", t)
    assert i["legal_entity_id"] == e2, i


@test("kural geçerlilik tarihlidir: geçmişe yazılmaz, kayıtlı kural değiştirilemez, yetkisiz eklenemez")
def _(db):
    e2, tr = second_entity(db), db.country("TR")
    today = db.val("SELECT fn_entity_today(%s)", db.entity)
    yesterday = today - datetime.timedelta(days=1)
    db.fails("MG059", SET, "BILLING", tr, None, None, e2, yesterday, db.finance)
    db.fails("42501", SET, "BILLING", tr, None, None, e2, today, db.advertiser())
    r = db.val(SET, "BILLING", tr, None, None, e2, today, db.finance)
    db.fails("MG005", "UPDATE entity_selection_rule SET legal_entity_id = %s WHERE entity_rule_id = %s", db.entity, r)


if __name__ == "__main__":
    main("FR-52")
