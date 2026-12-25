"""FR-18 [M] Gerçekleşen kur farkı

Yükleme ile harcama/çekim kuru arasındaki fark fonksiyonel para biriminde otomatik hesaplanır ve ayrı muhasebe kalemi olur.

Kullanım:  python tests/gereksinim/test_fr_18.py
"""
import datetime

from ortak import main, test


@test("SEK 3,0'dan yazıldı, 3,3'ten çekildi: 400 × 0,3 = 120 TRY kâr, ayrı satırda")
def _(db):
    o = db.owner()
    db.rate("SEK", "TRY", 3, age="3 days")
    db.rate("SEK", "TRY", "3.3")
    db.rate("SEK", "NOK", 1)
    db.credit(o, 1000, "SEK", at=datetime.datetime.now(datetime.timezone.utc) - datetime.timedelta(days=2, hours=23))
    w = db.withdraw(o, 400, "SEK")
    db.run("SELECT fn_withdrawal_set_target(%s, 'NOK', %s)", w, o)
    t = db.complete(w, o)
    r = db.row("SELECT f.* FROM fx_ledger f JOIN journal_entry j USING (journal_entry_id) WHERE j.source_transaction_id = %s AND kind = 'REALIZED'", t)
    assert r and (r["amount"], r["functional_currency"], r["source_amount"]) == (120, "TRY", 400), r
    assert db.val("SELECT amount FROM financial_transaction WHERE transaction_id = %s", t) == 400, "ana tutar farktan etkilenmez"
    assert db.account_sum(t, "FX_GAIN_LOSS") == 120


@test("kur değişmediyse fark kaydı oluşmaz")
def _(db):
    o = db.owner()
    db.rate("DKK", "TRY", 6, age="3 days")
    db.credit(o, 100, "DKK")
    t = db.complete(db.withdraw(o, 100, "DKK"), o)
    assert not db.val("SELECT count(*) FROM fx_ledger JOIN journal_entry USING (journal_entry_id) WHERE source_transaction_id = %s AND amount <> 0", t)


if __name__ == "__main__":
    main("FR-18")
