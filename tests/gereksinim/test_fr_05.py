"""FR-05 [M] Emanet (escrow) ve hakediş

Bütçe önce kampanya emanetine aktarılır; vergi ve komisyon kesildikten sonra net hakediş sahibin kullanılabilir bakiyesine geçer.

Kullanım:  python tests/gereksinim/test_fr_05.py
"""
from ortak import key, main, test


@test("bütçe reklamveren cüzdanından emanete geçer, sahibe doğrudan gitmez")
def _(db):
    adv, o = db.advertiser(), db.owner()
    db.community(o)
    c = db.campaign(adv, 1000)
    assert db.balance(adv) == (0, 0, 0) and db.balance(o) == (0, 0, 0)
    assert db.val("SELECT balance FROM escrow_account WHERE campaign_id = %s", c) == 1000


@test("1.000 USD harcama: komisyon 200, stopaj %15 = 120, net hakediş 680 USD")
def _(db):
    db.obligation("TR", is_withholding_agent=True)
    adv, o = db.advertiser(), db.owner(status="B2C")
    c = db.campaign(adv, 1000)
    t = db.pay(c, db.community(o), 1000)
    assert db.val("SELECT balance FROM escrow_account WHERE campaign_id = %s", c) == 0
    assert db.balance(o) == (680, 0, 0), db.balance(o)
    assert db.val("SELECT tax_amount FROM tax_line WHERE transaction_id = %s AND tax_type = 'WHT'", t) == 120
    assert db.account_sum(t, "COMMISSION_INCOME") == 200
    db.reconciled()


@test("emanetten fazlası harcanamaz (MG014)")
def _(db):
    adv = db.advertiser()
    c, m = db.campaign(adv, 100), db.community(db.owner())
    db.fails("MG014", "SELECT fn_campaign_payout('TEST', %s, %s, %s, 100.01, %s)", key(), c, m, adv)


if __name__ == "__main__":
    main("FR-05")
