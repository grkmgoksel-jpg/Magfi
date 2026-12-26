"""FR-43 [M] Fatura numaralandırma

Numaralar tüzel kişilik ve yargı alanı bazında boşluksuz ve tekrarsızdır; SEQUENCE değil kilitli sayaç; iptal edilen numara silinmez.

Kullanım:  python tests/gereksinim/test_fr_43.py
"""
import psycopg

from ortak import key, main, test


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


def issued(db):
    """Magfi'nin düzenlediği, resmî sisteme iletilmeyi bekleyen fatura ve işlemi."""
    db.run("SET CONSTRAINTS ALL DEFERRED")   # e-belge kaydı, uygulamadaki gibi fatura satırları yazıldıktan sonra oluşur
    db.obligation("BR", einvoice_required=True, einvoice_format="NFS-E")
    t = db.pay(db.campaign(db.advertiser(), 1000, "BRL"), db.community(db.owner("BR"), "BRL", "BR"), 1000)
    inv = db.row("SELECT i.* FROM invoice i JOIN invoice_line l USING (invoice_id) WHERE l.transaction_id = %s AND direction = 'ISSUED_BY_MAGFI'", t)
    db.run("SET CONSTRAINTS invoice_edocument, credit_note_edocument IMMEDIATE")
    return t, inv


CANCEL = "SELECT fn_invoice_cancel(%s, %s, %s)"
WHY = "Alıcı adı yanlış yazıldı"


@test("hatalı fatura iptal edilir: numarası kalır, yerine sıradaki numarayla aynı tutarda yenisi düzenlenir")
def _(db):
    t, old = issued(db)
    new = db.row("SELECT * FROM invoice WHERE invoice_id = %s", db.val(CANCEL, old["invoice_id"], WHY, db.finance))
    kept = db.row("SELECT status, invoice_no, invoice_number FROM invoice WHERE invoice_id = %s", old["invoice_id"])
    assert kept == {"status": "CANCELLED", "invoice_no": old["invoice_no"], "invoice_number": old["invoice_number"]}, kept
    assert (new["status"], new["invoice_no"], new["reissues_invoice_id"]) == ("ISSUED", old["invoice_no"] + 1, old["invoice_id"]), new
    same = ("invoice_series_id", "counterparty_id", "currency_code", "net_amount", "tax_amount", "gross_amount")
    assert [new[c] for c in same] == [old[c] for c in same], (old, new)
    lines = "SELECT line_no, transaction_id, net_amount, tax_amount FROM invoice_line WHERE invoice_id = %s ORDER BY line_no"
    assert db.rows(lines, new["invoice_id"]) == db.rows(lines, old["invoice_id"]) != []
    queue = "SELECT status FROM external_compliance_queue WHERE reference_type = 'INVOICE' AND reference_id = %s"
    assert [db.val(queue, i["invoice_id"]) for i in (old, new)] == ["REJECTED", "PENDING"], "iptal edilen belge hâlâ iletilmeyi bekliyor"
    db.reconciled()


@test("iletilmiş, düzeltme belgesi almış ya da iptal edilmiş fatura iptal edilemez (MG092)")
def _(db):
    for status in ("SENT", "ACCEPTED"):
        _t, inv = issued(db)
        db.run("UPDATE external_compliance_queue SET status = %s, external_ref = 'REF-1' WHERE reference_type = 'INVOICE' AND reference_id = %s",
               status, inv["invoice_id"])
        db.fails("MG092", CANCEL, inv["invoice_id"], WHY, db.finance)
    t, inv = issued(db)
    db.run("SELECT fn_payout_correct(%s, 400, 'Yayın eksik yapıldı', %s)", t, db.finance)
    db.fails("MG092", CANCEL, inv["invoice_id"], WHY, db.finance)
    _t, inv = issued(db)
    db.run(CANCEL, inv["invoice_id"], WHY, db.finance)
    db.fails("MG092", CANCEL, inv["invoice_id"], WHY, db.finance)


