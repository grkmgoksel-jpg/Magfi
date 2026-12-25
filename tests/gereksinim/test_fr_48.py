"""FR-48 [M] Belge yönü ve alıcı adına belge (self-billing)

Belgeyi düzenleyen ve alan taraf kayıtlıdır: Magfi faturası, sahibin faturası ya da Magfi'nin sahip adına düzenlediği belge; tür ülke ve statüye göre veridir.

Kullanım:  python tests/gereksinim/test_fr_48.py
"""

from ortak import main, test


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


@test("belge düzenlenmeyen ödemede sahibin faturası (ISSUED_BY_COUNTERPARTY) kaydedilir")
def _(db):
    o, docs = documents(db, "B2B", "NONE")
    assert set(docs) == {"INVOICE"}, docs
    d = db.row("SELECT * FROM v_owner_invoice_due WHERE crm_account_id = %s", o)
    assert d["amount"] == 80, d
    save = "SELECT fn_owner_invoice_record(%s, %s, fn_entity_today(%s), 16, %s, NULL, %s)"
    db.fails("42501", save, o, "AYS2026001", db.entity, [d["transaction_id"]], db.advertiser())
    db.fails("MG086", save, o, "", db.entity, [d["transaction_id"]], o)
    i = db.val(save, o, "AYS2026001", db.entity, [d["transaction_id"]], o)
    inv = db.row("SELECT * FROM invoice WHERE invoice_id = %s", i)
    assert (inv["direction"], inv["counterparty_id"], inv["net_amount"], inv["gross_amount"], inv["invoice_series_id"]) == ("ISSUED_BY_COUNTERPARTY", o, 80, 96, None), inv
    db.fails("MG086", save, o, "AYS2026002", db.entity, [d["transaction_id"]], o)
    t = db.pay(db.campaign(db.advertiser(), 100), db.community(o), 100)
    db.fails("MG087", save, o, "ays2026001", db.entity, [t], o)
    db.run("SELECT fn_owner_invoice_cancel(%s, 'Yanlış tutar', %s)", i, db.finance)
    assert db.val("SELECT count(*) FROM v_owner_invoice_due WHERE crm_account_id = %s", o) == 2


if __name__ == "__main__":
    main("FR-48")
