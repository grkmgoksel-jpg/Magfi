"""FR-32 [S] Kayıt eşiği ve yükümlülük takibi

Kayıt tetikleyicisi (hacim eşiği ya da ilk B2C ödemesi), süresi ve durumu veridir; tetiklenince son tarihli uyarı, kayıt olunca kural devreye girer.

Kullanım:  python tests/gereksinim/test_fr_32.py
"""
from ortak import main, test


def setup(db, **trigger):
    ob = db.obligation("KZ", registration_status="NOT_REGISTERED", registration_deadline="1 month", **trigger)
    db.run("UPDATE tax_rule SET requires_registration = TRUE WHERE rule_code = 'KZ-QQS'")
    db.run("INSERT INTO contact_point (crm_account_id, channel, address_enc, address_hash, is_verified, verified_at) "
           "VALUES (%s, 'EMAIL', pgp_sym_encrypt('f@test', fn_data_key()), repeat('e', 64), TRUE, now())", db.finance)
    return ob, db.campaign(db.advertiser(), 5000), db.community(db.owner("KZ", "B2C"), "USD", "KZ")


def status(db, ob):
    return db.row("SELECT registration_status s, threshold_reached_on r, registration_due_on d FROM entity_jurisdiction_obligation WHERE obligation_id = %s", ob)


@test("S4: ilk B2C ödemesi uyarıyı ve bir aylık son tarihi başlatır, finansa bildirim gider")
def _(db):
    db.rate("USD", "KZT", 500, "NBK")
    ob, c, m = setup(db, registration_trigger="FIRST_B2C_PAYMENT")
    t = db.pay(c, m, 1000)
    s = status(db, ob)
    assert s["s"] == "PENDING" and 28 <= (s["d"] - s["r"]).days <= 31, s
    assert db.val("SELECT count(*) FROM notification WHERE template_code = 'REGISTRATION_DEADLINE' AND crm_account_id = %s", db.finance) == 1
    assert not db.val("SELECT count(*) FROM tax_line WHERE transaction_id = %s AND tax_type = 'VAT'", t), "kayıttan önce KDV yok"


@test("eşikli rejimde eşik altında uyarı yok, aşılınca var")
def _(db):
    db.rate("USD", "KZT", 500, "NBK")
    ob, c, m = setup(db, registration_trigger="THRESHOLD", registration_threshold=1500, threshold_currency="USD")
    db.pay(c, m, 1000)
    assert status(db, ob)["s"] == "NOT_REGISTERED"
    db.pay(c, m, 600)
    assert status(db, ob)["s"] == "PENDING"


@test("kayıt tamamlanınca vergi kuralı uygulanır, geriye dönük fark düzeltme vergi satırı olur")
def _(db):
    db.rate("USD", "KZT", 500, "NBK")
    ob, c, m = setup(db, registration_trigger="FIRST_B2C_PAYMENT")
    old = db.pay(c, m, 1000)
    n = db.val("SELECT fn_registration_record(%s, fn_entity_today(%s), %s)", ob, db.entity, db.finance)
    assert n >= 1 and status(db, ob)["s"] == "REGISTERED"
    assert db.val("SELECT count(*) FROM tax_line WHERE transaction_id = %s AND is_correction AND tax_type = 'VAT'", old) == 1
    assert db.val("SELECT count(*) FROM tax_line WHERE transaction_id = %s AND tax_type = 'VAT' AND NOT is_correction", db.pay(c, m, 1000)) == 1


if __name__ == "__main__":
    main("FR-32")
