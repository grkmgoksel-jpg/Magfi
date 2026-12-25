"""FR-19 [S] Kur makası (spread)

Referans kurun üzerine ülke veya segment bazında geçerlilik tarihli makas uygulanır ve kambiyo geliri olarak ayrı izlenir.

Kullanım:  python tests/gereksinim/test_fr_19.py
"""
from ortak import main, test


@test("%0,5 makas: 100 USD, kur 40 → sahibe 3.184 TRY, 16 TRY kambiyo geliri")
def _(db):
    fx = db.rate("USD", "TRY", 40)
    rule = db.val("SELECT fn_fx_spread_rule_set(%s, NULL, 0.005, current_date, %s)", db.country("TR"), db.finance)
    o = db.owner()
    t = db.pay(db.campaign(db.advertiser(), 100), db.community(o, "TRY"), 100)
    assert db.balance(o, "TRY") == (3184, 0, 0), db.balance(o, "TRY")
    r = db.row("SELECT f.* FROM fx_ledger f JOIN journal_entry USING (journal_entry_id) WHERE source_transaction_id = %s AND kind = 'SPREAD'", t)
    assert r and (r["amount"], r["spread_rule_id"], r["fx_rate_id"]) == (16, rule, fx), r
    assert db.account_sum(t, "FX_SPREAD_INCOME") == 16


@test("segment makası yalnız o segmente uygulanır; geçmişe ve %10 üstüne kural yazılmaz")
def _(db):
    o = db.owner()
    seg = db.val("SELECT segment FROM crm_account WHERE crm_account_id = %s", o)
    db.run("SELECT fn_fx_spread_rule_set(NULL, %s, 0.01, current_date, %s)", seg, db.finance)
    pick = "SELECT rate FROM fn_fx_spread(%s, %s, current_date)"
    assert float(db.val(pick, db.country("TR"), seg)) == 0.01 and not db.val(pick, db.country("TR"), "BASKA")
    db.fails("MG047", "SELECT fn_fx_spread_rule_set(NULL, NULL, 0.2, current_date, %s)", db.finance)
    db.fails("MG047", "SELECT fn_fx_spread_rule_set(NULL, NULL, 0.01, current_date - 1, %s)", db.finance)


if __name__ == "__main__":
    main("FR-19")
