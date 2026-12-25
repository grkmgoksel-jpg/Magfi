"""FR-11 [M] Ters ibraz (chargeback)

Harcanmış yüklemeye ters ibrazda hakedişin kullanılabilir kısmı bloke edilir, çekilmiş kısmı borç yazılır ve gelecek hakedişten mahsup edilir; vergi ve fatura düzeltilir.

Kullanım:  python tests/gereksinim/test_fr_11.py
"""
from ortak import main, test


def spent(db, withdrawn=0):
    """100 USD yüklenir, tamamı harcanır (%20 komisyon → sahibe 80); sahip bir kısmını çeker."""
    adv, o = db.advertiser(), db.owner()
    c = db.campaign(adv, 100)
    m = db.community(o)
    txn = db.pay(c, m, 100)
    if withdrawn:
        db.complete(db.withdraw(o, withdrawn), o)
    t = db.val("SELECT topup_id FROM topup JOIN wallet USING (wallet_id) WHERE crm_account_id = %s", adv)
    cb = db.val("SELECT fn_topup_chargeback(%s, NULL, 'banka itirazı', %s)", t, db.finance)
    return adv, o, m, txn, cb


@test("çekilmemiş 30 USD bloke edilir, çekilmiş 50 USD borç yazılır, bakiye eksiye düşmez")
def _(db):
    _, o, _, _, _ = spent(db, withdrawn=50)
    available, held, debt = db.balance(o)
    assert (available, debt) == (0, 50) and held == 80, (available, held, debt)
    db.reconciled()


@test("kaybedilince borç sonraki hakedişten mahsup edilir")
def _(db):
    _, o, m, _, cb = spent(db, withdrawn=50)
    db.run("SELECT fn_chargeback_resolve(%s, FALSE, 'banka haklı', %s)", cb, db.finance)
    assert db.balance(o) == (0, 0, 50), db.balance(o)
    db.pay(db.campaign(db.advertiser(), 100), m, 100)
    assert db.balance(o) == (30, 0, 0), db.balance(o)
    db.reconciled()


@test("kaybedilince harcamanın komisyonu ters çevrilir, faturaya düzeltme belgesi kesilir")
def _(db):
    _, _, _, txn, cb = spent(db)
    db.run("SELECT fn_chargeback_resolve(%s, FALSE, 'banka haklı', %s)", cb, db.finance)
    assert db.account_sum(txn, "COMMISSION_INCOME") == 0
    n = db.row("SELECT c.* FROM credit_note c JOIN invoice_line l ON l.invoice_id = c.original_invoice_id WHERE l.transaction_id = %s", txn)
    assert n and n["reason"] == "CHARGEBACK" and n["net_amount"] == 20, n


@test("ters ibrazı yalnız finans işler (42501)")
def _(db):
    adv = db.advertiser()
    db.fails("42501", "SELECT fn_topup_chargeback(%s, NULL, 'x', %s)", db.topup(adv, 10), adv)


if __name__ == "__main__":
    main("FR-11")
