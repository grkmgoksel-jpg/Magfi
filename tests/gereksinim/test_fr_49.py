"""FR-49 [M] Düzeltme belgesi (credit note)

Tutarı değişen fatura için orijinale referans veren, FR-43'e göre numaralanan düzeltme belgesi aynı transaction'da üretilir ve outbox'a girer.

Kullanım:  python tests/gereksinim/test_fr_49.py
"""
import decimal

from ortak import main, test


def spend(db, **kw):
    t = db.pay(db.campaign(db.advertiser(), 1000, "BRL"), db.community(db.owner("BR"), "BRL", "BR"), 1000)
    inv = db.row("SELECT i.* FROM invoice i JOIN invoice_line l USING (invoice_id) WHERE l.transaction_id = %s AND direction = 'ISSUED_BY_MAGFI'", t)
    return t, inv


@test("kısmi iptal: orijinale bağlı belge, ters yevmiye ve eksi vergi satırları birlikte")
def _(db):
    t, inv = spend(db)
    db.run("SELECT fn_payout_correct(%s, 400, 'Yayın eksik yapıldı', %s)", t, db.finance)
    n = db.row("SELECT * FROM credit_note WHERE original_invoice_id = %s", inv["invoice_id"])
    assert n and n["reason"] == "CANCELLATION" and n["journal_entry_id"], n
    cent = decimal.Decimal("0.01")   # 400/1000 oranı kuruşa yuvarlanır
    assert abs(n["net_amount"] + n["tax_amount"] - inv["gross_amount"] * 4 / 10) <= cent, (n, inv)
    tax = "SELECT COALESCE(sum(l.tax_amount), 0) FROM tax_line l WHERE transaction_id = %s AND tax_type <> 'WHT' AND tax_amount "
    assert db.val(tax + "< 0", t) == -n["tax_amount"] and n["tax_amount"] > 0, "vergi satırları düzeltilmedi"
    db.reconciled()


@test("düzeltme belgeleri kendi serisinde boşluksuz numara alır")
def _(db):
    nos = []
    for _i in range(2):
        t, inv = spend(db)
        db.run("SELECT fn_payout_correct(%s, 100, 'Yayın eksik yapıldı', %s)", t, db.finance)
        nos.append(db.row("SELECT credit_note_no, invoice_series_id FROM credit_note WHERE original_invoice_id = %s", inv["invoice_id"]))
    assert nos[1]["credit_note_no"] == nos[0]["credit_note_no"] + 1 and nos[0]["invoice_series_id"] == nos[1]["invoice_series_id"], nos


@test("e-belge yükümlülüğü varsa düzeltme de dış bildirim kuyruğuna girer")
def _(db):
    db.obligation("BR", einvoice_required=True, einvoice_format="NFS-E")
    t, inv = spend(db)
    db.run("SELECT fn_payout_correct(%s, 400, 'Yayın eksik yapıldı', %s)", t, db.finance)
    db.run("SET CONSTRAINTS invoice_edocument, credit_note_edocument IMMEDIATE")
    q = db.row("SELECT q.* FROM external_compliance_queue q JOIN credit_note c ON c.credit_note_id = q.reference_id "
               "WHERE q.reference_type = 'CREDIT_NOTE' AND c.original_invoice_id = %s", inv["invoice_id"])
    assert q and q["status"] == "PENDING", q


if __name__ == "__main__":
    main("FR-49")
