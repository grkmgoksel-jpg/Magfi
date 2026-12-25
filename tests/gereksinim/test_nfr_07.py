"""NFR-07 [M] Güvenlik ve yetkilendirme

Rol tabanlı erişim (altı rol, denetçi salt okunur) ve en az yetki; hassas alanlar beklemede ve iletimde şifrelidir.

Kullanım:  python tests/gereksinim/test_nfr_07.py
"""
from ortak import gap, IBAN, main, settings, source, test
from app import access, auth  # noqa: E402


@test("denetçi hiçbir sayfada yazamaz; reklamveren ve sahip finans sayfası açamaz")
def _():
    for p in access.PAGES:
        assert not access.can("AUDITOR", p.path, write=True), p.path
        if p.path.startswith(("/finans", "/yonetim")):
            assert not access.can("ADVERTISER", p.path) and not access.can("COMMUNITY_OWNER", p.path), p.path


@test("veritabanında denetçi ve rapor rolleri yalnız okur; uygulama kullanıcısı üstün yetkili değil")
def _(db):
    for role in ("magfi_auditor", "magfi_reporting"):
        bad = [r["t"] for r in db.rows("SELECT relname t FROM pg_class WHERE relnamespace = 'magfi'::regnamespace AND relkind IN ('r', 'p') "
                                       "AND has_table_privilege(%s, oid, 'INSERT, UPDATE, DELETE, TRUNCATE')", role)]
        assert not bad, (role, bad)
    r = db.row("SELECT rolsuper, rolcreatedb, rolcreaterole, rolbypassrls FROM pg_roles WHERE rolname = 'magfi_web'")
    assert not any(r.values()), r


@test("vergi no, banka hesabı, kimlik belgesi ve e-posta veritabanında şifrelidir")
def _(db):
    o = db.owner("RO", email=True)
    db.run("SELECT fn_tax_id_record(%s, 'RO14399840', 'VIES', 'VALID', NULL)", o)
    db.credit(o, 100)
    w = db.withdraw(o, 10)
    db.run("SELECT fn_kyc_upload(%s, 'IDENTITY', 'k.pdf', 'application/pdf', '%%PDF-1.4 gizli'::bytea)", o)
    for sql, plain, arg in (("SELECT tax_number_enc FROM crm_account WHERE crm_account_id = %s", b"14399840", o),
                            ("SELECT bank_account_enc FROM withdrawal WHERE withdrawal_id = %s", IBAN[4:].encode(), w),
                            ("SELECT content_enc FROM kyc_document WHERE crm_account_id = %s", b"gizli", o),
                            ("SELECT address_enc FROM contact_point WHERE crm_account_id = %s", b"@test.local", o)):
        v = bytes(db.val(sql, arg))
        assert len(v) > 20 and plain not in v, sql


@test("parola özetlenir, oturum anahtarının yalnız özeti saklanır")
def _(db):
    a = db.advertiser()
    h = db.val("SELECT secret_hash FROM auth_identity WHERE crm_account_id = %s AND provider = 'PASSWORD'", a)
    assert h.startswith("$2") and "demo1234" not in h, h[:4]
    i = db.val("SELECT auth_identity_id FROM auth_identity WHERE crm_account_id = %s", a)
    token = auth.create_session(db.conn.cursor(), a, i, "192.0.2.1")
    assert db.val("SELECT token_hash FROM auth_session WHERE crm_account_id = %s", a) not in ("", token)


@gap("uyum (COMPLIANCE) rolünün giriş sayfası ve ekran yetkisi yok")
def _():
    assert "COMPLIANCE" in auth.ROLE_HOME and any("COMPLIANCE" in p.read for p in access.PAGES), "rol yalnız veritabanında tanımlı"


@gap("veritabanı bağlantısında iletim şifrelemesi (sslmode) zorunlu tutulmuyor")
def _():
    assert "sslmode" in settings.app_dsn or "sslmode" in source("app/config.py"), "bağlantı adresinde sslmode yok"


if __name__ == "__main__":
    main("NFR-07")
