"""FR-06 [M] Segment bazlı dinamik komisyon

Oran segment, işlem hacmi ve ülkeye göre geçerlilik tarihlidir; uygulanan oran ve kural sürümü işleme yazılır, paylar toplamı harcamaya eşittir.

Kullanım:  python tests/gereksinim/test_fr_06.py
"""
import decimal

from ortak import key, main, test


@test("iki segment aynı harcamada farklı oran öder; oran ve kural işlem kaydında")
def _(db):
    adv = db.advertiser()
    for rate, net in (("0.20", 80), ("0.10", 90)):
        o = db.owner(rate=rate)
        t = db.pay(db.campaign(adv, 100), db.community(o), 100)
        r = db.row("SELECT f.commission_rate, c.rate, c.segment, a.segment s FROM financial_transaction f JOIN commission_rule c "
                   "USING (commission_rule_id) JOIN crm_account a ON a.crm_account_id = f.community_owner_id WHERE transaction_id = %s", t)
        assert r["commission_rate"] == r["rate"] == decimal.Decimal(rate) and r["segment"] == r["s"], r
        assert db.balance(o)[0] == net


@test("S12: kural reklamverenin segmentine göre de tanımlanır: VIP %12 → 120 + 880, 33,33 → 4,00 + 29,33")
def _(db):
    seg = f"VIP{key()}".upper()
    db.val("SELECT fn_commission_rule_set('ADVERTISER', %s, NULL, 0, NULL, 0.12, fn_entity_today(%s), %s)", seg, db.entity, db.finance)
    adv, o = db.advertiser(segment=seg), db.owner()
    c, m = db.campaign(adv, 2000), db.community(o)
    for amount, com, share in ((1000, "120", "880"), ("33.33", "4.00", "29.33")):
        before = db.balance(o)[0]
        t = db.pay(c, m, amount)
        assert db.account_sum(t, "COMMISSION_INCOME") == decimal.Decimal(com), amount
        assert db.balance(o)[0] - before == decimal.Decimal(share), amount


@test("hacim basamağı: 1.000 altı %20, üstü %10")
def _(db):
    seg = f"H{key()}".upper()
    for lo, hi, rate in ((0, 1000, 0.20), (1000, None, 0.10)):
        db.val("SELECT fn_commission_rule_set('COMMUNITY_OWNER', %s, NULL, %s, %s, %s, fn_entity_today(%s), %s)", seg, lo, hi, rate, db.entity, db.finance)
    m = db.community(db.owner(segment=seg))
    c = db.campaign(db.advertiser(), 5000)
    small, large = (db.row("SELECT commission_rate r, commission c FROM fn_payout_quote(%s, %s, %s)", c, m, a) for a in (999, 1000))
    assert float(small["r"]) == 0.20 and float(large["r"]) == 0.10, (small, large)


@test("ülke kuralı genel kuralın önüne geçer")
def _(db):
    seg = f"U{key()}".upper()
    for juris, rate in ((None, 0.20), (db.country("TR"), 0.12)):
        db.val("SELECT fn_commission_rule_set('COMMUNITY_OWNER', %s, %s, 0, NULL, %s, fn_entity_today(%s), %s)", seg, juris, rate, db.entity, db.finance)
    m = db.community(db.owner(segment=seg))
    assert float(db.val("SELECT commission_rate FROM fn_payout_quote(%s, %s, 100)", db.campaign(db.advertiser(), 100), m)) == 0.12


@test("komisyon yuvarlanır, sahibin payı kalandır: 33,33 USD × %15 = 5,00 + 28,33")
def _(db):
    o = db.owner(rate="0.15")
    t = db.pay(db.campaign(db.advertiser(), 100), db.community(o), "33.33")
    share, com = db.balance(o)[0], db.account_sum(t, "COMMISSION_INCOME")
    assert (com, share) == (decimal.Decimal("5.00"), decimal.Decimal("28.33")), (com, share)


@test("aynı kapsamda çakışan geçerlilik aralığı reddedilir (23P01)")
def _(db):
    seg = f"C{key()}".upper()
    sql = "INSERT INTO commission_rule (segment, applies_to, rate, valid_period) VALUES (%s, 'COMMUNITY_OWNER', 0.2, daterange(%s, NULL))"
    db.run(sql, seg, "2026-01-01")
    db.fails("23P01", sql, seg, "2026-06-01")


if __name__ == "__main__":
    main("FR-06")
