"""FR-44 [M] Saklama politikası

Süre yargı alanı ve kayıt türüne göre veridir; birden çok yargı alanında en uzunu uygulanır; KYC/AML ayrı türdür.

Kullanım:  python tests/gereksinim/test_fr_44.py
"""
from ortak import main, test


UNTIL = "SELECT fn_retention_until(%s, %s, %s)"


@test("ülke ve tür bazında süre: TR finansal 10 yıl izleyen yıl başından, BR 5 yıl, KYC olay tarihinden")
def _(db):
    assert db.val(UNTIL, db.country("TR"), "FINANCIAL", "2026-12-10").isoformat() == "2037-01-01"
    assert db.val(UNTIL, db.country("BR"), "FINANCIAL", "2026-12-10").isoformat() == "2032-01-01"
    assert db.val(UNTIL, db.country("TR"), "KYC", "2026-12-10").isoformat() == "2034-12-10"


@test("beş ülkede finansal, fatura, KYC ve AML türleri ayrı ayrı tanımlı")
def _(db):
    for iso in ("TR", "BR", "RO", "KZ", "SA"):
        got = {r["record_type"] for r in db.rows("SELECT record_type FROM retention_policy WHERE jurisdiction_id = %s", db.country(iso))}
        assert {"FINANCIAL", "INVOICE", "KYC", "AML"} <= got, (iso, got)


@test("v2.1 süreleri: SA finansal ve fatura 6 yıl (KYC/AML 10 yıl kalır), SA sermaye varlığı 15 yıl, RO mali tablo 10 yıl")
def _(db):
    sa, ro = db.country("SA"), db.country("RO")
    for kind, until in (("FINANCIAL", "2033-01-01"), ("INVOICE", "2033-01-01"), ("CAPITAL_ASSET", "2042-01-01"), ("KYC", "2036-12-10"), ("AML", "2036-12-10")):
        assert db.val(UNTIL, sa, kind, "2026-12-10").isoformat() == until, kind
    assert db.val(UNTIL, ro, "FINANCIAL", "2026-12-10").isoformat() == "2032-07-01"
    assert db.val(UNTIL, ro, "FINANCIAL_STATEMENT", "2026-12-10").isoformat() == "2037-07-01"


@test("S16: Romanyalı sahibe Türkiye'den ödeme → en uzun süre (TR 10 yıl)")
def _(db):
    o = db.owner("RO")
    db.pay(db.campaign(db.advertiser(), 100, "RON"), db.community(o, "RON", "RO"), 100)
    day = db.val("SELECT max(occurred_at)::date FROM financial_transaction WHERE community_owner_id = %s", o)
    tr, ro = (db.val(UNTIL, db.country(i), "FINANCIAL", day) for i in ("TR", "RO"))
    assert ro < tr == db.val("SELECT fn_account_retention_until(%s, 'FINANCIAL')", o), (ro, tr)


@test("süre veriyle değişir")
def _(db):
    db.run("UPDATE retention_policy SET retention_years = 12 WHERE jurisdiction_id = %s AND record_type = 'FINANCIAL'", db.country("BR"))
    assert db.val(UNTIL, db.country("BR"), "FINANCIAL", "2026-12-10").isoformat() == "2039-01-01"


if __name__ == "__main__":
    main("FR-44")
