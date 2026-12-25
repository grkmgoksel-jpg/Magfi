"""FR-41 [M] Beyana hazır veri ve outbox

Otorite biçimleri ortak arayüzlü eklentilerle üretilir; e-belge yalnız yükümlülük varsa; kuyrukta özet, dış referans, deneme ve durum tutulur.

Kullanım:  python tests/gereksinim/test_fr_41.py
"""
import hashlib

from ortak import main, test


from app.services import edoc


@test("beş ülkenin biçimleri ortak arayüzün eklentisidir")
def _():
    assert {"UBL-TR", "TR-MUHTASAR", "NFS-E", "RO-CIUS", "RO-SAFT", "ESF", "FATOORA"} <= set(edoc.ADAPTERS)
    assert all(isinstance(a, edoc.Adapter) for a in edoc.ADAPTERS.values())


def invoice(db):
    t = db.pay(db.campaign(db.advertiser(), 1000, "BRL"), db.community(db.owner("BR"), "BRL", "BR"), 1000)
    db.run("SET CONSTRAINTS invoice_edocument IMMEDIATE")   # commit anında çalışan kuyruk tetikleyicisi
    return db.val("SELECT invoice_id FROM invoice_line WHERE transaction_id = %s", t)


QUEUE = "SELECT * FROM external_compliance_queue WHERE reference_type = 'INVOICE' AND reference_id = %s"


@test("yükümlülük yoksa kuyruğa yazılmaz, beyana hazır veri yine üretilir")
def _(db):
    db.obligation("BR", einvoice_required=False)
    i = invoice(db)
    assert not db.row(QUEUE, i)
    assert db.val("SELECT (fn_edocument_data('INVOICE', %s, %s) ->> 'gross')::numeric = gross_amount FROM invoice WHERE invoice_id = %s", i, db.country("BR"), i)


@test("yükümlülük varsa belge, yükün SHA-256 özetiyle PENDING kuyruğa girer")
def _(db):
    db.obligation("BR", einvoice_required=True, einvoice_format="NFS-E")
    q = db.row(QUEUE, invoice(db))
    assert (q["target_system"], q["status"], q["attempts"]) == ("NFSE", "PENDING", 0), q
    assert q["payload_hash"] == hashlib.sha256(db.val("SELECT fn_outbox_payload(%s)", q["queue_id"]).encode()).hexdigest()
    db.run("SELECT fn_outbox_result(%s, TRUE, 'NFSE-77')", q["queue_id"])
    q = db.row("SELECT * FROM external_compliance_queue WHERE queue_id = %s", q["queue_id"])
    assert (q["status"], q["external_ref"]) == ("ACCEPTED", "NFSE-77"), q


if __name__ == "__main__":
    main("FR-41")
