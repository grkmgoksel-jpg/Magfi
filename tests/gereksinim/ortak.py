"""Gereksinim testlerinin ortak parçası: her gereksinimin kendi dosyası var (test_fr_01.py … test_dr_34.py).

- Her sınama tek transaction'da çalışır ve geri alınır; kendi verisini kendi kurar, veritabanında iz bırakmaz.
- @test: gereksinimin karşılanan kısmı. Başarısızsa HATA yazılır ve dosya 1 ile çıkar.
- @gap("…"): raporda olup uygulamada henüz olmayan kısım. Sınama raporun istediğini denetler; sağlanmadığı sürece
  EKSİK yazılır ve çıkış kodunu bozmaz. Eksik giderilince sınama geçer, dosya HATA verir: @gap yerine @test yazılmalıdır.
  Yalnız AssertionError eksik sayılır; başka bir hata sınamanın kendisinin bozulduğunu gösterir.

Önkoşul: python scripts/setup_db.py ile kurulmuş (demo verisi olmayan) bir veritabanı; ağ ve sunucu gerekmez.
"""
import contextlib
import inspect
import os
import pathlib
import sys
import traceback
import uuid
from decimal import Decimal

import psycopg
from psycopg.rows import dict_row

for _s in (sys.stdout, sys.stderr):
    if hasattr(_s, "reconfigure"):
        _s.reconfigure(encoding="utf-8", errors="replace")

ROOT = pathlib.Path(__file__).resolve().parent.parent.parent
sys.path.insert(0, str(ROOT))
os.environ.setdefault("FX_AUTO_FETCH", "0")
os.environ["SANCTIONS_SOURCE"] = "test"   # resmî listeler indirilmesin
from app.config import settings  # noqa: E402

IBAN = "TR330006100519786457841326"
IBAN2 = "TR320010009999901234567890"
_tests = []


def test(title):
    return lambda fn: _tests.append((title, fn, False)) or fn


def gap(title):
    return lambda fn: _tests.append((title, fn, True)) or fn


def key():
    return uuid.uuid4().hex[:12]


def source(*patterns):
    """Depodaki kaynak metin (ör. 'app/**/*.py'); bir ekranın ya da işin var olup olmadığını denetlemek için."""
    return "\n".join(f.read_text(encoding="utf-8") for p in patterns for f in sorted(ROOT.glob(p)))


