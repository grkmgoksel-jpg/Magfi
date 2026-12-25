"""FR-02 [M] Çok para birimli cüzdan

Her para birimi için ayrı cüzdan; bakiye kullanılabilir, bloke ve borç bileşenlerine ayrılır, kullanılabilir bakiye eksiye düşemez.

Kullanım:  python tests/gereksinim/test_fr_02.py
"""
from ortak import main, test


@test("her para birimi için ayrı cüzdan açılır, aynı para biriminde ikincisi açılmaz")
def _(db):
    adv = db.advertiser()
    ids = {db.wallet(adv, c) for c in ("USD", "EUR", "TRY")}
    assert len(ids) == 3 and db.wallet(adv, "EUR") in ids
    db.fails("23505", "INSERT INTO wallet (crm_account_id, currency_code, available_account_id, held_account_id, receivable_account_id, "
                      "residency_region) SELECT crm_account_id, currency_code, available_account_id, held_account_id, "
                      "receivable_account_id, residency_region FROM wallet WHERE wallet_id = %s", db.wallet(adv, "EUR"))


@test("üç bileşenin ayrı bakiyesi ve ayrı muhasebe hesabı var")
def _(db):
    types = db.rows("SELECT a.account_type FROM wallet w JOIN account a ON a.account_id IN "
                    "(w.available_account_id, w.held_account_id, w.receivable_account_id) WHERE w.wallet_id = %s", db.wallet(db.advertiser(), "EUR"))
    assert {t["account_type"] for t in types} == {"WALLET_AVAILABLE", "WALLET_HELD", "WALLET_RECEIVABLE"}


@test("bileşenlerin hiçbiri eksi olamaz (23514)")
def _(db):
    w = db.wallet(db.advertiser(), "EUR")
    for col in ("available_balance", "held_balance", "receivable_balance"):
        db.fails("23514", f"UPDATE wallet SET {col} = -0.01 WHERE wallet_id = %s", w)


@test("çekim talebi tutarı kullanılabilirden blokeye taşır")
def _(db):
    o = db.owner()
    db.credit(o, 100)
    db.withdraw(o, 40)
    assert db.balance(o) == (60, 40, 0)


if __name__ == "__main__":
    main("FR-02")
