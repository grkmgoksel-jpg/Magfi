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


if __name__ == "__main__":
    main("FR-27")
