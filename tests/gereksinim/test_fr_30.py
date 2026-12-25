"""FR-30 [S] Çifte vergilendirmeyi önleme (DTT) oranı

Geçerli mukimlik belgesi varsa anlaşmadaki indirimli stopaj, belge yoksa ya da süresi geçmişse iç mevzuat oranı uygulanır.

Kullanım:  python tests/gereksinim/test_fr_30.py
"""
from ortak import main, test


def setup(db):
    db.obligation("TR", is_withholding_agent=True)
    o = db.owner(status="B2C", rate="0.00")
    return o, db.campaign(db.advertiser(), 4000, "TRY"), db.community(o, "TRY"), db.val("SELECT fn_entity_today(%s)", db.entity)


def wht(db, txn):
    r = db.row("SELECT tax_amount, reason_code FROM tax_line WHERE transaction_id = %s AND tax_type = 'WHT'", txn)
    return int(r["tax_amount"]), r["reason_code"]


SAVE = "SELECT fn_residency_save(%s, %s, %s, %s::date - 100, %s::date + %s, %s::date - 100, 'RO-1', %s)"


@test("S18: belgesiz 150, onaylı ve geçerli belgeyle 100 (DTT), süresi geçince yine 150")
def _(db):
    o, c, m, today = setup(db)
    assert wht(db, db.pay(c, m, 1000)) == (150, "STANDARD")
    cert = db.val(SAVE, o, None, db.country("RO"), today, today, 100, today, o)
    assert wht(db, db.pay(c, m, 1000)) == (150, "STANDARD"), "onaylanmamış belge"
    db.fails("42501", "SELECT fn_residency_review(%s, TRUE, '', %s)", cert, o)
    db.run("SELECT fn_residency_review(%s, TRUE, '', %s)", cert, db.staff("COMPLIANCE"))
    assert wht(db, db.pay(c, m, 1000)) == (100, "DTT_REDUCED")
    db.run(SAVE, o, cert, db.country("RO"), today, today, -1, today, o)
    assert wht(db, db.pay(c, m, 1000)) == (150, "STANDARD")


@test("anlaşma oranı veridir: finans yeni sürüm ekler, yetkisiz ekleyemez")
def _(db):
    tr, ro = db.country("TR"), db.country("RO")
    today = db.val("SELECT fn_entity_today(%s)", db.entity)
    db.run("SELECT fn_dtt_rate_set(%s, %s, 0.05, %s, %s)", tr, ro, today, db.finance)
    assert float(db.val("SELECT rate FROM dtt_rate WHERE source_country_id = %s AND residence_country_id = %s AND valid_period @> %s::date", tr, ro, today)) == 0.05
    db.fails("42501", "SELECT fn_dtt_rate_set(%s, %s, 0.01, %s, %s)", tr, ro, today, db.advertiser())


if __name__ == "__main__":
    main("FR-30")
