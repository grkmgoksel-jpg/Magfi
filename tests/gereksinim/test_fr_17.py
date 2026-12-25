"""FR-17 [S] Yedek kur kaynağı (fallback)

Birincil sağlayıcı yanıt vermezse sıradakine geçilir; yedek kur işaretlenir ve raporlanır; azami yaştan eski kurla dönüşüm yapılmaz.

Kullanım:  python tests/gereksinim/test_fr_17.py
"""
from ortak import main, test


@test("birincil kaynağın kuru bayatlayınca sıradaki sağlayıcıya geçilir")
def _(db):
    ro = db.country("RO")
    db.rate("EUR", "RON", 5, "BNR", age="1 hour")
    db.rate("EUR", "RON", "5.1", "ECB", age="2 hours")
    assert db.val("SELECT rate FROM fn_fx_rate('EUR', 'RON', %s)", ro) == 5
    db.run("UPDATE fx_rate SET valid_from = now() - interval '100 hours' WHERE quote_currency = 'RON' AND rate = 5")
    assert float(db.val("SELECT rate FROM fn_fx_rate('EUR', 'RON', %s)", ro)) == 5.1


@test("piyasa yedeği is_fallback işaretlidir ve dönüşüm hacmi raporunda ayrı görünür")
def _(db):
    db.rate("USD", "TRY", 42, "FRANKFURTER", kind="REFERENCE", is_fallback=True)
    db.pay(db.campaign(db.advertiser(), 100), db.community(db.owner(), "TRY"), 100)
    r = db.rows("SELECT * FROM v_fx_conversion_volume WHERE base_currency = 'USD' AND quote_currency = 'TRY' AND is_fallback")
    assert r and r[0]["conversions"] >= 1, r


@test("hiçbir kaynak azami yaştan güncel değilse dönüşüm reddedilir (MG007)")
def _(db):
    db.rate("USD", "TRY", 40, age="100 hours")
    db.fails("MG007", "SELECT * FROM fn_fx_rate('USD', 'TRY')")


if __name__ == "__main__":
    main("FR-17")
