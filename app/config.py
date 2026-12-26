"""Ayarlar: ortam değişkenlerinden (.env dosyası da okunur)."""
import os
import pathlib
import urllib.parse

ROOT = pathlib.Path(__file__).resolve().parent.parent


def _load_env():
    f = ROOT / ".env"
    if f.exists():
        for line in f.read_text(encoding="utf-8").splitlines():
            line = line.strip()
            if line and not line.startswith("#") and "=" in line:
                k, v = line.split("=", 1)
                os.environ.setdefault(k.strip(), v.strip())


_load_env()


def cookie_secure(value: str, public_url: str) -> bool:
    """Çerezler yalnız HTTPS ile mi gönderilsin? COOKIE_SECURE=1/0; boşsa PUBLIC_URL https:// ile başlıyorsa açık."""
    value = value.strip()
    if value not in ("", "0", "1"):   # "true" gibi bir değer sessizce kapalı sayılmasın
        raise ValueError("COOKIE_SECURE yalnız 1, 0 ya da boş olabilir")
    return value == "1" if value else public_url.strip().lower().startswith("https://")


LOOPBACK = ("localhost", "127.0.0.1", "::1")


def is_local(host: str) -> bool:
    """Aynı makine: ağdan geçmeyen bağlantı (Unix soketi de)."""
    return host.strip().lower() in LOOPBACK or host.startswith("/")


def db_sslmode(value: str, host: str, dev_mode: bool) -> str:
    """NFR-07: veritabanı bağlantısının TLS düzeyi (libpq sslmode). Boşsa: üretimde uzak sunucuda require, diğerlerinde prefer."""
    value = value.strip().lower()
    if value and value not in ("disable", "allow", "prefer", "require", "verify-ca", "verify-full"):
        raise ValueError("DB_SSLMODE geçersiz: disable, allow, prefer, require, verify-ca ya da verify-full olmalı")
    return value or ("prefer" if dev_mode or is_local(host) else "require")


