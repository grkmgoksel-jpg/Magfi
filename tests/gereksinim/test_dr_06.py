"""DR-06 [M] Parametrik yapı

Ülkeye özgü sütun ya da tablo yoktur; komisyon ve limit kuralı ayrı tablolarda, çakışmayan aralıklarla tutulur ve uygulanan sürüm işleme yazılır.

Kullanım:  python tests/gereksinim/test_dr_06.py
"""
from ortak import main, test


@test("şemada ülkeye özgü tablo ya da sütun yok")
def _(db):
    pattern = r"(^|_)(tr|br|ro|kz|sa|turkey|brazil|romania|kazakhstan|saudi)(_|$)"
    bad = db.rows("SELECT table_name, column_name FROM information_schema.columns WHERE table_schema = 'magfi' AND (table_name ~ %s OR column_name ~ %s) "
                  "AND column_name <> 'message_tr'", pattern, pattern)   # message_tr: Türkçe metin, ülke değil
    assert not bad, bad


@test("komisyon ve limit kuralı tabloları alanlarıyla var; çakışan aralık reddedilir")
def _(db):
    db.has("commission_rule", "jurisdiction_id", "segment", "volume_range", "rate", "applies_to", "valid_period")
    db.has("limit_fee_rule", "jurisdiction_id", "segment", "currency_code", "operation_type", "min_amount", "max_amount", "daily_limit", "monthly_limit",
           "fee_rate", "valid_period")
    sql = "INSERT INTO limit_fee_rule (operation_type, segment, currency_code, min_amount, valid_period) VALUES ('TOPUP', 'T-X', 'USD', 1, daterange(%s, NULL))"
    db.run(sql, "2026-01-01")
    db.fails("23P01", sql, "2026-06-01")


@test("uygulanan komisyon ve limit kuralı işlem kaydına bağlıdır")
def _(db):
    assert db.references("financial_transaction", "commission_rule") and db.references("financial_transaction", "limit_fee_rule")
    t = db.pay(db.campaign(db.advertiser(), 100), db.community(db.owner()), 100)
    assert db.val("SELECT commission_rule_id FROM financial_transaction WHERE transaction_id = %s", t)


if __name__ == "__main__":
    main("DR-06")
