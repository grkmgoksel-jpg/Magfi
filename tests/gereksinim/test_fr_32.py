"""FR-32 [S] Kayıt eşiği ve yükümlülük takibi

Kayıt tetikleyicisi (hacim eşiği ya da ilk B2C ödemesi), süresi ve durumu veridir; tetiklenince son tarihli uyarı, kayıt olunca kural devreye girer.

Kullanım:  python tests/gereksinim/test_fr_32.py
"""
from ortak import main, test


def setup(db, **trigger):
    ob = db.obligation("KZ", registration_status="NOT_REGISTERED", registration_deadline="1 month", **trigger)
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


@test("Kazakistan ve Suudi Arabistan KDV'si kayda bağlıdır; ilk B2C ödemesi ve süre kuralı arayüz fonksiyonuyla girilir")
def _(db):
    assert db.val("SELECT bool_and(requires_registration) FROM tax_rule WHERE rule_code IN ('KZ-QQS', 'SA-VAT')")
    ob = db.obligation("SA")
    rule = "SELECT fn_registration_rule_set(%s, %s, %s, %s, %s, %s::interval, %s, %s)"
    db.run(rule, ob, "FIRST_B2C_PAYMENT", None, None, 1, "1 month", "TRIGGER_DATE", db.finance)
    r = db.row("SELECT registration_status s, registration_trigger t, registration_effective_basis b FROM entity_jurisdiction_obligation WHERE obligation_id = %s", ob)
    assert (r["s"], r["t"], r["b"]) == ("NOT_REGISTERED", "FIRST_B2C_PAYMENT", "TRIGGER_DATE"), r
    db.fails("MG090", rule, ob, "THRESHOLD", None, None, 1, "1 month", "REGISTRATION_DATE", db.finance)
    db.fails("42501", rule, ob, "NONE", None, None, 1, None, "REGISTRATION_DATE", db.owner())


@test("uyarı eşiğin tanımlı oranında üretilir (%80)")
def _(db):
    db.rate("USD", "KZT", 500, "NBK")
    ob, c, m = setup(db, registration_trigger="THRESHOLD", registration_threshold=1500, threshold_currency="USD", registration_warn_ratio=0.8)
    db.pay(c, m, 1000)
    assert status(db, ob)["s"] == "NOT_REGISTERED"
    db.pay(c, m, 250)
    assert status(db, ob)["s"] == "PENDING"


@test("S4: son tarihe kadar kayıt girilmezse uyarı uyum sorumlusuna bir kez yükseltilir")
def _(db):
    db.rate("USD", "KZT", 500, "NBK")
    ob, c, m = setup(db, registration_trigger="FIRST_B2C_PAYMENT")
    cmp = db.staff("COMPLIANCE")
    db.run("INSERT INTO contact_point (crm_account_id, channel, address_enc, address_hash, is_verified, verified_at) "
           "VALUES (%s, 'EMAIL', pgp_sym_encrypt('u@test', fn_data_key()), repeat('d', 64), TRUE, now())", cmp)
    db.pay(c, m, 1000)
    assert db.val("SELECT fn_registration_escalate()") == 0, "süre dolmadan yükseltildi"
    db.run("UPDATE entity_jurisdiction_obligation SET registration_due_on = fn_jurisdiction_today(jurisdiction_id) - 1 WHERE obligation_id = %s", ob)
    assert db.val("SELECT fn_registration_escalate()") == 1 and db.val("SELECT fn_registration_escalate()") == 0
    assert db.val("SELECT count(*) FROM notification WHERE crm_account_id = %s AND template_code = 'REGISTRATION_OVERDUE'", cmp) == 1


def corrected_after(db, basis):
    """Ödeme bugün yapılır, kayıt üç gün sonra tamamlanır; ödemeye yazılan KDV düzeltme satırı sayısı."""
    db.rate("USD", "KZT", 500, "NBK")
    ob, c, m = setup(db, registration_trigger="FIRST_B2C_PAYMENT", registration_effective_basis=basis)
    t = db.pay(c, m, 1000)
    db.run("CREATE OR REPLACE FUNCTION fn_jurisdiction_today(p_jurisdiction BIGINT) RETURNS DATE LANGUAGE sql STABLE SET search_path = magfi, public AS "
           "$$ SELECT (now() AT TIME ZONE time_zone)::date + 3 FROM jurisdiction WHERE jurisdiction_id = p_jurisdiction $$")
    db.run("SELECT fn_registration_record(%s, fn_jurisdiction_today(%s), %s)", ob, db.country("KZ"), db.finance)
    return db.val("SELECT count(*) FROM tax_line WHERE transaction_id = %s AND is_correction AND tax_type = 'VAT'", t)


@test("S4: kural kayıt tarihinden başlarsa önceki ödemeler değişmez")
def _(db):
    assert corrected_after(db, "REGISTRATION_DATE") == 0


@test("S4 varyantı: kural tetikleyici tarihinden başlarsa aradaki ödemenin KDV'si düzeltme satırıyla yazılır")
def _(db):
    assert corrected_after(db, "TRIGGER_DATE") == 1


if __name__ == "__main__":
    main("FR-32")
