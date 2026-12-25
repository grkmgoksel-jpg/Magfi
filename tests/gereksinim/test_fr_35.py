"""FR-35 [M] KYC eşiği

Ülke bazında eşiği aşan çekimlerde kimlik ve ikametgâh belgesi zorunludur; KYC tamamlanmadan çekim bekler.

Kullanım:  python tests/gereksinim/test_fr_35.py
"""
from ortak import IBAN, key, main, test


def setup(db):
    o = db.owner()
    db.run("UPDATE crm_account SET kyc_status = 'NONE' WHERE crm_account_id = %s", o)
    db.credit(o, 5000)
    return o


@test("eşik veridir: altındaki çekim geçer, üstündeki belge bekler")
def _(db):
    o = setup(db)
    db.withdraw(o, 100)
    w = db.withdraw(o, 1500)
    assert db.val("SELECT status FROM withdrawal WHERE withdrawal_id = %s", w) == "PENDING_APPROVAL"
    db.run("SELECT fn_withdrawal_cancel(%s, %s)", w, o)
    db.run("UPDATE kyc_withdrawal_threshold SET amount = 4000 WHERE currency_code = 'USD'")
    db.withdraw(o, 1500)


@test("kimlik ve ikametgâh birlikte onaylanınca büyük çekim açılır; tek belge yetmez")
def _(db):
    o = setup(db)
    up = "SELECT fn_kyc_upload(%s, %s, %s, 'application/pdf', '%%PDF-1.4 a'::bytea)"
    db.run(up, o, "IDENTITY", "kimlik.pdf")
    try:
        with db.conn.transaction():
            db.run("SELECT fn_kyc_review(%s, TRUE, '', %s)", o, db.admin)
    except Exception:  # noqa: BLE001  eksik belgeyle onay reddedilir
        pass
    assert db.val("SELECT kyc_status FROM crm_account WHERE crm_account_id = %s", o) != "VERIFIED"
    db.run(up, o, "ADDRESS", "adres.pdf")
    db.run("SELECT fn_kyc_review(%s, TRUE, '', %s)", o, db.admin)
    db.withdraw(o, 3000)


@test("belge şifreli saklanır")
def _(db):
    o = setup(db)
    d = db.val("SELECT fn_kyc_upload(%s, 'IDENTITY', 'k.pdf', 'application/pdf', '%%PDF-1.4 gizli'::bytea)", o)
    assert b"gizli" not in bytes(db.val("SELECT content_enc FROM kyc_document WHERE kyc_document_id = %s", d))


@test("eşik üstü çekim bloke edilip Onay Bekliyor'da kalır; KYC onaylanınca bildirilir ve ödenir")
def _(db):
    o = db.owner(email=True)
    db.run("UPDATE crm_account SET kyc_status = 'NONE' WHERE crm_account_id = %s", o)
    db.credit(o, 5000)
    w = db.val("SELECT fn_withdrawal_request('TEST', %s, %s, 3000, %s, %s)", key(), db.wallet(o), IBAN, o)
    assert db.val("SELECT status FROM withdrawal WHERE withdrawal_id = %s", w) == "PENDING_APPROVAL"
    assert db.val("SELECT held_balance FROM wallet WHERE wallet_id = %s", db.wallet(o)) == 3000
    db.run("UPDATE withdrawal SET two_factor_verified_at = now() WHERE withdrawal_id = %s", w)
    db.fails("MG037", "SELECT fn_withdrawal_process(%s, %s)", w, o)
    db.fails("MG037", "SELECT fn_withdrawal_complete(%s, %s)", w, db.finance)
    for d in ("IDENTITY", "ADDRESS"):
        db.run("SELECT fn_kyc_upload(%s, %s, 'k.pdf', 'application/pdf', '%%PDF-1.4 a'::bytea)", o, d)
    db.run("SELECT fn_kyc_review(%s, TRUE, '', %s)", o, db.admin)
    assert db.val("SELECT count(*) FROM notification WHERE crm_account_id = %s AND template_code = 'WITHDRAWAL_RELEASED'", o) >= 1
    db.run("SELECT fn_withdrawal_complete(%s, %s)", w, o)
    assert db.val("SELECT held_balance FROM wallet WHERE wallet_id = %s", db.wallet(o)) == 0


if __name__ == "__main__":
    main("FR-35")
