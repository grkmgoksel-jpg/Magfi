"""FR-53 [S] Kur teklifi ve kur sapma kontrolü

Teklif (kur, makas, tutar) tanımlı süre kilitlidir, süre dolunca yenisi gerekir; son geçerli kurdan fazla sapan kur kullanılmaz ve incelemeye alınır.

Kullanım:  python tests/gereksinim/test_fr_53.py
"""
import re

from ortak import gap, main, source, test


TCMB = """<Tarih_Date Tarih="{day}"><Currency CurrencyCode="SEK"><Unit>1</Unit><ForexBuying>{buy}</ForexBuying><ForexSelling>{buy}</ForexSelling></Currency></Tarih_Date>"""


def quoted(db):
    o = db.owner()
    db.rate("USD", "TRY", 40)
    db.credit(o, 100)
    w = db.withdraw(o, 50)
    q = db.row("SELECT * FROM fn_fx_quote_create(%s, 50, 'TRY', %s)", db.wallet(o), o)
    return o, w, q


@test("teklif süresince kur kilitlidir: kur değişse de teklifteki tutar uygulanır")
def _(db):
    o, w, q = quoted(db)
    assert q["target_amount"] == 2000 and q["expires_at"] > q["created_at"], q
    db.rate("USD", "TRY", 30, age="1 minute")
    assert db.val("SELECT fn_withdrawal_apply_quote(%s, %s, %s)", w, q["fx_quote_id"], o) == 2000


@test("süresi dolan teklif reddedilir (MG075), yeni teklif güncel kuru verir")
def _(db):
    o, w, q = quoted(db)
    db.run("UPDATE fx_quote SET created_at = now() - interval '1 hour', expires_at = now() - interval '1 minute' WHERE fx_quote_id = %s", q["fx_quote_id"])
    db.fails("MG075", "SELECT fn_withdrawal_apply_quote(%s, %s, %s)", w, q["fx_quote_id"], o)
    db.rate("USD", "TRY", 30, age="1 minute")
    q = db.row("SELECT * FROM fn_fx_quote_create(%s, 50, 'TRY', %s)", db.wallet(o), o)
    assert db.val("SELECT fn_withdrawal_apply_quote(%s, %s, %s)", w, q["fx_quote_id"], o) == 1500


@test("son kurdan %5'ten fazla sapan kur incelemeye alınır ve dönüşümde kullanılmaz")
def _(db):
    db.rate("SEK", "TRY", 4, age="20 hours")
    day = db.val("SELECT to_char(fn_entity_today(%s), 'DD.MM.YYYY')", db.entity)
    job = db.val("INSERT INTO data_exchange_job (direction, job_type, file_format, file_name, file_hash, requested_by) "
                 "VALUES ('IMPORT', 'FX_RATES_TCMB', 'XML', 'k.xml', repeat('9', 64), %s) RETURNING data_exchange_job_id", db.finance)
    db.run("SELECT fn_import_tcmb_xml(%s, %s::xml)", job, TCMB.format(day=day, buy="8.0"))
    r = db.row("SELECT review_status FROM fx_rate WHERE base_currency = 'SEK' AND rate = 8 AND rate_type = 'BUY'")
    assert r and r["review_status"] != "ACCEPTED", r
    assert db.val("SELECT rate FROM fn_fx_rate('SEK', 'TRY')") == 4


@gap("incelemeye alınan kuru onaylayacak ya da reddedecek ekran veya fonksiyon yok")
def _():
    code = source("app/**/*.py", "db/migrations/[1-9]*.sql")
    assert re.search(r"UPDATE fx_rate\s+SET\s+review_status", code), "review_status yalnız içe aktarımda yazılıyor"


if __name__ == "__main__":
    main("FR-53")
