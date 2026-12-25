"""FR-43 [M] Fatura numaralandırma

Numaralar tüzel kişilik ve yargı alanı bazında boşluksuz ve tekrarsızdır; SEQUENCE değil kilitli sayaç; iptal edilen numara silinmez.

Kullanım:  python tests/gereksinim/test_fr_43.py
"""
import psycopg

from ortak import main, test


@test("üç fatura ardışık numara alır; geri alınan işlem boşluk bırakmaz")
def _(db):
    m = db.community(db.owner())
    c = db.campaign(db.advertiser(), 1000)
    pay = lambda: db.val("SELECT invoice_no FROM invoice JOIN invoice_line USING (invoice_id) WHERE transaction_id = %s", db.pay(c, m, 10))
    first = pay()
    try:
        with db.conn.transaction():
            pay()
            raise psycopg.errors.RaiseException("vazgeç")
    except psycopg.errors.RaiseException:
        pass
    assert [pay(), pay()] == [first + 1, first + 2]


@test("her tüzel kişilik ve ülke serisi kendi sayacını yürütür, numara tekrar edemez (23505)")
def _(db):
    a, b = db.series(iso="BR"), db.series(iso="RO")
    nxt = "SELECT fn_next_document_number(%s)"
    assert [db.val(nxt, a), db.val(nxt, a), db.val(nxt, b)] == [1, 2, 1]
    assert db.val("SELECT count(*) FROM pg_constraint WHERE conrelid = 'invoice'::regclass AND contype = 'u' "
                  "AND pg_get_constraintdef(oid) LIKE '%%invoice_series_id, invoice_no%%' AND %s", True) == 1


@test("sayaç SEQUENCE kullanmaz; fatura silinemez, CANCELLED olarak işaretlenir")
def _(db):
    assert "nextval" not in db.val("SELECT prosrc FROM pg_proc WHERE proname = 'fn_next_document_number'")
    i = db.val("SELECT invoice_id FROM invoice_line WHERE transaction_id = %s", db.pay(db.campaign(db.advertiser(), 10), db.community(db.owner()), 10))
    db.fails("MG005", "DELETE FROM invoice WHERE invoice_id = %s", i)
    db.run("UPDATE invoice SET status = 'CANCELLED' WHERE invoice_id = %s", i)
    assert db.val("SELECT invoice_number FROM invoice WHERE invoice_id = %s AND status = 'CANCELLED'", i)


if __name__ == "__main__":
    main("FR-43")
