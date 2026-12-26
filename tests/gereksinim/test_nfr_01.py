"""NFR-01 [M] Uçtan uca izlenebilirlik

Her cüzdan bakiyesi defterden yeniden hesaplanır; her defter satırı kaynak işleme, kullanılan kura ve ilgili vergi kuralına referans verir.

Kullanım:  python tests/gereksinim/test_nfr_01.py
"""
import re

from ortak import main, test


def spend(db):
    db.obligation("TR", is_withholding_agent=True)
    db.rate("USD", "TRY", 40)
    o = db.owner(status="B2C")
    return o, db.pay(db.campaign(db.advertiser(), 100), db.community(o, "TRY"), 100)


LINES = ("SELECT a.account_type t, l.fx_rate_id, l.tax_rule_id, j.source_transaction_id FROM journal_entry j JOIN ledger_line l USING (journal_entry_id) "
         "JOIN account a USING (account_id) WHERE j.source_transaction_id = %s")


@test("cüzdanın üç bileşeni de defter toplamından aynen çıkar")
def _(db):
    o, _t = spend(db)
    db.withdraw(o, 1000, "TRY")
    w = db.row("SELECT * FROM wallet WHERE wallet_id = %s", db.wallet(o, "TRY"))
    for part, sign in (("available", 1), ("held", 1), ("receivable", -1)):
        total = db.val("SELECT COALESCE(sum(credit - debit), 0) FROM ledger_line WHERE account_id = %s", w[f"{part}_account_id"])
        assert total * sign == w[f"{part}_balance"], (part, total, w)
    db.reconciled()


@test("harcamanın her satırı kaynak işleme bağlıdır; dönüşüm satırları kur kaydını taşır")
def _(db):
    _o, t = spend(db)
    rows = db.rows(LINES, t)
    assert rows and all(r["source_transaction_id"] == t for r in rows)
    fx = [r for r in rows if r["t"] == "FX_CLEARING"]
    assert len(fx) == 2 and all(r["fx_rate_id"] for r in fx), fx


@test("vergi satırı ve vergi borcu satırı uygulanan kurala bağlıdır")
def _(db):
    _o, t = spend(db)
    tax = [r for r in db.rows(LINES, t) if r["t"] == "TAX_PAYABLE"]
    rules = {r["tax_rule_id"] for r in db.rows("SELECT tax_rule_id FROM tax_line WHERE transaction_id = %s", t)}
    assert tax and all(r["tax_rule_id"] in rules for r in tax), (tax, rules)


SOURCE = "SELECT entry_type, source_type, source_id FROM journal_entry WHERE journal_entry_id = %s"


@test("işleme bağlı olmayan kayıtlar da kaynağını gösterir: çekim blokesi, blokenin çözülmesi, PSP ücreti, hakediş, düzeltme")
def _(db):
    db.run("DELETE FROM psp_fee_rule WHERE currency_code = 'USD'")
    for kind in ("TRANSACTION", "CHARGEBACK"):
        db.run("SELECT fn_psp_fee_rule_set(%s, 'USD', 0.02, 1, fn_entity_today(%s), %s)", kind, db.entity, db.finance)
    first = db.val("SELECT COALESCE(max(journal_entry_id), 0) FROM journal_entry")
    adv, o = db.advertiser(), db.owner()
    t = db.topup(adv, 100)
    cb = db.val("SELECT fn_topup_chargeback(%s, NULL, 'banka itirazı', %s)", t, db.finance)
    fees = {(r["source_type"], r["source_id"]) for r in db.rows("SELECT j.* FROM journal_entry j JOIN psp_fee f USING (journal_entry_id) WHERE f.topup_id = %s", t)}
    assert fees == {("TOPUP", t), ("CHARGEBACK", cb)}, fees
    db.pay(db.campaign(adv, 100), db.community(o), 100)
    w = db.withdraw(o, 20)
    db.run("SELECT fn_withdrawal_cancel(%s, %s)", w, o)
    hold = db.val("SELECT hold_entry_id FROM withdrawal WHERE withdrawal_id = %s", w)
    back = db.val("SELECT journal_entry_id FROM journal_entry WHERE reverses_entry_id = %s", hold)
    assert [db.row(SOURCE, e)["source_type"] for e in (hold, back)] == ["WITHDRAWAL"] * 2 and db.row(SOURCE, back)["source_id"] == w
    a, b = (db.val("SELECT fn_sys_account(%s, 'USD')", x) for x in ("FEE_EXPENSE", "FEE_INCOME"))
    adj = db.row("CALL sp_create_manual_adjustment('nfr01', %s, %s, 5, 'Düzeltme', 'OPS-7', %s, %s, NULL)", a, b, db.finance, db.finance2)["p_entry_id"]
    rev = db.row("CALL sp_reverse_journal_entry(%s, %s, 'Hatalı', NULL)", adj, db.finance)["p_reversal_id"]
    assert db.row(SOURCE, adj)["source_type"] == "TICKET" and db.row(SOURCE, rev) == {"entry_type": "REVERSAL", "source_type": "JOURNAL_ENTRY", "source_id": adj}
    lost = db.rows("SELECT j.journal_entry_id, j.entry_type, j.description FROM journal_entry j WHERE j.journal_entry_id > %s AND j.source_type IS NULL "
                   "AND j.journal_entry_id NOT IN (SELECT journal_entry_id FROM v_journal_source WHERE source_type IS NOT NULL)", first)
    assert not lost, lost


@test("PSP ücretinin ters kaydı yüklemenin durumuna dokunmaz")
def _(db):
    db.run("DELETE FROM psp_fee_rule WHERE currency_code = 'USD'")
    db.run("SELECT fn_psp_fee_rule_set('TRANSACTION', 'USD', 0.02, 1, fn_entity_today(%s), %s)", db.entity, db.finance)
    t = db.topup(db.advertiser(), 100)
    fee = db.val("SELECT journal_entry_id FROM psp_fee WHERE topup_id = %s", t)
    db.run("CALL sp_reverse_journal_entry(%s, %s, 'Ücret iade edildi', NULL)", fee, db.finance)
    assert db.val("SELECT status FROM financial_transaction WHERE topup_id = %s", t) == "POSTED"
    db.reconciled()


@test("yevmiye kaydı yazan her veritabanı fonksiyonu kaynağı da yazar")
def _(db):
    bad = []
    for r in db.rows("SELECT proname, prosrc FROM pg_proc WHERE pronamespace = 'magfi'::regnamespace"):
        for stmt in re.findall(r"INSERT INTO journal_entry\s*\((.*?)\)", r["prosrc"], re.S):
            if not any(c in stmt for c in ("source_transaction_id", "source_type", "reverses_entry_id", "ticket_ref")):
                bad.append(r["proname"])
    assert not bad, bad


if __name__ == "__main__":
    main("NFR-01")
