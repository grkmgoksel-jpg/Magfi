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


@test("eşik ülke bazında tanımlanır: ülkenin eşiği genel eşikten önce gelir, kaldırılınca genel eşiğe dönülür")
def _(db):
    ro, tr = db.owner("RO"), db.owner("TR")
    need = lambda o, x: db.val("SELECT fn_kyc_required(%s, %s)", db.wallet(o), x)  # noqa: E731
    db.run("UPDATE crm_account SET kyc_status = 'NONE' WHERE crm_account_id IN (%s, %s)", ro, tr)
    sql = "SELECT fn_kyc_country_threshold_set(%s, 'USD', %s, 30, %s)"
    db.run(sql, db.country("RO"), 300, db.staff("COMPLIANCE"))
    assert need(ro, 301) and not need(ro, 300) and not need(tr, 1000), "ülke eşiği"
    db.fails("42501", sql, db.country("RO"), 9000, ro)
    db.run(sql, db.country("RO"), None, db.admin)
    assert not need(ro, 1000) and need(ro, 1000.01), "genel eşik 1.000 USD (S6)"


@test("S6: 1.000 USD eşiği altında belge istenmez, 300 USD'ye inince 390,76 USD çekim bekler; eşik cüzdanın parasına çevrilir")
def _(db):
    o = setup(db)
    sql = "SELECT fn_kyc_country_threshold_set(%s, %s, %s, 30, %s)"
    db.run(sql, db.country("TR"), "USD", 1000, db.admin)
    assert not db.val("SELECT fn_kyc_required(%s, 390.76)", db.wallet(o))
    db.run(sql, db.country("TR"), "USD", 300, db.admin)
    assert db.val("SELECT status FROM withdrawal WHERE withdrawal_id = %s", db.withdraw(o, 390.76)) == "PENDING_APPROVAL"
    db.rate("USD", "TRY", 40)
    assert db.val("SELECT amount FROM fn_kyc_threshold(%s)", db.wallet(o, "TRY")) == 12000


@test("iptal edilen çekim toplama girmez; başka cüzdanın kuru yoksa ihtiyaten belge istenir")
def _(db):
    o = setup(db)
    db.run("SELECT fn_kyc_country_threshold_set(%s, 'USD', 300, 30, %s)", db.country("TR"), db.admin)
    db.rate("EUR", "USD", 1)
    db.credit(o, 1000, "EUR")
    w = db.withdraw(o, 250, "EUR")
    need = lambda x: db.val("SELECT fn_kyc_required(%s, %s)", db.wallet(o), x)  # noqa: E731
    assert need(51) and not need(50), "EUR cüzdanındaki çekim USD eşiğinden düşülmedi"
    db.run("UPDATE fx_rate SET review_status = 'REJECTED'")
    assert need(1), "kur yokken belge istenmedi"
    db.run("SELECT fn_withdrawal_cancel(%s, %s)", w, o)
    assert not need(300)


@test("S6: aralarında kur olmayan cüzdanların çekimi de toplanır (BRL → KZT, bilinen son USD kurlarıyla); eşiğin altında belge istenmez")
def _(db):
    o = setup(db)
    db.run("SELECT fn_kyc_country_threshold_set(%s, 'USD', 1000, 30, %s)", db.country("TR"), db.admin)
    db.rate("USD", "BRL", 5, age="10 days")   # işlem için eski; toplamı ölçmek için bilinen son kur yeter
    db.rate("USD", "KZT", 500, age="10 days")
    db.credit(o, 5000, "BRL")
    db.withdraw(o, 1000, "BRL")
    kzt = db.wallet(o, "KZT")
    assert db.val("SELECT fn_kyc_used(%s, 30)", kzt) == 100000   # 1.000 BRL = 200 USD = 100.000 KZT; Kimlik doğrulama sayfası da bunu gösterir
    need = lambda x: db.val("SELECT fn_kyc_required(%s, %s)", kzt, x)  # noqa: E731
    assert need(400001) and not need(400000), "BRL çekimi, 500.000 KZT'lik (1.000 USD) eşikten düşülmedi"


if __name__ == "__main__":
    main("FR-35")
