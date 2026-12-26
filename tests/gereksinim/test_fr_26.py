"""FR-26 [M] Çift para biriminde tutar

İşlem tutarı ve vergi satırı hem işlem hem beyan para biriminde, kur kaydına bağlı saklanır.

Kullanım:  python tests/gereksinim/test_fr_26.py
"""
from ortak import main, test


def kz_vat(db, currency):
    """Kazakistan topluluğunda 1.000 USD harcamanın KDV satırı; topluluğun para birimi verilir, beyan para birimi KZT."""
    db.registered("KZ")
    fx = db.rate("USD", "KZT", 500, "NBK")
    t = db.pay(db.campaign(db.advertiser(), 1000), db.community(db.owner("KZ"), currency, "KZ"), 1000)
    return fx, db.row("SELECT * FROM tax_line WHERE transaction_id = %s AND tax_type = 'VAT'", t)


@test("USD harcamanın Kazakistan vergisi KZT olarak da yazılır: tutar × kur, kur kaydına bağlı")
def _(db):
    fx, r = kz_vat(db, "KZT")
    assert r["currency_code"] == "USD" and r["local_currency_code"] == "KZT" and r["fx_rate_id"] == fx, r
    assert r["tax_amount"] > 0 and r["tax_amount_local"] == r["tax_amount"] * 500, r


@test("işlem kaydı iki para biriminde ve kuruyla saklanır")
def _(db):
    fx = db.rate("USD", "TRY", 40)
    t = db.pay(db.campaign(db.advertiser(), 100), db.community(db.owner(), "TRY"), 100)
    r = db.row("SELECT * FROM financial_transaction WHERE transaction_id = %s", t)
    assert (r["amount"], r["currency_code"], r["local_currency_code"], r["fx_rate_id"]) == (100, "USD", "TRY", fx) and r["amount_local"], r


@test("topluluğun para birimi farklı olsa da vergi, ülkenin beyan para biriminde (KZT) saklanır")
def _(db):
    fx, r = kz_vat(db, "USD")
    assert (r["currency_code"], r["local_currency_code"], r["fx_rate_id"]) == ("USD", "KZT", fx), r
    assert r["tax_amount"] > 0 and r["tax_amount_local"] == r["tax_amount"] * 500, r


if __name__ == "__main__":
    main("FR-26")
