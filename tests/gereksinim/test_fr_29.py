"""FR-29 [M] B2B vergi numarası doğrulaması

Ters yükümlülük doğrulanmış numara ister; sonuç, zaman ve referans saklanır; servis yanıt vermezse harcama durmaz, sonradan doğrulanınca düzeltilir.

Kullanım:  python tests/gereksinim/test_fr_29.py
"""
import httpx

from ortak import main, test


from app.services import vies


def spend(db, o):
    t = db.pay(db.campaign(db.advertiser(), 1000, "RON"), db.community(o, "RON", "RO"), 1000)
    return t, float(db.val("SELECT rate FROM tax_line WHERE transaction_id = %s AND tax_type = 'VAT' ORDER BY tax_line_id LIMIT 1", t))


@test("sonuç, zaman ve servis referansı saklanır; numara şifreli/özetli tutulur")
def _(db):
    o = db.owner("RO")
    db.run("SELECT fn_tax_id_record(%s, 'RO14399840', 'VIES', 'VALID', 'WAPI-1')", o)
    r = db.row("SELECT * FROM tax_id_validation_history WHERE crm_account_id = %s", o)
    assert (r["result"], r["response_ref"], r["service"]) == ("VALID", "WAPI-1", "VIES") and r["checked_at"] and r["valid_until"] > r["checked_at"], r
    assert "14399840" not in str(r)


@test("geçersiz ya da doğrulanmamış numarada standart KDV uygulanır")
def _(db):
    o = db.owner("RO")
    assert spend(db, o)[1] == 0.21
    db.run("SELECT fn_tax_id_record(%s, 'RO99999999', 'VIES', 'INVALID', NULL)", o)
    assert spend(db, o)[1] == 0.21


@test("servis kesintisinde süresi geçmemiş eski doğrulama kullanılır, harcama durmaz")
def _(db):
    o = db.owner("RO")
    for result in ("VALID", "UNAVAILABLE"):
        db.run("SELECT fn_tax_id_record(%s, 'RO14399840', 'VIES', %s, NULL)", o, result)
    assert spend(db, o)[1] == 0


@test("kesintide standart KDV'yle geçen harcama, doğrulama gelince düzeltilir")
def _(db):
    db.rate("RON", "TRY", 9)
    o = db.owner("RO")
    db.run("SELECT fn_tax_id_record(%s, 'RO14399840', 'VIES', 'UNAVAILABLE', NULL)", o)
    t, rate = spend(db, o)
    assert rate == 0.21 and db.val("SELECT count(*) FROM tax_id_check_queue WHERE crm_account_id = %s", o) == 1
    db.run("SELECT fn_tax_id_record(%s, 'RO14399840', 'VIES', 'VALID', 'ref')", o)
    db.run("SELECT fn_reverse_charge_correct(%s, (SELECT max(tax_id_validation_id) FROM tax_id_validation_history WHERE crm_account_id = %s))", o, o)
    assert db.val("SELECT count(*) FROM reverse_charge_correction WHERE transaction_id = %s", t) == 1
    assert db.val("SELECT sum(tax_amount) FROM tax_line WHERE transaction_id = %s AND tax_type = 'VAT'", t) == 0


@test("doğrulamanın geçerlilik süresi ülke parametresidir")
def _(db):
    o = db.owner("RO")
    db.run("SELECT fn_country_period_set(%s, 60, 26, %s)", db.country("RO"), db.finance)
    db.run("SELECT fn_tax_id_record(%s, 'RO14399840', 'VIES', 'VALID', NULL)", o)
    days = db.val("SELECT extract(day FROM valid_until - checked_at)::int FROM tax_id_validation_history WHERE crm_account_id = %s", o)
    assert days in (59, 60), days
    db.fails("42501", "SELECT fn_country_period_set(%s, 60, 26, %s)", db.country("RO"), o)


@test("VIES istemcisi: geçerli, geçersiz ve yanıt vermeyen servis ayrılır (ağ taklit edilir)")
def _():
    original = vies.httpx.get
    try:
        for body, want in (({"isValid": True, "userError": "VALID"}, "VALID"), ({"isValid": False, "userError": "INVALID"}, "INVALID"),
                           ({"isValid": False, "userError": "MS_UNAVAILABLE"}, "UNAVAILABLE")):
            vies.httpx.get = lambda url, timeout=None, b=body: httpx.Response(200, json=b, request=httpx.Request("GET", url))
            assert vies.check("RO", "RO14399840") == want
    finally:
        vies.httpx.get = original


if __name__ == "__main__":
    main("FR-29")
