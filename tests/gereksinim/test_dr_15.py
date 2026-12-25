"""DR-15 [M] Silinmez denetim izi tablosu

audit_log tablo, kayıt, eski/yeni değer, kullanıcı, zaman ve gerekçe tutar; uygulama rolü yalnız INSERT yapar; kişisel veri şifrelidir.

Kullanım:  python tests/gereksinim/test_dr_15.py
"""
from ortak import main, settings, test


@test("alanlar tam; uygulama rolü ekler ve okur, değiştiremez ve silemez")
def _(db):
    db.has("audit_log", "table_name", "record_id", "old_value_enc", "new_value_enc", "changed_by", "changed_at", "reason")
    got = {p: db.val("SELECT has_table_privilege('magfi_app', 'audit_log', %s)", p) for p in ("INSERT", "UPDATE", "DELETE", "TRUNCATE")}
    assert got == {"INSERT": True, "UPDATE": False, "DELETE": False, "TRUNCATE": False}, got


@test("eski ve yeni değer şifrelidir, anahtarsız okunamaz")
def _(db):
    db.run("UPDATE tax_rule SET rate = 0.123456 WHERE rule_code = 'KZ-QQS'")
    r = db.row("SELECT * FROM audit_log WHERE table_name = 'tax_rule' ORDER BY audit_log_id DESC LIMIT 1")
    assert b"0.123456" not in bytes(r["new_value_enc"])
    db.fails("39000", "SELECT pgp_sym_decrypt(new_value_enc, 'yanlis') FROM audit_log WHERE audit_log_id = %s", r["audit_log_id"])


@test("satırı bütünüyle günlüğe yazılan tablolarda kişisel veri sütunu yok")
def _(db):
    bad = db.rows("SELECT DISTINCT g.tgrelid::regclass::text t FROM pg_trigger g JOIN pg_proc p ON p.oid = g.tgfoid "
                  "WHERE p.proname = 'fn_audit_row' AND g.tgrelid::regclass::text IN (SELECT table_name FROM pii_column)")
    assert not bad, bad


@test("denetim anahtarı tanımlı değilse kritik değişiklik yapılamaz (MG012)")
def _(db):
    db.run("SELECT set_config('magfi.audit_key', '', false)")
    try:
        db.fails("MG012", "UPDATE tax_rule SET rate = 0.1 WHERE rule_code = 'KZ-QQS'")
    finally:
        db.run("SELECT set_config('magfi.audit_key', %s, false)", settings.audit_key)


if __name__ == "__main__":
    main("DR-15")
