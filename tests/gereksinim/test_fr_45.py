"""FR-45 [M] Saklama süresi koruması

Süresi dolmamış finansal kayıt silinemez ve değiştirilemez; yetki ve tetikleyiciyle zorlanır.

Kullanım:  python tests/gereksinim/test_fr_45.py
"""
from ortak import main, test


@test("yönetici bağlantısında bile finansal kayıt silinemez/değiştirilemez (MG005)")
def _(db):
    db.obligation("TR", is_withholding_agent=True)
    t = db.pay(db.campaign(db.advertiser(), 100), db.community(db.owner(status="B2C")), 100)
    for table in ("financial_transaction", "tax_line", "invoice_line"):
        db.fails("MG005", f"DELETE FROM {table} WHERE transaction_id = %s", t)
    db.fails("MG005", "UPDATE tax_line SET tax_amount = 0 WHERE transaction_id = %s", t)
    db.fails("MG005", "DELETE FROM journal_entry WHERE source_transaction_id = %s", t)
    db.fails("MG005", "UPDATE ledger_line SET debit = debit + 1 WHERE debit > 0")


@test("işlemi olan hesap ve süresi dolmamış KYC belgesi silinemez (MG042)")
def _(db):
    o = db.owner()
    db.pay(db.campaign(db.advertiser(), 100), db.community(o), 100)
    db.fails("MG042", "DELETE FROM crm_account WHERE crm_account_id = %s", o)
    d = db.val("SELECT fn_kyc_upload(%s, 'IDENTITY', 'k.pdf', 'application/pdf', '%%PDF-1.4 a'::bytea)", o)
    db.fails("MG042", "DELETE FROM kyc_document WHERE kyc_document_id = %s", d)


@test("uygulama rolünün silme ve değiştirme yetkisi hiç yok (42501)")
def _(db):
    with db.role():
        for sql in ("DELETE FROM ledger_line", "UPDATE ledger_line SET debit = 1", "DELETE FROM tax_line", "UPDATE tax_line SET rate = 0"):
            db.fails("42501", sql)


if __name__ == "__main__":
    main("FR-45")
