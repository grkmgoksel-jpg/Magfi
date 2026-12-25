"""DR-04 [M] Kur tabloları

fx_provider, fx_source_assignment (yargı alanı, amaç, sağlayıcı, öncelik) ve fx_rate (kaynak, hedef, oran, tür, geçerlilik, sağlayıcı, yedek bayrağı).

Kullanım:  python tests/gereksinim/test_dr_04.py
"""
from ortak import main, test


@test("alanlar tam ve sağlayıcıya bağlı")
def _(db):
    db.has("fx_source_assignment", "jurisdiction_id", "purpose", "fx_provider_id", "priority")
    db.has("fx_rate", "base_currency", "quote_currency", "rate", "rate_type", "valid_from", "fx_provider_id", "is_fallback")
    assert db.references("fx_rate", "fx_provider") and db.references("fx_source_assignment", "fx_provider")


@test("beş merkez bankası sağlayıcı olarak tanımlı")
def _(db):
    assert {"TCMB", "BCB_PTAX", "BNR", "NBK", "SAMA", "ECB"} <= {r["provider_code"] for r in db.rows("SELECT provider_code FROM fx_provider")}


@test("aynı kaynak ve anda aynı çiftin kuru iki kez yazılamaz; aynı önceliğe iki kaynak atanamaz")
def _(db):
    r = db.rate("USD", "TRY", 40)
    db.fails("23505", "INSERT INTO fx_rate (base_currency, quote_currency, rate, rate_type, fx_provider_id, valid_from) "
                      "SELECT base_currency, quote_currency, 41, rate_type, fx_provider_id, valid_from FROM fx_rate WHERE fx_rate_id = %s", r)
    db.fails("23P01", "INSERT INTO fx_source_assignment (jurisdiction_id, purpose, fx_provider_id, priority, valid_period) "
                      "SELECT jurisdiction_id, purpose, fx_provider_id, priority, valid_period FROM fx_source_assignment LIMIT 1")


if __name__ == "__main__":
    main("DR-04")
