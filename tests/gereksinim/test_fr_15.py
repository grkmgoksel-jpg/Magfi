"""FR-15 [M] Kur verisi ve dönüşüm kaydı

Kur; çift, değer, tür, sağlayıcı ve geçerlilik zamanıyla saklanır; dönüşüm kur kaydına, çapraz kur iki bacağına bağlıdır.

Kullanım:  python tests/gereksinim/test_fr_15.py
"""
from ortak import main, test


@test("alış, satış ve referans kurları sağlayıcı ve zamanla saklanır")
def _(db):
    db.has("fx_rate", "base_currency", "quote_currency", "rate", "rate_type", "fx_provider_id", "valid_from")
    db.fails("23514", "INSERT INTO fx_rate (base_currency, quote_currency, rate, rate_type, fx_provider_id, valid_from) "
                      "VALUES ('USD', 'TRY', 40, 'MID', 1, now())")
    db.fails("23514", "INSERT INTO fx_rate (base_currency, quote_currency, rate, rate_type, fx_provider_id, valid_from) "
                      "VALUES ('USD', 'TRY', 0, 'BUY', 1, now())")


@test("çapraz kur: USD/TRY 40 ve BRL/TRY 8 → USD/BRL 5; ara para birimi ve iki bacak kayıtlı")
def _(db):
    legs = {db.rate("USD", "TRY", 40), db.rate("BRL", "TRY", 8, kind="SELL")}
    q = db.row("SELECT * FROM fn_fx_rate('USD', 'BRL')")
    r = db.row("SELECT * FROM fx_rate WHERE fx_rate_id = %s", q["rate_id"])
    assert q["rate"] == 5 and r["pivot_currency"] == "TRY" and {r["base_leg_rate_id"], r["quote_leg_rate_id"]} == legs, r


@test("dönüşüm yapan harcama kullandığı kur kaydına bağlıdır")
def _(db):
    fx = db.rate("USD", "TRY", 40)
    t = db.pay(db.campaign(db.advertiser(), 100), db.community(db.owner(), "TRY"), 100)
    assert db.val("SELECT fx_rate_id FROM financial_transaction WHERE transaction_id = %s", t) == fx
    assert db.references("financial_transaction", "fx_rate")


if __name__ == "__main__":
    main("FR-15")
