"""FR-12 [M] Manuel finansal düzeltme (maker-checker)

Düzeltme gerekçe ve bilet numarası olmadan kaydedilemez; oluşturan ile onaylayan farklı kişilerdir; deftere yeni kayıt yazılır.

Kullanım:  python tests/gereksinim/test_fr_12.py
"""
from ortak import key, main, test


def adjust(db, account, reason="Promosyon tanımı", ticket="OPS-1", checker=None):
    w = db.row("SELECT * FROM wallet WHERE wallet_id = %s", db.wallet(account))
    return ("CALL sp_create_manual_adjustment(%s, fn_sys_account('PROMOTION_EXPENSE', 'USD'), %s, 25, %s, %s, %s, %s, NULL)",
            key(), w["available_account_id"], reason, ticket, db.finance, checker or db.finance2)


@test("iki farklı yetkiliyle 25 USD promosyon cüzdana yeni yevmiye kaydıyla geçer")
def _(db):
    adv = db.advertiser()
    e = db.row(*adjust(db, adv))["p_entry_id"]
    j = db.row("SELECT * FROM journal_entry WHERE journal_entry_id = %s", e)
    assert (j["entry_type"], j["created_by"], j["approved_by"], j["ticket_ref"]) == ("ADJUSTMENT", db.finance, db.finance2, "OPS-1"), j
    assert db.balance(adv) == (25, 0, 0)
    db.reconciled()


@test("oluşturan kendi düzeltmesini onaylayamaz (MG027)")
def _(db):
    db.fails("MG027", *adjust(db, db.advertiser(), checker=db.finance))


@test("gerekçesiz ve biletsiz düzeltme kaydedilemez")
def _(db):
    adv = db.advertiser()
    for kw in ({"reason": " "}, {"ticket": " "}):
        try:
            with db.conn.transaction():
                db.run(*adjust(db, adv, **kw))
        except Exception as e:  # noqa: BLE001
            assert getattr(e, "sqlstate", "") in ("22023", "23514", "MG027"), e
        else:
            raise AssertionError(f"kabul edildi: {kw}")
    assert db.balance(adv) == (0, 0, 0)


@test("tablo kısıtı da aynı kuralı zorlar (23514)")
def _(db):
    db.fails("23514", "INSERT INTO journal_entry (legal_entity_id, entry_date, entry_type, description, ticket_ref, created_by, approved_by) "
                      "VALUES (%s, current_date, 'ADJUSTMENT', 'x', 'OPS-2', %s, %s)", db.entity, db.finance, db.finance)


if __name__ == "__main__":
    main("FR-12")
