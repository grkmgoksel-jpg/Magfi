"""FR-62 [C] Şirketler arası işlemler

Tüzel kişilikler arası işlem işaretlenir; karşı kişilik ve geçerlilik tarihli fiyatlandırma kuralıyla ayrı raporlanır.

Kullanım:  python tests/gereksinim/test_fr_62.py
"""
import datetime as dt

from ortak import key, main, test
from app.routes import finance  # noqa: E402


def pair(db):
    e2 = db.val("INSERT INTO legal_entity (legal_name, tax_number, registration_country_id, functional_currency) "
                "VALUES ('Magfi Romania', %s, %s, 'RON') RETURNING legal_entity_id", key(), db.country("RO"))
    rule = lambda rate, day, who: db.val("SELECT fn_tp_rule_add('TP-SVC', %s, %s, 'GROUP_SERVICE', 'COST_PLUS', %s, %s, 'OECD TPG Bölüm 6.6', %s)",
                                         db.entity, e2, rate, day, who)
    return e2, rule


POST = "SELECT fn_intercompany_post(%s, %s, %s, 'GROUP_SERVICE', 10000, 'EUR', %s, 'Yönetim hizmeti', %s)"


@test("maliyet + %5: 10.000 → 10.500 EUR; iki kişilikte dengeli kayıt, karşı taraf ve kural raporda")
def _(db):
    e2, rule = pair(db)
    rule(0.05, "2026-01-01", db.finance)
    t = db.val(POST, key(), db.entity, e2, "2026-12-15", db.finance)
    r = db.row("SELECT * FROM v_intercompany WHERE transaction_id = %s", t)
    assert (r["amount"], r["base_amount"], r["rule_version"], r["counterparty_entity"]) == (10500, 10000, 1, "Magfi Romania"), r
    assert {x["legal_entity_id"] for x in db.rows("SELECT legal_entity_id FROM journal_entry WHERE source_transaction_id = %s", t)} == {db.entity, e2}
    db.reconciled()


@test("yeni fiyat kuralı eski işlemi değiştirmez; kuralı yalnız finans ekler")
def _(db):
    e2, rule = pair(db)
    rule(0.05, "2026-01-01", db.finance)
    old = db.val(POST, key(), db.entity, e2, "2026-11-15", db.finance)
    rule(0.08, "2026-12-01", db.finance)
    new = db.val(POST, key(), db.entity, e2, "2026-12-15", db.finance)
    assert [db.val("SELECT amount FROM v_intercompany WHERE transaction_id = %s", t) for t in (old, new)] == [10500, 10800]
    db.fails("42501", "SELECT fn_tp_rule_add('TP-X', %s, %s, 'GROUP_SERVICE', 'COST_PLUS', 0.05, '2026-01-01', 'belge', %s)", db.entity, e2, db.advertiser())


@test("ekran: işlem ve fiyat kuralı finansın formundan veritabanı fonksiyonuna gider")
def _():
    calls, original = [], finance.db.run
    finance.db.run = lambda name, work, *a, **k: calls.append(name)
    page, finance.require_page = finance.require_page, lambda *_a, **_k: {"id": 1}
    try:
        day = dt.date(2026, 12, 1)
        finance.intercompany_post(None, 1, 2, "GROUP_SERVICE", "10000", "EUR", day, "Yönetim hizmeti", "k1")
        finance.tp_rule_add(None, "TP-1", 1, 2, "GROUP_SERVICE", "COST_PLUS", 5, day, "Rapor", "")
    finally:
        finance.db.run, finance.require_page = original, page
    assert calls == ["intercompany_post", "tp_rule_add"], calls


if __name__ == "__main__":
    main("FR-62")
