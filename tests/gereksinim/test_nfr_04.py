"""NFR-04 [M] Değiştirilemezlik

Defter ve vergi satırları yalnız eklenebilir; uygulama rolünün UPDATE ve DELETE yetkisi yoktur; düzeltme ters kayıtla yapılır.

Kullanım:  python tests/gereksinim/test_nfr_04.py
"""
import re

from ortak import main, source, test


TABLES = ("ledger_line", "journal_entry", "tax_line", "fx_ledger", "audit_log", "state_history")


@test("uygulama rolünün bu tablolarda UPDATE, DELETE ve TRUNCATE yetkisi yok")
def _(db):
    for role in ("magfi_app", "magfi_web"):
        bad = [(t, p) for t in TABLES for p in ("UPDATE", "DELETE", "TRUNCATE") if db.val("SELECT has_table_privilege(%s, %s, %s)", role, t, p)]
        assert not bad, (role, bad)


@test("yönetici bağlantısında da tetikleyici engeller (MG005)")
def _(db):
    db.obligation("TR", is_withholding_agent=True)
    db.pay(db.campaign(db.advertiser(), 100), db.community(db.owner(status="B2C")), 100)
    db.run("SET CONSTRAINTS ALL IMMEDIATE")   # bekleyen denge denetimi varken TRUNCATE başka hatayla durur
    for t in ("ledger_line", "journal_entry", "tax_line"):
        db.fails("MG005", f"DELETE FROM {t}")
        db.fails("MG005", f"TRUNCATE {t} CASCADE")
    db.fails("MG005", "UPDATE ledger_line SET credit = credit")
    db.fails("MG005", "UPDATE tax_line SET rate = rate")


@test("düzeltme orijinale bağlı ters kayıttır ve bir kez yapılır")
def _(db):
    adv = db.advertiser()
    w = db.credit(adv, 100)
    e = db.val("SELECT max(journal_entry_id) FROM journal_entry")
    r = db.row("CALL sp_reverse_journal_entry(%s, %s, 'Hatalı kayıt', NULL)", e, db.finance)["p_reversal_id"]
    assert db.val("SELECT reverses_entry_id FROM journal_entry WHERE journal_entry_id = %s", r) == e
    both = db.rows("SELECT account_id, sum(debit) d, sum(credit) k FROM ledger_line WHERE journal_entry_id IN (%s, %s) GROUP BY 1", e, r)
    assert all(x["d"] == x["k"] for x in both), both
    assert db.val("SELECT available_balance FROM wallet WHERE wallet_id = %s", w) == 0
    db.fails("MG024", "CALL sp_reverse_journal_entry(%s, %s, 'İkinci kez', NULL)", e, db.finance)


@test("uygulama tablolara doğrudan yazmaz, yalnız veritabanı fonksiyonlarını çağırır (v3.0 §3.2)")
def _():
    found = re.findall(r"\b(?:INSERT INTO|DELETE FROM|UPDATE\s+(?:magfi\.)?[a-z_]+\s+SET|COPY\s+[a-z_]+\s*\()", source("app/**/*.py"))
    assert not found, found


if __name__ == "__main__":
    main("NFR-04")
