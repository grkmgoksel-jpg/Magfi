"""FR-58 [S] İndirilecek KDV (girdi KDV'si)

Alış KDV'si indirilebilirlik işareti ve gerekçesiyle ayrı vergi satırıdır; belge no, tarih ve tedarikçi vergi numarası saklanır.

Kullanım:  python tests/gereksinim/test_fr_58.py
"""
from ortak import key, main, test


SQL = ("SELECT fn_input_vat_record('TEST', %s, 1000, 'TRY', %s, %s, %s, %s, fn_entity_today(fn_default_entity()), 'DE 123456789', %s)")


@test("sorumlu sıfatıyla KDV: 1.000 TRY → 200 TRY, indirilebilir, belge bilgileri dolu, vergi no şifreli")
def _(db):
    t = db.val(SQL, key(), True, True, "BUSINESS_USE", "INV-77", db.finance)
    r = db.row("SELECT l.*, pgp_sym_decrypt(supplier_tax_no_enc, fn_data_key()) AS no FROM tax_line l WHERE transaction_id = %s", t)
    assert r["is_input_vat"] and r["is_deductible"] and r["tax_amount"] == 200, r
    assert (r["deduction_reason_code"], r["purchase_doc_no"], r["no"]) == ("BUSINESS_USE", "INV-77", "DE123456789") and r["purchase_doc_date"], r
    assert not r["supplier_tax_no"], "vergi numarası açık metin"
    db.reconciled()


@test("indirilemeyen KDV işaretlenir; çelişen gerekçe, tekrar belge ve yetkisiz giriş reddedilir")
def _(db):
    t = db.val(SQL, key(), False, False, "NON_BUSINESS", "F-9", db.finance)
    assert db.val("SELECT is_deductible FROM tax_line WHERE transaction_id = %s", t) is False
    db.fails("MG052", SQL, key(), True, True, "NON_BUSINESS", "F-10", db.finance)
    db.fails("MG076", SQL, key(), False, False, "NON_BUSINESS", "f-9", db.finance)
    db.fails("42501", SQL, key(), True, True, "BUSINESS_USE", "F-11", db.advertiser())


if __name__ == "__main__":
    main("FR-58")
