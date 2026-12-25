"""DR-28 [S] Dış mutabakat tabloları

psp_statement ve psp_statement_line kaynak, dosya özeti, satır tutarı, para birimi, eşleşen defter satırı ve durumu tutar.

Kullanım:  python tests/gereksinim/test_dr_28.py
"""
from ortak import main, test


@test("alanlar tam; satır defter satırına ve düzeltme kaydına bağlanabilir")
def _(db):
    db.has("psp_statement", "psp_code", "file_hash", "statement_date")
    db.has("psp_statement_line", "amount", "currency_code", "matched_ledger_line_id", "match_status", "resolution_entry_id")
    assert db.references("psp_statement_line", "ledger_line") and db.references("psp_statement_line", "journal_entry")


@test("aynı dosya özeti ikinci kez yazılamaz (23505); tanımsız durum reddedilir")
def _(db):
    sql = ("INSERT INTO psp_statement (psp_code, file_name, file_hash, statement_date, currency_code) VALUES ('T', %s, repeat('c', 64), current_date, 'USD') "
           "RETURNING psp_statement_id")
    s = db.val(sql, "a.csv")
    db.fails("23505", sql, "b.csv")
    db.fails("23514", "INSERT INTO psp_statement_line (psp_statement_id, line_no, psp_reference, amount, currency_code, value_date, match_status) "
                      "VALUES (%s, 1, 'X', 1, 'USD', current_date, 'KEYFI')", s)


if __name__ == "__main__":
    main("DR-28")
