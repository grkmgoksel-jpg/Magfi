"""FR-28 [M] KDV oranı, sorumlusu ve gerekçesi

Her işlemde KDV oranı, beyan eden taraf (Magfi, müşteri, yok) ve gerekçe kodu kaydedilir.

Kullanım:  python tests/gereksinim/test_fr_28.py
"""
from ortak import key, main, test


@test("Romanya: numarası doğrulanmış şirkette %0/müşteri/ters yükümlülük, bireyselde %21/Magfi/standart")
def _(db):
    b2b, b2c = db.owner("RO", "B2B"), db.owner("RO", "B2C")
    db.run("SELECT fn_tax_id_record(%s, 'RO14399840', 'VIES', 'VALID', 'ref')", b2b)
    got = []
    for o in (b2b, b2c):
        t = db.pay(db.campaign(db.advertiser(), 1000, "RON"), db.community(o, "RON", "RO"), 1000)
        r = db.row("SELECT rate, liable_party, reason_code FROM tax_line WHERE transaction_id = %s AND tax_type = 'VAT'", t)
        got.append((float(r["rate"]), r["liable_party"], r["reason_code"]))
    assert got == [(0.0, "CUSTOMER", "REVERSE_CHARGE"), (0.21, "MAGFI", "STANDARD")], got


@test("rapordaki dört gerekçe ve üç sorumlu kabul edilir, başkası edilmez")
def _(db):
    rule = ("INSERT INTO tax_rule (rule_code, version, jurisdiction_id, tax_type, tax_class, rate, liable_party, reason_code, valid_period) "
            "VALUES (%s, 1, %s, %s, 'LINE', 0, %s, %s, daterange('2025-01-01', NULL))")
    for i, (party, reason) in enumerate((("MAGFI", "STANDARD"), ("CUSTOMER", "REVERSE_CHARGE"), ("NONE", "EXPORT_EXEMPT"), ("NONE", "OUT_OF_SCOPE"))):
        db.run(rule, key(), db.country("TR"), f"T{i}", party, reason)
    db.fails("23514", rule, key(), db.country("TR"), "T8", "MAGFI", "KEYFI")
    db.fails("23514", rule, key(), db.country("TR"), "T9", "BANKA", "STANDARD")


@test("hizmet ihracı istisnası ve kapsam dışı gerekçeleri ödemenin vergi satırına yazılır")
def _(db):
    for reason in ("EXPORT_EXEMPT", "OUT_OF_SCOPE"):
        with db.conn.transaction(force_rollback=True):
            db.run("UPDATE tax_rule SET valid_period = daterange(lower(valid_period), '2025-01-02') WHERE jurisdiction_id = %s AND tax_type = 'VAT' "
                   "AND valid_period @> current_date AND lower(valid_period) < '2025-01-02'", db.country("RO"))
            db.run("DELETE FROM tax_rule WHERE jurisdiction_id = %s AND tax_type = 'VAT' AND valid_period @> current_date", db.country("RO"))
            db.run("INSERT INTO tax_rule (rule_code, version, jurisdiction_id, tax_type, tax_class, rate, liable_party, reason_code, valid_period) "
                   "VALUES (%s, 1, %s, 'VAT', 'LINE', 0, 'NONE', %s, daterange('2025-01-02', NULL))", key(), db.country("RO"), reason)
            t = db.pay(db.campaign(db.advertiser(), 1000, "RON"), db.community(db.owner("RO", "B2C"), "RON", "RO"), 1000)
            r = db.rows("SELECT rate, liable_party, reason_code, tax_amount FROM tax_line WHERE transaction_id = %s AND tax_type = 'VAT'", t)
            assert [(float(x["rate"]), x["liable_party"], x["reason_code"], float(x["tax_amount"])) for x in r] == [(0.0, "NONE", reason, 0.0)], r


if __name__ == "__main__":
    main("FR-28")
