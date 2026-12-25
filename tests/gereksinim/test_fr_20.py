"""FR-20 [S] Dönem sonu kur değerlemesi

Fonksiyonel para birimi dışındaki parasal kalemler dönem kapanış kuruyla değerlenir; gerçekleşmemiş fark ayrı kaydedilir.

Kullanım:  python tests/gereksinim/test_fr_20.py
"""
from ortak import main, test


@test("200 USD cüzdan yükümlülüğü 34'ten 35'e: kapanışta 200 TRY zarar, izleyen gün ters kayıt")
def _(db):
    p = db.period("2026-10-01", "2026-11-01")
    for rate, at in ((34, "2026-10-05 10:00+03"), (35, "2026-10-30 15:30+03")):
        db.run("INSERT INTO fx_rate (base_currency, quote_currency, rate, rate_type, fx_provider_id, valid_from) VALUES ('USD', 'TRY', %s, 'BUY', 1, %s)", rate, at)
    w = db.row("SELECT * FROM wallet WHERE wallet_id = %s", db.wallet(db.advertiser()))
    je = db.val("INSERT INTO journal_entry (legal_entity_id, entry_date, entry_type) VALUES (%s, '2026-10-05', 'TOPUP') RETURNING journal_entry_id", db.entity)
    db.run("SELECT fn_line(%s, fn_sys_account('CASH', 'USD'), 'USD', 200, 0, '2026-10-05 12:00+03'), fn_line(%s, %s, 'USD', 0, 200, '2026-10-05 12:00+03')",
           je, je, w["available_account_id"])
    db.run("SELECT fn_close_period(%s, %s)", p, db.finance)
    r = db.row("SELECT * FROM fx_revaluation WHERE accounting_period_id = %s", p)
    got = {x["position_type"]: x["amount"] for x in db.rows("SELECT * FROM fx_ledger WHERE journal_entry_id = %s AND kind = 'UNREALIZED'", r["journal_entry_id"])}
    assert sorted(got.values()) == [-200, 200] and got["CASH"] == 200, got
    dates = [db.val("SELECT entry_date FROM journal_entry WHERE journal_entry_id = %s", r[c]).isoformat() for c in ("journal_entry_id", "reversal_entry_id")]
    assert dates == ["2026-10-31", "2026-11-01"], dates


@test("kapanış kuru yoksa dönem kapanmaz (MG057)")
def _(db):
    p = db.period("2026-10-01", "2026-11-01")
    je = db.val("INSERT INTO journal_entry (legal_entity_id, entry_date, entry_type) VALUES (%s, '2026-10-05', 'TOPUP') RETURNING journal_entry_id", db.entity)
    db.run("SELECT fn_line(%s, fn_sys_account('CASH', 'SEK'), 'SEK', 10, 0, '2026-10-05 12:00+03'), "
           "fn_line(%s, fn_sys_account('FEE_INCOME', 'SEK'), 'SEK', 0, 10, '2026-10-05 12:00+03')", je, je)
    db.fails("MG057", "SELECT fn_close_period(%s, %s)", p, db.finance)


if __name__ == "__main__":
    main("FR-20")
