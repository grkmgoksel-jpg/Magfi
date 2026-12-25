"""NFR-05 [M] Denetim izi

Oran, komisyon, kural, yetki ve düzeltme gibi kritik değişikliklerde kim, ne zaman, eski/yeni değer ve gerekçe silinemez denetim izine yazılır.

Kullanım:  python tests/gereksinim/test_nfr_05.py
"""
from ortak import key, main, test


@test("oran değişikliği eski ve yeni değeri, kişiyi, zamanı ve gerekçeyi taşır; değerler şifreli")
def _(db):
    db.run("SELECT set_config('magfi.actor_id', %s, true), set_config('magfi.reason', 'Resmî Gazete 32000', true)", str(db.finance))
    rule = db.val("SELECT tax_rule_id FROM tax_rule WHERE rule_code = 'KZ-QQS'")
    db.run("UPDATE tax_rule SET rate = 0.12 WHERE tax_rule_id = %s", rule)
    r = db.row("SELECT a.*, pgp_sym_decrypt(old_value_enc, current_setting('magfi.audit_key'))::jsonb o, pgp_sym_decrypt(new_value_enc, "
               "current_setting('magfi.audit_key'))::jsonb n FROM audit_log a WHERE table_name = 'tax_rule' AND record_id = %s::text "
               "ORDER BY audit_log_id DESC LIMIT 1", rule)
    assert (r["action"], r["changed_by"], r["reason"]) == ("UPDATE", db.finance, "Resmî Gazete 32000") and r["changed_at"], r
    assert (r["o"]["rate"], r["n"]["rate"]) == (0.16, 0.12), (r["o"], r["n"])


@test("oran, komisyon, limit, makas, bekleme, dönem ve yükümlülük tabloları izlenir")
def _(db):
    have = {r["t"] for r in db.rows("SELECT DISTINCT tgrelid::regclass::text t FROM pg_trigger g JOIN pg_proc p ON p.oid = g.tgfoid WHERE p.proname = 'fn_audit_row'")}
    need = {"tax_rule", "commission_rule", "limit_fee_rule", "fx_spread_rule", "payout_hold_rule", "accounting_period", "entity_jurisdiction_obligation",
            "retention_policy", "fx_source_assignment", "dtt_rate", "entity_selection_rule"}
    assert need <= have, need - have


@test("denetim izi silinemez ve değiştirilemez (MG005)")
def _(db):
    db.run("SELECT set_config('magfi.actor_id', %s, true)", str(db.finance))
    db.run("UPDATE tax_rule SET rate = 0.12 WHERE rule_code = 'KZ-QQS'")
    for sql in ("DELETE FROM audit_log", "UPDATE audit_log SET reason = 'x'", "TRUNCATE audit_log"):
        db.fails("MG005", sql)


@test("uygulama kuralı gerekçesiz değiştiremez (MG084); gerekçe denetim izine yazılır")
def _(db):
    sql = "SELECT fn_commission_rule_set('COMMUNITY_OWNER', %s, NULL, 0, NULL, 0.15, fn_entity_today(%s), %s)"
    db.run("SELECT set_config('magfi.require_reason', 'on', true)")   # uygulama kullanıcısında her zaman böyledir
    db.fails("MG084", sql, f"G{key()}".upper(), db.entity, db.finance)
    db.run("SELECT set_config('magfi.reason', 'Yeni sözleşme 2026/14', true)")
    r = db.val(sql, f"G{key()}".upper(), db.entity, db.finance)
    assert db.val("SELECT reason FROM audit_log WHERE table_name = 'commission_rule' AND record_id = %s::text", r) == "Yeni sözleşme 2026/14"


if __name__ == "__main__":
    main("NFR-05")
