"""DR-19 [M] Saklama politikası tablosu

retention_policy yargı alanı, kayıt türü, süre (yıl) ve sürenin başlangıç kuralını tutar.

Kullanım:  python tests/gereksinim/test_dr_19.py
"""
from ortak import main, test


@test("alanlar tam; aynı ülke ve türde çakışan kural reddedilir (23P01)")
def _(db):
    db.has("retention_policy", "jurisdiction_id", "record_type", "retention_years", "start_rule", "valid_period")
    db.fails("23P01", "INSERT INTO retention_policy (jurisdiction_id, record_type, retention_years, start_rule, legal_basis, valid_period) "
                      "SELECT jurisdiction_id, record_type, 1, start_rule, 'kopya', valid_period FROM retention_policy LIMIT 1")


@test("başlangıç kuralı sonucu değiştirir: izleyen takvim yılı başı ya da olay günü")
def _(db):
    j = db.country("TR")
    until = "SELECT fn_retention_until(%s, 'FINANCIAL', '2026-03-15')"
    got = []
    for rule in ("NEXT_CALENDAR_YEAR", "EVENT_DATE"):
        db.run("UPDATE retention_policy SET start_rule = %s, retention_years = 10 WHERE jurisdiction_id = %s AND record_type = 'FINANCIAL'", rule, j)
        got.append(db.val(until, j).isoformat())
    assert got == ["2037-01-01", "2036-03-15"], got


if __name__ == "__main__":
    main("DR-19")
