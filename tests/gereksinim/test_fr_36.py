"""FR-36 [M] Yaptırım ve AML taraması

Kayıtta ve çekimde yaptırım taraması yapılır; eşleşen çekim Onay Bekliyor olur; liste güncellenince mevcut kullanıcılar yeniden taranır.

Kullanım:  python tests/gereksinim/test_fr_36.py
"""
from ortak import main, source, test
from app.services import sanctions  # noqa: E402


HIT = '[{"ref": "T-1", "name": "Test", "score": 1.0, "program": "TEST"}]'


def version(db, name):
    return db.val("SELECT list_version_id FROM fn_sanctions_list_seen('TEST', %s, now(), 2)", name)


def record(db, account, trigger, version_id, result, withdrawal=None):
    db.run("SELECT fn_sanctions_record(%s, %s, %s, %s, %s::jsonb, %s, NULL)", account, trigger, version_id, result,
           HIT if result == "MATCH" else "[]", withdrawal)


@test("eşleşme çekimi Onay Bekliyor'a alır, sonuç ve vaka kaydedilir, çekim tamamlanamaz (MG046)")
def _(db):
    o = db.owner()
    db.credit(o, 100)
    w = db.withdraw(o, 50)
    record(db, o, "WITHDRAWAL", version(db, "V1"), "MATCH", w)
    assert db.val("SELECT status FROM withdrawal WHERE withdrawal_id = %s", w) == "PENDING_APPROVAL"
    r = db.row("SELECT * FROM sanctions_screening WHERE withdrawal_id = %s", w)
    assert r["result"] == "MATCH" and r["aml_case_id"] and r["list_version_id"], r
    db.fails("MG046", "SELECT fn_withdrawal_complete(%s, %s)", db.verified(w), o)


@test("liste güncellenince daha önce taranan hesap yeniden tarama listesine girer")
def _(db):
    o = db.owner()
    v1 = version(db, "V1")
    record(db, o, "REGISTRATION", v1, "CLEAR")
    due = "SELECT count(*) FROM fn_sanctions_rescreen_targets(%s, 100000) WHERE crm_account_id = %s"
    assert db.val(due, v1, o) == 0 and db.val(due, version(db, "V2"), o) == 1


@test("ad eşleştirme büyük/küçük ve Türkçe harf farkını yok sayar, tek kelimeyle eşleşmez")
def _():
    entry = sanctions.TEST_LIST["entries"][0]
    assert sanctions.check(entry["name"].upper(), entry.get("country"))["result"] == "MATCH"
    assert sanctions.check(entry["name"].split()[0], entry.get("country"))["result"] == "CLEAR"


@test("uygulama kayıtta ve çekimde taramayı çağırır")
def _():
    code = source("app/**/*.py")
    assert '"REGISTRATION"' in code and '"WITHDRAWAL"' in code and "sanctions.screen(" in code


if __name__ == "__main__":
    main("FR-36")
