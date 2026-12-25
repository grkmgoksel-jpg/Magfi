"""FR-34 [M] CRM ve vergi profili

Vergisel statü, mukimlik, KYC durumu, komisyon segmenti ve risk bilgisi merkezi profilde, değişiklik tarihçesiyle tutulur.

Kullanım:  python tests/gereksinim/test_fr_34.py
"""
from ortak import key, main, test
from app import access  # noqa: E402
from app.routes import admin  # noqa: E402


@test("profil alanları tek tabloda")
def _(db):
    db.has("crm_account", "b2b_status", "tax_residence_country_id", "kyc_status", "segment", "risk_score", "residency_region")


@test("segment ve KYC değişikliği tarihçeye kimin yaptığıyla yazılır")
def _(db):
    o = db.owner()
    seg = f"VIP{key()}".upper()
    db.run("INSERT INTO commission_rule (segment, applies_to, rate, valid_period) VALUES (%s, 'COMMUNITY_OWNER', 0.1, daterange('2025-01-01', NULL))", seg)
    db.run("SELECT fn_account_set_segment(%s, %s, %s)", o, seg, db.finance)
    r = db.row("SELECT * FROM segment_history WHERE crm_account_id = %s ORDER BY segment_history_id DESC", o)
    assert (r["segment"], r["changed_by"]) == (seg, db.finance), r
    db.run("SELECT fn_kyc_set_status(%s, 'REJECTED', %s, 'belge okunmuyor', NULL)", o, db.admin)
    r = db.row("SELECT * FROM kyc_status_history WHERE crm_account_id = %s ORDER BY kyc_status_history_id DESC", o)
    assert (r["new_status"], r["changed_by"], r["reason"]) == ("REJECTED", db.admin, "belge okunmuyor"), r


@test("segmenti kişi kendisi değiştiremez (42501)")
def _(db):
    o = db.owner()
    db.fails("42501", "SELECT fn_account_set_segment(%s, 'STANDARD', %s)", o, o)


@test("segmenti ve vergi profilini gösteren müşteri ekranı finans, uyum ve yöneticiye açık; değişiklikler tek tarihçede")
def _(db):
    for role in ("PLATFORM_ADMIN", "FINANCE", "COMPLIANCE", "AUDITOR"):
        assert access.can(role, "/yonetim/musteriler"), role
    assert not access.can("AUDITOR", "/yonetim/musteriler", write=True) and not access.can("COMMUNITY_OWNER", "/yonetim/musteriler")
    assert {"/yonetim/musteriler/{acct}", "/yonetim/musteriler/{acct}/segment"} <= {r.path for r in admin.router.routes}
    o = db.owner("RO", "B2B")
    db.run("SELECT fn_kyc_set_status(%s, 'REJECTED', %s, 'belge okunmuyor', NULL)", o, db.admin)
    db.run("SELECT fn_tax_id_record(%s, 'RO14399840', 'VIES', 'VALID', 'ref')", o)
    db.run("SELECT fn_residency_save(%s, NULL, %s, '2026-01-01', '2026-12-31', '2026-01-05', 'RO-1', %s)", o, db.country("RO"), o)
    kinds = {r["kind"] for r in db.rows("SELECT kind FROM v_customer_history WHERE crm_account_id = %s", o)}
    assert kinds == {"SEGMENT", "KYC", "TAX_ID", "RESIDENCY"}, kinds


@test("risk puanı kurallardan hesaplanır, etken değişince güncellenir ve denetim izine girer")
def _(db):
    o = db.owner()
    db.run("UPDATE crm_account SET kyc_status = 'VERIFIED', created_at = now() - interval '1 year' WHERE crm_account_id = %s", o)
    score = lambda: int(db.val("SELECT risk_score FROM crm_account WHERE crm_account_id = %s", o))
    db.run("SELECT fn_risk_refresh(%s)", o)
    assert score() == 0
    db.run("INSERT INTO aml_case (rule_code, crm_account_id, details) VALUES ('MULTI_ACCOUNT_WITHDRAWAL', %s, '{}')", o)
    db.run("UPDATE crm_account SET kyc_status = 'REJECTED' WHERE crm_account_id = %s", o)
    db.run("SELECT fn_risk_refresh()")
    assert score() == 50, db.rows("SELECT * FROM fn_risk_factors(%s)", o)
    db.run("SELECT set_config('magfi.reason', 'Etken ağırlığı güncellendi', true)")
    db.fails("42501", "SELECT fn_risk_rule_set('AML_OPEN', 60, 60, %s)", db.finance)
    db.run("SELECT fn_risk_rule_set('AML_OPEN', 90, 90, %s)", db.staff("COMPLIANCE"))
    db.run("SELECT fn_risk_refresh(%s)", o)
    assert score() == 100
    assert db.val("SELECT count(*) FROM audit_log WHERE table_name = 'crm_account' AND record_id = %s::text", o) >= 2


if __name__ == "__main__":
    main("FR-34")
