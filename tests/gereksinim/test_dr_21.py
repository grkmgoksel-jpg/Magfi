"""DR-21 [M] Idempotency kısıtı

Benzersizlik bölümlenmemiş idempotency_key tablosunda (kaynak sistem, anahtar) çiftiyle zorlanır; işlem bu tabloya bağlanır.

Kullanım:  python tests/gereksinim/test_dr_21.py
"""
from ortak import key, main, test


@test("tablo bölümlü değil; (kaynak, anahtar) benzersiz, farklı kaynakta aynı anahtar serbest")
def _(db):
    assert db.val("SELECT relkind::text FROM pg_class WHERE oid = 'idempotency_key'::regclass") == "r"
    sql, k = "INSERT INTO idempotency_key (source_system, idem_key, request_hash) VALUES (%s, %s, repeat('a', 64))", key()
    db.run(sql, "WEB", k)
    db.run(sql, "API", k)
    db.fails("23505", sql, "WEB", k)


@test("işlem, yükleme ve çekim anahtar kaydına bağlı")
def _(db):
    for t in ("financial_transaction", "topup", "withdrawal"):
        assert db.references(t, "idempotency_key"), t
    t = db.pay(db.campaign(db.advertiser(), 100), db.community(db.owner()), 100)
    assert db.val("SELECT idempotency_key_id FROM financial_transaction WHERE transaction_id = %s", t)


if __name__ == "__main__":
    main("DR-21")
