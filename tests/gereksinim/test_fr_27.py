"""FR-27 [M] Stopaj satırı ve brüte iblağ

Stopaj ayrı vergi satırıdır ve sorumlusu bellidir; vergi üstlenilirse brüt = net ÷ (1 − oran), üç tutar birlikte saklanır.

Kullanım:  python tests/gereksinim/test_fr_27.py
"""
from decimal import Decimal as D

from ortak import main, test


@test("brüte iblağ: net 850, %15 → brüt 1.000; net 100, %20 → 125")
def _(db):
    assert db.val("SELECT fn_gross_up(850, 0.15, 'TRY')") == 1000 and db.val("SELECT fn_gross_up(100, 0.20, 'USD')") == 125


@test("Magfi'nin kestiği stopaj ayrı satır, sorumlusu MAGFI: 800 × %15 = 120")
def _(db):
    db.obligation("TR", is_withholding_agent=True)
    t = db.pay(db.campaign(db.advertiser(), 1000), db.community(db.owner(status="B2C")), 1000)
    r = db.row("SELECT * FROM tax_line WHERE transaction_id = %s AND tax_type = 'WHT'", t)
    assert (r["taxable_base"], r["tax_amount"], r["liable_party"]) == (800, 120, "MAGFI"), r


@test("vergiyi Magfi üstlenirse sahip neti tam alır; brüt, oran ve vergi satırda")
def _(db):
    db.obligation("TR", is_withholding_agent=True)
    db.run("UPDATE tax_rule SET borne_by_payer = TRUE WHERE rule_code = 'TR-STOPAJ'")
    o = db.owner(status="B2C")
    t = db.pay(db.campaign(db.advertiser(), 850), db.community(o), 850)
    r = db.row("SELECT * FROM tax_line WHERE transaction_id = %s AND tax_type = 'WHT'", t)
    assert db.balance(o)[0] == 680 and r["taxable_base"] == 800 and r["tax_amount"] == 120, (db.balance(o), r)
    db.reconciled()


@test("müşterinin kestiği stopaj (S5): 10.000 SAR, %5 → sorumlu CUSTOMER, 500 SAR")
def _(db):
    db.run("INSERT INTO tax_rule (rule_code, version, jurisdiction_id, tax_type, tax_class, customer_status, rate, base_method, liable_party, reason_code, "
           "place_of_supply_basis, valid_period) VALUES ('T-SA', 1, %s, 'WHT', 'LINE', 'B2B', 0.05, 'NET', 'CUSTOMER', 'STANDARD', 'ADVERTISER_COUNTRY', "
           "daterange('2025-01-01', NULL))", db.country("SA"))
    c = db.campaign(db.advertiser("SA"), 10000, "SAR")
    t = db.pay(c, db.community(db.owner(), "SAR"), 10000)
    r = db.row("SELECT * FROM tax_line WHERE transaction_id = %s AND liable_party = 'CUSTOMER'", t)
    assert r and r["tax_amount"] == 500 and r["rate"] == D("0.05"), r
    assert db.account_sum(t, "TAX_RECEIVABLE") == -500 and db.val("SELECT balance FROM escrow_account WHERE campaign_id = %s", c) == 500


@test("v2.1 oranları: Kazakistan %20, Suudi Arabistan'da reklam hizmeti %5")
def _(db):
    got = {r["rule_code"]: float(r["rate"]) for r in db.rows("SELECT rule_code, rate FROM tax_rule WHERE rule_code IN ('KZ-WHT', 'SA-WHT') AND upper_inf(valid_period)")}
    assert got == {"KZ-WHT": 0.20, "SA-WHT": 0.05}, got


