"""FR-66 [S] İçe aktarım (xls/xml)

TCMB XML'i ve ekstre (xlsx/csv) içe alınır; aynı dosya iki kez alınamaz; hatalı satır işi durdurmaz, satır numarası ve hata koduyla raporlanır.

Kullanım:  python tests/gereksinim/test_fr_66.py
"""
import datetime
import io
import openpyxl

from ortak import key, main, test
from app import db as appdb  # noqa: E402
from app.services import transfer  # noqa: E402


def importer(db, fn, content, name):
    """İçe aktarmayı testin transaction'ında, uygulamanın hata çevirisi olmadan çalıştırır."""
    original = appdb.run

    def run(_routine, work, *_a, **_k):
        with db.conn.transaction():
            return work(db.conn.cursor())
    appdb.run = run
    try:
        return db.row("SELECT * FROM data_exchange_job WHERE data_exchange_job_id = %s", fn(content, name, db.finance))
    finally:
        appdb.run = original


def errors(db, job):
    return db.rows("SELECT row_no, field_name, sqlstate FROM data_exchange_error WHERE data_exchange_job_id = %s ORDER BY row_no", job["data_exchange_job_id"])


def twice(db, fn, content, name):
    try:
        importer(db, fn, content, name)
    except Exception as e:  # noqa: BLE001
        assert getattr(e, "sqlstate", "") == "23505", e
    else:
        raise AssertionError("aynı dosya ikinci kez alındı")


@test("S31: TCMB XML'inde doğru kur yüklenir, hatalı satır raporlanır, ikinci yükleme reddedilir")
def _(db):
    day = db.val("SELECT to_char(fn_entity_today(%s), 'DD.MM.YYYY')", db.entity)
    row = '<Currency CurrencyCode="{}"><Unit>1</Unit><ForexBuying>{}</ForexBuying><ForexSelling>{}</ForexSelling></Currency>'
    xml = f'<Tarih_Date Tarih="{day}">{row.format("SEK", "4.10", "4.20")}{row.format("NOK", "abc", "abc")}</Tarih_Date>'.encode()
    job = importer(db, transfer.import_tcmb, xml, "bugun.xml")
    assert job["status"] == "COMPLETED_WITH_ERRORS" and job["ok_rows"] >= 1 and job["error_rows"] >= 1, job
    assert db.val("SELECT count(*) FROM fx_rate WHERE base_currency = 'SEK' AND rate = 4.10") == 1
    e = errors(db, job)
    assert e and all(x["row_no"] and x["sqlstate"].startswith("MGI") for x in e), e
    twice(db, transfer.import_tcmb, xml, "kopya.xml")


@test("xlsx ve csv ekstrede hatalı satırlar satır no ve kodla raporlanır, diğerleri işlenir")
def _(db):
    rows = [["psp_reference", "amount", "currency", "value_date"], [key(), 10, "USD", datetime.date(2026, 12, 1)],
            [key(), "on", "USD", "2026-12-01"], [key(), 5, "ZZZ", "2026-12-01"]]
    wb = openpyxl.Workbook()
    for r in rows:
        wb.active.append(r)
    buf = io.BytesIO()
    wb.save(buf)
    csv = "\n".join(",".join(map(str, r)) for r in rows).encode()
    for content, name in ((buf.getvalue(), "e.xlsx"), (csv, "e.csv")):
        job = importer(db, transfer.import_psp_statement, content, name)
        assert (job["total_rows"], job["ok_rows"], job["error_rows"], job["status"]) == (3, 1, 2, "COMPLETED_WITH_ERRORS"), job
        assert [(e["row_no"], e["sqlstate"]) for e in errors(db, job)] == [(3, "MGI01"), (4, "MGI02")], errors(db, job)
        twice(db, transfer.import_psp_statement, content, name)


if __name__ == "__main__":
    main("FR-66")
