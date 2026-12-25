"""DR-11 [M] Çift para birimli tutar sütunları

İşlem, defter ve vergi satırında tutar işlem para biriminde ve beyan/fonksiyonel para biriminde ayrı sütunlardadır; fx_rate'e yabancı anahtarla bağlıdır.

Kullanım:  python tests/gereksinim/test_dr_11.py
"""
from ortak import gap, main, test


@test("üç tabloda da ikinci tutar, para birimi ve kur bağlantısı var")
def _(db):
    for table, col in (("financial_transaction", "amount_local"), ("ledger_line", "amount_local"), ("tax_line", "tax_amount_local")):
        db.has(table, col, "currency_code", "local_currency_code", "fx_rate_id")
        assert db.references(table, "fx_rate") and db.references(table, "currency"), table


def converted(db):
    db.rate("USD", "KZT", 500, "NBK")
    return db.pay(db.campaign(db.advertiser(), 1000), db.community(db.owner("KZ"), "KZT", "KZ"), 1000)


@test("dönüşümlü harcamada işlem ve vergi satırının ikinci tutarı dolu")
def _(db):
    t = converted(db)
    r = db.row("SELECT amount_local, local_currency_code, fx_rate_id FROM financial_transaction WHERE transaction_id = %s", t)
    x = db.row("SELECT tax_amount_local, local_currency_code, fx_rate_id FROM tax_line WHERE transaction_id = %s", t)
    assert all(r.values()) and all(x.values()) and r["local_currency_code"] == x["local_currency_code"] == "KZT", (r, x)


@gap("defter satırlarında fonksiyonel para birimindeki tutar (amount_local) hiç doldurulmuyor")
def _(db):
    t = converted(db)
    n = db.val("SELECT count(l.amount_local) FROM ledger_line l JOIN journal_entry j USING (journal_entry_id) WHERE j.source_transaction_id = %s", t)
    assert n, "bütün satırlarda NULL"


if __name__ == "__main__":
    main("DR-11")
