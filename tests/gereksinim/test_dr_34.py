"""DR-34 [M] Hata yönetimi tabloları

error_code (kod, ad, sınıf, mesaj, yeniden denenebilirlik) ve error_log (zaman, kod, yordam, mesaj, referans, işlenme biçimi).

Kullanım:  python tests/gereksinim/test_dr_34.py
"""
from ortak import main, test


@test("alanlar tam; yeniden denenebilir kodlar işaretli")
def _(db):
    db.has("error_code", "sqlstate", "name", "category", "is_retryable", "message_tr", "message_en")
    db.has("error_log", "occurred_at", "sqlstate", "routine", "message", "crm_account_id", "request_ref", "handling")
    r = {x["sqlstate"]: x["is_retryable"] for x in db.rows("SELECT * FROM error_code")}
    assert r["40001"] and r["40P01"] and not r["MG001"], r


@test("tanımsız kod kullanıcıya genel mesaj verir, teknik ayrıntı göstermez")
def _(db):
    known, unknown = (db.val("SELECT fn_user_message(%s)", c) for c in ("MG001", "42P01"))
    assert "bakiye" in known.lower() and "Beklenmeyen" in unknown and "42P01" not in unknown, (known, unknown)


@test("günlüğe yazılan hata özet görünümünde sayılır; işlenme biçimi kümeyle sınırlı")
def _(db):
    for _i in range(2):
        db.val("SELECT fn_log_error('MG001', 'test', 'Yetersiz bakiye', NULL, NULL, NULL, NULL, 'USER_MESSAGE')")
    assert db.val("SELECT occurrences FROM v_error_summary_24h WHERE sqlstate = 'MG001'") >= 2
    db.fails("23514", "INSERT INTO error_log (sqlstate, routine, message, handling) VALUES ('MG001', 'test', 'x', 'KEYFI')")


if __name__ == "__main__":
    main("DR-34")
