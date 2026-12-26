"""NFR-07 [M] Güvenlik ve yetkilendirme

Rol tabanlı erişim (altı rol, denetçi salt okunur) ve en az yetki; hassas alanlar beklemede ve iletimde şifrelidir.

Kullanım:  python tests/gereksinim/test_nfr_07.py
"""
import re

from ortak import IBAN, main, settings, source, test
from app import access, auth, config  # noqa: E402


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


@test("uyum (COMPLIANCE) rolü kimlik, şüpheli işlem ve veri koruma ekranlarını kullanır; finans kurallarını değiştiremez")
def _():
    home = auth.ROLE_HOME["COMPLIANCE"]
    assert access.can("COMPLIANCE", home) and "COMPLIANCE" in auth.ROLE_TR
    for path in ("/yonetim/kimlik", "/yonetim/supheli", "/yonetim/veri-koruma", "/yonetim/musteriler"):
        assert access.can("COMPLIANCE", path, write=True), path
    assert not any(access.can("COMPLIANCE", p.path, write=True) for p in access.PAGES if p.path.startswith("/finans"))


@test("iletimde şifreleme: uzak veritabanında TLS'siz bağlantı ve HTTPS'siz adresle üretim açılmaz")
def _():
    assert f"sslmode={settings.db_sslmode}" in settings.app_dsn and "sslmode=" in settings.admin_dsn
    assert (config.db_sslmode("", "db.ornek.com", False), config.db_sslmode("", "localhost", False)) == ("require", "prefer")
    s = config.Settings()
    s.dev_mode, s.db_host, s.db_sslmode, s.public_url = False, "db.ornek.com", "prefer", "http://magfi.ornek.com"
    try:
        s.check_production()
        raise AssertionError("şifresiz bağlantı kabul edildi")
    except RuntimeError as e:
        assert "DB_SSLMODE" in str(e) and "PUBLIC_URL" in str(e), e


@test("uygulamanın çağırdığı her fonksiyon ona açıktır; veri yazanı sahibinin yetkisiyle ve sabit search_path ile çalışır")
def _(db):
    """Yeni migration'larda unutulmasın diye: tablo yetkisi olmayan rolde bu fonksiyonlar ekranda 42501 verirdi."""
    rows = db.rows("SELECT proname n, prosrc s, prosecdef d, COALESCE(proconfig::text, '') c, has_function_privilege('magfi_web', oid, 'EXECUTE') x "
                   "FROM pg_proc WHERE pronamespace = 'magfi'::regnamespace")
    called = set(re.findall(r"\b(?:fn|sp)_[a-z0-9_]+", source("app/**/*.py")))
    writes = re.compile(r"\b(?:INSERT\s+INTO|DELETE\s+FROM|UPDATE\s+[a-z_]+(?:\s+[a-z]+)?\s+SET)\b")
    closed = [r["n"] for r in rows if r["n"] in called and not r["x"]]
    weak = [r["n"] for r in rows if r["n"] in called and writes.search(r["s"]) and not r["d"]]
    loose = [r["n"] for r in rows if r["d"] and "pg_temp" not in r["c"]]
    assert not closed and not weak and not loose, {"EXECUTE yok": closed, "SECURITY DEFINER değil": weak, "search_path'te pg_temp yok": loose}


@test("uygulama rolünün yazabildiği tek tablo denetim izidir (DR-15)")
def _(db):
    got = [r["t"] for r in db.rows("SELECT relname t FROM pg_class WHERE relnamespace = 'magfi'::regnamespace AND relkind IN ('r', 'p') "
                                   "AND (has_any_column_privilege('magfi_web', oid, 'INSERT, UPDATE') OR has_table_privilege('magfi_web', oid, 'DELETE, TRUNCATE'))")]
    assert got == ["audit_log"], got


@test("işlem sonunda çalışan (ertelenen) tetikleyiciler sahibinin yetkisiyle çalışır")
def _(db):
    """PostgreSQL 18'den önce bu tetikleyiciler COMMIT'i veren rolle çalışır; uygulama rolü yazamadığı için işlem 42501 ile geri alınırdı."""
    weak = db.rows("SELECT DISTINCT p.proname FROM pg_trigger t JOIN pg_proc p ON p.oid = t.tgfoid "
                   "WHERE t.tgdeferrable AND NOT t.tgisinternal AND p.pronamespace = 'magfi'::regnamespace AND NOT p.prosecdef")
    assert not weak, weak


if __name__ == "__main__":
    main("NFR-07")
