"""FR-22 [M] Kural tabanlı vergi belirleme

Vergi türü, oran, matrah ve sorumlu taraf kural tablosundan gelir; bir işlem birden çok vergi satırı üretir, her satır kuralını ve sınıfını taşır.

Kullanım:  python tests/gereksinim/test_fr_22.py
"""
from ortak import key, main, test


@test("Brezilya'da bir harcama ISS, PIS, COFINS ve stopaj satırı üretir; hepsi kuralına bağlı")
def _(db):
    db.obligation("BR", is_withholding_agent=True)
    t = db.pay(db.campaign(db.advertiser(), 1000, "BRL"), db.community(db.owner("BR"), "BRL", "BR"), 1000)
    rows = db.rows("SELECT l.*, r.rate rule_rate, r.liable_party lp, r.tax_class tc FROM tax_line l JOIN tax_rule r USING (tax_rule_id) WHERE transaction_id = %s", t)
    assert {r["tax_type"] for r in rows} == {"ISS", "PIS", "COFINS", "WHT"}, rows
    assert all(r["rate"] == r["rule_rate"] and r["liable_party"] == r["lp"] and r["tax_class"] == r["tc"] for r in rows)


@test("oran koddan değil tablodan: kural değişince aynı harcamanın vergisi değişir")
def _(db):
    db.registered("KZ")
    c, m = db.campaign(db.advertiser(), 2000, "KZT"), db.community(db.owner("KZ", "B2C"), "KZT", "KZ")
    q = "SELECT taxes FROM fn_payout_quote(%s, %s, 1000)"
    before = db.val(q, c, m)
    db.run("UPDATE tax_rule SET rate = 0.12 WHERE rule_code = 'KZ-QQS'")
    assert before != db.val(q, c, m)


@test("sınıflar: satıra yansıyan, gömülü ve dönemsel; başka sınıf kabul edilmez")
def _(db):
    sql = ("INSERT INTO tax_rule (rule_code, version, jurisdiction_id, tax_type, tax_class, rate, base_method, liable_party, place_of_supply_basis, valid_period) "
           "VALUES (%s, 1, %s, %s, %s, 0.01, 'NET', 'MAGFI', 'ADVERTISER_COUNTRY', daterange('2025-01-01', NULL))")
    for tax, cls in (("T1", "LINE"), ("T2", "EMBEDDED"), ("T3", "PERIODIC")):
        db.run(sql, key(), db.country("TR"), tax, cls)
    db.fails("23514", sql, key(), db.country("TR"), "T4", "OTHER")


if __name__ == "__main__":
    main("FR-22")
