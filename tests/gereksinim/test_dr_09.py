"""DR-09 [M] Mutabakat sorguları

Cüzdan–defter, emanet–kampanya, outbox–dış onay ve PSP–defter tutarlılığını denetler; sapan satırları, yoksa 0 satır döndürür.

Kullanım:  python tests/gereksinim/test_dr_09.py
"""
from ortak import main, test


@test("dört sorgu var; tutarlı veride 0 satır")
def _(db):
    db.pay(db.campaign(db.advertiser(), 100), db.community(db.owner()), 60)
    for v in ("v_recon_wallet_ledger", "v_recon_escrow", "v_recon_outbox", "v_recon_psp", "v_recon_journal_balance"):
        assert not db.rows(f"SELECT * FROM {v}"), v


@test("bozulan cüzdan ve emanet sapmasıyla listelenir")
def _(db):
    adv = db.advertiser()
    c = db.campaign(adv, 100)
    w = db.credit(adv, 50)
    db.run("UPDATE wallet SET available_balance = available_balance + 7 WHERE wallet_id = %s", w)
    r = db.rows("SELECT * FROM v_recon_wallet_ledger")
    assert len(r) == 1 and r[0]["wallet_id"] == w and abs(r[0]["difference"]) == 7, r
    db.run("UPDATE escrow_account SET balance = 1 WHERE campaign_id = %s", c)
    r = db.rows("SELECT * FROM v_recon_escrow")
    assert len(r) == 1 and r[0]["campaign_id"] == c, r


@test("elle incelemeye düşen bildirim ve eşleşmeyen ekstre satırı listelenir")
def _(db):
    q = db.val("INSERT INTO external_compliance_queue (target_system, reference_type, reference_id, payload_hash, residency_region, status) "
               "VALUES ('NFSE', 'TEST', 1, repeat('a', 64), 'BR', 'MANUAL_REVIEW') RETURNING queue_id")
    assert [r["queue_id"] for r in db.rows("SELECT * FROM v_recon_outbox")] == [q]
    s = db.val("INSERT INTO psp_statement (psp_code, file_name, file_hash, statement_date, currency_code) "
               "VALUES ('T', 'a.csv', repeat('b', 64), current_date, 'USD') RETURNING psp_statement_id")
    db.run("INSERT INTO psp_statement_line (psp_statement_id, line_no, psp_reference, amount, currency_code, value_date, match_status) "
           "VALUES (%s, 1, 'YOK', 5, 'USD', current_date, 'MISSING_IN_LEDGER')", s)
    assert [r["psp_reference"] for r in db.rows("SELECT * FROM v_recon_psp")] == ["YOK"]


if __name__ == "__main__":
    main("DR-09")
