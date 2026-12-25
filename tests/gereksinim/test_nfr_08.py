"""NFR-08 [S] Performans

Referans yükte kritik işlemler p95 ≤ 3 sn, standart raporlar p95 ≤ 30 sn. Burada küçük veriyle üst sınır denetlenir; hacim ve eşzamanlı yük ölçümü tests/test_volume.py ve tests/load_test.py içindedir.

Kullanım:  python tests/gereksinim/test_nfr_08.py
"""
import time

from ortak import main, test


def p95(fn, n):
    times = []
    for _i in range(n):
        start = time.perf_counter()
        fn()
        times.append(time.perf_counter() - start)
    return sorted(times)[max(0, round(n * 0.95) - 1)]


@test("yükleme, harcama ve çekim talebi p95 ≤ 3 sn")
def _(db):
    adv, o = db.advertiser(), db.owner()
    c, m = db.campaign(adv, 5000), db.community(o)
    db.credit(o, 1000)
    got = {"yükleme": p95(lambda: db.topup(adv, 10), 20), "harcama": p95(lambda: db.pay(c, m, 10), 20), "çekim": p95(lambda: db.withdraw(o, 1), 20)}
    assert max(got.values()) <= 3, got


@test("standart raporlar p95 ≤ 30 sn")
def _(db):
    db.pay(db.campaign(db.advertiser(), 100), db.community(db.owner()), 100)
    for view in ("v_tax_totals", "v_commission_by_segment", "v_fx_conversion_volume", "v_escrow_aging", "v_pending_outbox", "v_periodic_tax"):
        assert p95(lambda v=view: db.rows(f"SELECT * FROM {v}"), 5) <= 30, view


if __name__ == "__main__":
    main("NFR-08")