class DB:
    """Yönetici bağlantısı üzerinde kısa sorgu yardımcıları ve testlerin ortak verisi."""

    def __init__(self, conn):
        self.conn = conn
        conn.execute("SELECT set_config('search_path', 'magfi,public', false), set_config('magfi.audit_key', %s, false), "
                     "set_config('magfi.data_key', %s, false)", (settings.audit_key, settings.data_key))
        if not self.val("SELECT fn_default_entity()"):
            self.run("INSERT INTO legal_entity (legal_name, tax_number, registration_country_id, functional_currency) "
                     "VALUES ('Magfi Test A.Ş.', '1111111111', %s, 'TRY')", self.country("TR"))
        self.entity = self.val("SELECT fn_default_entity()")
        if not self.val("SELECT 1 FROM invoice_series WHERE legal_entity_id = %s AND document_kind = 'INVOICE'", self.entity):
            self.series()
        self.finance, self.finance2, self.admin = (self.staff(r) for r in ("FINANCE", "FINANCE", "PLATFORM_ADMIN"))

    # --- sorgu ---
    def run(self, sql, *params):
        # float NUMERIC'e kendiliğinden dönüşmez; testlerdeki 0.20 gibi oranlar Decimal gider
        return self.conn.execute(sql, [Decimal(str(p)) if isinstance(p, float) else p for p in params] or None)

    def rows(self, sql, *params):
        return self.run(sql, *params).fetchall()

    def row(self, sql, *params):
        return self.run(sql, *params).fetchone()

    def val(self, sql, *params):
        r = self.row(sql, *params)
        return next(iter(r.values())) if r else None

    def fails(self, sqlstate, sql, *params):
        """İfade bu SQLSTATE ile reddedilmeli; ertelenmiş kısıtlar da hemen denetlenir."""
        try:
            with self.conn.transaction():
                self.run(sql, *params)
                self.run("SET CONSTRAINTS ALL IMMEDIATE")
        except psycopg.Error as e:
            assert e.sqlstate == sqlstate, f"beklenen {sqlstate}, gelen {e.sqlstate}: {e}"
            return e
        raise AssertionError(f"beklenen {sqlstate} gelmedi: {sql[:120]}")

    @contextlib.contextmanager
    def role(self, name="magfi_app"):
        self.run(f"SET LOCAL ROLE {name}")
        yield
        self.run("RESET ROLE")

    # --- şema ---
    def columns(self, table):
        return {r["column_name"]: r for r in self.rows(
            "SELECT * FROM information_schema.columns WHERE table_schema = 'magfi' AND table_name = %s", table)}

    def has(self, table, *cols):
        missing = set(cols) - set(self.columns(table))
        assert not missing, f"{table} tablosunda eksik sütun: {sorted(missing)}"

    def references(self, table, target):
        """table tablosundan target tablosuna yabancı anahtar var mı?"""
        return self.val("SELECT EXISTS (SELECT 1 FROM pg_constraint WHERE contype = 'f' AND conrelid = %s::regclass "
                        "AND confrelid = %s::regclass)", table, target)

    # --- taraflar ---
    def country(self, iso):
        return self.val("SELECT jurisdiction_id FROM jurisdiction WHERE iso_country_code = %s AND level = 'COUNTRY'", iso)

    def staff(self, role):
        return self.val("INSERT INTO crm_account (role, party_type, b2b_status, country_id, residency_region, display_name) "
                        "VALUES (%s, 'INDIVIDUAL', 'B2C', %s, 'TR', %s) RETURNING crm_account_id", role, self.country("TR"), f"Test {role}")

    def user(self, role, iso="TR", status="B2B", email=False):
        k = key()
        return self.val("SELECT fn_register_user(%s, %s, 'demo1234', %s, %s, %s, %s)", role, f"g_{k}", f"Test {k}", iso, status,
                        f"g_{k}@test.local" if email else None)

    def advertiser(self, iso="TR", status="B2B", segment=None, **kw):
        a = self.user("ADVERTISER", iso, status, **kw)
        if segment:
            self.run("UPDATE crm_account SET segment = %s WHERE crm_account_id = %s", segment, a)
        return a

    def owner(self, iso="TR", status="B2B", segment="STANDARD", rate="0.20", **kw):
        """Topluluk sahibi; segmentinin komisyon oranı verilir (varsayılan %20)."""
        o = self.user("COMMUNITY_OWNER", iso, status, **kw)
        seg = f"T{key()}".upper() if segment == "STANDARD" else segment
        if not self.val("SELECT 1 FROM commission_rule WHERE segment = %s", seg):
            self.run("INSERT INTO commission_rule (segment, applies_to, rate, valid_period) "
                     "VALUES (%s, 'COMMUNITY_OWNER', %s, daterange('2025-01-01', NULL))", seg, rate)
        self.run("UPDATE crm_account SET segment = %s, kyc_status = 'VERIFIED' WHERE crm_account_id = %s", seg, o)
        return o

    def community(self, owner, currency="USD", iso="TR"):
        return self.val("INSERT INTO community (owner_id, external_id, title, country_id, currency_code, is_listed, price_per_post) "
                        "VALUES (%s, %s, 'Test kanalı', %s, %s, TRUE, 100) RETURNING community_id",
                        owner, f"-100{uuid.uuid4().int % 10**10}", self.country(iso), currency)

    # --- para ---
    def wallet(self, account, currency="USD"):
        return self.val("SELECT fn_open_wallet(%s, %s)", account, currency)

    def balance(self, account, currency="USD"):
        """(kullanılabilir, bloke, borç)"""
        r = self.row("SELECT available_balance a, held_balance h, receivable_balance r FROM wallet "
                     "WHERE crm_account_id = %s AND currency_code = %s", account, currency)
        return (r["a"], r["h"], r["r"]) if r else (0, 0, 0)

    def pending_topup(self, account, amount, currency="USD"):
        return self.val("SELECT fn_topup_create('TEST', %s, %s, %s, 'CARD', %s)", key(), self.wallet(account, currency), amount, account)

    def topup(self, account, amount, currency="USD"):
        t = self.pending_topup(account, amount, currency)
        self.run("SELECT fn_topup_confirm(%s, %s, %s)", t, f"PSP-{key()}", account)
        return t

    def credit(self, account, amount, currency="USD", at=None):
        """Cüzdana dengeli yevmiye kaydıyla bakiye yazar (kasa borç / cüzdan alacak)."""
        w = self.row("SELECT * FROM wallet WHERE wallet_id = %s", self.wallet(account, currency))
        je = self.val("INSERT INTO journal_entry (legal_entity_id, entry_date, entry_type, description) "
                      "VALUES (%s, current_date, 'TOPUP', 'test hazırlık') RETURNING journal_entry_id", self.entity)
        self.run("SELECT fn_line(%s, fn_sys_account('PSP_CLEARING', %s), %s, %s, 0, COALESCE(%s, now()))", je, currency, currency, amount, at)
        self.run("SELECT fn_line(%s, %s, %s, 0, %s, COALESCE(%s, now()))", je, w["available_account_id"], currency, amount, at)
        self.run("UPDATE wallet SET available_balance = available_balance + %s WHERE wallet_id = %s", amount, w["wallet_id"])
        return w["wallet_id"]

    def campaign(self, advertiser, budget, currency="USD", fund=True):
        c = self.val("SELECT fn_campaign_create(%s, 'Test kampanyası', %s, %s, now(), now() + interval '5 days')", advertiser, currency, budget)
        if fund:
            self.topup(advertiser, budget, currency)
            self.run("SELECT fn_campaign_fund('TEST', %s, %s, %s, %s)", key(), c, budget, advertiser)
        self.run("UPDATE campaign SET ad_text = 'Test reklam metni' WHERE campaign_id = %s", c)
        return c

    def pay(self, campaign, community, amount):
        """Yayın ödemesi (harcama + hakediş); işlem numarasını döndürür."""
        return self.val("SELECT fn_campaign_payout('TEST', %s, %s, %s, %s, (SELECT advertiser_id FROM campaign WHERE campaign_id = %s))",
                        key(), campaign, community, amount, campaign)

    def withdraw(self, owner, amount, currency="USD", iban=IBAN):
        return self.val("SELECT fn_withdrawal_request('TEST', %s, %s, %s, %s, %s)", key(), self.wallet(owner, currency), amount, iban, owner)

    def verified(self, withdrawal):
        self.run("UPDATE withdrawal SET two_factor_verified_at = now() WHERE withdrawal_id = %s", withdrawal)
        return withdrawal

    def complete(self, withdrawal, owner):
        return self.val("SELECT fn_withdrawal_complete(%s, %s)", self.verified(withdrawal), owner)

    def rate(self, base, quote, rate, provider="TCMB", age="1 hour", kind="BUY", **cols):
        extra = "".join(f", {c}" for c in cols)
        return self.val(f"INSERT INTO fx_rate (base_currency, quote_currency, rate, rate_type, fx_provider_id, valid_from{extra}) "
                        "SELECT %s, %s, %s, %s, fx_provider_id, now() - %s::interval" + ", %s" * len(cols) +
                        " FROM fx_provider WHERE provider_code = %s RETURNING fx_rate_id",
                        base, quote, rate, kind, age, *cols.values(), provider)

    def series(self, kind="INVOICE", entity=None, iso="TR"):
        return self.val("INSERT INTO invoice_series (legal_entity_id, jurisdiction_id, document_kind, prefix) VALUES (%s, %s, %s, %s) "
                        "RETURNING invoice_series_id", entity or self.entity, self.country(iso), kind, f"T{key()[:5]}".upper())

    def obligation(self, iso="TR", **cols):
        """Tüzel kişiliğin o ülkedeki yükümlülüğü; ör. is_withholding_agent=True stopaj sorumlusu yapar (FR-33)."""
        self.run("DELETE FROM entity_jurisdiction_obligation WHERE legal_entity_id = %s AND jurisdiction_id = %s", self.entity, self.country(iso))
        return self.val(f"INSERT INTO entity_jurisdiction_obligation (legal_entity_id, jurisdiction_id, valid_period{''.join(', ' + c for c in cols)}) "
                        f"VALUES (%s, %s, daterange('2025-01-01', NULL){', %s' * len(cols)}) RETURNING obligation_id",
                        self.entity, self.country(iso), *cols.values())

    def registered(self, iso, **cols):
        """O ülkede vergi kaydı tamamlanmış yükümlülük: kayda bağlı KDV kuralı (KZ, SA) uygulanır (FR-32)."""
        return self.obligation(iso, registration_status="REGISTERED", registered_on="2025-01-01", **cols)

    def period(self, start, end, kind="ACCOUNTING"):
        return self.val("INSERT INTO accounting_period (legal_entity_id, period_type, period) VALUES (%s, %s, daterange(%s, %s)) "
                        "RETURNING accounting_period_id", self.entity, kind, start, end)

    def account_sum(self, txn, account_type):
        """İşleme ait kayıtlarda hesap türünün alacak − borç toplamı."""
        return self.val("SELECT COALESCE(sum(l.credit - l.debit), 0) FROM journal_entry j JOIN ledger_line l USING (journal_entry_id) "
                        "JOIN account a USING (account_id) WHERE j.source_transaction_id = %s AND a.account_type = %s", txn, account_type)

    def reconciled(self):
        """DR-09: cüzdan = defter, her yevmiye her para biriminde dengeli, emanet = açık kampanyalar."""
        for v in ("v_recon_wallet_ledger", "v_recon_journal_balance", "v_recon_escrow"):
            bad = self.rows(f"SELECT * FROM {v}")
            assert not bad, f"{v}: {bad[:2]}"


