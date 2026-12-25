"""FR-39 [M] Aktör bazlı finansal raporlama

Reklamveren bütçesini, sahip kazanç/kesinti/çekimini, yönetici ve finans gelir, komisyon, kur farkı ve vergiyi görür; herkes yalnız yetkili olduğu veriyi görür.

Kullanım:  python tests/gereksinim/test_fr_39.py
"""
from ortak import main, test
from app import access  # noqa: E402


@test("her rol yalnız kendi raporunu açar")
def _():
    can = {role: {p for p in ("/reklamveren", "/topluluk", "/finans/raporlar") if access.can(role, p)}
           for role in ("ADVERTISER", "COMMUNITY_OWNER", "FINANCE", "PLATFORM_ADMIN", "AUDITOR")}
    staff = {"/finans/raporlar"}
    assert can == {"ADVERTISER": {"/reklamveren"}, "COMMUNITY_OWNER": {"/topluluk"}, "FINANCE": staff, "PLATFORM_ADMIN": staff, "AUDITOR": staff}, can


@test("platform raporları: gelir, komisyon, kur farkı ve vergi, yargı alanı ve dönem bazında")
def _(db):
    db.obligation("TR", is_withholding_agent=True)
    db.rate("USD", "TRY", 40)
    db.pay(db.campaign(db.advertiser(), 100), db.community(db.owner(status="B2C"), "TRY"), 100)
    for view, cols in {"v_tax_totals": ("period_month", "iso_country_code", "tax_type"), "v_commission_by_segment": ("period_month", "segment"),
                       "v_fx_result": ("period_month", "realized", "unrealized", "spread"), "v_periodic_tax": ("period_month", "legal_entity_id")}.items():
        db.has(view, *cols)
    assert db.val("SELECT sum(commission_income) FROM v_commission_by_segment WHERE currency_code = 'USD'") == 20
    assert db.val("SELECT count(*) FROM v_tax_totals WHERE iso_country_code = 'TR' AND tax_type = 'WHT'") == 1


@test("reklamverenin faturalar ekranı var; topluluk sahibine kapalıdır")
def _():
    assert access.can("ADVERTISER", "/reklamveren/faturalar") and not access.can("COMMUNITY_OWNER", "/reklamveren/faturalar")


if __name__ == "__main__":
    main("FR-39")
