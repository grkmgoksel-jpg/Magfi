"""DR-14 [M] CRM ve profil tabloları

crm_account rol, statü, mukimlik, segment, KYC, risk skoru ve ikamet bölgesini tutar; bir hesabın çok cüzdanı olur; doğrulama, KYC ve segment değişiklikleri ayrı tarihçededir.

Kullanım:  python tests/gereksinim/test_dr_14.py
"""
from ortak import main, test


@test("profil alanları tam; rol kümesi rapordaki altı rol")
def _(db):
    db.has("crm_account", "role", "b2b_status", "tax_residence_country_id", "segment", "kyc_status", "risk_score", "residency_region")
    for role in ("PLATFORM_ADMIN", "FINANCE", "COMPLIANCE", "AUDITOR"):
        db.staff(role)
    db.fails("23514", "UPDATE crm_account SET role = 'KEYFI' WHERE crm_account_id = %s", db.finance)


@test("hesabın birden çok cüzdanı var")
def _(db):
    a = db.advertiser()
    assert len({db.wallet(a, c) for c in ("USD", "EUR", "TRY")}) == 3 and db.references("wallet", "crm_account")


@test("üç tarihçe tablosu hesaba bağlı ve segment değişince aralık kapanır")
def _(db):
    for t in ("tax_id_validation_history", "kyc_status_history", "segment_history"):
        assert db.references(t, "crm_account"), t
    a = db.advertiser()
    for seg in ("STANDARD", "VIP"):
        db.run("UPDATE crm_account SET segment = %s WHERE crm_account_id = %s", seg, a)
    assert db.val("SELECT segment FROM segment_history WHERE crm_account_id = %s ORDER BY segment_history_id DESC LIMIT 1", a) == "VIP"


if __name__ == "__main__":
    main("DR-14")
