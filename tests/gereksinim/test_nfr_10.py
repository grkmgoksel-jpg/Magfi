"""NFR-10 [M] Dış servis kesintilerine dayanıklılık

Vergi doğrulama, e-belge ve kur servislerinde devre kesici uygulanır; harcama sürer; bekleyen bildirim üstel aralıkla denenir, sonra elle incelemeye düşer.

Kullanım:  python tests/gereksinim/test_nfr_10.py
"""
from ortak import main, test


@test("üç hatada devre açılır, bekleme sonunda tek deneme geçer, başarıda kapanır")
def _(db):
    allow = lambda: db.val("SELECT fn_breaker_allow('VIES')")
    fail = lambda: db.val("SELECT fn_breaker_record('VIES', FALSE, 'zaman aşımı')")
    assert allow() and [fail(), fail(), fail()] == ["CLOSED", "CLOSED", "OPEN"] and not allow()
    db.run("UPDATE external_service SET opened_at = now() - interval '1 day' WHERE service_code = 'VIES'")
    assert allow() and not allow(), "yarı açık devrede tek deneme"
    assert db.val("SELECT fn_breaker_record('VIES', TRUE, NULL)") == "CLOSED" and allow()


@test("bütün dış servisler kapalıyken harcama tamamlanır, e-belge kuyrukta bekler")
def _(db):
    db.run("UPDATE external_service SET state = 'OPEN', opened_at = now(), failure_count = 9")
    db.obligation("BR", einvoice_required=True, einvoice_format="NFS-E")
    o = db.owner("BR")
    db.pay(db.campaign(db.advertiser(), 1000, "BRL"), db.community(o, "BRL", "BR"), 1000)
    assert db.balance(o, "BRL")[0] > 0
    db.run("SET CONSTRAINTS invoice_edocument IMMEDIATE")
    assert db.val("SELECT count(*) FROM external_compliance_queue WHERE status = 'PENDING' AND target_system = 'NFSE'") >= 1


@test("bekleme 60, 120, 240, 480 sn; 5. başarısızlıkta MANUAL_REVIEW")
def _(db):
    q = db.val("INSERT INTO external_compliance_queue (target_system, reference_type, reference_id, payload_hash, residency_region) "
               "VALUES ('NFSE', 'TEST', 1, repeat('c', 64), 'BR') RETURNING queue_id")
    waits = []
    for _i in range(4):
        assert db.val("SELECT fn_outbox_result(%s, FALSE, NULL, 'yanıt yok')", q) == "PENDING"
        waits.append(db.val("SELECT extract(epoch FROM next_attempt_at - now())::int FROM external_compliance_queue WHERE queue_id = %s", q))
    assert waits == [60, 120, 240, 480], waits
    assert db.val("SELECT fn_outbox_result(%s, FALSE, NULL, 'yanıt yok')", q) == "MANUAL_REVIEW"


if __name__ == "__main__":
    main("NFR-10")
