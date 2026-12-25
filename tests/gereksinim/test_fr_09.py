"""FR-09 [M] Çekim durum makinesi

Talep, Onay Bekliyor, İşleniyor, Tamamlandı, Başarısız, İptal; başarısız ya da iptal edilen çekim ters kayıtla cüzdana döner.

Kullanım:  python tests/gereksinim/test_fr_09.py
"""
from ortak import main, test


def ready(db):
    o = db.owner()
    db.credit(o, 100)
    return o, db.withdraw(o, 60)


@test("rapordaki altı durum tanımlı; tamamlanan çekim geri dönmez (MG003)")
def _(db):
    states = {s for r in db.rows("SELECT from_state, to_state FROM state_transition_rule WHERE entity_type = 'WITHDRAWAL'") for s in r.values()}
    assert states == {"REQUESTED", "PENDING_APPROVAL", "PROCESSING", "COMPLETED", "FAILED", "CANCELLED"}, states
    o, w = ready(db)
    db.complete(w, o)
    assert db.balance(o) == (40, 0, 0)
    db.fails("MG003", "SELECT fn_transition_state('WITHDRAWAL', %s, 'REQUESTED', %s)", w, o)


@test("iptal edilen çekimin tutarı ters kayıtla kullanılabilir bakiyeye döner")
def _(db):
    o, w = ready(db)
    assert db.balance(o) == (40, 60, 0)
    db.run("SELECT fn_withdrawal_cancel(%s, %s)", w, o)
    assert db.balance(o) == (100, 0, 0) and db.val("SELECT status FROM withdrawal WHERE withdrawal_id = %s", w) == "CANCELLED"
    hold = db.val("SELECT hold_entry_id FROM withdrawal WHERE withdrawal_id = %s", w)
    assert db.val("SELECT count(*) FROM journal_entry WHERE reverses_entry_id = %s", hold) == 1, "bloke kaydının tersi yok"
    db.reconciled()


@test("bankanın geri çevirdiği çekim Başarısız olur, para cüzdana döner")
def _(db):
    o, w = ready(db)
    db.run("SELECT fn_withdrawal_process(%s, %s)", db.verified(w), o)
    assert db.val("SELECT status FROM withdrawal WHERE withdrawal_id = %s", w) == "PROCESSING"
    db.run("SELECT fn_withdrawal_fail(%s, 'Hesap kapalı', %s)", w, db.finance)
    assert db.balance(o) == (100, 0, 0) and db.val("SELECT status FROM withdrawal WHERE withdrawal_id = %s", w) == "FAILED"
    db.reconciled()


if __name__ == "__main__":
    main("FR-09")
