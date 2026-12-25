"""FR-38 [S] Sahtekârlık uyarısı

Parametrik kurallarla şüpheli örüntü bulunur (aynı IP'den farklı ülke kartları); uyarı üretilir ve yükleme Beklemede tutulur.

Kullanım:  python tests/gereksinim/test_fr_38.py
"""
from ortak import main, test


def attempts(db, *countries):
    adv = db.advertiser(email=True)
    tops = [db.pending_topup(adv, 50) for _ in countries]
    for t, iso in zip(tops, countries):
        db.run("SELECT fn_card_attempt(%s, %s, '192.0.2.44', %s)", t, iso, adv)
    return adv, tops


def statuses(db, tops):
    return {db.val("SELECT status FROM topup WHERE topup_id = %s", t) for t in tops}


@test("aynı IP'den iki ülke kartı: vaka açılır, bildirim gider, yüklemeler Beklemede")
def _(db):
    adv, tops = attempts(db, "TR", "US")
    assert statuses(db, tops) == {"ON_HOLD"}
    assert db.val("SELECT rule_code FROM aml_case WHERE crm_account_id = %s", adv) == "IP_MULTI_COUNTRY_CARD"
    assert db.val("SELECT count(*) FROM notification WHERE crm_account_id = %s AND template_code = 'TOPUP_HELD'", adv) == 2


@test("bekleyen yüklemenin PSP onayı bakiyeye geçmez; vaka kapanınca geçer")
def _(db):
    adv, tops = attempts(db, "TR", "US")
    db.run("SELECT fn_topup_confirm(%s, 'PSP-1', %s)", tops[0], adv)
    assert db.balance(adv) == (0, 0, 0)
    db.run("SELECT fn_aml_case_review((SELECT aml_case_id FROM aml_case WHERE crm_account_id = %s), 'CLOSE', 'Kart doğrulandı', %s)", adv, db.admin)
    assert db.balance(adv) == (50, 0, 0)


@test("eşik parametredir: üç ülke istenirse iki ülke uyarı üretmez")
def _(db):
    db.run("UPDATE fraud_rule SET min_countries = 3 WHERE rule_code = 'IP_MULTI_COUNTRY_CARD'")
    assert statuses(db, attempts(db, "TR", "US")[1]) == {"PENDING"}
    assert statuses(db, attempts(db, "TR", "US", "DE")[1]) == {"ON_HOLD"}


if __name__ == "__main__":
    main("FR-38")
