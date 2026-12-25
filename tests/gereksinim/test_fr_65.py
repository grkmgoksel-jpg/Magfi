"""FR-65 [M] Tek kullanımlık kod

6 haneli kod 5 dakika geçerlidir, en fazla 5 deneme hakkı vardır, bir kez kullanılır; veritabanında yalnız özeti saklanır.

Kullanım:  python tests/gereksinim/test_fr_65.py
"""
from ortak import main, test


def issued(db):
    o = db.owner(email=True)
    db.credit(o, 100)
    w = db.withdraw(o, 40)
    cp = db.val("SELECT contact_point_id FROM contact_point WHERE crm_account_id = %s", o)
    code = db.val("SELECT fn_issue_otp(%s, 'WITHDRAWAL_2FA', 'WITHDRAWAL', %s, %s)", o, w, cp)
    return o, w, code, lambda c: db.val("SELECT fn_verify_otp(%s, 'WITHDRAWAL_2FA', 'WITHDRAWAL', %s, %s)", o, w, c)


def rejected(db, verify, code):
    """Kod kabul edilmiyorsa True (fonksiyon FALSE döner ya da MG008/MG009 verir)."""
    try:
        with db.conn.transaction():
            return not verify(code)
    except Exception as e:  # noqa: BLE001
        assert getattr(e, "sqlstate", "") in ("MG008", "MG009"), e
        return True


@test("6 hane, 5 dakika, 5 deneme; veritabanında yalnız özet")
def _(db):
    o, _w, code, _v = issued(db)
    r = db.row("SELECT * FROM one_time_code WHERE crm_account_id = %s", o)
    assert len(code) == 6 and code.isdigit() and r["max_attempts"] == 5 and (r["expires_at"] - r["created_at"]).total_seconds() == 300, r
    assert all(code != str(v) for v in r.values()) and len(r["code_hash"]) >= 32, r


@test("S30: yanlış kod reddedilir, doğru kod bir kez kullanılır")
def _(db):
    _o, _w, code, verify = issued(db)
    assert rejected(db, verify, "000000" if code != "000000" else "111111")
    assert verify(code) and rejected(db, verify, code)


@test("süresi dolan ve 5 kez yanlış girilen kod artık geçmez")
def _(db):
    o, _w, code, verify = issued(db)
    db.run("UPDATE one_time_code SET created_at = now() - interval '10 minutes', expires_at = now() - interval '1 second' WHERE crm_account_id = %s", o)
    assert rejected(db, verify, code)
    o, _w, code, verify = issued(db)
    db.run("UPDATE one_time_code SET attempts = max_attempts WHERE crm_account_id = %s", o)
    assert rejected(db, verify, code)


@test("yanlış deneme sayılır")
def _(db):
    o, _w, code, verify = issued(db)
    verify("000000" if code != "000000" else "111111")
    assert db.val("SELECT attempts FROM one_time_code WHERE crm_account_id = %s", o) == 1


if __name__ == "__main__":
    main("FR-65")
