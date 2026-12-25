"""NFR-14 [M] VTYS hata yönetimi

İş kuralı hataları tanımlı kodlarla üretilir; kullanıcı anlaşılır mesaj ve referans görür, hata günlüğe yazılır, yarım kayıt kalmaz; eşzamanlılık hatasında en fazla 3 deneme.

Kullanım:  python tests/gereksinim/test_nfr_14.py
"""
import psycopg

from ortak import app_copy, IBAN, key, main, test


@test("kodlar Türkçe ve İngilizce mesajıyla tanımlı: MG001 yetersiz bakiye, MG002 dönem kapalı")
def _(db):
    r = {x["sqlstate"]: x for x in db.rows("SELECT * FROM error_code WHERE sqlstate LIKE 'MG%%' AND %s", True)}
    assert (r["MG001"]["name"], r["MG002"]["name"]) == ("INSUFFICIENT_BALANCE", "PERIOD_CLOSED")
    assert all(x["message_tr"] and x["message_en"] for x in r.values())


@test("veritabanı fonksiyonlarının ürettiği her MG kodu tabloda tanımlı")
def _(db):
    bad = db.rows("SELECT DISTINCT m[1] code FROM pg_proc p, regexp_matches(p.prosrc, 'ERRCODE = ''(MG[0-9A-Z]{3})''', 'g') m "
                  "WHERE p.pronamespace = 'magfi'::regnamespace AND m[1] NOT IN (SELECT sqlstate FROM error_code)")
    assert not bad, bad


@test("S32: bakiyeden fazla harcama → MG001, anlaşılır mesaj, referans ve günlük; yarım kayıt yok; 40001 üç kez denenir")
def _():
    with app_copy() as (db, appdb):
        o = db.owner()
        w = db.credit(o, 100)
        db.conn.commit()
        count = "SELECT (SELECT count(*) FROM ledger_line) + (SELECT count(*) FROM withdrawal) + (SELECT count(*) FROM idempotency_key)"
        before = db.val(count)
        try:
            appdb.run("cekim", lambda cur: cur.execute("SELECT fn_withdrawal_request('TEST', %s, %s, 500, %s, %s)", (key(), w, IBAN, o)), o)
            raise AssertionError("fazla çekim kabul edildi")
        except appdb.AppError as e:
            error = e
        assert error.sqlstate == "MG001" and error.ref and "SQL" not in error.message and str(error.ref) in str(error), str(error)
        log = db.row("SELECT * FROM error_log WHERE error_log_id = %s", error.ref)
        assert (log["sqlstate"], log["routine"], log["crm_account_id"]) == ("MG001", "cekim", o), log
        assert db.val(count) == before and db.balance(o) == (100, 0, 0)
        tries = []

        def conflict(_cur):
            tries.append(1)
            raise psycopg.errors.SerializationFailure("çakışma")
        try:
            appdb.run("cakisma", conflict)
        except (appdb.AppError, psycopg.Error):
            pass
        assert len(tries) == 3, len(tries)


if __name__ == "__main__":
    main("NFR-14")
