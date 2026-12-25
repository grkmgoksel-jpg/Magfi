"""FR-33 [M] Tüzel kişilik ve yükümlülük tanımı

Her tüzel kişiliğin ülke bazında vergi acenteliği, stopaj, yerel temsilci, e-fatura ve faiz politikası geçerlilik tarihli tanımlanır.

Kullanım:  python tests/gereksinim/test_fr_33.py
"""
from ortak import main, test


SET = "SELECT fn_obligation_set(%s, %s, TRUE, TRUE, TRUE, TRUE, 'NFS-E', 'RETURN', 'STANDARD', %s, %s)"


@test("beş yükümlülük alanı kaydedilir; yeni sürüm eskisini kapatır")
def _(db):
    db.obligation("BR")
    today = db.val("SELECT fn_entity_today(%s)", db.entity)
    ob = db.val(SET, db.entity, db.country("BR"), today, db.finance)
    r = db.row("SELECT * FROM entity_jurisdiction_obligation WHERE obligation_id = %s", ob)
    assert r["is_tax_agent"] and r["is_withholding_agent"] and r["needs_local_representative"] and r["einvoice_required"], r
    assert (r["einvoice_format"], r["interest_policy"]) == ("NFS-E", "STANDARD"), r
    assert db.val("SELECT count(*) FROM entity_jurisdiction_obligation WHERE legal_entity_id = %s AND jurisdiction_id = %s AND upper(valid_period) = %s",
                  db.entity, db.country("BR"), today) == 1


@test("geçmişe tarihli ve yetkisiz tanım reddedilir")
def _(db):
    today = db.val("SELECT fn_entity_today(%s)", db.entity)
    db.fails("42501", SET, db.entity, db.country("BR"), today, db.advertiser())
    db.fails("MG071", SET, db.entity, db.country("BR"), today - __import__("datetime").timedelta(days=1), db.finance)


@test("yükümlülük davranışı değiştirir: stopaj sorumlusu değilse stopaj kesilmez")
def _(db):
    for agent, net in ((False, 80), (True, 68)):
        db.obligation("TR", is_withholding_agent=agent)
        o = db.owner(status="B2C")
        db.pay(db.campaign(db.advertiser(), 100), db.community(o), 100)
        assert db.balance(o)[0] == net, (agent, db.balance(o))


if __name__ == "__main__":
    main("FR-33")
