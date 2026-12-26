"""DR-01 [M] Referans tablolar ve standartlar

Para birimleri ISO 4217 kodu ve ondalıkla, ülkeler ISO 3166-1 alpha-2 koduyla tutulur; bütün tutar ve ülke sütunları bu tablolara yabancı anahtarla bağlıdır.

Kullanım:  python tests/gereksinim/test_dr_01.py
"""
from ortak import main, test


def unlinked(db, pattern, *targets):
    """Adı kalıba uyan, hedef tablolardan hiçbirine yabancı anahtarı olmayan sütunlar (bölümler ve görünümler hariç)."""
    return {f"{r['t']}.{r['c']}" for r in db.rows(
        "SELECT k.relname t, a.attname c FROM pg_class k JOIN pg_attribute a ON a.attrelid = k.oid AND a.attnum > 0 AND NOT a.attisdropped "
        "WHERE k.relnamespace = 'magfi'::regnamespace AND k.relkind IN ('r', 'p') AND NOT k.relispartition AND a.attname ~ %s "
        "AND NOT EXISTS (SELECT 1 FROM pg_constraint f WHERE f.contype = 'f' AND f.conrelid = k.oid AND f.confrelid = ANY (%s::text[]::regclass[]) AND a.attnum = ANY (f.conkey))",
        pattern, list(targets))}


@test("para birimi üç harfli ISO kodu, üç haneli sayı kodu ve ondalık basamakla tutulur")
def _(db):
    bad = db.rows("SELECT * FROM currency WHERE currency_code !~ '^[A-Z]{3}$' OR numeric_code !~ '^[0-9]{3}$' OR minor_unit NOT BETWEEN 0 AND 4")
    assert not bad and db.val("SELECT count(*) FROM currency") >= 7, bad


@test("ülkeler iki harfli ISO kodludur, aynı ülke iki kez tanımlanamaz")
def _(db):
    assert not db.rows("SELECT 1 FROM jurisdiction WHERE iso_country_code !~ '^[A-Z]{2}$'")
    db.fails("23505", "INSERT INTO jurisdiction (level, iso_country_code, name, reporting_currency, time_zone, residency_region) "
                      "VALUES ('COUNTRY', 'TR', 'Kopya', 'TRY', 'Europe/Istanbul', 'TR')")


@test("bütün para birimi sütunları currency tablosuna bağlıdır")
def _(db):
    assert unlinked(db, "currency", "currency") <= {"currency.currency_code"}, unlinked(db, "currency", "currency")


@test("bütün ülke ve yargı alanı sütunları jurisdiction ya da ISO 3166-1 ülke listesine bağlıdır")
def _(db):
    keys = {"jurisdiction.jurisdiction_id", "campaign_target_country.campaign_target_country_id"}   # tabloların kendi anahtarı
    free = unlinked(db, "country|jurisdiction_id$", "jurisdiction", "iso_country") - keys
    assert not free, free


@test("uydurma ülke kodu (ZZ) reddedilir (23503); faaliyet gösterilmeyen gerçek ülkenin kartı kabul edilir")
def _(db):
    assert db.val("SELECT count(*) FROM iso_country") == 249
    t = db.pending_topup(db.advertiser(), 50)
    db.fails("23503", "UPDATE topup SET card_country = 'ZZ' WHERE topup_id = %s", t)
    db.fails("23503", "UPDATE edocument_format SET country_code = 'ZZ' WHERE country_code = 'BR'")
    db.fails("23503", "INSERT INTO jurisdiction (level, iso_country_code, name, reporting_currency, time_zone, residency_region) "
                      "VALUES ('COUNTRY', 'ZZ', 'Uydurma', 'USD', 'UTC', 'EU')")
    assert not db.country("JP"), "sınama için faaliyet gösterilmeyen bir ülke seçin"
    db.run("UPDATE topup SET card_country = 'JP' WHERE topup_id = %s", t)


if __name__ == "__main__":
    main("DR-01")
