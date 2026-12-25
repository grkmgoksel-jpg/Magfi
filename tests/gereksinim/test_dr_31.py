"""DR-31 [M] Kimlik ve oturum tabloları

auth_identity (sağlayıcı, sağlayıcıdaki kimlik, bağlanma) ve auth_session (oturum özeti, süre, iptal).

Kullanım:  python tests/gereksinim/test_dr_31.py
"""
from ortak import key, main, test


@test("alanlar ve bağlantılar tam")
def _(db):
    db.has("auth_identity", "crm_account_id", "provider", "provider_user_id", "linked_at")
    db.has("auth_session", "crm_account_id", "auth_identity_id", "token_hash", "expires_at", "revoked_at")
    assert db.references("auth_identity", "crm_account") and db.references("auth_session", "auth_identity")


@test("aynı sağlayıcı kimliği iki hesapta olamaz; parola özetsiz ve geçmiş süreli oturum yazılamaz")
def _(db):
    a, b, tg = db.advertiser(), db.advertiser(), key()
    sql = "INSERT INTO auth_identity (crm_account_id, provider, provider_user_id) VALUES (%s, %s, %s) RETURNING auth_identity_id"
    i = db.val(sql, a, "TELEGRAM", tg)
    db.fails("23505", sql, b, "TELEGRAM", tg)
    db.fails("23514", sql, b, "PASSWORD", key())
    db.fails("23514", "INSERT INTO auth_session (crm_account_id, auth_identity_id, token_hash, expires_at) VALUES (%s, %s, repeat('a', 64), now() - interval '1 hour')", a, i)


if __name__ == "__main__":
    main("DR-31")
