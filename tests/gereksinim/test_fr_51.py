"""FR-51 [S] Mukimlik belgesi süre takibi

Bitişe tanımlı süre kala uyarı üretilir; alındığı tarih ve geçerlilik aralığı değişiklik tarihçesiyle saklanır.

Kullanım:  python tests/gereksinim/test_fr_51.py
"""
from ortak import main, test


SAVE = "SELECT fn_residency_save(%s, %s, %s, current_date - 100, current_date + %s, current_date - 90, %s, %s)"


@test("tanımlı süre kala bir kez uyarı gider; süresi uzak belgede uyarı yok")
def _(db):
    near, far = db.owner(email=True), db.owner(email=True)
    for o, days in ((near, 10), (far, 300)):
        db.run(SAVE, o, None, db.country("RO"), days, "RO-1", o)
    for _i in range(2):
        db.run("SELECT fn_residency_reminders(current_date)")
    n = "SELECT count(*) FROM notification WHERE crm_account_id = %s AND template_code = 'RESIDENCY_EXPIRING'"
    assert db.val(n, near) == 1 and db.val(n, far) == 0


@test("belge değişince eski aralık tarihçede kalır ve tarihçe değiştirilemez")
def _(db):
    o = db.owner()
    c = db.val(SAVE, o, None, db.country("RO"), 100, "RO-1", o)
    db.run(SAVE, o, c, db.country("RO"), 200, "RO-2", o)
    h = db.rows("SELECT * FROM residency_certificate_history WHERE crm_account_id = %s ORDER BY residency_history_id", o)
    assert [r["document_ref"] for r in h][0] == "RO-1" and all(r["received_on"] and r["valid_period"] and r["changed_by"] == o for r in h), h
    db.fails("MG005", "DELETE FROM residency_certificate_history WHERE crm_account_id = %s", o)


if __name__ == "__main__":
    main("FR-51")
