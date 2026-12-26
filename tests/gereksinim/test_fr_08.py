"""FR-08 [M] Yükleme durum makinesi

Beklemede, Onaylandı, Başarısız, İade, Ters ibraz, itiraz ve kazanıldı durumları; yalnız tanımlı geçişler, her geçiş zaman ve aktörle kayıtlı.

Kullanım:  python tests/gereksinim/test_fr_08.py
"""
from ortak import main, test


@test("rapordaki durumların hepsi tanımlı")
def _(db):
    states = {s for r in db.rows("SELECT from_state, to_state FROM state_transition_rule WHERE entity_type = 'TOPUP'") for s in r.values()}
    assert {"PENDING", "CONFIRMED", "FAILED", "REFUNDED_PARTIAL", "REFUNDED_FULL", "CHARGEBACK", "CHARGEBACK_DISPUTE", "CHARGEBACK_WON"} <= states


@test("Başarısız → İade Edildi ve Beklemede → İade Edildi reddedilir (MG003)")
def _(db):
    adv = db.advertiser()
    t = db.pending_topup(adv, 50)
    db.fails("MG003", "SELECT fn_transition_state('TOPUP', %s, 'REFUNDED_FULL', %s)", t, db.finance)
    db.run("SELECT fn_transition_state('TOPUP', %s, 'FAILED', %s, 'kart reddi')", t, adv)
    db.fails("MG003", "SELECT fn_transition_state('TOPUP', %s, 'REFUNDED_FULL', %s)", t, db.finance)


@test("her geçiş eski/yeni durum, aktör, zaman ve gerekçeyle yazılır")
def _(db):
    adv = db.advertiser()
    t = db.pending_topup(adv, 50)
    db.run("SELECT fn_transition_state('TOPUP', %s, 'FAILED', %s, 'kart reddi')", t, adv)
    h = db.rows("SELECT * FROM state_history WHERE entity_type = 'TOPUP' AND entity_id = %s ORDER BY state_history_id", t)
    assert [(r["from_state"], r["to_state"], r["actor_id"], r["reason"]) for r in h][-1] == ("PENDING", "FAILED", adv, "kart reddi")
    assert all(r["changed_at"] for r in h)


@test("ters ibraz itirazı kazanılınca yükleme CHARGEBACK_WON olur, ara durumlar tarihçede")
def _(db):
    t = db.topup(db.advertiser(), 100)
    cb = db.val("SELECT fn_topup_chargeback(%s, NULL, 'banka itirazı', %s)", t, db.finance)
    db.run("SELECT fn_chargeback_resolve(%s, TRUE, 'PSP kabul etti', %s)", cb, db.finance)
    path = [r["to_state"] for r in db.rows("SELECT to_state FROM state_history WHERE entity_type = 'TOPUP' AND entity_id = %s ORDER BY state_history_id", t)]
    assert path[-3:] == ["CHARGEBACK", "CHARGEBACK_DISPUTE", "CHARGEBACK_WON"], path


@test("uygulama rolü Başarısız yüklemeyi doğrudan Onaylandı yapamaz (42501); durum yalnız geçiş fonksiyonuyla değişir")
def _(db):
    adv = db.advertiser()
    t = db.pending_topup(adv, 50)
    db.run("SELECT fn_transition_state('TOPUP', %s, 'FAILED', %s, 'deneme')", t, adv)
    with db.role():
        db.fails("42501", "UPDATE topup SET status = 'CONFIRMED' WHERE topup_id = %s", t)
        db.fails("MG003", "SELECT fn_transition_state('TOPUP', %s, 'CONFIRMED', %s)", t, adv)
    assert db.val("SELECT status FROM topup WHERE topup_id = %s", t) == "FAILED"


@test("yönetici bağlantısı da tanımsız geçiş yapamaz (MG003); tanımlı doğrudan değişiklik tarihçeye yazılır")
def _(db):
    t = db.pending_topup(db.advertiser(), 50)
    assert db.val("SELECT rolsuper FROM pg_roles WHERE rolname = current_user"), "sınama yönetici bağlantısı ister"
    db.fails("MG003", "UPDATE topup SET status = 'REFUNDED_FULL' WHERE topup_id = %s", t)
    db.run("UPDATE topup SET status = 'FAILED' WHERE topup_id = %s", t)
    db.fails("MG003", "UPDATE topup SET status = 'CONFIRMED' WHERE topup_id = %s", t)
    h = db.rows("SELECT from_state, to_state, reason FROM state_history WHERE entity_type = 'TOPUP' AND entity_id = %s ORDER BY state_history_id", t)[-1]
    assert (h["from_state"], h["to_state"]) == ("PENDING", "FAILED") and "Doğrudan değişiklik" in h["reason"], h


if __name__ == "__main__":
    main("FR-08")
