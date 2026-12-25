"""FR-23 [M] Oran versiyonlama ve geçmişin korunması

Vergi kuralları geçerlilik aralığıyla sürümlenir, aynı kapsamda çakışamaz; yeni oran geçmişi etkilemez, geçmiş kayıtlı kuralla yeniden hesaplanabilir.

Kullanım:  python tests/gereksinim/test_fr_23.py
"""
from ortak import main, test


@test("DHV %7,5 → %5: iki sürüm yan yana, çakışan üçüncü aralık reddedilir (23P01)")
def _(db):
    sql = ("INSERT INTO tax_rule (rule_code, version, jurisdiction_id, tax_type, tax_class, rate, base_method, liable_party, valid_period) "
           "VALUES ('T-DST', %s, %s, 'DST', 'PERIODIC', %s, 'PERIOD_REVENUE', 'MAGFI', daterange(%s, %s))")
    tr = db.country("TR")
    db.run(sql, 1, tr, 0.075, "2020-03-01", "2026-01-01")
    db.run(sql, 2, tr, 0.05, "2026-01-01", None)
    db.fails("23P01", sql, 3, tr, 0.04, "2025-06-01", "2026-06-01")
    at = "SELECT rate FROM tax_rule WHERE rule_code = 'T-DST' AND valid_period @> %s::date"
    assert float(db.val(at, "2025-12-31")) == 0.075 and float(db.val(at, "2026-01-01")) == 0.05


@test("yeni oran yalnız kendi tarihinden sonra; eski işlem kayıtlı kuralıyla aynı sonucu verir")
def _(db):
    db.obligation("KZ", is_withholding_agent=False)
    c, m = db.campaign(db.advertiser(), 3000, "KZT"), db.community(db.owner("KZ", "B2C"), "KZT", "KZ")
    old = db.pay(c, m, 1000)
    today = db.val("SELECT fn_jurisdiction_today(%s)", db.country("KZ"))
    db.run("UPDATE tax_rule SET valid_period = daterange(lower(valid_period), %s) WHERE rule_code = 'KZ-QQS'", today)
    db.run("INSERT INTO tax_rule (rule_code, version, jurisdiction_id, tax_type, tax_class, rate, liable_party, place_of_supply_basis, valid_period) "
           "VALUES ('KZ-QQS', 2, %s, 'VAT', 'LINE', 0.20, 'MAGFI', 'COMMUNITY_COUNTRY', daterange(%s, NULL))", db.country("KZ"), today)
    new = db.pay(c, m, 1000)
    line = ("SELECT l.rate, r.version, l.tax_amount, fn_round_money(l.taxable_base * r.rate, l.currency_code) again FROM tax_line l "
            "JOIN tax_rule r USING (tax_rule_id) WHERE transaction_id = %s AND l.tax_type = 'VAT'")
    a, b = db.row(line, old), db.row(line, new)
    assert (a["version"], float(a["rate"])) == (1, 0.16) and (b["version"], float(b["rate"])) == (2, 0.20), (a, b)
    assert a["again"] == a["tax_amount"] and b["again"] == b["tax_amount"], (a, b)


if __name__ == "__main__":
    main("FR-23")
