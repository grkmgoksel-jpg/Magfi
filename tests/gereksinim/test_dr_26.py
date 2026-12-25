"""DR-26 [M] Dönem tablosu

accounting_period tüzel kişilik, dönem türü, başlangıç/bitiş, durum, kapatan ve zamanı tutar; kapalı döneme kayıt tetikleyiciyle engellenir.

Kullanım:  python tests/gereksinim/test_dr_26.py
"""
from ortak import main, test


@test("alanlar tam; aynı türde çakışan dönem reddedilir, muhasebe ve vergi dönemi yan yana olur")
def _(db):
    db.has("accounting_period", "legal_entity_id", "period_type", "period", "status", "closed_by", "closed_at")
    db.period("2026-10-01", "2026-11-01")
    db.period("2026-10-01", "2026-11-01", "TAX")
    db.fails("23P01", "INSERT INTO accounting_period (legal_entity_id, period_type, period) VALUES (%s, 'ACCOUNTING', daterange('2026-10-15', '2026-11-15'))", db.entity)


@test("kapatan kişi ve zaman olmadan CLOSED yazılamaz (23514)")
def _(db):
    p = db.period("2026-10-01", "2026-11-01")
    db.fails("23514", "UPDATE accounting_period SET status = 'CLOSED' WHERE accounting_period_id = %s", p)
    db.run("SELECT fn_close_period(%s, %s)", p, db.finance)
    r = db.row("SELECT * FROM accounting_period WHERE accounting_period_id = %s", p)
    assert (r["status"], r["closed_by"]) == ("CLOSED", db.finance) and r["closed_at"], r


@test("engel iki tabloda da tetikleyicidir")
def _(db):
    have = {r["t"] for r in db.rows("SELECT tgrelid::regclass::text t FROM pg_trigger g JOIN pg_proc p ON p.oid = g.tgfoid WHERE p.proname = 'fn_check_period_open'")}
    assert {"journal_entry", "tax_line"} <= have, have


if __name__ == "__main__":
    main("DR-26")
