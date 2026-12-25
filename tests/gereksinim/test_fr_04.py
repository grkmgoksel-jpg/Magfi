"""FR-04 [M] Çapraz para birimli harcama

Kampanya bütçesi, para biriminden bağımsız olarak farklı para birimli topluluklarda harcanabilir; dönüşüm kur kaydına bağlanır.

Kullanım:  python tests/gereksinim/test_fr_04.py
"""
from ortak import key, main, test


@test("USD bütçe TRY topluluğunda harcanır: 100 USD, %20 komisyon, kur 40 → 3.200 TRY")
def _(db):
    o = db.owner()
    fx = db.rate("USD", "TRY", 40)
    t = db.pay(db.campaign(db.advertiser(), 100), db.community(o, "TRY"), 100)
    assert db.balance(o, "TRY") == (3200, 0, 0), db.balance(o, "TRY")
    r = db.row("SELECT * FROM financial_transaction WHERE transaction_id = %s", t)
    assert (r["amount"], r["currency_code"], r["fx_rate_id"]) == (100, "USD", fx), r
    db.reconciled()


@test("dönüşüm FX_CLEARING hesabından geçer; her para birimi kendi içinde dengelidir")
def _(db):
    db.rate("EUR", "TRY", 45)
    t = db.pay(db.campaign(db.advertiser(), 200, "EUR"), db.community(db.owner(), "TRY"), 200)
    rows = db.rows("SELECT l.currency_code c, sum(l.debit) d, sum(l.credit) k, bool_or(a.account_type = 'FX_CLEARING') fx "
                   "FROM journal_entry j JOIN ledger_line l USING (journal_entry_id) JOIN account a USING (account_id) "
                   "WHERE j.source_transaction_id = %s GROUP BY 1", t)
    assert {r["c"] for r in rows} == {"EUR", "TRY"} and all(r["d"] == r["k"] and r["fx"] for r in rows), rows


@test("kuru olmayan çiftte harcama reddedilir, bütçeye dokunulmaz (MG007)")
def _(db):
    adv = db.advertiser()
    c, m = db.campaign(adv, 100, "SEK"), db.community(db.owner(), "NOK")
    db.fails("MG007", "SELECT fn_campaign_payout('TEST', %s, %s, %s, 50, %s)", key(), c, m, adv)
    assert db.val("SELECT balance FROM escrow_account WHERE campaign_id = %s", c) == 100


if __name__ == "__main__":
    main("FR-04")
