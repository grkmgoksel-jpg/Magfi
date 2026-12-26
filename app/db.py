"""Veritabanı erişimi.

- Uygulama kısıtlı `magfi_web` kullanıcısıyla bağlanır (magfi_app rolü, NFR-04).
- Para hareketi yapan işlemler SERIALIZABLE çalışır; 40001/40P01 hatasında en fazla 3 kez yeniden denenir (NFR-03, NFR-14).
- Denetim ve veri anahtarı bağlantı açılırken bir kez, işlemi yapan kullanıcı ise yalnız kullanıcı adına yapılan
  transaction başında oturum ayarlarına yazılır (denetim izi, pgcrypto).
- Veritabanı hatası SQLSTATE'e göre `error_code` tablosundaki Türkçe mesaja çevrilir ve `error_log`'a yazılır.
"""
import logging
import threading
import time
from contextlib import contextmanager, nullcontext

import psycopg
from psycopg.rows import dict_row
from psycopg_pool import ConnectionPool, PoolTimeout

from .config import settings

log = logging.getLogger("magfi.db")
# Havuz doluysa istek en fazla db_pool_timeout saniye bekler, sonra PoolTimeout → kullanıcıya 503 "yoğunuz" (guard.py).
# statement_timeout: tek bir yavaş sorgu bağlantıyı sonsuza dek tutup havuzu tüketemesin.
# Aylık bölümlere ayrılmış tablolar ve ısıtmada kullanılan (indeksli) sütun. Yeni bir bağlantıda bu tablolara giden
# ilk sorgu bütün bölümlerin meta verisini ve istatistiklerini yükler (~50 ms); bunu bağlantı açılırken yaparız.
WARM_TABLES = {"financial_transaction": "campaign_id", "ledger_line": "account_id", "tax_line": "transaction_id"}
# Sorgu bir bağlantıda ilk çalıştırmada sunucuda hazırlanır (psycopg varsayılanı 5. çalıştırma) ve PostgreSQL genel planı
# (generic plan) baştan kullanır. Varsayılan "auto" kipinde bölümlü tablolarda her çalıştırma yeniden planlanıyor;
# planlama (~6 ms) sorgunun kendisinden (~0,6 ms) on kat uzun. Ay bölümü budaması genel planda da çalışır
# (çalışma anında, "Subplans Removed"). Ölçüm ve gerekçe: tests/test_perf.py.
PREPARE_THRESHOLD = 0
PREPARED_MAX = 300      # bağlantı başına hazır tutulan sorgu sayısı; uygulamadaki farklı sorgular bunun altında
PLAN_CACHE_MODE = "force_generic_plan"
# Yazma işlemleri (SERIALIZABLE) tabloyu baştan sona taramaz. Tam tarama bütün tabloya okuma kilidi koyar: küçük tabloda
# (istatistik güncellenince planlayıcı bunu seçer) farklı cüzdanlardaki iki eşzamanlı harcama bile çakışır (40001). İndeksle
# yalnız ilgili satır kilitlenir. Kısa işlemde JIT derlemesi de kapalıdır. Ekran ve raporlar etkilenmez.
# Ölçüm: tests/test_pgbench.py (NFR-03, NFR-08).
WRITE_SETTINGS = {"enable_seqscan": "off", "jit": "off"}
# Fonksiyonun planı bağlantıda saklanır ve ayar sonradan değişse de yenilenmez: fonksiyonu o bağlantıda önce bir ekran çağırdıysa
# (kampanya özeti, KYC, çekim durumu) yazma işlemi ekranın planını kullanır, WRITE_SETTINGS ona yetişmez. Bu yüzden planlayıcı
# bağlantının tamamında dizini yeğler; veri bellekteyken gerçek maliyet de buna yakındır. Büyük raporlar yine tam tarama yapabilir.
PLANNER_COSTS = {"random_page_cost": "1.1", "cpu_tuple_cost": "0.05"}
# Bütün defteri okuyan sorgular (rapor, mutabakat, özet yenileme, dönem sonu) milyonlarca satırda DB_STATEMENT_TIMEOUT_MS'yi
# aşar. `heavy` = saniye cinsinden kendi süre sınırı: ekranı bekleten sorguda SCREEN, arka plan işinde JOB. Aylık bölümler
# tek tek ve daha çok bellekle toplanır (NFR-08, NFR-09).
SCREEN, JOB = 60, 1800
HEAVY_SETTINGS = {"work_mem": "64MB", "enable_partitionwise_aggregate": "on"}


