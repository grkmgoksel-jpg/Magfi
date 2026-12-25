"""DR-30 [M] Gizlilik kayıt tabloları

consent_record, data_subject_request ve data_breach_incident; sürüm/tarih, talep türü/süre/durum, olay/bildirim süresi/durum.

Kullanım:  python tests/gereksinim/test_dr_30.py
"""
from ortak import main, test


@test("üç tablo alanlarıyla var")
def _(db):
    db.has("consent_record", "crm_account_id", "consent_type", "text_version", "accepted_at", "withdrawn_at")
    db.has("data_subject_request", "crm_account_id", "request_type", "received_at", "due_at", "status")
    db.has("data_breach_incident", "detected_at", "description", "notification_deadline", "status")


@test("geçersiz tarih ve tür reddedilir")
def _(db):
    a = db.advertiser()
    db.fails("23514", "INSERT INTO consent_record (crm_account_id, consent_type, text_version, accepted_at, withdrawn_at) "
                      "VALUES (%s, 'MARKETING', 'v1', now(), now() - interval '1 day')", a)
    db.fails("23514", "INSERT INTO data_subject_request (crm_account_id, request_type, legal_basis, received_at, due_at) "
                      "VALUES (%s, 'KEYFI', 'KVKK', now(), now() + interval '30 days')", a)
    db.fails("23514", "INSERT INTO data_breach_incident (detected_at, description, jurisdiction_id, notification_deadline, reported_by) "
                      "VALUES (now(), 'Sızıntı denemesi', %s, now() - interval '1 hour', %s)", db.country("TR"), db.admin)


if __name__ == "__main__":
    main("DR-30")
