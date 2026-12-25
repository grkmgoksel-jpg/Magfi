"""FR-47 [M] Dönem kapanışı ve kilitleme

Tüzel kişilik başına muhasebe ve vergi dönemi açık/kapalıdır; kapalı döneme kayıt eklenemez; kapatma ve yeniden açma yetkili onayıyla yapılıp denetim izine yazılır.

Kullanım:  python tests/gereksinim/test_fr_47.py
"""
from ortak import gap, main, source, test
from app import access, auth  # noqa: E402


def entry(db, day):
    return ("INSERT INTO journal_entry (legal_entity_id, entry_date, entry_type) VALUES (%s, %s, 'TOPUP')", db.entity, day)


@test("kapalı döneme geriye dönük kayıt eklenemez (MG002), yeniden açılınca eklenir")
def _(db):
    p = db.period("2026-10-01", "2026-11-01")
    db.run("SELECT fn_close_period(%s, %s)", p, db.finance)
    db.fails("MG002", *entry(db, "2026-10-15"))
    db.run("SELECT fn_reopen_period(%s, %s, 'Eksik fatura işlenecek')", p, db.finance)
    r = db.row("SELECT status, reopen_reason FROM accounting_period WHERE accounting_period_id = %s", p)
    assert r == {"status": "OPEN", "reopen_reason": "Eksik fatura işlenecek"}, r
    db.run(*entry(db, "2026-10-15"))


@test("vergi dönemi ayrı türdür; kapalı vergi dönemine vergi satırı yazılamaz (MG002)")
def _(db):
    t = db.pay(db.campaign(db.advertiser(), 1000, "KZT"), db.community(db.owner("KZ"), "KZT", "KZ"), 1000)
    p = db.period("2026-10-01", "2026-11-01", "TAX")
    db.run("SELECT fn_close_period(%s, %s)", p, db.finance)
    db.fails("MG002", "INSERT INTO tax_line (transaction_occurred_at, transaction_id, legal_entity_id, jurisdiction_id, tax_rule_id, tax_type, tax_class, "
                      "tax_point_date, taxable_base, rate, tax_amount, currency_code, liable_party, reason_code) SELECT transaction_occurred_at, transaction_id, "
                      "legal_entity_id, jurisdiction_id, tax_rule_id, tax_type, tax_class, '2026-10-15', 1, rate, 1, currency_code, liable_party, reason_code "
                      "FROM tax_line WHERE transaction_id = %s LIMIT 1", t)


@test("kapatma ve açma denetim izine kimin yaptığıyla yazılır")
def _(db):
    p = db.period("2026-10-01", "2026-11-01")
    db.run("SELECT fn_close_period(%s, %s)", p, db.finance)
    db.run("SELECT fn_reopen_period(%s, %s, 'Eksik fatura işlenecek')", p, db.finance)
    who = [r["changed_by"] for r in db.rows("SELECT changed_by FROM audit_log WHERE table_name = 'accounting_period' AND record_id = %s::text "
                                            "AND action = 'UPDATE' ORDER BY audit_log_id", p)]
    assert who == [db.finance, db.finance], who


@test("dönem ekranında kapatma yalnız finansın yetkisidir")
def _():
    writers = {r for r in auth.ROLE_HOME if access.can(r, "/finans/donemler", write=True)}
    assert writers == {"FINANCE"}, writers


@gap("yeni dönemi açan ekran, fonksiyon ya da zamanlanmış iş yok; dönem tanımlanmazsa kilit de çalışmaz")
def _():
    assert "INSERT INTO accounting_period" in source("app/**/*.py", "db/migrations/*.sql"), "dönem yalnız demo verisinde açılıyor"


if __name__ == "__main__":
    main("FR-47")