def _configure(conn):
    """Yeni bağlantı açılınca bir kez, havuzun arka plan iş parçacığında çalışır (kullanıcı beklemez):
    - denetim ve veri anahtarları oturum boyunca geçerli olur; her transaction başında yeniden yazılmaz,
    - bölümlü tabloların meta verisi önceden yüklenir (EXPLAIN yalnız planlar, veri okumaz),
    - hazırlanan sorgular ilk çalıştırmadan itibaren genel planı kullanır; planlayıcı dizini yeğler (PLANNER_COSTS)."""
    conn.prepare_threshold, conn.prepared_max = PREPARE_THRESHOLD, PREPARED_MAX
    conn.execute("SELECT set_config('magfi.audit_key', %s, false), set_config('magfi.data_key', %s, false), "
                 "set_config('plan_cache_mode', %s, false)"
                 + "".join(f", set_config('{name}', '{value}', false)" for name, value in PLANNER_COSTS.items()),
                 (settings.audit_key, settings.data_key, PLAN_CACHE_MODE))
    for table, column in WARM_TABLES.items():
        conn.execute(f"EXPLAIN SELECT 1 FROM {table} WHERE {column} = 0")
    conn.commit()


class _Pool(ConnectionPool):
    """Uygulamanın havuzu. `queue`: QUEUED işlemlerinin sırayla kullandığı tek bağlantı; onunla birlikte açılır ve kapanır."""

    def __init__(self, conninfo, **options):
        super().__init__(conninfo, **options)
        self.queue = ConnectionPool(conninfo, **{**options, "min_size": 1, "max_size": 1, "name": "magfi-sira"})

    def open(self, *args, **options):
        super().open(*args, **options)
        self.queue.open(*args, **options)

    def close(self, *args, **options):
        self.queue.close(*args, **options)
        super().close(*args, **options)


pool = _Pool(settings.app_dsn, min_size=2, max_size=settings.db_pool_max, timeout=settings.db_pool_timeout,
             open=False, name="magfi", configure=_configure,
             kwargs={"row_factory": dict_row,
                     "options": f"-c search_path=magfi,public -c statement_timeout={settings.db_statement_timeout_ms}"})

RETRYABLE = {"40001", "40P01", "55P03"}

# Para işlemleri sırayla çalışır (NFR-08). Yükleme onayı ve yayın ödemesi boşluksuz belge numarasını (DR-25) aynı satırdan alır, çekim
# talebi onların yazdığı satırları denetler, hepsi defterin aynı son sayfasına yazar: SERIALIZABLE'da aynı anda çalışanlardan yalnız
# biri tamamlanabilir, ötekiler geri alınırdı. Bir işlem 3–10 ms sürer; sıra beklemek, çakışıp yeniden denemekten kısadır.
# Dönem kapanışı da sıradadır: bütün defteri okur, o sırada tamamlanan tek bir ödeme onu geri aldırırdı.
# Sıra tek bir bağlantıdır (pool.queue), süreçler arasında danışma kilidiyle korunur. Kilit işlem başlamadan alınır: SERIALIZABLE
# işlemin okuma anı ilk sorguda sabitlenir, içeride beklemek çakışmayı önlemez. Bu işlemlerin içinden dış servis çağrılmaz.
QUEUED = {"topup_confirm", "topup_bank_confirm", "campaign_fund", "campaign_payout", "offer_pay", "withdrawal_request",
          "period_close"}
QUEUE_LOCK = 0x6D61676671  # "magfq"


@contextmanager
def _turn():
    """QUEUED sırası: bağlantı ve kilit işlem başlamadan alınır, yeniden denemelerde bırakılmaz."""
    with pool.queue.connection() as conn:
        try:
            _autocommit(conn, "SELECT pg_advisory_lock(%s)", (QUEUE_LOCK,))
        except psycopg.errors.QueryCanceled as e:   # öteki süreç sorgu süresi boyunca bırakmadı
            raise PoolTimeout("para işlemi sırası dolu") from e
        try:
            yield conn
        finally:
            try:
                _autocommit(conn, "SELECT pg_advisory_unlock(%s)", (QUEUE_LOCK,))
            except psycopg.Error:   # işlem çoktan sonuçlandı, hata gösterilmez; kilit bağlantıyla birlikte düşer
                conn.close()


