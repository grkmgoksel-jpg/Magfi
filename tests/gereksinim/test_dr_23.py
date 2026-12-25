"""DR-23 [M] Hesap planı

account hesap kodu, türü, sahibi, para birimi ve durumunu tutar; her defter satırı bir hesaba bağlıdır; kalan kuruş yuvarlama hesabına yazılır.

Kullanım:  python tests/gereksinim/test_dr_23.py
"""
from ortak import main, test


@test("alanlar tam; defter satırı hesapsız yazılamaz")
def _(db):
    db.has("account", "account_code", "account_type", "owner_legal_entity_id", "owner_crm_account_id", "currency_code", "status")
    assert db.references("ledger_line", "account") and db.columns("ledger_line")["account_id"]["is_nullable"] == "NO"


@test("rapordaki hesap türleri tanımlı ve açılabiliyor")
def _(db):
    for kind in ("COMMISSION_INCOME", "TAX_PAYABLE", "FX_GAIN_LOSS", "FX_CLEARING", "ROUNDING"):
        r = db.row("SELECT * FROM account WHERE account_id = %s", db.val("SELECT fn_sys_account(%s, 'USD')", kind))
        assert (r["account_type"], r["currency_code"], r["status"]) == (kind, "USD", "ACTIVE") and r["owner_legal_entity_id"], r
    db.fails("23514", "INSERT INTO account (account_code, account_type, normal_side, owner_legal_entity_id, currency_code) "
                      "VALUES ('T-X', 'KEYFI', 'DEBIT', %s, 'USD')", db.entity)


@test("cüzdan hesabının sahibi zorunlu (23514); hesap kodu benzersiz (23505)")
def _(db):
    db.fails("23514", "INSERT INTO account (account_code, account_type, normal_side, owner_legal_entity_id, currency_code) "
                      "VALUES ('T-W', 'WALLET_AVAILABLE', 'CREDIT', %s, 'USD')", db.entity)
    code = db.val("SELECT account_code FROM account WHERE account_id = %s", db.val("SELECT fn_sys_account('CASH', 'USD')"))
    db.fails("23505", "INSERT INTO account (account_code, account_type, normal_side, owner_legal_entity_id, currency_code) "
                      "VALUES (%s, 'CASH', 'DEBIT', %s, 'USD')", code, db.entity)


if __name__ == "__main__":
    main("DR-23")
