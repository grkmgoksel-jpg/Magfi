"""DR-27 [S] Belge takip tabloları

withholding_certificate ve residency_certificate; belge dosyaları veri ikamet bölgesine uygun saklanır.

Kullanım:  python tests/gereksinim/test_dr_27.py
"""
from ortak import main, test


@test("stopaj belgesi: ilgili vergi satırı, durum ve bekleme süresi; tarihsiz ve numarasız RECEIVED yazılamaz")
def _(db):
    db.has("withholding_certificate", "tax_line_id", "status", "expected_by", "received_on", "document_ref", "residency_region")
    assert db.references("withholding_certificate", "tax_line")
    db.obligation("TR", is_withholding_agent=True)
    t = db.pay(db.campaign(db.advertiser(), 100), db.community(db.owner(status="B2C")), 100)
    w = db.val("SELECT withholding_certificate_id FROM withholding_certificate w JOIN tax_line l ON l.tax_line_id = w.tax_line_id WHERE l.transaction_id = %s", t)
    db.fails("23514", "UPDATE withholding_certificate SET status = 'RECEIVED' WHERE withholding_certificate_id = %s", w)


@test("mukimlik belgesi: hesap, ülke, geçerlilik ve belge referansı; çakışan aralık reddedilir")
def _(db):
    db.has("residency_certificate", "crm_account_id", "country_id", "valid_period", "document_ref")
    o = db.owner()
    sql = "SELECT fn_residency_save(%s, NULL, %s, '2026-01-01', '2026-12-31', '2026-01-05', 'RO-1', %s)"
    db.run(sql, o, db.country("RO"), o)
    db.fails("MG051", sql, o, db.country("RO"), o)


@test("belge dosyaları şifreli saklanır, veri bölgesi kuralına girer; yalnız sahibi ve görevli açar")
def _(db):
    assert db.val("SELECT count(*) FROM pii_column WHERE table_name = 'document_file' AND column_name = 'content_enc'") == 1
    o = db.owner(status="B2C")
    add = "SELECT fn_document_file_add(%s, %s, 'belge.pdf', %s, %s, %s)"
    db.fails("MG038", add, o, "RESIDENCY", "application/octet-stream", b"MZ", o)
    db.fails("MG018", add, o, "RESIDENCY", "application/pdf", b"%PDF-1.4 gizli", db.advertiser())
    f = db.val(add, o, "RESIDENCY", "application/pdf", b"%PDF-1.4 gizli", o)
    assert b"gizli" not in bytes(db.val("SELECT content_enc FROM document_file WHERE document_file_id = %s", f))
    read = "SELECT content FROM fn_document_file_get(%s, %s)"
    assert bytes(db.val(read, f, o)) == bytes(db.val(read, f, db.finance)) == b"%PDF-1.4 gizli"
    assert db.row(read, f, db.advertiser()) is None and db.row(read, f, db.staff("AUDITOR")) is None
    c = db.val("SELECT fn_residency_save(%s, NULL, %s, '2026-01-01', '2026-12-31', '2026-01-05', 'RO-1', %s)", o, db.country("RO"), o)
    db.run("SELECT fn_residency_file_set(%s, %s, %s)", c, f, o)
    assert db.val("SELECT document_file_id FROM residency_certificate WHERE residency_certificate_id = %s", c) == f


@test("stopaj belgesinin dosyası finansın işlediği satırlara bağlanır")
def _(db):
    db.obligation("TR", is_withholding_agent=True)
    o = db.owner(status="B2C")
    db.pay(db.campaign(db.advertiser(), 100), db.community(o), 100)
    g = db.row("SELECT period_month, currency_code FROM withholding_certificate WHERE community_owner_id = %s", o)
    db.run("SELECT fn_wht_record_certificate(%s, %s, %s, 'THK-1', current_date, %s)", o, g["period_month"], g["currency_code"], db.finance)
    f = db.val("SELECT fn_document_file_add(%s, 'WITHHOLDING', 'thk.pdf', 'application/pdf', %s, %s)", o, b"%PDF-1.4 thk", db.finance)
    assert db.val("SELECT fn_wht_file_set(%s, %s, %s, 'THK-1', %s, %s)", o, g["period_month"], g["currency_code"], f, db.finance) == 1


if __name__ == "__main__":
    main("DR-27")
