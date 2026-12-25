"""FR-34 [M] CRM ve vergi profili

Vergisel statü, mukimlik, KYC durumu, komisyon segmenti ve risk bilgisi merkezi profilde, değişiklik tarihçesiyle tutulur.

Kullanım:  python tests/gereksinim/test_fr_34.py
"""
import re

from ortak import gap, key, main, source, test


@test("profil alanları tek tabloda")
def _(db):
    db.has("crm_account", "b2b_status", "tax_residence_country_id", "kyc_status", "segment", "risk_score", "residency_region")


@test("segment ve KYC değişikliği tarihçeye kimin yaptığıyla yazılır")
def _(db):
    o = db.owner()
    seg = f"VIP{key()}".upper()
    db.run("INSERT INTO commission_rule (segment, applies_to, rate, valid_period) VALUES (%s, 'COMMUNITY_OWNER', 0.1, daterange('2025-01-01', NULL))", seg)
    db.run("SELECT fn_account_set_segment(%s, %s, %s)", o, seg, db.finance)
    r = db.row("SELECT * FROM segment_history WHERE crm_account_id = %s ORDER BY segment_history_id DESC", o)
    assert (r["segment"], r["changed_by"]) == (seg, db.finance), r
    db.run("SELECT fn_kyc_set_status(%s, 'REJECTED', %s, 'belge okunmuyor', NULL)", o, db.admin)
    r = db.row("SELECT * FROM kyc_status_history WHERE crm_account_id = %s ORDER BY kyc_status_history_id DESC", o)
    assert (r["new_status"], r["changed_by"], r["reason"]) == ("REJECTED", db.admin, "belge okunmuyor"), r


@test("segmenti kişi kendisi değiştiremez (42501)")
def _(db):
    o = db.owner()
    db.fails("42501", "SELECT fn_account_set_segment(%s, 'STANDARD', %s)", o, o)


@gap("müşteriye segment (VIP, Ajans) atayacak ekran yok")
def _():
    assert "fn_account_set_segment" in source("app/**/*.py"), "uygulama segment fonksiyonunu çağırmıyor"


@gap("risk puanı hiçbir yerde hesaplanmıyor ya da girilmiyor")
def _():
    code = source("app/**/*.py", "db/migrations/[1-9]*.sql")
    assert re.search(r"risk_score\s*=(?!\s*NULL)", code), "risk_score yalnız tanımlanıyor ve anonimleştirmede siliniyor"


if __name__ == "__main__":
    main("FR-34")