@test("stopaj oranı ödeme türüne bağlıdır: SA gayrimaddi hak %15, yönetim ücreti %20; reklam ödemesinin vergisini değiştirmez")
def _(db):
    got = {(r["rule_code"], r["service_type"]): float(r["rate"]) for r in db.rows("SELECT rule_code, service_type, rate FROM tax_rule WHERE rule_code LIKE '%%-WHT-%%'", )}
    assert got == {("SA-WHT-ROYALTY", "ROYALTY"): 0.15, ("SA-WHT-MANAGEMENT", "MANAGEMENT_FEE"): 0.20, ("KZ-WHT-ROYALTY", "ROYALTY"): 0.15}, got
    db.obligation("SA", is_withholding_agent=True)
    t = db.pay(db.campaign(db.advertiser(), 1000, "SAR"), db.community(db.owner("SA"), "SAR", "SA"), 1000)
    assert [float(r["rate"]) for r in db.rows("SELECT rate FROM tax_line WHERE transaction_id = %s AND tax_type = 'WHT'", t)] == [0.05]


@test("kuralın yeni sürümü hizmet türünü korur: gayrimaddi hak kuralı reklam kuralına dönüşmez")
def _(db):
    today = db.val("SELECT fn_jurisdiction_today(%s)", db.country("SA"))
    db.run("SELECT fn_tax_rule_end((SELECT tax_rule_id FROM tax_rule WHERE rule_code = 'SA-WHT-ROYALTY'), %s + 1, %s)", today, db.finance)
    db.run("""SELECT fn_tax_rule_add('SA-WHT-ROYALTY', jsonb_build_object('jurisdiction_id', %s::bigint, 'tax_type', 'WHT', 'tax_class', 'LINE', 'customer_status', 'ANY',
              'rate', 0.10, 'liable_party', 'MAGFI', 'reason_code', 'STANDARD', 'rounding_level', 'LINE', 'place_of_supply_basis', 'COMMUNITY_COUNTRY',
              'borne_by_payer', FALSE, 'base_method', 'NET', 'tax_point_basis', 'PAYMENT', 'entity_tax_regime', 'ANY'), %s + 1, NULL, %s)""",
           db.country("SA"), today, db.finance)
    assert db.val("SELECT service_type FROM tax_rule WHERE rule_code = 'SA-WHT-ROYALTY' AND version = 2") == "ROYALTY"


@test("Türkiye: tam mükellef kurum %0, dar mükellef kurum ve gerçek kişi %15 (KVK m.30)")
def _(db):
    db.obligation("TR", is_withholding_agent=True)
    rate = lambda o: float(db.val("SELECT rate FROM tax_line WHERE transaction_id = %s AND tax_type = 'WHT'",  # noqa: E731
                                  db.pay(db.campaign(db.advertiser(), 1000, "TRY"), db.community(o, "TRY"), 1000)))
    assert rate(db.owner("TR", "B2B")) == 0
    assert rate(db.owner("RO", "B2B")) == 0.15, "dar mükellef kurum"
    assert rate(db.owner("TR", "B2C")) == rate(db.owner("RO", "B2C")) == 0.15


@test("yeni sürüm mukimlik koşulunu önceki sürümden alır; dar mükellefe %0 uygulanmaz")
def _(db):
    today = db.val("SELECT fn_jurisdiction_today(%s)", db.country("TR"))
    db.run("SELECT fn_tax_rule_end((SELECT tax_rule_id FROM tax_rule WHERE rule_code = 'TR-STOPAJ-KURUM'), %s + 1, %s)", today, db.finance)
    db.run("""SELECT fn_tax_rule_add('TR-STOPAJ-KURUM', jsonb_build_object('jurisdiction_id', %s::bigint, 'tax_type', 'WHT', 'tax_class', 'LINE', 'customer_status', 'B2B',
              'rate', 0.01, 'liable_party', 'MAGFI', 'reason_code', 'STANDARD', 'rounding_level', 'LINE', 'place_of_supply_basis', 'COMMUNITY_COUNTRY',
              'borne_by_payer', FALSE, 'base_method', 'NET', 'tax_point_basis', 'PAYMENT', 'entity_tax_regime', 'ANY'), %s + 1, NULL, %s)""",
           db.country("TR"), today, db.finance)
    assert db.val("SELECT recipient_residency FROM tax_rule WHERE rule_code = 'TR-STOPAJ-KURUM' ORDER BY version DESC LIMIT 1") == "RESIDENT"


if __name__ == "__main__":
    main("FR-27")
