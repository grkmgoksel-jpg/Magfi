"""DR-13 [M] Kur farkı tablosu (fx_ledger)

Gerçekleşen ve gerçekleşmemiş farklar tüzel kişilik, dönem, yevmiye kaydı ve fonksiyonel para birimindeki tutarla tutulur.

Kullanım:  python tests/gereksinim/test_dr_13.py
"""
from ortak import main, test


@test("alanlar ve bağlantılar tam; tür REALIZED / UNREALIZED / SPREAD")
def _(db):
    db.has("fx_ledger", "legal_entity_id", "period_month", "journal_entry_id", "kind", "functional_currency", "amount")
    assert db.references("fx_ledger", "legal_entity") and db.references("fx_ledger", "journal_entry")
    e = db.credit(db.advertiser(), 1) and db.val("SELECT max(journal_entry_id) FROM journal_entry")
    sql = ("INSERT INTO fx_ledger (legal_entity_id, journal_entry_id, period_month, kind, functional_currency, amount, source_currency, source_amount, position_type) "
           "VALUES (%s, %s, date_trunc('month', current_date), %s, 'TRY', 1, 'USD', 1, 'CASH')")
    for kind in ("REALIZED", "UNREALIZED"):
        db.run(sql, db.entity, e, kind)
    db.fails("23514", sql, db.entity, e, "KEYFI")


@test("kur farkı satırı değiştirilemez (MG005) ve sonuç raporunda dönemiyle görünür")
def _(db):
    db.rate("USD", "TRY", 40)
    db.run("SELECT fn_fx_spread_rule_set(%s, NULL, 0.01, current_date, %s)", db.country("TR"), db.finance)
    db.pay(db.campaign(db.advertiser(), 100), db.community(db.owner(), "TRY"), 100)
    db.fails("MG005", "UPDATE fx_ledger SET amount = 0")
    assert db.val("SELECT sum(spread) FROM v_fx_result WHERE legal_entity_id = %s AND functional_currency = 'TRY'", db.entity) == 32


if __name__ == "__main__":
    main("DR-13")
