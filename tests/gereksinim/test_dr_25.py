"""DR-25 [M] Fatura ve seri tabloları

invoice, invoice_line, credit_note ve invoice_series; numara aynı transaction'da seri satırı kilitlenerek alınır (SEQUENCE yok); iptal edilen belge silinmez.

Kullanım:  python tests/gereksinim/test_dr_25.py
"""
from ortak import connect, main, test


@test("tablolar, seri alanları ve bağlantılar")
def _(db):
    db.has("invoice_series", "legal_entity_id", "jurisdiction_id", "prefix", "last_number")
    for t, target in (("invoice", "invoice_series"), ("invoice_line", "invoice"), ("credit_note", "invoice"), ("credit_note", "invoice_series")):
        assert db.references(t, target), (t, target)


@test("numara seri satırındaki sayaçtan gelir ve satır kilitlenir")
def _(db):
    s = db.series()
    assert [db.val("SELECT fn_next_document_number(%s)", s) for _i in range(3)] == [1, 2, 3]
    assert db.val("SELECT last_number FROM invoice_series WHERE invoice_series_id = %s", s) == 3
    # ikinci bağlantı aynı satırı kilitleyemez: kilit transaction sonuna kadar tutulur
    i = db.val("SELECT min(invoice_series_id) FROM invoice_series WHERE xmin::text <> pg_current_xact_id()::text")
    if i:
        db.run("SELECT fn_next_document_number(%s)", i)
        with connect() as other:
            try:
                other.execute("SELECT 1 FROM magfi.invoice_series WHERE invoice_series_id = %s FOR UPDATE NOWAIT", (i,))
            except Exception as e:  # noqa: BLE001
                assert getattr(e, "sqlstate", "") == "55P03", e
            else:
                raise AssertionError("seri satırı kilitlenmemiş")


@test("belge silinemez; iptal durumu işaretlenir")
def _(db):
    t = db.pay(db.campaign(db.advertiser(), 100), db.community(db.owner()), 100)
    i = db.val("SELECT min(invoice_id) FROM invoice_line WHERE transaction_id = %s", t)
    db.fails("MG005", "DELETE FROM invoice WHERE invoice_id = %s", i)
    db.run("UPDATE invoice SET status = 'CANCELLED' WHERE invoice_id = %s", i)
    db.fails("23514", "UPDATE invoice SET status = 'SILINDI' WHERE invoice_id = %s", i)


@test("iptal geri alınamaz, belge numarası değiştirilemez (MG092); iptal gerekçesiyle denetim izine yazılır")
def _(db):
    t = db.pay(db.campaign(db.advertiser(), 100), db.community(db.owner()), 100)
    i = db.val("SELECT i.invoice_id FROM invoice i JOIN invoice_line l USING (invoice_id) WHERE l.transaction_id = %s AND direction = 'ISSUED_BY_MAGFI'", t)
    db.fails("MG092", "UPDATE invoice SET invoice_no = invoice_no + 1000 WHERE invoice_id = %s", i)
    db.fails("MG092", "UPDATE invoice SET invoice_number = 'X1' WHERE invoice_id = %s", i)
    db.run("SELECT fn_invoice_cancel(%s, 'Alıcı adı yanlış yazıldı', %s)", i, db.finance)
    db.fails("MG092", "UPDATE invoice SET status = 'ISSUED' WHERE invoice_id = %s", i)
    log = db.rows("SELECT changed_by, reason FROM audit_log WHERE table_name = 'invoice' AND record_id = %s::text AND action = 'UPDATE'", i)
    assert log == [{"changed_by": db.finance, "reason": "Alıcı adı yanlış yazıldı"}], log


if __name__ == "__main__":
    main("DR-25")
