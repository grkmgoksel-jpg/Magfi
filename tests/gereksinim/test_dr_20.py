"""DR-20 [M] Durum makinesi tabloları

Yükleme ve çekim durumlarıyla izin verilen geçişler ayrı tablodadır; her geçiş tarihçeye yazılır.

Kullanım:  python tests/gereksinim/test_dr_20.py
"""
from ortak import main, test


@test("geçişler tabloda; tabloya eklenen geçiş kod değişmeden çalışır")
def _(db):
    db.has("state_transition_rule", "entity_type", "from_state", "to_state")
    adv = db.advertiser()
    t = db.pending_topup(adv, 10)
    db.run("SELECT fn_transition_state('TOPUP', %s, 'FAILED', %s, 'red')", t, adv)
    db.fails("MG003", "SELECT fn_transition_state('TOPUP', %s, 'PENDING', %s)", t, db.finance)
    db.run("INSERT INTO state_transition_rule (entity_type, from_state, to_state) VALUES ('TOPUP', 'FAILED', 'PENDING')")
    db.run("SELECT fn_transition_state('TOPUP', %s, 'PENDING', %s)", t, db.finance)


@test("çekimin bütün yolu tarihçede; tarihçe değiştirilemez (MG005)")
def _(db):
    o = db.owner()
    db.credit(o, 100)
    w = db.withdraw(o, 40)
    db.complete(w, o)
    path = [r["to_state"] for r in db.rows("SELECT to_state FROM state_history WHERE entity_type = 'WITHDRAWAL' AND entity_id = %s ORDER BY state_history_id", w)]
    assert path[-1] == "COMPLETED" and "PROCESSING" in path, path
    db.fails("MG005", "DELETE FROM state_history")


@test("tamamlanan çekimin durumu yönetici bağlantısıyla da değiştirilemez (MG003), tarihçeye satır eklenmez")
def _(db):
    o = db.owner()
    db.credit(o, 100)
    w = db.withdraw(o, 40)
    db.complete(w, o)
    count = "SELECT count(*) FROM state_history WHERE entity_type = 'WITHDRAWAL' AND entity_id = %s"
    before = db.val(count, w)
    db.fails("MG003", "UPDATE withdrawal SET status = 'PROCESSING' WHERE withdrawal_id = %s", w)
    assert db.val("SELECT status FROM withdrawal WHERE withdrawal_id = %s", w) == "COMPLETED" and db.val(count, w) == before


@test("aynı işlemde fonksiyonla ve doğrudan yapılan değişikliklerin yapanı ve gerekçesi tarihçede karışmaz")
def _(db):
    adv = db.advertiser()
    by_function, direct = db.pending_topup(adv, 50), db.pending_topup(adv, 50)
    db.run("SELECT fn_transition_state('TOPUP', %s, 'FAILED', %s, 'kart reddi')", by_function, adv)
    db.run("SELECT set_config('magfi.actor_id', %s::text, true)", db.admin)
    db.run("UPDATE topup SET status = 'FAILED' WHERE topup_id = %s", direct)
    history = "SELECT actor_id, reason FROM state_history WHERE entity_type = 'TOPUP' AND entity_id = %s AND to_state = 'FAILED'"
    assert db.rows(history, by_function) == [{"actor_id": adv, "reason": "kart reddi"}]
    (h,) = db.rows(history, direct)
    assert h["actor_id"] == db.admin and h["reason"].startswith("Doğrudan değişiklik"), h


if __name__ == "__main__":
    main("DR-20")
