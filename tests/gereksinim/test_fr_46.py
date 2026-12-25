"""FR-46 [M] Süre sonunda anonimleştirme

Süre dolunca kişisel veri anonimleşir, finansal tutar kalır; erken silme talebinde finansal kayıt gerekçeyle korunur; anahtar silinerek yük okunamaz olur.

Kullanım:  python tests/gereksinim/test_fr_46.py
"""
from ortak import main, test


@test("süresi dolan hesap kendiliğinden anonimleşir, süresi dolmayan kalır; denetim izine yazılır")
def _(db):
    db.run("UPDATE retention_policy SET valid_period = daterange('2000-01-01', upper(valid_period))")
    old, young = db.owner(email=True), db.owner(email=True)
    db.run("UPDATE crm_account SET created_at = now() - interval '13 years' WHERE crm_account_id = %s", old)
    db.run("SELECT fn_retention_expire()")
    at = "SELECT anonymized_at FROM crm_account WHERE crm_account_id = %s"
    assert db.val(at, old) and not db.val(at, young)
    assert db.val("SELECT bool_and(address_enc = '') FROM contact_point WHERE crm_account_id = %s", old), "iletişim adresi duruyor"
    assert db.val("SELECT count(*) FROM audit_log WHERE record_id = %s::text AND reason LIKE 'FR-46%%'", old) >= 1


@test("erken silme talebi: kişisel veri gider, finansal kayıt ve gerekçe kalır")
def _(db):
    o = db.owner(email=True)
    db.pay(db.campaign(db.advertiser(), 100), db.community(o), 100)
    db.complete(db.withdraw(o, 80), o)
    ledger = db.val("SELECT count(*) FROM ledger_line")
    r = db.val("SELECT fn_dsr_create(%s, 'ERASURE')", o)
    db.run("SELECT fn_dsr_review(%s, 'APPROVE', 'Silme uygun', %s)", r, db.admin)
    db.run("SELECT fn_dsr_anonymize(%s, %s)", r, db.admin)
    d = db.row("SELECT * FROM data_subject_request WHERE data_subject_request_id = %s", r)
    assert d["status"] == "PARTIALLY_COMPLETED" and d["retention_reason"], d
    a = db.row("SELECT * FROM crm_account WHERE crm_account_id = %s", o)
    assert a["anonymized_at"] and not a["full_name_enc"] and not a["tax_number_enc"], a
    assert db.val("SELECT count(*) FROM ledger_line") == ledger


@test("bakiyesi olan hesap anonimleştirilmez (MG043)")
def _(db):
    o = db.owner()
    db.credit(o, 10)
    r = db.val("SELECT fn_dsr_create(%s, 'ERASURE')", o)
    db.run("SELECT fn_dsr_review(%s, 'APPROVE', 'Silme uygun', %s)", r, db.admin)
    db.fails("MG043", "SELECT fn_dsr_anonymize(%s, %s)", r, db.admin)


@test("anahtarı silinen kuyruk yükü okunamaz (crypto-shredding)")
def _(db):
    q = db.val("INSERT INTO external_compliance_queue (target_system, reference_type, reference_id, payload_hash, payload_enc, residency_region) "
               "VALUES ('NFSE', 'TEST', 1, repeat('a', 64), pgp_sym_encrypt('gizli yük', fn_data_key()), 'BR') RETURNING queue_id")
    assert db.val("SELECT fn_outbox_payload(%s)", q) == "gizli yük"
    db.run("DELETE FROM outbox_payload_key WHERE queue_id = %s", q)
    assert db.val("SELECT fn_outbox_payload(%s)", q) != "gizli yük"


if __name__ == "__main__":
    main("FR-46")
