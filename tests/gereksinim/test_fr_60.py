"""FR-60 [S] Şüpheli işlem izleme ve bildirim verisi

Parametrik AML kuralları (yükleme–çekim döngüsü, çok hesaba çekim) işlemi işaretler; inceleme sonucu ve STR verisi kaydedilir, bildirim outbox'a girer.

Kullanım:  python tests/gereksinim/test_fr_60.py
"""
from lxml import etree

from ortak import IBAN, main, test
from app.services import edoc  # noqa: E402


def ibans(n):
    """Denetim hanesi doğru n farklı Türk IBAN'ı."""
    for i in range(n):
        bban = f"0006100519786457{841000 + i:06d}"
        yield f"TR{98 - int(bban + '292700') % 97:02d}{bban}"


def multi(db):
    o = db.owner()
    db.credit(o, 500)
    for iban in ibans(3):
        db.withdraw(o, 10, iban=iban)
    return o, db.row("SELECT * FROM aml_case WHERE crm_account_id = %s AND rule_code = 'MULTI_ACCOUNT_WITHDRAWAL'", o)


@test("üç farklı hesaba çekim vaka açar; eşik parametredir")
def _(db):
    assert multi(db)[1]["status"] == "OPEN"
    db.run("UPDATE fraud_rule SET min_accounts = 5 WHERE rule_code = 'MULTI_ACCOUNT_WITHDRAWAL'")
    assert multi(db)[1] is None


@test("yükleme–çekim döngüsü: yüklenen paranın %80'den fazlası çekilince vaka")
def _(db):
    adv, o = db.advertiser(), db.owner()
    db.pay(db.campaign(adv, 100), db.community(o), 100)
    db.withdraw(o, 30)
    find = "SELECT count(*) FROM aml_case WHERE crm_account_id = %s AND rule_code = 'TOPUP_WITHDRAWAL_CYCLE'"
    assert db.val(find, o) == 0
    db.withdraw(o, 40)
    assert db.val(find, o) == 1


@test("inceleme sonucu kaydedilir; bildirim kararında STR verisi şifreli kuyruğa girer")
def _(db):
    o, case = multi(db)
    db.run("SELECT fn_aml_case_review(%s, 'REPORT', 'Örüntü açıklanamadı, bildirildi', %s)", case["aml_case_id"], db.admin)
    c = db.row("SELECT * FROM aml_case WHERE aml_case_id = %s", case["aml_case_id"])
    assert (c["status"], c["review_result"], c["reviewed_by"]) == ("REPORTED", "Örüntü açıklanamadı, bildirildi", db.admin) and c["str_queue_id"], c
    q = db.row("SELECT * FROM external_compliance_queue WHERE queue_id = %s", c["str_queue_id"])
    assert q["status"] == "PENDING" and q["payload_enc"] and "MULTI_ACCOUNT" in db.val("SELECT fn_outbox_payload(%s)", q["queue_id"]), q


@test("bildirim dosyası kişi, işlem ve gerekçeyle üretilir; sonucu finans göremez ve giremez")
def _(db):
    _o, case = multi(db)
    db.run("SELECT fn_aml_case_review(%s, 'REPORT', 'Örüntü açıklanamadı, bildirildi', %s)", case["aml_case_id"], db.admin)
    q = db.row("SELECT q.* FROM external_compliance_queue q JOIN aml_case ON str_queue_id = queue_id WHERE aml_case_id = %s", case["aml_case_id"])
    a = edoc.ADAPTERS[q["document_format"]]
    doc = edoc.loads(db.val("SELECT fn_edocument_job(%s)::text", q["queue_id"]))
    out = a.render(doc)
    x = etree.fromstring(out)
    assert not a.missing(doc) and not a.validate(out, doc), a.validate(out, doc)
    assert len(x.findall(".//Transaction")) == 3 and x.findtext("Grounds") == "Örüntü açıklanamadı, bildirildi" and x.find(".//BankAccount") is not None, out
    result = "SELECT fn_edocument_manual_result(%s, TRUE, 'MASAK-1', NULL, %s)"
    db.fails("42501", result, q["queue_id"], db.finance)
    assert db.val(result, q["queue_id"], db.staff("COMPLIANCE")) == "ACCEPTED"


if __name__ == "__main__":
    main("FR-60")
