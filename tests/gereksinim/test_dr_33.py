"""DR-33 [S] İçe/dışa aktarım tabloları

data_exchange_job (yön, tür, dosya özeti, satır sayıları, durum) ve data_exchange_error (satır no, alan, hata kodu).

Kullanım:  python tests/gereksinim/test_dr_33.py
"""
from ortak import main, test


def job(db, file_hash, direction="IMPORT"):
    return ("INSERT INTO data_exchange_job (direction, job_type, file_format, file_name, file_hash, requested_by) "
            "VALUES (%s, 'PSP_STATEMENT', 'CSV', 'a.csv', %s, %s) RETURNING data_exchange_job_id", direction, file_hash, db.finance)


@test("alanlar tam; hata satırı işe ve hata kodu tablosuna bağlı")
def _(db):
    db.has("data_exchange_job", "direction", "job_type", "file_format", "file_hash", "status", "total_rows", "ok_rows", "error_rows")
    db.has("data_exchange_error", "data_exchange_job_id", "row_no", "field_name", "raw_value", "sqlstate", "message")
    assert db.references("data_exchange_error", "data_exchange_job") and db.references("data_exchange_error", "error_code")


@test("özetsiz içe aktarım ve aynı dosya reddedilir; tanımsız hata kodu yazılamaz")
def _(db):
    db.fails("23514", *job(db, None))
    j = db.val(*job(db, "d" * 64))
    db.fails("23505", *job(db, "d" * 64))
    db.fails("23503", "INSERT INTO data_exchange_error (data_exchange_job_id, row_no, sqlstate, message) VALUES (%s, 1, 'ZZ999', 'x')", j)


if __name__ == "__main__":
    main("DR-33")
