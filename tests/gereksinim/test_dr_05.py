"""DR-05 [M] Versiyonlu vergi kuralı tablosu

tax_rule yargı alanı, tür, sınıf, koşullar, oran, matrah, sorumlu ve geçerlilik tutar; aynı kapsamda çakışan aralık exclusion constraint ile engellenir.

Kullanım:  python tests/gereksinim/test_dr_05.py
"""
from ortak import main, test


SQL = ("INSERT INTO tax_rule (rule_code, version, jurisdiction_id, tax_type, tax_class, rate, liable_party, customer_status, entity_tax_regime, valid_period) "
       "VALUES ('T-X', %s, %s, 'TX', 'LINE', 0.1, 'MAGFI', %s, %s, daterange(%s, %s))")


@test("alanlar tam")
def _(db):
    db.has("tax_rule", "jurisdiction_id", "tax_type", "tax_class", "customer_status", "service_type", "place_of_supply_basis", "entity_tax_regime", "rate",
           "base_method", "liable_party", "valid_period", "version")


@test("çakışan aralık reddedilir; ardışık aralık, başka statü ve başka rejim kabul edilir")
def _(db):
    j = db.country("TR")
    db.run(SQL, 1, j, "B2B", "ANY", "2026-01-01", "2026-07-01")
    db.fails("23P01", SQL, 2, j, "B2B", "ANY", "2026-06-30", None)
    db.run(SQL, 2, j, "B2B", "ANY", "2026-07-01", None)
    db.run(SQL, 3, j, "B2C", "ANY", "2026-01-01", None)
    db.run(SQL, 4, j, "B2B", "LUCRO_REAL", "2026-01-01", None)


@test("engel btree_gist kullanan bir exclusion constraint'tir")
def _(db):
    assert db.val("SELECT count(*) FROM pg_constraint WHERE conrelid = 'tax_rule'::regclass AND contype = 'x'") >= 1
    assert db.val("SELECT count(*) FROM pg_extension WHERE extname = 'btree_gist'") == 1


if __name__ == "__main__":
    main("DR-05")
