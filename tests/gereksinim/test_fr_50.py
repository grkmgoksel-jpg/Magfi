"""FR-50 [S] Müşteri tarafından kesilen stopaj belgesi takibi

Beklenen belge kaydı açılır; alınınca ya da süresi aşılınca durum güncellenir, uyum sorumlusuna uyarı gider; belgeli stopaj mahsup edilebilir alacak olarak döneme bağlanır.

Kullanım:  python tests/gereksinim/test_fr_50.py
"""
from ortak import main, test


def withheld(db):
    """Suudi reklamveren %5 stopaj keser; beklenen belge kaydı döner."""
    db.run("INSERT INTO tax_rule (rule_code, version, jurisdiction_id, tax_type, tax_class, customer_status, rate, base_method, liable_party, reason_code, "
           "place_of_supply_basis, valid_period) VALUES ('T-SA', 1, %s, 'WHT', 'LINE', 'B2B', 0.05, 'NET', 'CUSTOMER', 'STANDARD', 'ADVERTISER_COUNTRY', "
           "daterange('2025-01-01', NULL))", db.country("SA"))
    db.run("INSERT INTO contact_point (crm_account_id, channel, address_enc, address_hash, is_verified, verified_at) "
           "VALUES (%s, 'EMAIL', pgp_sym_encrypt('f@test', fn_data_key()), repeat('e', 64), TRUE, now())", db.finance)
    adv = db.advertiser("SA", email=True)
    t = db.pay(db.campaign(adv, 1000, "SAR"), db.community(db.owner(), "SAR"), 1000)
    return adv, t, lambda: db.row("SELECT w.* FROM withholding_certificate w JOIN tax_line l ON l.tax_line_id = w.tax_line_id WHERE l.transaction_id = %s", t)


@test("müşteri stopajı beklenen belge kaydı açar")
def _(db):
    _adv, _t, cert = withheld(db)
    c = cert()
    assert c["status"] == "EXPECTED" and c["tax_amount"] == 50 and c["expected_by"] > c["period_month"], c


@test("süre aşılınca OVERDUE olur; müşteriye ve sorumluya bildirim gider")
def _(db):
    adv, _t, cert = withheld(db)
    db.run("UPDATE withholding_certificate SET expected_by = current_date - 1 WHERE withholding_certificate_id = %s", cert()["withholding_certificate_id"])
    db.run("SELECT fn_wht_mark_overdue()")
    assert cert()["status"] == "OVERDUE"
    told = {r["crm_account_id"] for r in db.rows("SELECT crm_account_id FROM notification WHERE template_code IN ('WHT_CERT_MISSING', 'WHT_CERT_OVERDUE')")}
    assert {adv, db.finance} <= told, told


@test("alınan belge numarasıyla kaydedilir ve mahsup dönemine bağlanır")
def _(db):
    adv, _t, cert = withheld(db)
    month = cert()["period_month"]
    p = db.val("INSERT INTO accounting_period (legal_entity_id, period_type, period) VALUES (%s, 'TAX', daterange(%s::date, (%s::date + interval '1 month')::date)) "
               "RETURNING accounting_period_id", db.entity, month, month)
    db.run("SELECT fn_wht_record_certificate(%s, %s, 'SAR', 'ZATCA-778', current_date, %s)", adv, month, db.finance)
    c = cert()
    assert (c["status"], c["document_ref"], c["offset_period_id"]) == ("RECEIVED", "ZATCA-778", p), c


@test("süre ülke parametresidir; aşılınca uyarı uyum sorumlusuna da gider")
def _(db):
    cmp = db.staff("COMPLIANCE")
    db.run("INSERT INTO contact_point (crm_account_id, channel, address_enc, address_hash, is_verified, verified_at) "
           "VALUES (%s, 'EMAIL', pgp_sym_encrypt('u@test', fn_data_key()), repeat('d', 64), TRUE, now())", cmp)
    db.run("SELECT fn_country_period_set(%s, 30, 10, %s)", db.country("SA"), db.finance)
    c = withheld(db)[2]()
    assert c["expected_by"].day == 10 and c["expected_by"] > c["period_month"], c
    db.run("UPDATE withholding_certificate SET expected_by = current_date - 1 WHERE withholding_certificate_id = %s", c["withholding_certificate_id"])
    db.run("SELECT fn_wht_mark_overdue()")
    assert db.val("SELECT count(*) FROM notification WHERE crm_account_id = %s AND template_code = 'WHT_CERT_OVERDUE'", cmp) == 1


if __name__ == "__main__":
    main("FR-50")
