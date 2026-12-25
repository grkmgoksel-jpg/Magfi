"""FR-37 [M] Çekimde iki faktörlü doğrulama

Daha önce tanımlanmamış banka hesabına çekimde iki faktörlü doğrulama zorunludur.

Kullanım:  python tests/gereksinim/test_fr_37.py
"""
from ortak import main, test


@test("yeni hesaba kodsuz çekim tamamlanamaz (MG015), doğru kodla tamamlanır")
def _(db):
    o = db.owner(email=True)
    db.credit(o, 100)
    w = db.withdraw(o, 40)
    assert db.val("SELECT is_new_bank_account FROM withdrawal WHERE withdrawal_id = %s", w)
    db.fails("MG015", "SELECT fn_withdrawal_complete(%s, %s)", w, o)
    contact = db.val("SELECT contact_point_id FROM contact_point WHERE crm_account_id = %s", o)
    code = db.val("SELECT fn_issue_otp(%s, 'WITHDRAWAL_2FA', 'WITHDRAWAL', %s, %s)", o, w, contact)
    assert db.val("SELECT fn_verify_otp(%s, 'WITHDRAWAL_2FA', 'WITHDRAWAL', %s, %s)", o, w, code)
    db.run("SELECT fn_withdrawal_complete(%s, %s)", w, o)
    assert db.balance(o) == (60, 0, 0)


@test("ödemesi yapılmış hesap yeni sayılmaz, farklı hesap yine yenidir")
def _(db):
    o = db.owner()
    db.credit(o, 100)
    db.complete(db.withdraw(o, 10), o)
    new = "SELECT is_new_bank_account FROM withdrawal WHERE withdrawal_id = %s"
    assert not db.val(new, db.withdraw(o, 10)) and db.val(new, db.withdraw(o, 10, iban="TR050009900000000000000001"))


if __name__ == "__main__":
    main("FR-37")
