"""DR-08 [M] Commit anında denge kontrolü

Denge, transaction sonunda çalışan ertelenmiş kısıt tetikleyicisiyle (DEFERRABLE INITIALLY DEFERRED) doğrulanır; dengesiz transaction geri alınır.

Kullanım:  python tests/gereksinim/test_dr_08.py
"""
from ortak import main, test


def one_sided(db):
    e = db.val("INSERT INTO journal_entry (legal_entity_id, entry_date, entry_type) VALUES (%s, current_date, 'TOPUP') RETURNING journal_entry_id", db.entity)
    db.run("SELECT fn_line(%s, fn_sys_account('CASH', 'USD'), 'USD', 100, 0, now())", e)
    return e


@test("tetikleyici ertelenmiş bir constraint trigger'dır")
def _(db):
    r = db.row("SELECT tgdeferrable, tginitdeferred, tgconstraint <> 0 AS c FROM pg_trigger WHERE tgrelid = 'ledger_line'::regclass AND tgname = 'ledger_line_balanced'")
    assert r and all(r.values()), r


@test("tek taraflı kayıt transaction içinde kabul edilir, sonunda MG004 ile reddedilir")
def _(db):
    one_sided(db)
    db.fails("MG004", "SELECT 1")


@test("aynı transaction'da tamamlanan kayıt geçer; satırsız kayıt geçmez")
def _(db):
    e = one_sided(db)
    db.run("SELECT fn_line(%s, fn_sys_account('FEE_INCOME', 'USD'), 'USD', 0, 100, now())", e)
    db.run("SET CONSTRAINTS ALL IMMEDIATE")
    db.run("SET CONSTRAINTS ALL DEFERRED")
    db.fails("MG004", "INSERT INTO journal_entry (legal_entity_id, entry_date, entry_type) VALUES (%s, current_date, 'TOPUP')", db.entity)


@test("borç ve alacak farklı para birimindeyse dengesizdir")
def _(db):
    e = one_sided(db)
    db.run("SELECT fn_line(%s, fn_sys_account('FEE_INCOME', 'EUR'), 'EUR', 0, 100, now())", e)
    db.fails("MG004", "SELECT 1")


if __name__ == "__main__":
    main("DR-08")