@test("kapalı dönemdeki fatura iptal edilemez (MG002); iptal finansın yetkisidir (42501) ve gerekçe ister (23514)")
def _(db):
    _t, inv = issued(db)
    db.fails("42501", CANCEL, inv["invoice_id"], WHY, db.advertiser())
    db.fails("23514", CANCEL, inv["invoice_id"], "  ", db.finance)
    db.run("INSERT INTO accounting_period (legal_entity_id, period_type, period, status, closed_by, closed_at) "
           "VALUES (%s, 'ACCOUNTING', daterange(%s, %s, '[]'), 'CLOSED', %s, now())", inv["legal_entity_id"], inv["issue_date"], inv["issue_date"], db.finance)
    db.fails("MG002", CANCEL, inv["invoice_id"], WHY, db.finance)
    assert db.val("SELECT status FROM invoice WHERE invoice_id = %s", inv["invoice_id"]) == "ISSUED"


@test("iptal edilen fatura beyanda, satıcı bildiriminde, AB raporunda ve dönemsel vergide sayılmaz; yerini yenisi alır")
def _(db):
    for a, b, r in (("EUR", "RON", 5), ("RON", "EUR", "0.2")):
        db.rate(a, b, r, "BNR")
        db.rate(a, b, r, "TCMB")
    db.run("INSERT INTO tax_rule (rule_code, version, jurisdiction_id, tax_type, tax_class, rate, base_method, liable_party, threshold_amount, valid_period) "
           "VALUES ('T-DHV', 1, %s, 'DST', 'PERIODIC', 0.05, 'PERIOD_REVENUE', 'MAGFI', 0, daterange('2025-01-01', NULL))", db.country("RO"))
    o = db.owner("RO")
    db.run("SELECT fn_tax_id_record(%s, 'RO14399840', 'VIES', 'VALID', 'ref')", o)
    t = db.pay(db.campaign(db.advertiser(), 1000, "RON"), db.community(o, "RON", "RO"), 1000)
    old = db.row("SELECT i.* FROM invoice i JOIN invoice_line l USING (invoice_id) WHERE l.transaction_id = %s AND direction = 'ISSUED_BY_MAGFI'", t)
    day = old["issue_date"]
    db.run("SELECT fn_dac7_set_scope(%s, TRUE, 'Kapsam analizi sonucu', %s)", day.year, db.finance)

    def filed():
        return {"beyan": [d["number"] for d in db.val("SELECT fn_declaration_data('RO-SAFT', %s, %s)", db.entity, day)["documents"]],
                "AB raporu": [r["invoice_number"] for r in db.rows("SELECT invoice_number FROM v_eu_b2b_reverse_charge WHERE transaction_id = %s", t)],
                "satıcı": db.rows("SELECT * FROM fn_dac7_sellers(%s)", day.year),
                "hasılat": db.val("SELECT sum(revenue) FROM v_periodic_tax WHERE rule_code = 'T-DHV'")}
    before = filed()
    assert before["beyan"] == before["AB raporu"] == [old["invoice_number"]] and before["satıcı"] and before["hasılat"] > 0, before
    new = db.val("SELECT invoice_number FROM invoice WHERE invoice_id = %s", db.val(CANCEL, old["invoice_id"], WHY, db.finance))
    assert filed() == {**before, "beyan": [new], "AB raporu": [new]}, (before, filed())


@test("iade ve kısmi iptal, iptal edilen belgeye değil yerine düzenlenene düzeltme belgesi keser")
def _(db):
    adv = db.advertiser()
    topup = db.topup(adv, 100)
    receipt = db.val("SELECT invoice_id FROM invoice WHERE topup_id = %s", topup)
    new_receipt = db.val(CANCEL, receipt, WHY, db.finance)
    db.run("SELECT fn_topup_refund('TEST', %s, %s, 40, 'Vazgeçildi', %s)", key(), topup, adv)
    t, inv = issued(db)
    new_inv = db.val(CANCEL, inv["invoice_id"], WHY, db.finance)
    db.run("SELECT fn_payout_correct(%s, 400, 'Yayın eksik yapıldı', %s)", t, db.finance)
    for old, new in ((receipt, new_receipt), (inv["invoice_id"], new_inv)):
        got = db.rows("SELECT original_invoice_id FROM credit_note WHERE original_invoice_id IN (%s, %s)", old, new)
        assert got == [{"original_invoice_id": new}], (old, new, got)


if __name__ == "__main__":
    main("FR-43")
