"""NFR-03 [M] ACID ve eşzamanlılık

Bakiye etkileyen işlem tek transaction'dadır; aynı cüzdana eşzamanlı işlemlerde çifte harcama olmaz, kullanılabilir bakiye eksiye düşmez.
Farklı cüzdanlardan aynı anda yapılan ödemeler birbirini iptal etmez. Para işlemleri ve dönem kapanışı sunucu süreçleri arasında da sıraya girer.

Kullanım:  python tests/gereksinim/test_nfr_03.py
"""
import time
from concurrent.futures import ThreadPoolExecutor

from ortak import app_copy, IBAN, key, main, test


@test("aynı anda 8 kez çekim: en çok üçü geçer, aynı anahtar bir kez işlenir; farklı cüzdanların ödemeleri birbirini iptal etmez; ödeme ve dönem kapanışı sırasını bekler")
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

        # Üst üste binen iki ödeme, farklı reklamverenler. İstatistikler güncelken planlayıcı küçük tabloyu baştan sona okumak
        # ister; o zaman bütün tablo okuma kilidi alır ve ikinci commit 40001 ile düşer (app/db.py WRITE_SETTINGS bunu önler).
        pay = []
        for _ in range(4):
            adv = db.advertiser()
            pay.append((db.campaign(adv, 1), adv))
            db.credit(adv, 100)
        db.run("ANALYZE")
        db.conn.commit()

        def fund(cur, i):
            cur.execute("SELECT fn_campaign_fund('TEST', %s, %s, 5, %s)", (key(), *pay[i]))
        for i in (0, 2):
            with appdb.tx(pay[i][1], serializable=True) as first, appdb.tx(pay[i + 1][1], serializable=True) as second:
                fund(first, i)
                fund(second, i + 1)
        assert [db.balance(adv)[0] for _, adv in pay] == [95] * 4

        # Dönem kapanışı bütün defteri okur; sırada olmasaydı o sırada tamamlanan ödeme onu geri aldırırdı (app/db.py QUEUED).
        # Başka bir sunucu süreci sırayı tutarken ikisi de bekler, bırakınca tamamlanır.
        p = db.period("2031-01-01", "2031-02-01")
        db.conn.commit()
        db.run("SELECT pg_advisory_lock(%s)", appdb.QUEUE_LOCK)
        with ThreadPoolExecutor(2) as pool:
            jobs = [pool.submit(appdb.run, "period_close", lambda cur: cur.execute("SELECT fn_close_period(%s, %s)", (p, db.finance)), db.finance),
                    pool.submit(appdb.run, "campaign_fund", lambda cur: fund(cur, 0), pay[0][1])]
            time.sleep(1)
            early = [j.done() for j in jobs]
            db.run("SELECT pg_advisory_unlock(%s)", appdb.QUEUE_LOCK)
            for j in jobs:
                j.result(30)
        assert early == [False, False], f"sırasını beklemedi (dönem kapanışı, ödeme): {early}"
        assert db.balance(pay[0][1])[0] == 90 and db.val("SELECT status FROM accounting_period WHERE accounting_period_id = %s", p) == "CLOSED"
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
