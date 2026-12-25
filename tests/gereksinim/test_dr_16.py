"""DR-16 [M] Dış bildirim kuyruğu

external_compliance_queue hedef, referans, yük özeti, yük, durum, deneme ve dış referansı tutar; kişisel veri içeren yük şifreli ve ikamet bölgesindedir.

Kullanım:  python tests/gereksinim/test_dr_16.py
"""
from ortak import main, test


def item(db):
    return db.val("INSERT INTO external_compliance_queue (target_system, reference_type, reference_id, payload_hash, payload_enc, residency_region) "
                  "VALUES ('ZATCA_FATOORA', 'TEST', 1, repeat('a', 64), pgp_sym_encrypt('gizli yük', fn_data_key()), 'SA') RETURNING queue_id")


@test("alanlar tam; ikamet bölgesi zorunlu")
def _(db):
    db.has("external_compliance_queue", "target_system", "reference_type", "reference_id", "payload_hash", "payload_enc", "status", "attempts", "external_ref",
           "residency_region")
    q = item(db)
    db.fails("23502", "UPDATE external_compliance_queue SET residency_region = NULL WHERE queue_id = %s", q)


@test("yük şifrelidir; kendi anahtarı silinince okunamaz, özet kalır")
def _(db):
    q = item(db)
    assert "gizli".encode() not in bytes(db.val("SELECT payload_enc FROM external_compliance_queue WHERE queue_id = %s", q))
    assert db.val("SELECT fn_outbox_payload(%s)", q) == "gizli yük"
    db.run("DELETE FROM outbox_payload_key WHERE queue_id = %s", q)
    assert db.val("SELECT fn_outbox_payload(%s)", q) != "gizli yük"
    assert db.val("SELECT payload_hash FROM external_compliance_queue WHERE queue_id = %s", q) == "a" * 64


@test("durum, deneme sayısı ve dış referans güncellenir")
def _(db):
    q = item(db)
    db.run("SELECT fn_outbox_result(%s, FALSE, NULL, 'yanıt yok')", q)
    db.run("SELECT fn_outbox_result(%s, TRUE, 'ZATCA-1')", q)
    r = db.row("SELECT status, attempts, external_ref FROM external_compliance_queue WHERE queue_id = %s", q)
    assert (r["status"], r["external_ref"]) == ("ACCEPTED", "ZATCA-1") and r["attempts"] >= 1, r


if __name__ == "__main__":
    main("DR-16")
