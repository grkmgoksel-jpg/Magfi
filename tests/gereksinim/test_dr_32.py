"""DR-32 [M] İletişim, bildirim ve kod tabloları

contact_point, notification ve one_time_code; adres şifreli, bildirim durumu ve denemesi, kod özeti ve süresi.

Kullanım:  python tests/gereksinim/test_dr_32.py
"""
from ortak import main, test


@test("alanlar ve bağlantılar tam")
def _(db):
    db.has("contact_point", "crm_account_id", "channel", "address_enc", "address_hash", "is_verified")
    db.has("notification", "contact_point_id", "channel", "template_code", "status", "attempts", "next_attempt_at")
    db.has("one_time_code", "crm_account_id", "purpose", "code_hash", "expires_at", "attempts", "max_attempts")
    assert db.references("notification", "contact_point") and db.references("one_time_code", "crm_account")


@test("adres şifreli saklanır; gönderilme zamanı olmayan SENT ve hakkı aşan deneme reddedilir")
def _(db):
    o = db.owner(email=True)
    cp = db.row("SELECT * FROM contact_point WHERE crm_account_id = %s", o)
    assert b"@test.local" not in bytes(cp["address_enc"]) and len(cp["address_hash"]) == 64
    n = db.val("SELECT fn_notify(%s, 'WELCOME', '{}'::jsonb, NULL, NULL)", o)
    db.fails("23514", "UPDATE notification SET status = 'SENT', sent_at = NULL WHERE notification_id = %s", n)
    db.val("SELECT fn_issue_otp(%s, 'CONTACT_VERIFY', NULL, NULL, %s)", o, cp["contact_point_id"])
    db.fails("23514", "UPDATE one_time_code SET attempts = max_attempts + 1 WHERE crm_account_id = %s", o)


if __name__ == "__main__":
    main("DR-32")