def _autocommit(conn, sql, params):
    conn.autocommit = True
    try:
        return conn.execute(sql, params)
    finally:
        conn.autocommit = False


class AppError(Exception):
    """Kullanıcıya gösterilecek hata: SQLSTATE, Türkçe mesaj ve hata referansı."""

    def __init__(self, sqlstate, message, ref=None, detail=None):
        super().__init__(message)
        self.sqlstate, self.message, self.ref, self.detail = sqlstate, message, ref, detail

    def __str__(self):
        return f"{self.message}" + (f" (Hata ref: #{self.ref})" if self.ref else "")


def _set_session(cur, actor, reason=None, serializable=False, heavy=None):
    """İşlemi yapan kullanıcıyı yalnız bu transaction için yazar (denetim izi). Kullanıcısız okumalarda sorgu atılmaz:
    transaction'a özel ayar bittiğinde kendiliğinden boşalır, denetim tetikleyicisi boş değeri NULL sayar.
    Bütün ayarlar tek sorguda gider."""
    values = dict(WRITE_SETTINGS) if serializable else {}
    if heavy:
        values.update(HEAVY_SETTINGS, statement_timeout=f"{heavy}s")
    if actor:
        values["magfi.actor_id"] = str(actor)
    if reason and reason.strip():   # NFR-05: kural ve oran değişikliğinin gerekçesi
        values["magfi.reason"] = reason.strip()[:500]
    if values:
        cur.execute("SELECT " + ", ".join(f"set_config('{name}', %s, true)" for name in values), tuple(values.values()))


@contextmanager
def tx(actor=None, serializable=False, reason=None, conn=None, heavy=None):
    """Tek transaction. Hata olursa her şey geri alınır. `conn`: sıradaki işlemin bağlantısı (_turn); verilmezse havuzdan alınır.
    `heavy`: bütün defteri okuyan işin süre sınırı, saniye (HEAVY_SETTINGS)."""
    with nullcontext(conn) if conn else pool.connection() as conn:
        if serializable:
            conn.isolation_level = psycopg.IsolationLevel.SERIALIZABLE
        try:
            with conn.transaction():
                cur = conn.cursor()
                _set_session(cur, actor, reason, serializable, heavy)
                yield cur
        finally:
            conn.isolation_level = None


def query(sql, params=None, actor=None, heavy=None):
    """Tek sorgu. Kullanıcısız sorgu autocommit çalışır: BEGIN/COMMIT gidiş-dönüşü olmadan kendi başına tamamlanır
    (tek ifade zaten atomiktir). Kullanıcı adına sorgu, denetim izi için kullanıcıyı yazan transaction'da çalışır.
    Bağlantı yalnız sorgu süresince tutulur; bir istek başka bir bağlantıyı beklerken bağlantı tutmaz."""
    if actor or heavy:
        with tx(actor, heavy=heavy) as cur:
            cur.execute(sql, params)
            return cur.fetchall() if cur.description else []
    with pool.connection() as conn:
        conn.autocommit = True
        try:
            cur = conn.execute(sql, params)
            return cur.fetchall() if cur.description else []
        finally:
            conn.autocommit = False


def stream(sql, params=None, size=2000):
    """Büyük sonuç: satırlar sunucudaki imleçten `size` satırlık parçalarla okunur, hepsi belleğe alınmaz."""
    with tx(heavy=JOB) as cur, cur.connection.cursor("stream") as big:
        big.itersize = size
        yield from big.execute(sql, params)


def one(sql, params=None, actor=None, heavy=None):
    rows = query(sql, params, actor, heavy)
    return rows[0] if rows else None


_MESSAGES = {}  # SQLSTATE → kullanıcı mesajı; error_code tablosu çalışırken değişmez, her hatada yeniden okunmaz
UNEXPECTED = "Beklenmeyen bir hata oluştu. Lütfen hata referansıyla destek ekibine başvurun."


def user_message(sqlstate):
    if sqlstate in _MESSAGES:
        return _MESSAGES[sqlstate]
    try:
        r = one("SELECT message_tr FROM error_code WHERE sqlstate = %s", (sqlstate,))
    except Exception:  # noqa: BLE001  veritabanına ulaşılamıyorsa genel mesaj; önbelleğe yazılmaz
        return UNEXPECTED
    _MESSAGES[sqlstate] = r["message_tr"] if r else UNEXPECTED
    return _MESSAGES[sqlstate]


