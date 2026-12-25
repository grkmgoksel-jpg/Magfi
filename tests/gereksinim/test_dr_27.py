"""DR-27 [S] Belge takip tabloları

withholding_certificate ve residency_certificate; belge dosyaları veri ikamet bölgesine uygun saklanır.

Kullanım:  python tests/gereksinim/test_dr_27.py
"""
from ortak import gap, main, test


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


@gap("belgelerin dosyası yüklenemiyor; yalnız numarası saklanıyor")
def _(db):
    for t in ("withholding_certificate", "residency_certificate"):
        assert any("content" in c or "file" in c for c in db.columns(t)), t


if __name__ == "__main__":
    main("DR-27")
