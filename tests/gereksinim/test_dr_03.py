"""DR-03 [M] Tüzel kişilik tabloları

legal_entity (unvan, vergi no, ülke, fonksiyonel para birimi, geçerlilik tarihli vergi rejimi) ve entity_jurisdiction_obligation (yükümlülük bayrakları, geçerlilik).

Kullanım:  python tests/gereksinim/test_dr_03.py
"""
from ortak import main, test


@test("alanlar ve bağlantılar tam")
def _(db):
    db.has("legal_entity", "legal_name", "tax_number", "registration_country_id", "functional_currency")
    db.has("entity_jurisdiction_obligation", "tax_regime", "is_tax_agent", "is_withholding_agent", "needs_local_representative", "einvoice_required",
           "interest_policy", "valid_period")
    assert db.references("legal_entity", "currency") and db.references("entity_jurisdiction_obligation", "legal_entity")


@test("vergi rejimi geçerlilik tarihlidir: Brezilya'da presumido → real")
def _(db):
    j = db.country("BR")
    db.run("DELETE FROM entity_jurisdiction_obligation WHERE legal_entity_id = %s AND jurisdiction_id = %s", db.entity, j)
    for regime, start, end in (("LUCRO_PRESUMIDO", "2025-01-01", "2026-01-01"), ("LUCRO_REAL", "2026-01-01", None)):
        db.run("INSERT INTO entity_jurisdiction_obligation (legal_entity_id, jurisdiction_id, tax_regime, valid_period) VALUES (%s, %s, %s, daterange(%s, %s))",
               db.entity, j, regime, start, end)
    at = "SELECT fn_entity_regime(%s, %s, %s)"
    assert [db.val(at, db.entity, j, d) for d in ("2025-06-01", "2026-06-01")] == ["LUCRO_PRESUMIDO", "LUCRO_REAL"]
    db.fails("23P01", "INSERT INTO entity_jurisdiction_obligation (legal_entity_id, jurisdiction_id, valid_period) VALUES (%s, %s, daterange('2025-06-01', NULL))",
             db.entity, j)


if __name__ == "__main__":
    main("DR-03")
