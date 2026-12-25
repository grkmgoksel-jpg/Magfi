"""FR-25 [M] Platform düzeyindeki vergiler

DHV, kurumlar vergisi gibi dönemsel vergiler müşteriye yansıtılmaz; tüzel kişilik ve dönem bazında, eşik aşılınca hesaplanır.

Kullanım:  python tests/gereksinim/test_fr_25.py
"""
from ortak import gap, main, test


def dst(db, threshold):
    db.run("INSERT INTO tax_rule (rule_code, version, jurisdiction_id, tax_type, tax_class, rate, base_method, liable_party, threshold_amount, valid_period) "
           "VALUES ('T-DHV', 1, %s, 'DST', 'PERIODIC', 0.05, 'PERIOD_REVENUE', 'MAGFI', %s, daterange('2025-01-01', NULL))", db.country("TR"), threshold)
    t = db.pay(db.campaign(db.advertiser(), 1000, "TRY"), db.community(db.owner(), "TRY"), 1000)
    return t, db.row("SELECT * FROM v_periodic_tax WHERE rule_code = 'T-DHV' AND legal_entity_id = %s", db.entity)


@test("eşik altında vergi doğmaz, üstünde dönem hasılatından hesaplanır (200 × %5 = 10)")
def _(db):
    _, low = dst(db, 1_000_000)
    assert low and not low["is_due"] and not low["tax_amount"], low
    db.run("UPDATE tax_rule SET threshold_amount = 100 WHERE rule_code = 'T-DHV'")
    high = db.row("SELECT * FROM v_periodic_tax WHERE rule_code = 'T-DHV'")
    assert high["is_due"] and high["revenue"] == 200 and high["tax_amount"] == 10, high


@test("dönemsel vergi işlem satırında müşteriye yansıtılmaz")
def _(db):
    t, _ = dst(db, 0)
    assert not db.val("SELECT count(*) FROM tax_line WHERE transaction_id = %s AND (tax_type = 'DST' OR tax_class = 'PERIODIC')", t)


@test("kurumlar vergisi dönem kârından tüzel kişilik bazında hesaplanır")
def _(db):
    db.run("INSERT INTO tax_rule (rule_code, version, jurisdiction_id, tax_type, tax_class, rate, base_method, liable_party, place_of_supply_basis, valid_period) "
           "VALUES ('T-KV', 1, %s, 'CIT', 'PERIODIC', 0.25, 'PERIOD_PROFIT', 'MAGFI', 'ENTITY_COUNTRY', daterange('2025-01-01', NULL))", db.country("TR"))
    db.pay(db.campaign(db.advertiser(), 1000, "TRY"), db.community(db.owner(), "TRY"), 1000)
    r = db.row("SELECT * FROM v_periodic_tax WHERE rule_code = 'T-KV' AND legal_entity_id = %s", db.entity)
    assert r and r["revenue"] == 200 and r["tax_amount"] == 50, r


@gap("DHV'nin dünya geneli hasılat eşiği (750 milyon avro) tutulmuyor ve denetlenmiyor")
def _(db):
    cols = set(db.columns("tax_rule"))
    assert any("global" in c or "world" in c for c in cols), "tax_rule'da yalnız tek eşik var"


if __name__ == "__main__":
    main("FR-25")
