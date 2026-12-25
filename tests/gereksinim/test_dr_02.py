"""DR-02 [M] Yargı alanı tablosu

Ülke kodu, beyan para birimi ve saat dilimi tutulur; kur kaynağı, vergi, saklama ve yükümlülük ayrı bağlı tablolardadır; hiyerarşi üst yargı alanı sütunuyla kurulur.

Kullanım:  python tests/gereksinim/test_dr_02.py
"""
from ortak import key, main, test


@test("beş ülkenin beyan para birimi ve saat dilimi")
def _(db):
    got = {r["i"]: (r["c"], r["z"]) for r in db.rows("SELECT iso_country_code i, reporting_currency c, time_zone z FROM jurisdiction WHERE level = 'COUNTRY'")}
    want = {"TR": ("TRY", "Europe/Istanbul"), "BR": ("BRL", "America/Sao_Paulo"), "RO": ("RON", "Europe/Bucharest"), "SA": ("SAR", "Asia/Riyadh")}
    assert {k: got[k] for k in want} == want and got["KZ"][0] == "KZT" and got["KZ"][1].startswith("Asia/"), got


@test("vergi, kur kaynağı, saklama ve yükümlülük ayrı tablolarda, jurisdiction'a bağlı")
def _(db):
    for t in ("tax_rule", "fx_source_assignment", "retention_policy", "entity_jurisdiction_obligation"):
        assert db.references(t, "jurisdiction"), t
    assert not {c for c in db.columns("jurisdiction") if any(w in c for w in ("rate", "provider", "retention", "vat"))}


@test("ülke → eyalet → belediye aynı tabloda")
def _(db):
    parent = db.country("BR")
    for level in ("STATE", "MUNICIPALITY"):
        parent = db.val("INSERT INTO jurisdiction (parent_jurisdiction_id, level, iso_country_code, subdivision_code, name, reporting_currency, time_zone, "
                        "residency_region) VALUES (%s, %s, 'BR', %s, 'Alt', 'BRL', 'America/Sao_Paulo', 'BR') RETURNING jurisdiction_id", parent, level, key())
    assert db.val("SELECT fn_country_of(%s)", parent) == db.country("BR")


if __name__ == "__main__":
    main("DR-02")
