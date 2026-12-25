"""FR-59 [S] Hizmetin yeri verisi

Kampanya hedef ülkeleri ve gösterimlerin ülke dağılımı kaydedilir; hizmetin yeri ülke ve vergi türü bazında kuralla belirlenir, DHV hasılatı bundan hesaplanır.

Kullanım:  python tests/gereksinim/test_fr_59.py
"""
import psycopg.types.json

from ortak import main, test


def setup(db):
    db.run("INSERT INTO tax_rule (rule_code, version, jurisdiction_id, tax_type, tax_class, rate, base_method, liable_party, threshold_amount, "
           "place_of_supply_basis, valid_period) VALUES ('T-DHV', 1, %s, 'DST', 'PERIODIC', 0.05, 'PERIOD_REVENUE', 'MAGFI', 0, 'IMPRESSION_COUNTRY', "
           "daterange('2025-01-01', NULL))", db.country("TR"))
    adv, o = db.advertiser("BR"), db.owner("BR")
    c, m = db.campaign(adv, 1000, "TRY"), db.community(o, "TRY", "BR")
    db.pay(c, m, 1000)
    return adv, o, c, m


def revenue(db):
    return db.val("SELECT COALESCE(sum(revenue), 0) FROM v_periodic_tax WHERE rule_code = 'T-DHV'")


def impressions(db, *pairs):
    return psycopg.types.json.Jsonb([{"country": db.country(iso), "count": n} for iso, n in pairs])


@test("hedef ülkeler kaydedilir; başkasının kampanyası değiştirilemez (MG018)")
def _(db):
    adv, o, c, _m = setup(db)
    assert db.val("SELECT fn_campaign_targets_set(%s, %s, %s)", c, [db.country("TR"), db.country("BR")], adv) == 2
    db.fails("MG018", "SELECT fn_campaign_targets_set(%s, %s, %s)", c, [db.country("TR")], o)


@test("S27: gösterimlerin %60'ı Türkiye'deyse DHV hasılatı net gelirin %60'ıdır")
def _(db):
    _adv, o, c, m = setup(db)
    assert revenue(db) == 0, "dağılım yokken topluluğun ülkesi (Brezilya) sayılır"
    net = db.val("SELECT l.net_amount FROM invoice_line l JOIN invoice i USING (invoice_id) JOIN financial_transaction f USING (transaction_id) "
                 "WHERE f.campaign_id = %s AND i.direction = 'ISSUED_BY_MAGFI'", c)
    db.run("SELECT fn_impressions_set(%s, %s, %s, %s)", c, m, impressions(db, ("TR", 600), ("BR", 400)), o)
    assert revenue(db) == round(net * 6 / 10, 2), (revenue(db), net)


@test("hizmetin yeri kuralla değişir: topluluk ülkesi seçilirse Türkiye hasılatı 0")
def _(db):
    _adv, o, c, m = setup(db)
    db.run("SELECT fn_impressions_set(%s, %s, %s, %s)", c, m, impressions(db, ("TR", 1)), o)
    assert revenue(db) > 0
    db.run("UPDATE tax_rule SET place_of_supply_basis = 'COMMUNITY_COUNTRY' WHERE rule_code = 'T-DHV'")
    assert revenue(db) == 0


if __name__ == "__main__":
    main("FR-59")
