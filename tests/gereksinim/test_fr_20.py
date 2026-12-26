"""FR-20 [S] Dönem sonu kur değerlemesi

Fonksiyonel para birimi dışındaki parasal kalemler dönem kapanış kuruyla değerlenir; gerçekleşmemiş fark ayrı kaydedilir.

Kullanım:  python tests/gereksinim/test_fr_20.py
"""
from ortak import main, test


@test("200 USD cüzdan yükümlülüğü 34'ten 35'e: kapanışta 200 TRY zarar, izleyen gün ters kayıt")
def _(db):
    p = db.period("2026-10-01", "2026-11-01")
    for rate, at in ((34, "2026-10-05 10:00+03"), (35, "2026-10-30 15:30+03")):
        db.run("INSERT INTO fx_rate (base_currency, quote_currency, rate, rate_type, fx_provider_id, valid_from) VALUES ('USD', 'TRY', %s, 'BUY', 1, %s)", rate, at)
    w = db.row("SELECT * FROM wallet WHERE wallet_id = %s", db.wallet(db.advertiser()))
    je = db.val("INSERT INTO journal_entry (legal_entity_id, entry_date, entry_type) VALUES (%s, '2026-10-05', 'TOPUP') RETURNING journal_entry_id", db.entity)
    db.run("SELECT fn_line(%s, fn_sys_account('CASH', 'USD'), 'USD', 200, 0, '2026-10-05 12:00+03'), fn_line(%s, %s, 'USD', 0, 200, '2026-10-05 12:00+03')",
           je, je, w["available_account_id"])
    db.run("SELECT fn_close_period(%s, %s)", p, db.finance)
    r = db.row("SELECT * FROM fx_revaluation WHERE accounting_period_id = %s", p)
    got = {x["position_type"]: x["amount"] for x in db.rows("SELECT * FROM fx_ledger WHERE journal_entry_id = %s AND kind = 'UNREALIZED'", r["journal_entry_id"])}
    assert sorted(got.values()) == [-200, 200] and got["CASH"] == 200, got
    dates = [db.val("SELECT entry_date FROM journal_entry WHERE journal_entry_id = %s", r[c]).isoformat() for c in ("journal_entry_id", "reversal_entry_id")]
    assert dates == ["2026-10-31", "2026-11-01"], dates


@test("kapanış kuru yoksa dönem kapanmaz (MG057)")
def _(db):
    p = db.period("2026-10-01", "2026-11-01")
    je = db.val("INSERT INTO journal_entry (legal_entity_id, entry_date, entry_type) VALUES (%s, '2026-10-05', 'TOPUP') RETURNING journal_entry_id", db.entity)
    db.run("SELECT fn_line(%s, fn_sys_account('CASH', 'SEK'), 'SEK', 10, 0, '2026-10-05 12:00+03'), "
           "fn_line(%s, fn_sys_account('FEE_INCOME', 'SEK'), 'SEK', 0, 10, '2026-10-05 12:00+03')", je, je)
    db.fails("MG057", "SELECT fn_close_period(%s, %s)", p, db.finance)


