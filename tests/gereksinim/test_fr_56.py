"""FR-56 [S] Dış mutabakat (PSP ve banka)

Ekstre dosyası alınır, defterdeki tahsilat, iade, çekim ve ücretlerle eşleştirilir; farklar listelenir ve onayla düzeltme kaydına dönüşür.

Kullanım:  python tests/gereksinim/test_fr_56.py
"""

from ortak import key, main, test
from app.services import transfer  # noqa: E402


def statement(db, *rows):
    """Ekstreyi uygulamanın içe aktarma koduyla, testin transaction'ında işler."""
    text = "psp_reference,amount,currency,value_date\n" + "".join(f"{ref},{amount},{cur},2026-12-20\n" for ref, amount, cur in rows)
    original = transfer.db.run
    transfer.db.run = lambda _name, work, *_a, **_k: work(db.conn.cursor())
    try:
        job = transfer.import_psp_statement(text.encode(), f"{key()}.csv", db.finance)
    finally:
        transfer.db.run = original
    return {r["line_no"]: r["match_status"] for r in db.rows("SELECT l.* FROM psp_statement_line l JOIN psp_statement USING (psp_statement_id) "
                                                             "WHERE data_exchange_job_id = %s", job)}


def confirmed(db, amount):
    return db.val("SELECT psp_reference FROM topup WHERE topup_id = %s", db.topup(db.advertiser(), amount))


@test("S26: eşleşen, tutarı farklı, yinelenen ve defterde olmayan satır ayrılır")
def _(db):
    a, b = confirmed(db, 100), confirmed(db, 50)
    got = statement(db, (a, 100, "USD"), (b, 49, "USD"), (a, 100, "USD"), ("PSP-YOK", 10, "USD"))
    assert list(dict(sorted(got.items())).values()) == ["MATCHED", "AMOUNT_MISMATCH", "DUPLICATE", "MISSING_IN_LEDGER"], got


@test("farklar mutabakat sorgusunda listelenir, eşleşen satır listelenmez")
def _(db):
    a = confirmed(db, 100)
    statement(db, (a, 100, "USD"), ("PSP-YOK", 10, "USD"))
    refs = [r["psp_reference"] for r in db.rows("SELECT psp_reference FROM v_recon_psp")]
    assert "PSP-YOK" in refs and a not in refs, refs


@test("çekim, iade ve PSP ücreti de defterdeki hareketle eşleşir")
def _(db):
    db.run("DELETE FROM psp_fee_rule WHERE fee_type = 'TRANSACTION' AND currency_code = 'USD'")
    db.run("SELECT fn_psp_fee_rule_set('TRANSACTION', 'USD', 0.025, 0.5, fn_entity_today(%s), %s)", db.entity, db.finance)
    adv, o = db.advertiser(), db.owner()
    top = db.topup(adv, 100)
    ref = db.val("SELECT psp_reference FROM topup WHERE topup_id = %s", top)
    db.run("SELECT fn_topup_refund('TEST', %s, %s, 30, 'iade', %s)", key(), top, adv)
    db.credit(o, 100)
    w = db.withdraw(o, 40)
    db.complete(w, o)
    got = statement(db, (ref, 100, "USD"), (ref, -30, "USD"), (ref, -3, "USD"), (f"CEK-{w}", -40, "USD"), (f"CEK-{w}", -41, "USD"), (ref, -30, "USD"))
    assert [s for _n, s in sorted(got.items())] == ["MATCHED"] * 4 + ["DUPLICATE"] * 2, got


@test("defterde olup ekstrede olmayan hareket listelenir")
def _(db):
    a, missing = confirmed(db, 100), confirmed(db, 70)
    statement(db, (a, 100, "USD"))
    r = {x["psp_reference"]: x for x in db.rows("SELECT * FROM v_recon_psp")}
    assert a not in r and r[missing]["match_status"] == "MISSING_IN_STATEMENT" and r[missing]["ledger_amount"] == 70, r


@test("fark ikinci kişinin onayıyla düzeltme kaydına dönüşür ve listeden düşer")
def _(db):
    a = confirmed(db, 100)
    statement(db, (a, 98, "USD"))
    line = db.val("SELECT psp_statement_line_id FROM v_recon_psp WHERE psp_reference = %s", a)
    fix = "SELECT fn_recon_resolve(%s, NULL, 'FEE_EXPENSE', 'PSP kesintisi', 'FIN-7', %s, %s)"
    db.fails("42501", fix, line, db.advertiser(), db.admin)
    db.fails("MG027", fix, line, db.finance, db.finance)
    e = db.val(fix, line, db.finance, db.admin)
    assert db.val("SELECT match_status FROM psp_statement_line WHERE psp_statement_line_id = %s AND resolution_entry_id = %s", line, e) == "RESOLVED"
    got = {r["account_type"]: (r["debit"], r["credit"]) for r in db.rows("SELECT a.account_type, l.debit, l.credit FROM ledger_line l JOIN account a USING (account_id) WHERE journal_entry_id = %s", e)}
    assert got == {"PSP_CLEARING": (0, 2), "FEE_EXPENSE": (2, 0)}, got
    db.fails("MG089", fix, line, db.finance, db.admin)
    late = confirmed(db, 55)
    move = db.val("SELECT ledger_line_id FROM v_recon_psp WHERE psp_reference = %s", late)
    assert db.val("SELECT fn_recon_resolve(NULL, %s, NULL, 'Sonraki ekstrede', 'FIN-8', %s, %s)", move, db.finance, db.admin) is None
    assert late not in [r["psp_reference"] for r in db.rows("SELECT psp_reference FROM v_recon_psp")]


if __name__ == "__main__":
    main("FR-56")
