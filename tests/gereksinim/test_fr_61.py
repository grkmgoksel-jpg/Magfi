"""FR-61 [M] Veri sahibi hakları, rıza ve ihlal bildirimi

Rıza ve aydınlatma sürümü tarihle saklanır; erişim, düzeltme, taşınabilirlik ve silme talepleri süreyle izlenir; ihlalde olay kaydı ve bildirim süresi tutulur.

Kullanım:  python tests/gereksinim/test_fr_61.py
"""
from ortak import gap, key, main, ROOT, test


CREATE = "SELECT fn_dsr_create(%s, %s, %s, %s, %s)"


@test("kayıtta aydınlatma metni sürümü ve kabul tarihi saklanır")
def _(db):
    a = db.val("SELECT fn_register_user('ADVERTISER', %s, 'demo1234', 'Rıza testi', 'TR', 'B2B', NULL)", key())
    r = db.row("SELECT * FROM consent_record WHERE crm_account_id = %s AND consent_type = 'PRIVACY_NOTICE'", a)
    assert r and r["text_version"] and r["accepted_at"], r


@test("dört talep türü son tarihiyle açılır; erişim talebi şifreli dökümle tamamlanır")
def _(db):
    o = db.owner()
    for kind, field, value in (("ACCESS", None, None), ("PORTABILITY", None, None), ("RECTIFICATION", "NAME", "Yeni Ad"), ("ERASURE", None, None)):
        r = db.val(CREATE, o, kind, None, field, value)
        d = db.row("SELECT * FROM data_subject_request WHERE data_subject_request_id = %s", r)
        assert d["status"] == "RECEIVED" and d["due_at"] > d["received_at"] and d["legal_basis"] == "KVKK", d
    r = db.val("SELECT min(data_subject_request_id) FROM data_subject_request WHERE crm_account_id = %s", o)
    assert db.val("SELECT fn_dsr_review(%s, 'APPROVE', 'Kimlik doğrulandı', %s)", r, db.admin) == "COMPLETED"
    out = db.val("SELECT fn_dsr_export_get(%s, %s)", r, o)
    assert {"account", "wallets", "transactions", "consents"} <= set(out), out.keys()


@test("düzeltme talebi onaylanınca profil değişir; süresi geçen talep kuyrukta görünür")
def _(db):
    o = db.owner()
    r = db.val(CREATE, o, "RECTIFICATION", None, "NAME", "Yeni Ad")
    db.run("UPDATE data_subject_request SET received_at = now() - interval '60 days', due_at = now() - interval '30 days' WHERE data_subject_request_id = %s", r)
    assert db.val("SELECT is_overdue FROM v_dsr_queue WHERE data_subject_request_id = %s", r)
    db.run("SELECT fn_dsr_review(%s, 'APPROVE', 'Belge görüldü', %s)", r, db.admin)
    assert db.val("SELECT pgp_sym_decrypt(fn_pii(full_name_enc), fn_data_key()) FROM crm_account WHERE crm_account_id = %s", o) == "Yeni Ad"


@test("ihlal: 72 saatlik bildirim süresi ülkeden gelir, zamanında bildirildiği izlenir")
def _(db):
    b = db.val("SELECT fn_breach_open(%s, now() - interval '1 hour', 'Yedek dosyası sızdı', 12, %s)", db.country("TR"), db.admin)
    r = db.row("SELECT * FROM v_breach_status WHERE data_breach_incident_id = %s", b)
    assert (r["notification_deadline"] - r["detected_at"]).total_seconds() == 72 * 3600 and not r["is_overdue"], r
    assert db.val("SELECT fn_breach_notified(%s, 'KVKK-2026-1', %s)", b, db.admin)
    assert db.val("SELECT notified_in_time FROM v_breach_status WHERE data_breach_incident_id = %s", b)


@gap("kayıt sayfasında kabul edilen aydınlatma metninin kendisi yok")
def _():
    names = [p.name.lower() for p in ROOT.glob("app/templates/*.html")]
    assert any(w in n for n in names for w in ("aydinlatma", "gizlilik", "privacy", "kvkk")), "metin sayfası yok"


if __name__ == "__main__":
    main("FR-61")