def connect(name=None, **kw):
    return psycopg.connect(settings.admin_dsn if name is None else settings.admin_dsn.replace(f"dbname={settings.db_name}", f"dbname={name}"),
                           row_factory=dict_row, **kw)


@contextlib.contextmanager
def app_copy():
    """Uygulama katmanını (app.db) kalıcı kayıtla sınamak için veritabanının geçici kopyası; sonunda silinir.
    Süreç başına bir kez kullanılır: uygulama ayarları ilk kopyaya bağlanır."""
    template, name = settings.db_name, f"magfi_g_{key()}"
    with connect("postgres", autocommit=True) as c:
        c.execute(f'CREATE DATABASE "{name}" TEMPLATE "{template}"')
    type(settings).db_name = name
    try:
        from app import db as appdb
        appdb.pool.open()
        try:
            with connect(autocommit=False) as c:
                yield DB(c), appdb
        finally:
            appdb.pool.close()
    finally:
        type(settings).db_name = template
        with connect("postgres", autocommit=True) as c:
            c.execute(f'DROP DATABASE "{name}" WITH (FORCE)')


def main(code):
    """Dosyadaki sınamaları çalıştırır. Son satır koşucu (calistir.py) içindir."""
    ok = missing = bad = 0
    print(code)
    for title, fn, is_gap in _tests:
        error = None
        try:
            if inspect.signature(fn).parameters:
                with connect() as conn:
                    try:
                        fn(DB(conn))
                    finally:
                        conn.rollback()
            else:
                fn()
        except AssertionError as e:
            error = str(e) or traceback.extract_tb(e.__traceback__)[-1].line
        except Exception as e:  # noqa: BLE001  sınamanın kendisi çalışmadı
            traceback.print_exc()
            error, is_gap = f"{type(e).__name__}: {e}", False
        if is_gap and error:
            missing += 1
            print(f"  EKSİK {title}")
        elif error or is_gap:
            bad += 1
            print(f"  HATA  {title}  [{error or 'eksik giderilmiş: @gap yerine @test yazın'}]")
        else:
            ok += 1
            print(f"  OK    {title}")
    print(f"SONUÇ {code} ok={ok} eksik={missing} hata={bad}")
    sys.exit(1 if bad else 0)
