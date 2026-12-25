"""DR-12 [M] Vergi satırı tablosu

tax_line işlem, kural, tür, sınıf, matrah, oran, iki para biriminde tutar, sorumlu taraf ve gerekçe kodunu tutar.

Kullanım:  python tests/gereksinim/test_dr_12.py
"""
from ortak import main, test


@test("alanlar tam; işlem ve kurala yabancı anahtar")
def _(db):
    db.has("tax_line", "transaction_id", "tax_rule_id", "tax_type", "tax_class", "taxable_base", "rate", "tax_amount", "tax_amount_local", "liable_party", "reason_code")
    assert db.references("tax_line", "tax_rule") and db.references("tax_line", "financial_transaction")


@test("satırın alanları doludur ve matrah × oran = tutar")
def _(db):
    t = db.pay(db.campaign(db.advertiser(), 1000, "BRL"), db.community(db.owner("BR"), "BRL", "BR"), 1000)
    rows = db.rows("SELECT *, abs(taxable_base * rate - tax_amount) <= 0.01 AS ok FROM tax_line WHERE transaction_id = %s", t)
    assert rows and all(r["ok"] and r["tax_rule_id"] and r["liable_party"] and r["reason_code"] for r in rows), rows


@test("kuralsız vergi satırı yazılamaz")
def _(db):
    t = db.pay(db.campaign(db.advertiser(), 1000, "BRL"), db.community(db.owner("BR"), "BRL", "BR"), 1000)
    db.fails("23502", "INSERT INTO tax_line (transaction_occurred_at, transaction_id, legal_entity_id, jurisdiction_id, tax_type, tax_class, tax_point_date, "
                      "taxable_base, rate, tax_amount, currency_code, liable_party, reason_code) SELECT occurred_at, transaction_id, %s, %s, 'ISS', 'LINE', "
                      "current_date, 1, 0, 0, 'BRL', 'MAGFI', 'STANDARD' FROM financial_transaction WHERE transaction_id = %s", db.entity, db.country("BR"), t)


if __name__ == "__main__":
    main("DR-12")
