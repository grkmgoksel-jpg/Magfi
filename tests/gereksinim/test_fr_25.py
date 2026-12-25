"""FR-25 [M] Platform düzeyindeki vergiler

DHV, kurumlar vergisi gibi dönemsel vergiler müşteriye yansıtılmaz; tüzel kişilik ve dönem bazında, eşik aşılınca hesaplanır.

Kullanım:  python tests/gereksinim/test_fr_25.py
"""
from ortak import main, test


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


@test("DHV'nin dünya geneli eşiği (750 milyon avro) ayrıca aranır; grup hasılatını finans girer")
def _(db):
    dst(db, 100)
    rule = db.row("SELECT * FROM tax_rule WHERE tax_type = 'DST' AND rule_code <> 'T-DHV' ORDER BY version DESC LIMIT 1")
    assert not rule or (rule["global_threshold_amount"], rule["global_threshold_currency"]) == (750_000_000, "EUR"), rule
    db.run("UPDATE tax_rule SET global_threshold_amount = 750000000, global_threshold_currency = 'EUR' WHERE rule_code = 'T-DHV'")
    sql, view = "SELECT fn_group_revenue_set(%s::int, %s::numeric, %s::text, %s::text, %s::bigint)", "SELECT * FROM v_periodic_tax WHERE rule_code = 'T-DHV'"
    year = db.val("SELECT extract(year FROM current_date)::int")
    assert not db.row(view)["is_due"] and db.row(view)["group_revenue"] is None, "hasılat girilmeden vergi doğdu"
    db.run(sql, year - 1, 700_000_000, "EUR", "Konsolide mali tablo", db.finance)
    assert not db.row(view)["is_due"] and db.row(view)["tax_amount"] == 0, db.row(view)
    db.run(sql, year - 1, 800_000_000, "EUR", "Konsolide mali tablo (düzeltme)", db.finance)
    assert db.row(view)["is_due"] and db.row(view)["tax_amount"] == 10, db.row(view)
    db.fails("42501", sql, year, 1, "EUR", "Belge", db.advertiser())
    db.fails("MG085", sql, year, -1, "EUR", "Belge", db.finance)


if __name__ == "__main__":
    main("FR-25")
