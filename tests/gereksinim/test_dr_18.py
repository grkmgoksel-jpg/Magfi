"""DR-18 [S] Raporlama veri modeli

Raporlar materialized view'dan üretilir; REFRESH … CONCURRENTLY ile yenilenir (benzersiz indeks); kabul edilebilir gecikme tanımlıdır.

Kullanım:  python tests/gereksinim/test_dr_18.py
"""
from ortak import main, source, test


VIEWS = ("mv_tax_totals_monthly", "mv_commission_by_segment", "mv_fx_conversion_volume")


@test("üç rapor görünümünün benzersiz indeksi var ve CONCURRENTLY yenileniyor")
def _(db):
    for v in VIEWS:
        assert db.val("SELECT count(*) FROM pg_index WHERE indrelid = %s::regclass AND indisunique AND indpred IS NULL", v) >= 1, v
    assert "CONCURRENTLY" in db.val("SELECT prosrc FROM pg_proc WHERE proname = 'fn_refresh_report_views'")


@test("yenileme sonrası özet canlı görünümle aynıdır, zamanı kaydedilir")
def _(db):
    db.pay(db.campaign(db.advertiser(), 100), db.community(db.owner()), 100)
    q = "SELECT COALESCE(sum(commission_income), 0) FROM {} WHERE currency_code = 'USD'"
    live = db.val(q.format("v_commission_by_segment"))
    assert db.val(q.format("mv_commission_by_segment")) != live
    assert db.val("SELECT fn_refresh_report_views(%s)", db.finance) == 3
    assert db.val(q.format("mv_commission_by_segment")) == live
    assert db.val("SELECT count(*) FROM report_refresh WHERE refreshed_by = %s AND refreshed_at IS NOT NULL", db.finance) == 3


@test("yenileme zamanlanmış işte: gecikme sınırı uygulamada tanımlı")
def _():
    from app.services import reminders
    assert "fn_refresh_report_views" in source("app/services/reminders.py") and 0 < reminders.EVERY_SECONDS <= 3600, reminders.EVERY_SECONDS


if __name__ == "__main__":
    main("DR-18")
