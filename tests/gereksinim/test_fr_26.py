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


@test("yalnız dönüşümlü ödeme değil, her işlem beyan para birimindeki tutarını ve kurunu taşır")
def _(db):
    fx = db.rate("USD", "TRY", 40)
    adv, o = db.advertiser(), db.owner()
    c = db.campaign(adv, 100)                                  # TOPUP, SPEND
    db.pay(c, db.community(o), 100)                            # PAYOUT: topluluk da USD, dönüşüm yok
    db.complete(db.withdraw(o, 50), o)                         # WITHDRAWAL
    db.run("SELECT fn_topup_chargeback(%s, NULL, 'banka itirazı', %s)", db.topup(adv, 30), db.finance)   # CHARGEBACK
    rows = db.rows("SELECT * FROM financial_transaction WHERE advertiser_id = %s OR community_owner_id = %s", adv, o)
    assert {"TOPUP", "SPEND", "PAYOUT", "WITHDRAWAL", "CHARGEBACK"} <= {r["transaction_type"] for r in rows}, rows
    for r in rows:
        assert (r["reporting_currency_code"], r["reporting_fx_rate_id"], r["reporting_amount"]) == ("TRY", fx, r["amount"] * 40), r


@test("işlem zaten beyan para birimindeyse kur aranmaz; kur hiç yoksa işlem durmaz")
def _(db):
    r = "SELECT reporting_amount a, reporting_currency_code c, reporting_fx_rate_id f FROM financial_transaction WHERE topup_id = %s"
    assert db.row(r, db.topup(db.advertiser(), 70, "TRY")) == {"a": 70, "c": "TRY", "f": None}
    db.run("UPDATE fx_rate SET review_status = 'REJECTED'")
    assert db.row(r, db.topup(db.advertiser(), 70, "USD")) == {"a": None, "c": None, "f": None}


@test("çiftin alış kuru yoksa (USD → RON) ve güncel kur bulunamazsa merkez bankasının bilinen son kuru yazılır")
def _(db):
    db.run("UPDATE fx_rate SET review_status = 'REJECTED'")
    db.run("UPDATE legal_entity SET registration_country_id = %s WHERE legal_entity_id = %s", db.country("RO"), db.entity)
    db.rate("USD", "RON", 4, "BNR", age="40 days", kind="REFERENCE")
    fx = db.rate("USD", "RON", 5, "BNR", age="20 days", kind="REFERENCE")
    r = db.row("SELECT * FROM financial_transaction WHERE topup_id = %s", db.topup(db.advertiser(), 70, "USD"))
    assert (r["reporting_amount"], r["reporting_currency_code"], r["reporting_fx_rate_id"]) == (350, "RON", fx), r
    assert (r["amount_local"], r["local_currency_code"], r["fx_rate_id"]) == (350, "RON", fx), r


if __name__ == "__main__":
    main("FR-26")
