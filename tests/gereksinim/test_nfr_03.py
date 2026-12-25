"""NFR-03 [M] ACID ve eşzamanlılık

Bakiye etkileyen işlem tek transaction'dadır; aynı cüzdana eşzamanlı işlemlerde çifte harcama olmaz, kullanılabilir bakiye eksiye düşmez.

Kullanım:  python tests/gereksinim/test_nfr_03.py
"""
from concurrent.futures import ThreadPoolExecutor

from ortak import app_copy, IBAN, key, main, test


@test("100 USD'ye aynı anda 8 kez 30 USD çekim: en çok üçü geçer; aynı anahtar bir kez işlenir")
def _():
    with app_copy() as (db, appdb):
        o = db.owner()
        w = db.credit(o, 100)
        db.conn.commit()

        def withdraw(k):
            try:
                return appdb.run("test", lambda cur: cur.execute("SELECT fn_withdrawal_request('TEST', %s, %s, 30, %s, %s) AS id",
                                                                 (k, w, IBAN, o)).fetchone()["id"], o, retries=10)
            except appdb.AppError as e:
                assert e.sqlstate in ("MG001", "40001", "40P01"), e.sqlstate
                return None
        with ThreadPoolExecutor(8) as pool:
            same = set(pool.map(withdraw, ["ayni-anahtar"] * 6)) - {None}
            assert len(same) == 1, same
            done = [r for r in pool.map(withdraw, [key() for _ in range(8)]) if r]
        assert 1 <= len(done) <= 2, done
        n = 1 + len(done)
        assert db.balance(o) == (100 - 30 * n, 30 * n, 0), (db.balance(o), n)
        db.reconciled()


@test("işlemin ortasında hata olursa hiçbir parçası kalmaz")
def _(db):
    adv = db.advertiser()
    c, m = db.campaign(adv, 100), db.community(db.owner())
    count = "SELECT (SELECT count(*) FROM financial_transaction) + (SELECT count(*) FROM ledger_line) + (SELECT count(*) FROM invoice) + (SELECT count(*) FROM idempotency_key)"
    before = db.val(count)
    db.run("UPDATE invoice_series SET last_number = 0, prefix = prefix WHERE FALSE")
    db.fails("MG014", "SELECT fn_campaign_payout('TEST', %s, %s, %s, 500, %s)", key(), c, m, adv)
    assert db.val(count) == before and db.val("SELECT balance FROM escrow_account WHERE campaign_id = %s", c) == 100


if __name__ == "__main__":
    main("NFR-03")