class Settings:
    db_host = os.getenv("DB_HOST", "localhost")
    db_port = os.getenv("DB_PORT", "5432")
    db_name = os.getenv("DB_NAME", "magfi")
    db_admin_user = os.getenv("DB_ADMIN_USER", "postgres")
    db_admin_password = os.getenv("DB_ADMIN_PASSWORD", "postgres")
    app_db_user = os.getenv("APP_DB_USER", "magfi_web")
    app_db_password = os.getenv("APP_DB_PASSWORD", "magfi_web_dev")
    # pgcrypto anahtarları (üretimde KMS / gizli kasa)
    audit_key = os.getenv("MAGFI_AUDIT_KEY", "dev-audit-key-degistirin")
    data_key = os.getenv("MAGFI_DATA_KEY", "dev-data-key-degistirin")
    session_hours = int(os.getenv("SESSION_HOURS", "12"))
    dev_mode = os.getenv("DEV_MODE", "1") == "1"
    # NFR-07: DB_SSLROOTCERT verify-ca / verify-full için kök sertifika dosyası
    db_sslmode = db_sslmode(os.getenv("DB_SSLMODE", ""), db_host, dev_mode)
    db_sslrootcert = os.getenv("DB_SSLROOTCERT", "").strip()
    # Canlı kullanım: para yalnız bankada gerçekleşince deftere yazılır, e-belge otoriteye elle verilir. 0: test sağlayıcıları.
    live_mode = (os.getenv("LIVE_MODE", "").strip() or ("0" if dev_mode else "1")) == "1"
    # Telegram (isteğe bağlı): bot bağlama, bildirim, giriş
    telegram_bot_token = os.getenv("TELEGRAM_BOT_TOKEN", "")
    telegram_bot_username = os.getenv("TELEGRAM_BOT_USERNAME", "")
    telegram_login_widget = os.getenv("TELEGRAM_LOGIN_WIDGET", "0") == "1"
    # Dışarıdan erişilen adres: reklam takip bağlantıları (/r/<kod>) bununla verilir
    public_url = os.getenv("PUBLIC_URL", "http://localhost:8000").rstrip("/")
    cookie_secure = cookie_secure(os.getenv("COOKIE_SECURE", ""), public_url)
    # E-posta (isteğe bağlı): geliştirmede Mailpit
    smtp_host = os.getenv("SMTP_HOST", "")
    smtp_port = int(os.getenv("SMTP_PORT", "1025"))
    smtp_from = os.getenv("SMTP_FROM", "Magfi <noreply@magfi.local>")
    smtp_user = os.getenv("SMTP_USER", "")
    smtp_password = os.getenv("SMTP_PASSWORD", "")
    smtp_tls = os.getenv("SMTP_TLS", "").strip().lower()   # starttls (587), ssl (465) ya da boş (şifresiz; yalnız geliştirme)
    # Test bankasının geri çevirdiği hesaplar (virgülle ayrılır); başarısız çekimi denemek için
    bank_reject_accounts = [a.strip().upper() for a in os.getenv("BANK_REJECT_ACCOUNTS", "TR050009900000000000000001").split(",") if a.strip()]
    tcmb_url = os.getenv("TCMB_URL", "https://www.tcmb.gov.tr/kurlar/today.xml")
    # Açılışta ve 15 dakikada bir bütün kur kaynaklarını kendiliğinden denetler (services/fx_auto.py)
    fx_auto_fetch = os.getenv("FX_AUTO_FETCH", "1") == "1"
    # TCMB'nin yayımlamadığı para birimleri (ör. BRL) için ECB referans kurları; anahtar gerekmez
    ecb_url = os.getenv("ECB_URL", "https://api.frankfurter.dev/v1/latest")
    # Piyasa kuru: karşılaştırma ve TCMB'ye ulaşılamadığında yedek (ücretsiz, anahtarsız, hafta sonu da güncellenir)
    fx_api_url = os.getenv("FX_API_URL", "https://api.frankfurter.dev/v2/rates")
    # Merkez bankaları (anahtarsız): Brezilya, Romanya, Kazakistan (services/fx_central.py)
    bcb_url = os.getenv("BCB_URL", "https://olinda.bcb.gov.br/olinda/servico/PTAX/versao/v1/odata").rstrip("/")
    bnr_url = os.getenv("BNR_URL", "https://curs.bnr.ro/nbrfxrates.xml")
    nbk_url = os.getenv("NBK_URL", "https://nationalbank.kz/rss/get_rates.cfm")
    # Yaptırım taraması (FR-36). public: BM, OFAC ve AB'nin yayımladığı listeler; test: yerleşik kurgusal liste.
    # SANCTIONS_URL verilirse ikisinin yerine o servis kullanılır.
    sanctions_source = os.getenv("SANCTIONS_SOURCE", "public").strip().lower()
    sanctions_un_url = os.getenv("SANCTIONS_UN_URL", "https://scsanctions.un.org/resources/xml/en/consolidated.xml")
    sanctions_ofac_url = os.getenv("SANCTIONS_OFAC_URL", "https://sanctionslistservice.ofac.treas.gov/api/PublicationPreview/exports").rstrip("/")
    sanctions_eu_url = os.getenv("SANCTIONS_EU_URL", "https://webgate.ec.europa.eu/fsd/fsf/public/files/csvFullSanctionsList_1_1/content?token=dG9rZW4tMjAxNw")
    sanctions_url = os.getenv("SANCTIONS_URL", "").rstrip("/")
    sanctions_api_key = os.getenv("SANCTIONS_API_KEY", "")

    # Yük altında dayanıklılık (bkz. app/guard.py). İşçi başına değerlerdir: toplam veritabanı bağlantısı
    # ≈ işçi sayısı × (DB_POOL_MAX + 1) olur (artı 1: para işlemi sırası) ve PostgreSQL'in max_connections değerinin (varsayılan 100) altında kalmalıdır.
    db_pool_max = int(os.getenv("DB_POOL_MAX", "20"))
    db_pool_timeout = float(os.getenv("DB_POOL_TIMEOUT", "5"))          # havuzda boş bağlantı bekleme (sn)
    db_statement_timeout_ms = int(os.getenv("DB_STATEMENT_TIMEOUT_MS", "15000"))  # kaçak sorgu sınırı
    max_inflight = int(os.getenv("MAX_INFLIGHT", "48"))                  # aynı anda işlenen istek
    queue_wait = float(os.getenv("QUEUE_WAIT", "3"))                     # sıra bekleme; aşılırsa 503
    login_per_minute = int(os.getenv("LOGIN_PER_MINUTE", "30"))          # IP başına giriş denemesi

    @property
    def admin_dsn(self):
        return (f"host={self.db_host} port={self.db_port} dbname={self.db_name} "
                f"user={self.db_admin_user} password={self.db_admin_password} {self._ssl}")

    @property
    def app_dsn(self):
        return (f"host={self.db_host} port={self.db_port} dbname={self.db_name} "
                f"user={self.app_db_user} password={self.app_db_password} {self._ssl}")

    @property
    def _ssl(self):
        return f"sslmode={self.db_sslmode}" + (f" sslrootcert='{self.db_sslrootcert}'" if self.db_sslrootcert else "")


    def check_production(self):
        """DEV_MODE=0 iken geliştirme varsayılanlarıyla açılmayı reddeder.

        Varsayılan anahtarlar herkesin bildiği değerlerdir; bunlarla şifrelenen IBAN, e-posta ve denetim izi
        fiilen şifresiz sayılır. Dikkat: dolu bir veritabanında anahtarı değiştirmek eski kayıtları okunamaz yapar.
        """
        if self.dev_mode:
            return
        problems = []
        for name, value, default in (("MAGFI_AUDIT_KEY", self.audit_key, "dev-audit-key-degistirin"),
                                     ("MAGFI_DATA_KEY", self.data_key, "dev-data-key-degistirin"),
                                     ("APP_DB_PASSWORD", self.app_db_password, "magfi_web_dev")):
            if value == default:
                problems.append(f"{name} geliştirme varsayılanında")
            elif len(value) < 16:
                problems.append(f"{name} en az 16 karakter olmalı")
        if self.audit_key == self.data_key:
            problems.append("MAGFI_AUDIT_KEY ile MAGFI_DATA_KEY aynı olmamalı")
        # NFR-07: iletimde şifreleme. Aynı makinedeki veritabanı ve adres (deneme kurulumu) ağdan geçmez.
        if not is_local(self.db_host) and self.db_sslmode not in ("require", "verify-ca", "verify-full"):
            problems.append("DB_SSLMODE uzak veritabanında require, verify-ca ya da verify-full olmalı")
        url = urllib.parse.urlsplit(self.public_url)
        if url.scheme != "https" and not is_local(url.hostname or ""):
            problems.append("PUBLIC_URL https:// ile başlamalı")
        elif url.scheme == "https" and not self.cookie_secure:
            problems.append("COOKIE_SECURE=0 HTTPS adresinde kullanılmaz")
        if not self.live_mode:   # test sağlayıcısında kullanıcı kendi ödemesini onaylar
            problems.append("LIVE_MODE=0 yalnız geliştirmede kullanılır")
        if self.sanctions_source != "public" and not self.sanctions_url:
            problems.append("SANCTIONS_SOURCE=test yalnız geliştirmede kullanılır")
        if not self.smtp_host and not self.telegram_bot_token:
            problems.append("SMTP_HOST ya da TELEGRAM_BOT_TOKEN gerekir (doğrulama kodları gönderilemez)")
        if self.smtp_user and self.smtp_tls not in ("starttls", "ssl"):
            problems.append("SMTP_USER verildiyse SMTP_TLS starttls ya da ssl olmalı (şifre açık gitmesin)")
        if problems:
            raise RuntimeError("Üretim modunda (DEV_MODE=0) uygun olmayan ayar: " + "; ".join(problems)
                               + ". Rastgele değer için: python -c \"import secrets; print(secrets.token_urlsafe(32))\"")


settings = Settings()
# pg_dump, pg_restore ve betiklerin doğrudan bağlantıları da aynı düzeyi kullanır
os.environ.setdefault("PGSSLMODE", settings.db_sslmode)
if settings.db_sslrootcert:
    os.environ.setdefault("PGSSLROOTCERT", settings.db_sslrootcert)
