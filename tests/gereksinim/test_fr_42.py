"""FR-42 [C] DAC7 ve AB B2B raporlama verisi

Kapsamda ise AB'de yerleşik satıcıların verileri yıllık raporlanır; ters yükümlülüklü AB içi B2B işlemler ayrıca raporlanır.

Kullanım:  python tests/gereksinim/test_fr_42.py
"""
from lxml import etree

from ortak import main, test
from app.services import edoc  # noqa: E402


def romanian(db, status, vat=None):
    o = db.owner("RO", status)
    if vat:
        db.run("SELECT fn_tax_id_record(%s, %s, 'VIES', 'VALID', 'ref')", o, vat)
    return o, db.pay(db.campaign(db.advertiser(), 20000, "RON"), db.community(o, "RON", "RO"), 20000)


@test("AB B2B raporunda yalnız ters yükümlülüklü işlem görünür")
def _(db):
    (_, rc), (_, std) = romanian(db, "B2B", "RO14399840"), romanian(db, "B2C")
    r = db.rows("SELECT * FROM v_eu_b2b_reverse_charge WHERE transaction_id IN (%s, %s)", rc, std)
    assert [x["transaction_id"] for x in r] == [rc] and r[0]["customer_vat_number"] == "RO14399840", r


@test("DAC7: kapsam kapalıyken boş; açılınca AB satıcısı yıllık kazancıyla listelenir, Türkiye'deki listelenmez")
def _(db):
    db.rate("EUR", "RON", 5, "BNR")
    db.rate("EUR", "RON", 5, "TCMB")
    db.rate("RON", "EUR", "0.2", "BNR")
    db.rate("RON", "EUR", "0.2", "TCMB")
    o, _t = romanian(db, "B2C")
    tr = db.owner(status="B2C")
    db.pay(db.campaign(db.advertiser(), 100), db.community(tr), 100)
    year = db.val("SELECT extract(year FROM fn_entity_today(%s))::int", db.entity)
    assert not db.rows("SELECT * FROM fn_dac7_sellers(%s)", year)
    db.run("SELECT fn_dac7_set_scope(%s, TRUE, 'Kapsam analizi sonucu', %s)", year, db.finance)
    r = db.rows("SELECT * FROM fn_dac7_sellers(%s)", year)
    ids = {x["crm_account_id"] for x in r}
    assert o in ids and tr not in ids and all(x["address_country"] == "RO" and x["total_consideration"] for x in r), r


@test("DAC7 kuyruğa biçimiyle girer; dosyada satıcı, çeyrekler ve hesap bulunur, eksik bilgi bildirilir")
def _(db):
    for a, b, r in (("EUR", "RON", 5), ("RON", "EUR", "0.2")):
        db.rate(a, b, r, "BNR")
        db.rate(a, b, r, "TCMB")
    o, _t = romanian(db, "B2C")
    year = db.val("SELECT extract(year FROM fn_entity_today(%s))::int", db.entity)
    db.run("SELECT fn_dac7_set_scope(%s, TRUE, 'Kapsam analizi sonucu', %s)", year, db.finance)
    db.run("SELECT fn_dac7_enqueue(%s, %s)", year, db.finance)
    q = db.row("SELECT * FROM external_compliance_queue WHERE reference_type = 'DAC7_SELLER_YEAR' AND reference_id = %s", o)
    a, doc = edoc.ADAPTERS[q["document_format"]], edoc.loads(db.val("SELECT fn_edocument_job(%s)::text", q["queue_id"]))
    assert any("adresi" in m for m in a.missing(doc)), a.missing(doc)
    doc["amounts"][0].update(address="Strada Lunga 1, Brasov", iban="RO49AAAA1B31007593840000", birth_date="1990-01-02", seller_name="Ion Pop")
    out = a.render(doc)
    x = etree.fromstring(out)
    assert not a.missing(doc) and not a.validate(out, doc), (a.missing(doc), a.validate(out, doc))
    ns = {"d": "urn:oecd:ties:dpi:v1"}
    assert x.findtext(".//d:BirthDate", namespaces=ns) == "1990-01-02" and len(x.findall(".//d:Consideration/*", ns)) == 4, out


if __name__ == "__main__":
    main("FR-42")
