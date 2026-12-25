"""FR-56 [S] Dış mutabakat (PSP ve banka)

Ekstre dosyası alınır, defterdeki tahsilat, iade, çekim ve ücretlerle eşleştirilir; farklar listelenir ve onayla düzeltme kaydına dönüşür.

Kullanım:  python tests/gereksinim/test_fr_56.py
"""
import re

from ortak import gap, key, main, source, test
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


@gap("çekim satırları ekstreyle eşleştirilmiyor (yalnız yüklemeler)")
def _(db):
    o = db.owner()
    db.credit(o, 100)
    w = db.withdraw(o, 40)
    db.complete(w, o)
    refs = [str(w), f"CEK-{w}", db.val("SELECT max(bank_reference) FROM bank_order WHERE withdrawal_id = %s", w) or "-"]
    assert "MATCHED" in statement(db, *((r, -40, "USD") for r in refs)).values(), "çekim defterde bulunamadı"


@gap("defterde olup ekstrede olmayan hareket listelenmiyor")
def _(db):
    a, missing = confirmed(db, 100), confirmed(db, 70)
    statement(db, (a, 100, "USD"))
    assert missing in [r["psp_reference"] for r in db.rows("SELECT psp_reference FROM v_recon_psp")], "eksik satır görünmüyor"


@gap("mutabakat farkı finans onayıyla düzeltme kaydına dönüştürülemiyor")
def _():
    assert re.search(r"SET[^;]*resolution_entry_id|match_status\s*=\s*'RESOLVED'", source("app/**/*.py", "db/migrations/*.sql")), "RESOLVED durumunu yazan yol yok"


if __name__ == "__main__":
    main("FR-56")
