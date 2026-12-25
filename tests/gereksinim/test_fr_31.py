"""FR-31 [M] Kod değişmeden yeni yargı alanı

Yeni ülke yalnız veri eklenerek tanımlanır; yargı alanları hiyerarşiktir, vergi kuralı alt yargı alanında da tanımlanabilir.

Kullanım:  python tests/gereksinim/test_fr_31.py
"""
from ortak import main, test


@test("Mısır yalnız veriyle eklenir; kayıt, harcama, vergi ve saklama çalışır")
def _(db):
    db.run("INSERT INTO currency (currency_code, numeric_code, name, minor_unit) VALUES ('EGP', '818', 'Mısır lirası', 2)")
    db.run("INSERT INTO data_region (region_code, name) VALUES ('EG', 'Mısır')")
    eg = db.val("INSERT INTO jurisdiction (level, iso_country_code, name, reporting_currency, time_zone, residency_region) "
                "VALUES ('COUNTRY', 'EG', 'Mısır', 'EGP', 'Africa/Cairo', 'EG') RETURNING jurisdiction_id")
    db.run("INSERT INTO tax_rule (rule_code, version, jurisdiction_id, tax_type, tax_class, rate, liable_party, place_of_supply_basis, valid_period) "
           "VALUES ('EG-VAT', 1, %s, 'VAT', 'LINE', 0.14, 'MAGFI', 'COMMUNITY_COUNTRY', daterange('2025-01-01', NULL))", eg)
    db.run("INSERT INTO retention_policy (jurisdiction_id, record_type, retention_years, start_rule, legal_basis, valid_period) "
           "VALUES (%s, 'FINANCIAL', 7, 'NEXT_CALENDAR_YEAR', 'test', daterange('2025-01-01', NULL))", eg)
    db.run("INSERT INTO fx_source_assignment (jurisdiction_id, purpose, fx_provider_id, priority, valid_period) VALUES (%s, 'TRANSACTION', 6, 1, daterange('2025-01-01', NULL))", eg)
    db.obligation("EG")
    o = db.owner("EG")
    t = db.pay(db.campaign(db.advertiser("EG"), 1000, "EGP"), db.community(o, "EGP", "EG"), 1000)
    r = db.row("SELECT * FROM tax_line WHERE transaction_id = %s", t)
    assert r["tax_type"] == "VAT" and float(r["rate"]) == 0.14 and db.balance(o, "EGP")[0] == 800, r
    assert db.val("SELECT fn_retention_until(%s, 'FINANCIAL', '2026-06-01')", eg).isoformat() == "2034-01-01"


@test("S27: ülke → eyalet → belediye; ISS belediyenin kuralından, tüzel kişiliğin kayıtlı olduğu belediyeye göre")
def _(db):
    br, parent, cities = db.country("BR"), db.country("BR"), []
    sql = ("INSERT INTO jurisdiction (iso_country_code, subdivision_code, name, level, parent_jurisdiction_id, time_zone, reporting_currency, residency_region) "
           "VALUES ('BR', %s, %s, %s, %s, 'America/Sao_Paulo', 'BRL', 'BR') RETURNING jurisdiction_id")
    parent = db.val(sql, "T-ST", "Eyalet", "STATE", br)
    db.run("DELETE FROM tax_rule WHERE rule_code = 'BR-ISS'")
    for code, rate in (("T-M1", 0.02), ("T-M2", 0.05)):
        cities.append(db.val(sql, code, code, "MUNICIPALITY", parent))
        db.run("INSERT INTO tax_rule (rule_code, version, jurisdiction_id, tax_type, tax_class, rate, liable_party, place_of_supply_basis, valid_period) "
               "VALUES (%s, 1, %s, 'ISS', 'LINE', %s, 'MAGFI', 'COMMUNITY_COUNTRY', daterange('2025-01-01', NULL))", code, cities[-1], rate)
    db.run("INSERT INTO entity_jurisdiction_obligation (legal_entity_id, jurisdiction_id, registration_status, valid_period) "
           "VALUES (%s, %s, 'REGISTERED', daterange('2025-01-01', NULL))", db.entity, cities[1])
    t = db.pay(db.campaign(db.advertiser(), 1000, "BRL"), db.community(db.owner("BR"), "BRL", "BR"), 1000)
    r = db.rows("SELECT jurisdiction_id, rate FROM tax_line WHERE transaction_id = %s AND tax_type = 'ISS'", t)
    assert len(r) == 1 and r[0]["jurisdiction_id"] == cities[1] and float(r[0]["rate"]) == 0.05, r


if __name__ == "__main__":
    main("FR-31")
