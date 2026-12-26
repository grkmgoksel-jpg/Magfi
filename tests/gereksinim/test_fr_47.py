"""FR-47 [M] Dönem kapanışı ve kilitleme

Tüzel kişilik başına muhasebe ve vergi dönemi açık/kapalıdır; kapalı döneme kayıt eklenemez; kapatma ve yeniden açma yetkili onayıyla yapılıp denetim izine yazılır.

Kullanım:  python tests/gereksinim/test_fr_47.py
"""
import inspect

from ortak import main, test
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
    db.registered("KZ")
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


@test("dönemi finans açar; içinde bulunulan ve izleyen ayın dönemleri kendiliğinden açılır")
def _(db):
    from app.services import reminders
    db.run("DELETE FROM accounting_period WHERE legal_entity_id = %s", db.entity)
    sql = "SELECT fn_period_open(%s::bigint, %s::text, %s::date, %s::date, %s::bigint)"
    q = db.val(sql, db.entity, "TAX", "2031-01-01", "2031-03-31", db.finance)
    assert str(db.val("SELECT upper(period) FROM accounting_period WHERE accounting_period_id = %s", q)) == "2031-04-01"
    db.fails("MG083", sql, db.entity, "TAX", "2031-02-01", "2031-02-28", db.finance)
    db.fails("42501", sql, db.entity, "TAX", "2032-01-01", "2032-01-31", db.advertiser())
    db.fails("42501", "SELECT fn_close_period(%s, %s)", q, db.advertiser())
    db.run("SELECT fn_periods_ensure()")
    got = {(r["period_type"], r["d"]) for r in db.rows("SELECT period_type, lower(period) - date_trunc('month', fn_entity_today(%s))::date AS d "
           "FROM accounting_period WHERE legal_entity_id = %s AND accounting_period_id <> %s", db.entity, db.entity, q)}
    assert len(got) == 4 and {("ACCOUNTING", 0), ("TAX", 0)} <= got, got
    assert db.val("SELECT fn_periods_ensure()") == 0, "aynı dönem iki kez açıldı"
    assert "fn_periods_ensure" in inspect.getsource(reminders.run_now), "zamanlanmış iş yok"


@test("kapalı dönemdeki yevmiye kaydına dengeli iki satır da eklenemez (MG002)")
def _(db):
    p = db.period("2026-10-01", "2026-11-01")
    je = db.val("INSERT INTO journal_entry (legal_entity_id, entry_date, entry_type) VALUES (%s, '2026-10-05', 'TOPUP') "
                "RETURNING journal_entry_id", db.entity)
    a, b = (db.val("SELECT fn_sys_account(%s, 'TRY')", t) for t in ("CASH", "FEE_INCOME"))
    sql = "SELECT fn_line(%s, %s, 'TRY', %s, 0, '2026-10-05 12:00+03'), fn_line(%s, %s, 'TRY', 0, %s, '2026-10-05 12:00+03')"
    db.run(sql, je, a, 10, je, b, 10)
    db.run("SET CONSTRAINTS ALL IMMEDIATE")
    db.run("SELECT fn_close_period(%s, %s)", p, db.finance)
    db.fails("MG002", sql, je, a, 999, je, b, 999)
    assert db.val("SELECT count(*) FROM ledger_line WHERE journal_entry_id = %s", je) == 2


if __name__ == "__main__":
    main("FR-47")
