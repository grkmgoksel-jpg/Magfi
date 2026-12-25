"""FR-48 [M] Belge yönü ve alıcı adına belge (self-billing)

Belgeyi düzenleyen ve alan taraf kayıtlıdır: Magfi faturası, sahibin faturası ya da Magfi'nin sahip adına düzenlediği belge; tür ülke ve statüye göre veridir.

Kullanım:  python tests/gereksinim/test_fr_48.py
"""
import re

from ortak import gap, main, source, test


def documents(db, status, kind):
    today = db.val("SELECT fn_jurisdiction_today(%s)", db.country("TR"))
    db.run("SELECT fn_payout_document_rule_set(%s, %s, %s, %s, %s)", db.country("TR"), status, kind, today, db.finance)
    o = db.owner(status=status)
    t = db.pay(db.campaign(db.advertiser(), 100), db.community(o), 100)
    return o, {r["document_type"]: r for r in db.rows("SELECT i.* FROM invoice i JOIN invoice_line l USING (invoice_id) WHERE l.transaction_id = %s", t)}


@test("bireysel sahipte gider pusulası, şirkette alıcı adına fatura; ikisi de sahip adına ve ayrı seride")
def _(db):
    for status, kind in (("B2C", "EXPENSE_VOUCHER"), ("B2B", "SELF_BILLED")):
        o, docs = documents(db, status, kind)
        d = docs[kind]
        assert (d["direction"], d["counterparty_id"], d["legal_entity_id"], d["net_amount"]) == ("ISSUED_ON_BEHALF", o, db.entity, 80), d
        assert docs["INVOICE"]["direction"] == "ISSUED_BY_MAGFI" and docs["INVOICE"]["invoice_series_id"] != d["invoice_series_id"], docs


@test("belge türü veridir ve yalnız finans değiştirir")
def _(db):
    today = db.val("SELECT fn_jurisdiction_today(%s)", db.country("TR"))
    db.fails("42501", "SELECT fn_payout_document_rule_set(%s, 'B2B', 'NONE', %s, %s)", db.country("TR"), today, db.advertiser())


@gap("topluluk sahibinin Magfi'ye kestiği fatura (ISSUED_BY_COUNTERPARTY) kaydedilemiyor")
def _():
    code = source("app/**/*.py", "db/migrations/[1-9]*.sql")
    assert re.search(r"INSERT INTO invoice\b[^;]*ISSUED_BY_COUNTERPARTY", code), "bu yönde belge yazan akış yok"


if __name__ == "__main__":
    main("FR-48")
