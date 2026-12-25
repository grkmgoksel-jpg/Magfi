"""DR-29 [S] AML vaka tablosu

aml_case tetikleyen kural, kullanıcı, ilgili işlem, durum, inceleme sonucu ve şüpheli işlem bildirimi referansını tutar.

Kullanım:  python tests/gereksinim/test_dr_29.py
"""
from ortak import main, test


@test("alanlar ve bağlantılar tam")
def _(db):
    db.has("aml_case", "rule_code", "crm_account_id", "transaction_id", "status", "review_result", "str_queue_id")
    for target in ("crm_account", "financial_transaction", "external_compliance_queue"):
        assert db.references("aml_case", target), target


@test("bildirim referansı olmadan REPORTED yazılamaz (23514)")
def _(db):
    c = db.val("INSERT INTO aml_case (rule_code, crm_account_id, status) VALUES ('MULTI_ACCOUNT_WITHDRAWAL', %s, 'OPEN') RETURNING aml_case_id", db.owner())
    db.fails("23514", "UPDATE aml_case SET status = 'REPORTED' WHERE aml_case_id = %s", c)


if __name__ == "__main__":
    main("DR-29")
