"""NFR-08 [S] Performans

Referans yükte kritik işlemler p95 ≤ 3 sn, standart raporlar p95 ≤ 30 sn. Burada küçük veriyle üst sınır denetlenir; hacim ve eşzamanlı yük ölçümü tests/test_volume.py ve tests/load_test.py içindedir.

Kullanım:  python tests/gereksinim/test_nfr_08.py
"""
import io
import random
import time
from concurrent.futures import ThreadPoolExecutor
from decimal import Decimal

import psycopg
from openpyxl import load_workbook

from ortak import app_copy, IBAN, key, main, test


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


@test("aynı anda gelen 40 karışık para işleminin hepsi ilk denemede tamamlanır; büyük sonuç veritabanından parça parça okunur")
def _():
    with app_copy() as (db, appdb):
        people = []
        for _i in range(5):
            adv, o = db.advertiser(), db.owner()
            c, m = db.campaign(adv, 500), db.community(o)
            db.credit(adv, 500)
            db.credit(o, 500)
            waiting = [db.pending_topup(adv, 20) for _j in range(2)]   # onaylanacak yüklemeler; her onay birini alır
            people.append((adv, o, c, m, waiting, db.wallet(o)))
        retried = "SELECT count(*) FROM error_log WHERE handling = 'RETRIED'"
        before = db.val(retried)
        db.conn.commit()

        def fund(adv, o, c, m, waiting, ow):
            appdb.run("campaign_fund", lambda cur: cur.execute("SELECT fn_campaign_fund('TEST', %s, %s, 5, %s)", (key(), c, adv)), adv)

        def topup(adv, o, c, m, waiting, ow):
            t = waiting.pop()
            appdb.run("topup_confirm", lambda cur: cur.execute("SELECT fn_topup_confirm(%s, %s, %s)", (t, f"PSP-{key()}", adv)), adv)

        def payout(adv, o, c, m, waiting, ow):
            appdb.run("campaign_payout", lambda cur: cur.execute("SELECT fn_campaign_payout('TEST', %s, %s, %s, 10, %s)", (key(), c, m, adv)), adv)

        def withdraw(adv, o, c, m, waiting, ow):
            appdb.run("withdrawal_request", lambda cur: cur.execute("SELECT fn_withdrawal_request('TEST', %s, %s, 10, %s, %s)", (key(), ow, IBAN, o)), o)

        def attempt(job):
            op, who = job
            try:
                op(*who)
            except Exception as e:  # noqa: BLE001  kaybolan işlem sayılır
                return f"{op.__name__}: {getattr(e, 'sqlstate', None) or e!r}"
        jobs = [(op, who) for op in (fund, topup, payout, withdraw) for who in people for _i in range(2)]
        random.Random(8).shuffle(jobs)
        with ThreadPoolExecutor(len(jobs)) as pool:
            lost = [r for r in pool.map(attempt, jobs) if r]
        assert not lost, f"{len(lost)}/{len(jobs)} işlem kayboldu: {lost[:5]}"
        again = db.val(retried) - before
        assert again == 0, f"{again} kez geri alınıp yeniden denendi: para işlemleri sırayla çalışmıyor"
        for adv, o, *_rest in people:
            assert db.balance(adv)[0] == 500 - 2 * 5 + 2 * 20, db.balance(adv)
            assert db.balance(o)[1] == 2 * 10, db.balance(o)
        db.reconciled()
        db.conn.commit()

        # 5000. satır sıfıra bölme hatası verir: sonuç parça parça okunuyorsa ondan önceki satırlar çoktan gelmiştir
        seen = 0
        try:
            for _row in appdb.stream("SELECT 1 / (5000 - g) AS x FROM generate_series(1, 6000) g", size=1000):
                seen += 1
        except psycopg.errors.DivisionByZero:
            pass
        assert seen == 4000, seen


@test("Excel raporunun süresi satır sayısıyla doğru orantılıdır")
def _():
    from app.services import transfer
    cols = [(f"c{i}", f"Sütun {i}") for i in range(8)]

    def took(n):
        start = time.perf_counter()
        transfer.to_xlsx("Deneme", cols, ({c: i for c, _t in cols} for i in range(n)))
        return time.perf_counter() - start
    took(100)
    small, big = min(took(500) for _i in range(3)), took(5000)   # doğru orantıda ~10 kat, karesiyle uzarsa ~100 kat
    assert big <= 30 * small, f"500 satır {small:.2f} sn, 5000 satır {big:.2f} sn"


@test("Excel'in sayfa sınırını aşan rapor yeni sayfada sürer; satır kaybolmaz, '=' ile başlayan metin formül olmaz")
def _():
    from app.services import transfer
    limit, transfer.SHEET_ROWS = transfer.SHEET_ROWS, 4
    try:
        data = transfer.to_xlsx("Büyük rapor", [("no", "No"), ("ad", "Ad"), ("tutar", "Tutar")],
                                ({"no": i, "ad": "=1+1", "tutar": Decimal("2.5")} for i in range(8)))
    finally:
        transfer.SHEET_ROWS = limit
    assert limit == 1_048_576
    sheets = load_workbook(io.BytesIO(data)).worksheets
    assert [ws.max_row for ws in sheets] == [4, 4, 3], [ws.max_row for ws in sheets]
    rows = [[c.value for c in r] for ws in sheets for r in ws.iter_rows()]
    assert rows.count(["No", "Ad", "Tutar"]) == 3 and [r[0] for r in rows if r[0] != "No"] == list(range(8)), rows
    assert {ws["B2"].data_type for ws in sheets} == {"s"} and sheets[0]["C2"].value == 2.5


if __name__ == "__main__":
    main("NFR-08")
