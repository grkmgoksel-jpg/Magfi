"""DR-11 [M] Çift para birimli tutar sütunları

İşlem, defter ve vergi satırında tutar işlem para biriminde ve beyan/fonksiyonel para biriminde ayrı sütunlardadır; fx_rate'e yabancı anahtarla bağlıdır.

Kullanım:  python tests/gereksinim/test_dr_11.py
"""
from ortak import main, test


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
    db.registered("KZ")
    t = converted(db)
    r = db.row("SELECT amount_local, local_currency_code, fx_rate_id FROM financial_transaction WHERE transaction_id = %s", t)
    x = db.row("SELECT tax_amount_local, local_currency_code, fx_rate_id FROM tax_line WHERE transaction_id = %s", t)
    assert all(r.values()) and all(x.values()) and r["local_currency_code"] == x["local_currency_code"] == "KZT", (r, x)


@test("her defter satırı fonksiyonel para birimindeki karşılığını ve kurunu taşır; ters kayıt aslının tutarını alır")
def _(db):
    usd = db.rate("USD", "TRY", 40)
    db.rate("KZT", "TRY", 0.08)
    t = converted(db)
    sql = ("SELECT l.* FROM ledger_line l JOIN journal_entry j USING (journal_entry_id) WHERE j.source_transaction_id = %s ORDER BY l.line_no")
    lines = db.rows(sql, t)
    assert lines and all(l["local_currency_code"] == "TRY" and l["amount_local"] is not None for l in lines), lines
    for l in lines:
        if l["currency_code"] == "USD":
            assert l["amount_local"] == (l["debit"] + l["credit"]) * 40 and l["local_fx_rate_id"] == usd, l
    je = db.val("SELECT min(journal_entry_id) FROM journal_entry WHERE source_transaction_id = %s AND entry_type = 'PAYOUT'", t)
    db.rate("USD", "TRY", 50, age="1 minute")   # kur değişse de ters kayıt ilk kurla
    db.run("CALL sp_reverse_journal_entry(%s, %s, 'Test iptali')", je, db.finance)
    back = db.rows("SELECT l.* FROM ledger_line l JOIN journal_entry j USING (journal_entry_id) WHERE j.reverses_entry_id = %s AND l.currency_code = 'USD'", je)
    assert back and all(l["amount_local"] == (l["debit"] + l["credit"]) * 40 and l["local_fx_rate_id"] == usd for l in back), back


if __name__ == "__main__":
    main("DR-11")
