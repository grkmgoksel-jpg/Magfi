"""FR-55 [S] Ters ibraz itirazı, PSP ücretleri ve alacak silme

Kazanılan itirazda bloke ve borç ters kayıtla geri alınır; PSP ücretleri ayrı giderdir; mahsup edilemeyen borç maker-checker onayıyla yeni kayıtla silinir.

Kullanım:  python tests/gereksinim/test_fr_55.py
"""
import re

from ortak import gap, main, source, test


def disputed(db):
    adv, o = db.advertiser(), db.owner()
    c = db.campaign(adv, 100)
    db.pay(c, db.community(o), 100)
    db.complete(db.withdraw(o, 50), o)
    t = db.val("SELECT topup_id FROM topup JOIN wallet USING (wallet_id) WHERE crm_account_id = %s", adv)
    return adv, o, db.val("SELECT fn_topup_chargeback(%s, NULL, 'banka itirazı', %s)", t, db.finance)


@test("itiraz kazanılınca bloke ve borç geri alınır")
def _(db):
    _adv, o, cb = disputed(db)
    assert db.balance(o)[2] == 50
    db.run("SELECT fn_chargeback_resolve(%s, TRUE, 'PSP kabul etti', %s)", cb, db.finance)
    assert db.balance(o) == (30, 0, 0), db.balance(o)
    db.reconciled()


@test("PSP işlem ve ters ibraz ücretleri ayrı gider hesabına yazılır, müşteriye yansımaz")
def _(db):
    for kind, rate, fixed in (("TRANSACTION", 0.025, 0.30), ("CHARGEBACK", 0, 15)):
        db.run("DELETE FROM psp_fee_rule WHERE fee_type = %s AND currency_code = 'EUR'", kind)
        db.run("SELECT fn_psp_fee_rule_set(%s, 'EUR', %s, %s, fn_entity_today(%s), %s)", kind, rate, fixed, db.entity, db.finance)
    adv = db.advertiser()
    t = db.topup(adv, 200, "EUR")
    assert db.balance(adv, "EUR") == (200, 0, 0)
    db.run("SELECT fn_topup_chargeback(%s, NULL, 'banka itirazı', %s)", t, db.finance)
    fees = {r["fee_type"]: r for r in db.rows("SELECT f.*, a.account_type FROM psp_fee f JOIN ledger_line l USING (journal_entry_id) "
                                              "JOIN account a USING (account_id) WHERE f.topup_id = %s AND l.debit > 0", t)}
    assert float(fees["TRANSACTION"]["amount"]) == 5.30 and fees["TRANSACTION"]["account_type"] == "FEE_EXPENSE", fees
    total = db.val("SELECT sum(f.amount) FROM psp_fee f LEFT JOIN chargeback c USING (chargeback_id) WHERE f.fee_type = 'CHARGEBACK' AND c.topup_id = %s", t)
    assert total == 15, total


@test("silme kaydı iki farklı kişi ister (tablo kısıtı, 23514)")
def _(db):
    db.fails("23514", "INSERT INTO journal_entry (legal_entity_id, entry_date, entry_type, description, ticket_ref, created_by, approved_by) "
                      "VALUES (%s, current_date, 'WRITE_OFF', 'Tahsil edilemiyor', 'FIN-1', %s, %s)", db.entity, db.finance, db.finance)


@gap("topluluk sahibinin mahsup edilemeyen borcunu silecek akış yok")
def _():
    assert re.search(r"INSERT INTO journal_entry[^;]*'WRITE_OFF'", source("app/**/*.py", "db/migrations/*.sql")), "WRITE_OFF türünde kayıt yazan yol yok"


if __name__ == "__main__":
    main("FR-55")
