"""FR-16 [M] Kur kaynağı ataması

Her yargı alanı ve amaç (işlem, dönem sonu, beyan) için kaynak ve öncelik sırası veri olarak tanımlanır.

Kullanım:  python tests/gereksinim/test_fr_16.py
"""
from ortak import main, test


@test("her ülkede üç amaç için birinci kaynak kendi merkez bankasıdır")
def _(db):
    rows = db.rows("SELECT j.iso_country_code i, a.purpose, p.provider_code p FROM fx_source_assignment a JOIN jurisdiction j USING (jurisdiction_id) "
                   "JOIN fx_provider p USING (fx_provider_id) WHERE a.priority = 1")
    banks = {"TR": "TCMB", "BR": "BCB_PTAX", "RO": "BNR", "KZ": "NBK", "SA": "SAMA"}
    for iso, bank in banks.items():
        got = {r["purpose"]: r["p"] for r in rows if r["i"] == iso}
        assert got == dict.fromkeys(("TRANSACTION", "PERIOD_END", "TAX_REPORTING"), bank), (iso, got)


@test("aynı çiftin kuru ülkeye ve amaca göre farklı kaynaktan gelir")
def _(db):
    br, tr = db.country("BR"), db.country("TR")
    db.rate("USD", "BRL", "5.5", "BCB_PTAX")
    db.rate("USD", "BRL", "5.2", "ECB")
    pick = "SELECT rate FROM fn_fx_rate('USD', 'BRL', %s, %s)"
    assert float(db.val(pick, br, "TRANSACTION")) == 5.5 and float(db.val(pick, tr, "TRANSACTION")) == 5.2
    today = db.val("SELECT fn_entity_today(%s)", db.entity)
    ecb = db.val("SELECT fx_provider_id FROM fx_provider WHERE provider_code = 'ECB'")
    db.run("SELECT fn_fx_source_set(%s, 'TAX_REPORTING', 2, NULL, NULL, %s, %s)", br, today, db.finance)
    db.run("SELECT fn_fx_source_set(%s, 'TAX_REPORTING', 1, %s, 72, %s, %s)", br, ecb, today, db.finance)
    assert float(db.val(pick, br, "TAX_REPORTING")) == 5.2 and float(db.val(pick, br, "TRANSACTION")) == 5.5


@test("atamayı yalnız finans değiştirir (42501)")
def _(db):
    db.fails("42501", "SELECT fn_fx_source_set(%s, 'TRANSACTION', 1, 1, 72, current_date + 1, %s)", db.country("TR"), db.advertiser())


if __name__ == "__main__":
    main("FR-16")