@test("büyük defter ve iki yıllık kur geçmişinde dönem 15 saniyede kapanır; taşıma kurları satır satır hesapla aynıdır")
def _(db):
    p = db.period("2026-10-01", "2026-11-01")
    db.run("SET LOCAL session_replication_role = replica")   # yalnız veri hazırlığı: satır başına tetikleyici çalışmasın
    db.run("INSERT INTO fx_rate (base_currency, quote_currency, rate, rate_type, fx_provider_id, valid_from, review_status) "
           "SELECT 'USD', 'TRY', 30 + g * 0.005, 'BUY', 1, timestamptz '2025-01-01 10:00+03' + g * interval '12 hours', 'ACCEPTED' FROM generate_series(0, 1330) g")
    db.run("INSERT INTO account (account_code, account_type, normal_side, owner_legal_entity_id, currency_code) "
           "SELECT 'BUYUK-' || g, CASE WHEN g < 10 THEN 'CASH' ELSE 'TAX_PAYABLE' END, CASE WHEN g < 10 THEN 'DEBIT' ELSE 'CREDIT' END, %s, 'USD' "
           "FROM generate_series(0, 16) g", db.entity)
    db.run("""WITH je AS (INSERT INTO journal_entry (legal_entity_id, entry_date, entry_type, description, posted_at)
                          SELECT %s, at::date, 'FEE', g::text, at
                            FROM (SELECT g, timestamptz '2025-01-02 12:00+03' + g * interval '47 minutes' AS at FROM generate_series(1, 20000) g) x
                          RETURNING journal_entry_id, posted_at, description::int AS g)
              INSERT INTO ledger_line (posted_at, journal_entry_id, line_no, account_id, currency_code, debit, credit)
              SELECT posted_at, journal_entry_id, s, (SELECT account_id FROM account WHERE account_code = 'BUYUK-' || (CASE s WHEN 1 THEN g %% 10 ELSE 10 + g %% 7 END)),
                     'USD', CASE s WHEN 1 THEN 1 + g %% 90 ELSE 0 END, CASE s WHEN 2 THEN 1 + g %% 90 ELSE 0 END FROM je, generate_series(1, 2) s""", db.entity)
    db.run("SET LOCAL session_replication_role = origin")
    db.run("ANALYZE ledger_line, journal_entry, account, fx_rate")

    # Her satır, geçerli olduğu aralıktaki kurla tek tek çarpılır; uygulamanın toplu hesabı bununla karşılaştırılır
    want = db.rows("""WITH k AS (SELECT rate, valid_from AS lo, lead(valid_from) OVER (ORDER BY valid_from) AS hi FROM fx_rate
                                  WHERE base_currency = 'USD' AND quote_currency = 'TRY' AND rate_type = 'BUY' AND review_status = 'ACCEPTED')
                      SELECT a.account_id, sum(l.debit - l.credit) AS net, round(sum((l.debit + l.credit) * k.rate) / sum(l.debit + l.credit), 8) AS rate
                        FROM ledger_line l JOIN journal_entry j USING (journal_entry_id) JOIN account a USING (account_id)
                        JOIN k ON l.posted_at >= k.lo AND (k.hi IS NULL OR l.posted_at < k.hi)
                       WHERE a.account_code LIKE 'BUYUK-%%' AND j.entry_date < '2026-11-01' AND %s GROUP BY 1 ORDER BY 1""", True)
    db.run("SET LOCAL statement_timeout = '15s'")
    got = db.rows("SELECT account_id, net, round(carrying_rate, 8) AS rate FROM fn_fx_positions(%s, '2026-11-01') JOIN account a USING (account_id) "
                  "WHERE a.account_code LIKE 'BUYUK-%%' ORDER BY 1", db.entity)
    assert len(want) == 17 and got == want, (got[:2], want[:2])
    db.run("SELECT fn_close_period(%s, %s)", p, db.finance)
    assert db.val("SELECT status FROM accounting_period WHERE accounting_period_id = %s", p) == "CLOSED"
    assert db.val("SELECT count(*) FROM fx_revaluation WHERE accounting_period_id = %s", p) == 1


@test("taşıma kuru: ilk kurdan önceki giriş ilk kuru alır, satış kuru ve reddedilen kur sayılmaz; emanet ve bloke tutar cüzdanın kurunu taşır")
def _(db):
    # Aynı anda birden çok kur varsa geçerli olanlardan önce kaydedilen kullanılır: ocakta 40, şubatta 50
    for rate, kind, provider, status, day in ((45, "SELL", 1, "ACCEPTED", "2026-01-10"), (40, "BUY", 1, "ACCEPTED", "2026-01-10"), (41, "BUY", 6, "ACCEPTED", "2026-01-10"),
                                              (99, "BUY", 6, "REJECTED", "2026-02-10"), (50, "BUY", 1, "ACCEPTED", "2026-02-10")):
        db.run("INSERT INTO fx_rate (base_currency, quote_currency, rate, rate_type, fx_provider_id, review_status, valid_from) "
               "VALUES ('USD', 'TRY', %s, %s, %s, %s, %s)", rate, kind, provider, status, day)
    adv, cash = db.advertiser(), db.val("SELECT fn_sys_account('CASH', 'USD')")
    wallet, held = db.row("SELECT available_account_id, held_account_id FROM wallet WHERE wallet_id = %s", db.wallet(adv)).values()
    escrow = db.val("SELECT account_id FROM escrow_account WHERE campaign_id = %s", db.campaign(adv, 100, fund=False))
    for debit, credit, amount, day in ((cash, wallet, 100, "2026-01-05"), (cash, wallet, 100, "2026-01-20"), (cash, wallet, 200, "2026-02-20"),
                                       (wallet, escrow, 60, "2026-03-01"), (wallet, held, 30, "2026-03-01")):
        je = db.val("INSERT INTO journal_entry (legal_entity_id, entry_date, entry_type) VALUES (%s, %s, 'TOPUP') RETURNING journal_entry_id", db.entity, day)
        db.run("SELECT fn_line(%s, %s, 'USD', %s, 0, %s), fn_line(%s, %s, 'USD', 0, %s, %s)", je, debit, amount, day, je, credit, amount, day)
    got = {r["account_id"]: (r["net"], r["carrying_rate"]) for r in db.rows("SELECT * FROM fn_fx_positions(%s, '2026-04-01')", db.entity)}
    # (100 × 40 + 100 × 40 + 200 × 50) / 400 = 45
    assert got == {cash: (400, 45), wallet: (-310, 45), escrow: (-60, 45), held: (-30, 45)}, got


if __name__ == "__main__":
    main("FR-20")
