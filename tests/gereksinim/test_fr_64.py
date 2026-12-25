"""FR-64 [M] E-posta bildirimleri

Çekim kodu ve durumu, ters ibraz, eksik stopaj belgesi, dönem kapanışı ve hazır raporda e-posta gider; önce kaydedilir, en fazla 5 kez denenir, hatası asıl işlemi durdurmaz.

Kullanım:  python tests/gereksinim/test_fr_64.py
"""
from ortak import gap, main, test


@test("altı olayın şablonu tanımlı")
def _(db):
    have = {r["template_code"] for r in db.rows("SELECT template_code FROM notification_template")}
    assert {"OTP_WITHDRAWAL", "WITHDRAWAL_STATUS", "CHARGEBACK_NOTICE", "WHT_CERT_MISSING", "PERIOD_CLOSE_REMINDER", "EXPORT_READY"} <= have


@test("çekim olayı bildirimi e-posta kanalıyla kuyruğa yazar")
def _(db):
    o = db.owner(email=True)
    db.credit(o, 100)
    db.complete(db.withdraw(o, 40), o)
    n = db.row("SELECT * FROM notification WHERE crm_account_id = %s AND template_code = 'WITHDRAWAL_STATUS' ORDER BY notification_id DESC", o)
    assert n and (n["channel"], n["status"]) == ("EMAIL", "QUEUED"), n


@test("gönderilemeyen bildirim artan aralıkla 5 kez denenir, sonra elle incelemeye düşer")
def _(db):
    n = db.val("SELECT fn_notify(%s, 'EXPORT_READY', '{}'::jsonb, NULL, NULL)", db.owner(email=True))
    got = [db.val("SELECT fn_notification_result(%s, FALSE)", n) for _i in range(5)]
    assert got == ["QUEUED"] * 4 + ["MANUAL_REVIEW"], got


@test("adresi olmayan kullanıcıda asıl işlem durmaz")
def _(db):
    o = db.owner()
    assert db.val("SELECT fn_notify(%s, 'EXPORT_READY', '{}'::jsonb, NULL, NULL)", o) is None
    db.credit(o, 100)
    db.complete(db.withdraw(o, 40), o)
    assert db.balance(o) == (60, 0, 0)


@gap("Telegram bağlı kullanıcıya bu olaylarda e-posta gitmiyor, yalnız Telegram mesajı yazılıyor")
def _(db):
    o = db.owner(email=True)
    db.run("INSERT INTO contact_point (crm_account_id, channel, address_enc, address_hash, is_verified, verified_at) "
           "VALUES (%s, 'TELEGRAM', pgp_sym_encrypt('42', fn_data_key()), md5(random()::text) || md5(random()::text), TRUE, now())", o)
    db.run("SELECT fn_notify(%s, 'WITHDRAWAL_STATUS', '{}'::jsonb, NULL, NULL)", o)
    assert db.val("SELECT count(*) FROM notification WHERE crm_account_id = %s AND channel = 'EMAIL'", o) >= 1, "e-posta yazılmadı"


if __name__ == "__main__":
    main("FR-64")