def log_error(sqlstate, routine, message, detail=None, account=None, request_ref=None, handling="USER_MESSAGE", conn=None):
    """Hata günlüğü asıl işlemden sonra kendi başına yazılır; işlem geri alınsa bile kayıt kalır."""
    try:
        with nullcontext(conn) if conn else pool.connection() as conn:
            conn.autocommit = True
            ref = conn.execute("SELECT fn_log_error(%s::text, %s::text, %s::text, %s::text, NULL, %s::bigint, %s::text, %s::text) AS error_log_id",
                               (sqlstate, routine, (message or "")[:2000], (detail or "")[:2000], account, request_ref,
                                handling)).fetchone()["error_log_id"]
            conn.autocommit = False
            return ref
    except Exception:  # noqa: BLE001
        log.exception("error_log yazılamadı")
        return None


# NFR-13: süresi ölçülen kritik işlemler (NFR-08: p95 en çok 3 saniye)
CRITICAL = {"topup_create": "TOPUP", "topup_confirm": "TOPUP", "topup_bank_confirm": "TOPUP", "campaign_fund": "SPEND", "campaign_payout": "SPEND", "offer_pay": "SPEND",
            "withdrawal_request": "WITHDRAWAL", "withdrawal_resume": "WITHDRAWAL", "withdrawal_complete": "WITHDRAWAL"}
_samples, _samples_lock, _samples_at = [], threading.Lock(), 0.0


def _sample(operation, seconds, ok):
    """Ölçüm bellekte toplanır, en çok on saniyede bir tek yazışta kaydedilir; ölçüm hatası işlemi etkilemez."""
    with _samples_lock:
        _samples.append((operation, int(seconds * 1000), ok))
        due = time.monotonic() - _samples_at > 10 or len(_samples) >= 100
    if due:
        flush_samples()


def flush_samples():
    global _samples_at
    with _samples_lock:
        batch, _samples[:] = _samples[:], []
        _samples_at = time.monotonic()
    if batch:
        try:
            query("SELECT fn_operation_record(%s::text[], %s::int[], %s::boolean[])", tuple(map(list, zip(*batch))))
        except Exception:  # noqa: BLE001
            log.exception("işlem süresi yazılamadı")


def run(routine, fn, actor=None, request_ref=None, serializable=True, retries=3, reason=None, heavy=None):
    operation = CRITICAL.get(routine)
    if not operation:
        return _run(routine, fn, actor, request_ref, serializable, retries, reason, heavy)
    start, ok = time.perf_counter(), False
    try:
        out = _run(routine, fn, actor, request_ref, serializable, retries, reason, heavy)
        ok = True
        return out
    finally:
        _sample(operation, time.perf_counter() - start, ok)


def _run(routine, fn, actor, request_ref, serializable, retries, reason, heavy=None):
    """İş fonksiyonunu tek transaction içinde çalıştırır; hata yönetimi burada (NFR-14).

    `reason`: değişikliğin gerekçesi. Kural tablolarında zorunludur (veritabanı MG084 ile reddeder) ve denetim izine yazılır."""
    with _turn() if routine in QUEUED else nullcontext() as conn:
        for attempt in range(1, retries + 1):
            try:
                with tx(actor, serializable, reason, conn, heavy) as cur:
                    return fn(cur)
            except PoolTimeout:   # havuz dolu, işlem hiç başlamadı: "beklenmeyen hata" değil 503 "yoğunuz" (main.py)
                raise
            except psycopg.Error as e:
                error, state = e, e.sqlstate or "XX000"
                if state not in RETRYABLE or attempt == retries:
                    break
                log_error(state, routine, str(e), "yeniden deneniyor", actor, request_ref, "RETRIED", conn)
                if not conn:   # sırası gelen işlem beklemeden yeniden dener: arkasındakiler onu bekliyor
                    time.sleep(0.05 * attempt)
    diag = getattr(error, "diag", None)
    ref = log_error(state, routine, getattr(diag, "message_primary", None) or str(error),
                    getattr(diag, "message_detail", None), actor, request_ref,
                    "ALERT" if state.startswith(("XX", "42P", "08")) else "USER_MESSAGE")
    raise AppError(state, user_message(state), ref, getattr(diag, "message_primary", None)) from error
