"""DR-22 [M] Veri ikamet bölgesi

Kişisel veri tabloları ve e-fatura arşivi ikamet bölgesini tutar; finansal tablolar kişiye takma adlı hesap kimliğiyle referans verir.

Kullanım:  python tests/gereksinim/test_dr_22.py
"""
from ortak import main, test


@test("bölge sütunu hesapta, cüzdanda, faturada, stopaj belgesinde ve kuyrukta; bölge tablosuna bağlı")
def _(db):
    for t in ("crm_account", "wallet", "invoice", "withholding_certificate", "external_compliance_queue"):
        db.has(t, "residency_region")
        assert db.references(t, "data_region"), t


@test("finansal tablolarda ad, e-posta, vergi no gibi kişisel sütun yok")
def _(db):
    for t in ("financial_transaction", "ledger_line", "journal_entry", "wallet", "topup", "escrow_account", "fx_ledger"):
        bad = [c for c in db.columns(t) if any(w in c for w in ("full_name", "display_name", "email", "phone", "tax_number", "address", "birth"))]
        assert not bad, (t, bad)


@test("hesabın dışa verilen kimliği rastgele bir takma addır")
def _(db):
    a, b = (db.val("SELECT public_ref::text FROM crm_account WHERE crm_account_id = %s", db.advertiser()) for _i in range(2))
    assert a != b and len(a) >= 32, (a, b)


@test("bölge sütunu olmayan kişisel veri tabloları bölgeye zorunlu bağla ulaşır: hesap ya da cüzdan üzerinden")
def _(db):
    for t, via, target in (("contact_point", "crm_account_id", "crm_account"), ("kyc_document", "crm_account_id", "crm_account"),
                           ("document_file", "crm_account_id", "crm_account"), ("data_subject_request", "crm_account_id", "crm_account"),
                           ("notification", "crm_account_id", "crm_account"), ("withdrawal", "wallet_id", "wallet")):
        assert db.references(t, target), (t, target)
        assert db.columns(t)[via]["is_nullable"] == "NO", (t, via)
        assert db.columns(target)["residency_region"]["is_nullable"] == "NO", target


@test("kişisel veri sütunu olan her tablo bölgesini hangi yoldan bulduğunu bildirir (pii_column)")
def _(db):
    for r in db.rows("SELECT DISTINCT table_name, region_via FROM pii_column"):
        need = {"SELF": "residency_region", "ACCOUNT": "crm_account_id", "WALLET": "wallet_id", "JURISDICTION": "jurisdiction_id"}[r["region_via"]]
        db.has(r["table_name"], need)


if __name__ == "__main__":
    main("DR-22")
