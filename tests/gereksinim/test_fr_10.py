"""FR-10 [M] Kısmi ve tam iade

Harcanmamış bakiye iade edilir, işlem ücreti hesaplanır, vergi satırı ters kayıtla düzeltilir, iade faturaya bağlı düzeltme belgesiyle belgelenir.

Kullanım:  python tests/gereksinim/test_fr_10.py
"""
from ortak import key, main, test


REFUND = "SELECT fn_topup_refund('TEST', %s, %s, %s, 'Müşteri talebi', %s)"


@test("40 USD kısmi, kalan 60 USD tam iade; durumlar ve bakiye")
def _(db):
    adv = db.advertiser()
    t = db.topup(adv, 100)
    for amount, status, left in ((40, "REFUNDED_PARTIAL", 60), (60, "REFUNDED_FULL", 0)):
        db.run(REFUND, key(), t, amount, adv)
        assert db.val("SELECT status FROM topup WHERE topup_id = %s", t) == status
        assert db.balance(adv) == (left, 0, 0)
    db.reconciled()


@test("harcanan ya da yüklenenden fazla tutar iade edilemez")
def _(db):
    adv = db.advertiser()
    t = db.topup(adv, 100)
    db.fails("MG033", REFUND, key(), t, 101, adv)
    c = db.val("SELECT fn_campaign_create(%s, 'Kampanya', 'USD', 70, now(), now() + interval '1 day')", adv)
    db.run("SELECT fn_campaign_fund('TEST', %s, %s, 70, %s)", key(), c, adv)
    db.fails("MG001", REFUND, key(), t, 50, adv)


@test("iade, yükleme belgesine bağlı REFUND düzeltme belgesi üretir")
def _(db):
    db.series("PREPAYMENT")
    adv = db.advertiser()
    t = db.topup(adv, 100)
    inv = db.val("SELECT invoice_id FROM invoice WHERE topup_id = %s AND document_type = 'PREPAYMENT'", t)
    assert inv, "yükleme belgesi yok"
    db.run(REFUND, key(), t, 40, adv)
    n = db.row("SELECT * FROM credit_note WHERE original_invoice_id = %s", inv)
    assert n and n["reason"] == "REFUND" and n["net_amount"] + n["tax_amount"] == 40, n


@test("iade ücreti kuralı uygulanır ve kural sürümü işleme yazılır")
def _(db):
    adv = db.advertiser()
    rule = db.val("SELECT fn_limit_rule_set('REFUND', NULL, NULL, 'USD', 0, NULL, NULL, NULL, 0.05, 0, current_date, %s)", db.finance)
    t = db.topup(adv, 100)
    db.run(REFUND, key(), t, 40, adv)
    r = db.row("SELECT fee_amount, limit_fee_rule_id FROM financial_transaction WHERE topup_id = %s AND transaction_type = 'REFUND'", t)
    assert (r["fee_amount"], r["limit_fee_rule_id"]) == (2, rule), r


if __name__ == "__main__":
    main("FR-10")
