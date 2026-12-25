"""FR-54 [S] Hakediş bekleme süresi, itiraz ve geri alma

Hakediş ülke/segment bazlı süre boyunca blokede tutulur; süre içinde itirazla tamamen ya da kısmen ters kayıtla geri alınır, gerekçe saklanır.

Kullanım:  python tests/gereksinim/test_fr_54.py
"""
from ortak import IBAN, key, main, test


def held(db, days=7):
    db.run("DELETE FROM payout_hold_rule")
    db.run("SELECT fn_payout_hold_rule_set(%s, NULL, %s, current_date, %s)", db.country("TR"), days, db.finance)
    adv, o = db.advertiser(), db.owner()
    c = db.campaign(adv, 300)
    t = db.pay(c, db.community(o), 300)
    return o, c, db.row("SELECT * FROM payout_hold WHERE transaction_id = %s", t)


@test("7 gün: hakediş blokede bekler, çekilemez (MG001); süre dolunca kendiliğinden açılır")
def _(db):
    o, _c, h = held(db)
    assert db.balance(o) == (0, 240, 0) and (h["release_at"] - h["held_at"]).days == 7, h
    db.fails("MG001", "SELECT fn_withdrawal_request('TEST', %s, %s, 50, %s, %s)", key(), db.wallet(o), IBAN, o)
    db.run("SELECT fn_payout_release_due()")
    assert db.balance(o) == (0, 240, 0), "süre dolmadan açıldı"
    db.run("UPDATE payout_hold SET release_at = now() - interval '1 second', held_at = now() - interval '8 days' WHERE payout_hold_id = %s", h["payout_hold_id"])
    db.run("SELECT fn_payout_release_due()")
    assert db.balance(o) == (240, 0, 0)
    db.reconciled()


@test("kısmi itiraz: 40 USD ters kayıtla emanete döner, gerekçe kaydedilir")
def _(db):
    o, c, h = held(db)
    db.run("SELECT fn_payout_dispute(%s, 40, 'INVALID_TRAFFIC', 'Bot trafiği tespit edildi', %s)", h["payout_hold_id"], db.finance)
    assert db.balance(o) == (0, 200, 0) and db.val("SELECT balance FROM escrow_account WHERE campaign_id = %s", c) == 40
    d = db.row("SELECT * FROM payout_dispute WHERE payout_hold_id = %s", h["payout_hold_id"])
    assert (d["reason_code"], d["reason_text"], d["created_by"]) == ("INVALID_TRAFFIC", "Bot trafiği tespit edildi", db.finance) and d["journal_entry_id"], d
    db.reconciled()


@test("tam itiraz hakedişi tamamen geri alır; gerekçesiz ve fazla tutarlı itiraz reddedilir")
def _(db):
    o, _c, h = held(db)
    sql = "SELECT fn_payout_dispute(%s, %s, 'CAMPAIGN_CANCELLED', %s, %s)"
    db.fails("23514", sql, h["payout_hold_id"], 240, "kısa", db.finance)
    db.fails("MG049", sql, h["payout_hold_id"], 241, "Kampanya iptal edildi", db.finance)
    db.run(sql, h["payout_hold_id"], 240, "Kampanya iptal edildi", db.finance)
    assert db.balance(o) == (0, 0, 0)


@test("bekleme süresi veridir: segment kuralı ülke kuralından önce gelir")
def _(db):
    held(db)
    db.run("SELECT fn_payout_hold_rule_set(%s, 'VIP', 2, current_date, %s)", db.country("TR"), db.finance)
    pick = "SELECT hold_days FROM fn_payout_hold_rule(%s, %s, current_date)"
    assert db.val(pick, db.country("TR"), "VIP") == 2 and db.val(pick, db.country("TR"), "STANDARD") == 7


if __name__ == "__main__":
    main("FR-54")
