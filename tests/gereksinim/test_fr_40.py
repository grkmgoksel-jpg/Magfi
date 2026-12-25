"""FR-40 [S] Tanımlı analitik sorgular

En az beş sorgu: vergi toplamları, segment komisyonu, kur kaynağı hacmi ve yedek kur, emanet yaşlandırması, bekleyen dış bildirimler.

Kullanım:  python tests/gereksinim/test_fr_40.py
"""
from ortak import gap, main, test


@test("beş sorgu tanımlı ve rapordaki boyutları taşıyor")
def _(db):
    for view, cols in {"v_tax_totals": ("period_month", "iso_country_code", "tax_type", "tax_amount"),
                       "v_commission_by_segment": ("segment", "commission_income"),
                       "v_fx_conversion_volume": ("provider_code", "is_fallback", "volume"),
                       "v_escrow_aging": ("age_bucket", "escrow_balance"),
                       "v_pending_outbox": ("target_system", "status", "items", "oldest")}.items():
        db.has(view, *cols)
        db.rows(f"SELECT * FROM {view}")


@test("elle hesaplanan sonuç: 300 USD harcama → komisyon 60, stopaj 36, emanette 700")
def _(db):
    db.obligation("TR", is_withholding_agent=True)
    o = db.owner(status="B2C")
    before = db.val("SELECT COALESCE(sum(escrow_balance), 0) FROM v_escrow_aging WHERE currency_code = 'USD'")
    db.pay(db.campaign(db.advertiser(), 1000), db.community(o), 300)
    assert db.val("SELECT sum(commission_income) FROM v_commission_by_segment WHERE currency_code = 'USD'") == 60
    assert db.val("SELECT sum(tax_amount) FROM v_tax_totals WHERE tax_type = 'WHT' AND currency_code = 'USD' AND legal_entity_id = %s", db.entity) == 36
    assert db.val("SELECT sum(escrow_balance) FROM v_escrow_aging WHERE currency_code = 'USD'") - before == 700


@gap("segment raporu, sahibin segmentine göre alınan komisyonu reklamverenin segmentine yazıyor")
def _(db):
    o = db.owner()
    seg = db.val("SELECT segment FROM crm_account WHERE crm_account_id = %s", o)
    db.pay(db.campaign(db.advertiser(), 100), db.community(o), 100)
    assert db.val("SELECT sum(commission_income) FROM v_commission_by_segment WHERE segment = %s", seg) == 20, "kuralın segmenti raporda yok"


if __name__ == "__main__":
    main("FR-40")
