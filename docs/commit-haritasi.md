# Gereksinim → commit haritası

Rapordaki bir maddenin depoda nerede olduğunu gösterir: kodu hangi dosyada, hangi commit ile geldi, kendi testi hangisi.
Ayrıntılı açıklama ve durum için: [izlenebilirlik.md](izlenebilirlik.md).

- **Kod:** gereksinimin migration ve uygulama dosyaları. Fonksiyon ve ekran adları izlenebilirlik tablosunun *Nerede* sütunundadır.
- **Commit'ler:** mesajında gereksinimin kodu geçen ya da bu dosyaları depoya ekleyen commit'ler, eskiden yeniye.
- **Testi:** gereksinimin kendi test dosyası ve o dosyayı ekleyen ya da değiştiren commit'ler.

Yeni commit mesajları konu satırında gereksinim kodunu, gövdede test dosyasının yolunu taşır
(ör. `FR-35: ...` ve `Test: tests/gereksinim/test_fr_35.py`).


## Fonksiyonel gereksinimler (FR)

### FR-01

**Bütçe yükleme**

- **Kod:** [110_app_core.sql](../db/migrations/110_app_core.sql), [625_live_operations.sql](../db/migrations/625_live_operations.sql), [630_currency_period_partition.sql](../db/migrations/630_currency_period_partition.sql)
- **Commit'ler:**
  - [`f90ab07`](https://github.com/grkmgoksel-jpg/Magfi/commit/f90ab07) 18.12.2026 · Projenin ilk yüklemesi: temel şema (001-110) ve ilk ekranlar (mesajı: "Add files via upload")
  - [`0a811f5`](https://github.com/grkmgoksel-jpg/Magfi/commit/0a811f5) 25.12.2026 · Canlı kullanım: gerçek havale, banka ödeme emirleri, resmî yaptırım listeleri ve merkez bankası kurları
- **Testi:** [test_fr_01.py](../tests/gereksinim/test_fr_01.py) · [`98af1d9`](https://github.com/grkmgoksel-jpg/Magfi/commit/98af1d9) Her gereksinim için ayrı test dosyası eklendi, [`8267866`](https://github.com/grkmgoksel-jpg/Magfi/commit/8267866) Para birimi, muhasebe dönemi ve bölüm yönetimi ile zorunlu değişiklik gerekçesi eklendi

### FR-02

**Çok para birimli cüzdan (kullanılabilir, bloke, alacak bakiyesi)**

- **Kod:** [040_core_ledger.sql](../db/migrations/040_core_ledger.sql), [110_app_core.sql](../db/migrations/110_app_core.sql)
- **Commit'ler:**
  - [`f90ab07`](https://github.com/grkmgoksel-jpg/Magfi/commit/f90ab07) 18.12.2026 · Projenin ilk yüklemesi: temel şema (001-110) ve ilk ekranlar (mesajı: "Add files via upload")
- **Testi:** [test_fr_02.py](../tests/gereksinim/test_fr_02.py) · [`98af1d9`](https://github.com/grkmgoksel-jpg/Magfi/commit/98af1d9) Her gereksinim için ayrı test dosyası eklendi

### FR-03

**Çoklu topluluk yönetimi**

- **Kod:** [040_core_ledger.sql](../db/migrations/040_core_ledger.sql), [180_whatsapp.sql](../db/migrations/180_whatsapp.sql), [715_reporting_amount_source.sql](../db/migrations/715_reporting_amount_source.sql)
- **Commit'ler:**
  - [`f90ab07`](https://github.com/grkmgoksel-jpg/Magfi/commit/f90ab07) 18.12.2026 · Projenin ilk yüklemesi: temel şema (001-110) ve ilk ekranlar (mesajı: "Add files via upload")
  - [`2238aac`](https://github.com/grkmgoksel-jpg/Magfi/commit/2238aac) 19.12.2026 · WhatsApp kanallarını ekle: kodla sahiplik doğrulama, onay ekranı ve vitrinde platform süzgeci
  - [`b55369a`](https://github.com/grkmgoksel-jpg/Magfi/commit/b55369a) 26.12.2026 · Beyan para birimindeki tutar, yevmiye kaynağı ve topluluk para birimi seçimi eklendi (FR-03, FR-26, NFR-01)
  - [`057e778`](https://github.com/grkmgoksel-jpg/Magfi/commit/057e778) 26.12.2026 · Yeni ekran metinleri altı dile çevrildi (FR-03, FR-05, FR-66)
- **Testi:** [test_fr_03.py](../tests/gereksinim/test_fr_03.py) · [`98af1d9`](https://github.com/grkmgoksel-jpg/Magfi/commit/98af1d9) Her gereksinim için ayrı test dosyası eklendi, [`076d4cd`](https://github.com/grkmgoksel-jpg/Magfi/commit/076d4cd) FR-03 testi: topluluğun para birimi seçimi

### FR-04

**Çapraz para birimli harcama**

- **Kod:** [080_functions_triggers.sql](../db/migrations/080_functions_triggers.sql), [110_app_core.sql](../db/migrations/110_app_core.sql)
- **Commit'ler:**
  - [`f90ab07`](https://github.com/grkmgoksel-jpg/Magfi/commit/f90ab07) 18.12.2026 · Projenin ilk yüklemesi: temel şema (001-110) ve ilk ekranlar (mesajı: "Add files via upload")
- **Testi:** [test_fr_04.py](../tests/gereksinim/test_fr_04.py) · [`98af1d9`](https://github.com/grkmgoksel-jpg/Magfi/commit/98af1d9) Her gereksinim için ayrı test dosyası eklendi

### FR-05

**Emanet (escrow) ve hakediş**

- **Kod:** [040_core_ledger.sql](../db/migrations/040_core_ledger.sql), [210_country_taxes.sql](../db/migrations/210_country_taxes.sql), [710_offer_payment_kyc_period.sql](../db/migrations/710_offer_payment_kyc_period.sql)
- **Commit'ler:**
  - [`f90ab07`](https://github.com/grkmgoksel-jpg/Magfi/commit/f90ab07) 18.12.2026 · Projenin ilk yüklemesi: temel şema (001-110) ve ilk ekranlar (mesajı: "Add files via upload")
  - [`6937e33`](https://github.com/grkmgoksel-jpg/Magfi/commit/6937e33) 19.12.2026 · Vergiyi topluluğun ülkesine göre hesapla: KDV, ISS/PIS/COFINS, stopaj, DHV
  - [`1f8e313`](https://github.com/grkmgoksel-jpg/Magfi/commit/1f8e313) 26.12.2026 · Açık teklif varken doğrudan ödeme engellendi, çekim belge eşiği ve kapalı dönem kuralı düzeltildi (FR-05, FR-35, FR-47)
  - [`057e778`](https://github.com/grkmgoksel-jpg/Magfi/commit/057e778) 26.12.2026 · Yeni ekran metinleri altı dile çevrildi (FR-03, FR-05, FR-66)
  - [`fca346a`](https://github.com/grkmgoksel-jpg/Magfi/commit/fca346a) 26.12.2026 · FR-05 testi: açık teklif varken doğrudan ödeme reddedilir
- **Testi:** [test_fr_05.py](../tests/gereksinim/test_fr_05.py) · [`98af1d9`](https://github.com/grkmgoksel-jpg/Magfi/commit/98af1d9) Her gereksinim için ayrı test dosyası eklendi

### FR-06

**Segment bazlı dinamik komisyon**

- **Kod:** [030_entities_rules.sql](../db/migrations/030_entities_rules.sql), [575_rounding_commission.sql](../db/migrations/575_rounding_commission.sql)
- **Commit'ler:**
  - [`f90ab07`](https://github.com/grkmgoksel-jpg/Magfi/commit/f90ab07) 18.12.2026 · Projenin ilk yüklemesi: temel şema (001-110) ve ilk ekranlar (mesajı: "Add files via upload")
  - [`7ac7139`](https://github.com/grkmgoksel-jpg/Magfi/commit/7ac7139) 24.12.2026 · Yuvarlama kuralı ve reklamveren segmentine göre komisyon eklendi (NFR-02, FR-06)
  - [`ab1a581`](https://github.com/grkmgoksel-jpg/Magfi/commit/ab1a581) 25.12.2026 · Müşteri yönetimi ekranı, risk puanı ve uyum ekibi rolü eklendi
- **Testi:** [test_fr_06.py](../tests/gereksinim/test_fr_06.py) · [`98af1d9`](https://github.com/grkmgoksel-jpg/Magfi/commit/98af1d9) Her gereksinim için ayrı test dosyası eklendi

### FR-07

**Tek para biriminde çekim**

- **Kod:** [330_withdrawal_currency.sql](../db/migrations/330_withdrawal_currency.sql), [585_fx_quote.sql](../db/migrations/585_fx_quote.sql)
- **Commit'ler:**
  - [`ffac896`](https://github.com/grkmgoksel-jpg/Magfi/commit/ffac896) 20.12.2026 · FR-06: Kazancın seçilen para biriminde çekilmesi eklendi *(mesajdaki FR-06 eski numaradır, bugünkü karşılığı FR-07)*
  - [`dea059e`](https://github.com/grkmgoksel-jpg/Magfi/commit/dea059e) 24.12.2026 · Süreyle kilitlenen kur teklifi eklendi (FR-53)
- **Testi:** [test_fr_07.py](../tests/gereksinim/test_fr_07.py) · [`98af1d9`](https://github.com/grkmgoksel-jpg/Magfi/commit/98af1d9) Her gereksinim için ayrı test dosyası eklendi, [`667d156`](https://github.com/grkmgoksel-jpg/Magfi/commit/667d156) FR-07 testi: beş para birimindeki kazancın USD çekimi (S6)

### FR-08

**Yükleme durum makinesi**

- **Kod:** [080_functions_triggers.sql](../db/migrations/080_functions_triggers.sql), [099_seed_reference.sql](../db/migrations/099_seed_reference.sql), [260_refunds.sql](../db/migrations/260_refunds.sql), [270_chargebacks.sql](../db/migrations/270_chargebacks.sql), [720_least_privilege.sql](../db/migrations/720_least_privilege.sql), [810_state_guard.sql](../db/migrations/810_state_guard.sql)
- **Commit'ler:**
  - [`f90ab07`](https://github.com/grkmgoksel-jpg/Magfi/commit/f90ab07) 18.12.2026 · Projenin ilk yüklemesi: temel şema (001-110) ve ilk ekranlar (mesajı: "Add files via upload")
  - [`33a7fc0`](https://github.com/grkmgoksel-jpg/Magfi/commit/33a7fc0) 20.12.2026 · FR-23: Reklamverenin harcanmamış bakiyesini iade talebi eklendi *(mesajdaki FR-23 eski numaradır, bugünkü karşılığı FR-10)*
  - [`4c32371`](https://github.com/grkmgoksel-jpg/Magfi/commit/4c32371) 20.12.2026 · FR-24: Kart ödemelerine gelen ters ibraz için bloke ve borç kaydı eklendi *(mesajdaki FR-24 eski numaradır, bugünkü karşılığı FR-11)*
  - [`a6ef91e`](https://github.com/grkmgoksel-jpg/Magfi/commit/a6ef91e) 26.12.2026 · Uygulama kullanıcısının tablolara doğrudan yazması kapatıldı (NFR-07, FR-08)
  - [`585f203`](https://github.com/grkmgoksel-jpg/Magfi/commit/585f203) 26.12.2026 · Yükleme ve çekim durumu yönetici bağlantısıyla da kural dışı değiştirilemiyor (FR-08, DR-20)
- **Testi:** [test_fr_08.py](../tests/gereksinim/test_fr_08.py) · [`98af1d9`](https://github.com/grkmgoksel-jpg/Magfi/commit/98af1d9) Her gereksinim için ayrı test dosyası eklendi, [`a1a403c`](https://github.com/grkmgoksel-jpg/Magfi/commit/a1a403c) FR-08 testi: başarısız yükleme doğrudan onaylanamaz, [`384a2d2`](https://github.com/grkmgoksel-jpg/Magfi/commit/384a2d2) FR-08 ve DR-20 testi: yönetici bağlantısı da kural dışı durum değişikliği yapamaz

### FR-09

**Çekim durum makinesi**

- **Kod:** [080_functions_triggers.sql](../db/migrations/080_functions_triggers.sql), [099_seed_reference.sql](../db/migrations/099_seed_reference.sql), [560_withdrawal_failed.sql](../db/migrations/560_withdrawal_failed.sql), [625_live_operations.sql](../db/migrations/625_live_operations.sql), [app/services/bank.py](../app/services/bank.py), [app/services/bank_files.py](../app/services/bank_files.py)
- **Commit'ler:**
  - [`f90ab07`](https://github.com/grkmgoksel-jpg/Magfi/commit/f90ab07) 18.12.2026 · Projenin ilk yüklemesi: temel şema (001-110) ve ilk ekranlar (mesajı: "Add files via upload")
  - [`45440f5`](https://github.com/grkmgoksel-jpg/Magfi/commit/45440f5) 24.12.2026 · Bankanın geri çevirdiği çekim Başarısız durumuna bağlandı (FR-09)
  - [`0a811f5`](https://github.com/grkmgoksel-jpg/Magfi/commit/0a811f5) 25.12.2026 · Canlı kullanım: gerçek havale, banka ödeme emirleri, resmî yaptırım listeleri ve merkez bankası kurları
- **Testi:** [test_fr_09.py](../tests/gereksinim/test_fr_09.py) · [`98af1d9`](https://github.com/grkmgoksel-jpg/Magfi/commit/98af1d9) Her gereksinim için ayrı test dosyası eklendi

### FR-10

**Kısmi ve tam iade**

- **Kod:** [260_refunds.sql](../db/migrations/260_refunds.sql), [470_refund_credit_notes.sql](../db/migrations/470_refund_credit_notes.sql), [625_live_operations.sql](../db/migrations/625_live_operations.sql)
- **Commit'ler:**
  - [`33a7fc0`](https://github.com/grkmgoksel-jpg/Magfi/commit/33a7fc0) 20.12.2026 · FR-23: Reklamverenin harcanmamış bakiyesini iade talebi eklendi *(mesajdaki FR-23 eski numaradır, bugünkü karşılığı FR-10)*
  - [`819acbc`](https://github.com/grkmgoksel-jpg/Magfi/commit/819acbc) 22.12.2026 · İade için bakiye yükleme belgesine bağlı düzeltme belgesi eklendi (FR-10)
  - [`eab9c0a`](https://github.com/grkmgoksel-jpg/Magfi/commit/eab9c0a) 24.12.2026 · Günlük ve aylık limitler ile işlem ücretleri kurala bağlandı (FR-57, FR-10)
  - [`0a811f5`](https://github.com/grkmgoksel-jpg/Magfi/commit/0a811f5) 25.12.2026 · Canlı kullanım: gerçek havale, banka ödeme emirleri, resmî yaptırım listeleri ve merkez bankası kurları
- **Testi:** [test_fr_10.py](../tests/gereksinim/test_fr_10.py) · [`98af1d9`](https://github.com/grkmgoksel-jpg/Magfi/commit/98af1d9) Her gereksinim için ayrı test dosyası eklendi

### FR-11

**Ters ibraz (chargeback)**

- **Kod:** [270_chargebacks.sql](../db/migrations/270_chargebacks.sql), [565_partial_corrections.sql](../db/migrations/565_partial_corrections.sql)
- **Commit'ler:**
  - [`4c32371`](https://github.com/grkmgoksel-jpg/Magfi/commit/4c32371) 20.12.2026 · FR-24: Kart ödemelerine gelen ters ibraz için bloke ve borç kaydı eklendi *(mesajdaki FR-24 eski numaradır, bugünkü karşılığı FR-11)*
  - [`32daf12`](https://github.com/grkmgoksel-jpg/Magfi/commit/32daf12) 24.12.2026 · Kısmi düzeltme ve ters ibrazda vergi düzeltmesi eklendi (FR-49, FR-11)
- **Testi:** [test_fr_11.py](../tests/gereksinim/test_fr_11.py) · [`98af1d9`](https://github.com/grkmgoksel-jpg/Magfi/commit/98af1d9) Her gereksinim için ayrı test dosyası eklendi

### FR-12

**Manuel finansal düzeltme (maker-checker)**

- **Kod:** [150_procedures_and_fixes.sql](../db/migrations/150_procedures_and_fixes.sql)
- **Commit'ler:**
  - [`3005485`](https://github.com/grkmgoksel-jpg/Magfi/commit/3005485) 19.12.2026 · Ters kayıt ve çift onaylı düzeltme için saklı yordamlar ekle, yuvarlamayı para birimine göre yap
- **Testi:** [test_fr_12.py](../tests/gereksinim/test_fr_12.py) · [`98af1d9`](https://github.com/grkmgoksel-jpg/Magfi/commit/98af1d9) Her gereksinim için ayrı test dosyası eklendi

### FR-13

**Tekrarlanan işlem koruması (idempotency)**

- **Kod:** [040_core_ledger.sql](../db/migrations/040_core_ledger.sql), [080_functions_triggers.sql](../db/migrations/080_functions_triggers.sql)
- **Commit'ler:**
  - [`f90ab07`](https://github.com/grkmgoksel-jpg/Magfi/commit/f90ab07) 18.12.2026 · Projenin ilk yüklemesi: temel şema (001-110) ve ilk ekranlar (mesajı: "Add files via upload")
- **Testi:** [test_fr_13.py](../tests/gereksinim/test_fr_13.py) · [`98af1d9`](https://github.com/grkmgoksel-jpg/Magfi/commit/98af1d9) Her gereksinim için ayrı test dosyası eklendi

### FR-14

**Para birimi yönetimi**

- **Kod:** [010_reference.sql](../db/migrations/010_reference.sql), [150_procedures_and_fixes.sql](../db/migrations/150_procedures_and_fixes.sql), [630_currency_period_partition.sql](../db/migrations/630_currency_period_partition.sql)
- **Commit'ler:**
  - [`f90ab07`](https://github.com/grkmgoksel-jpg/Magfi/commit/f90ab07) 18.12.2026 · Projenin ilk yüklemesi: temel şema (001-110) ve ilk ekranlar (mesajı: "Add files via upload")
  - [`3005485`](https://github.com/grkmgoksel-jpg/Magfi/commit/3005485) 19.12.2026 · Ters kayıt ve çift onaylı düzeltme için saklı yordamlar ekle, yuvarlamayı para birimine göre yap
- **Testi:** [test_fr_14.py](../tests/gereksinim/test_fr_14.py) · [`98af1d9`](https://github.com/grkmgoksel-jpg/Magfi/commit/98af1d9) Her gereksinim için ayrı test dosyası eklendi, [`8267866`](https://github.com/grkmgoksel-jpg/Magfi/commit/8267866) Para birimi, muhasebe dönemi ve bölüm yönetimi ile zorunlu değişiklik gerekçesi eklendi

### FR-15

**Kur verisi ve dönüşüm kaydı**

- **Kod:** [010_reference.sql](../db/migrations/010_reference.sql), [080_functions_triggers.sql](../db/migrations/080_functions_triggers.sql), [220_market_rates.sql](../db/migrations/220_market_rates.sql), [610_fx_source_selection.sql](../db/migrations/610_fx_source_selection.sql), [app/services/fx_central.py](../app/services/fx_central.py), [app/services/fx_auto.py](../app/services/fx_auto.py)
- **Commit'ler:**
  - [`f90ab07`](https://github.com/grkmgoksel-jpg/Magfi/commit/f90ab07) 18.12.2026 · Projenin ilk yüklemesi: temel şema (001-110) ve ilk ekranlar (mesajı: "Add files via upload")
  - [`ee6823f`](https://github.com/grkmgoksel-jpg/Magfi/commit/ee6823f) 18.12.2026 · TCMB kurlarını otomatik çek, süresi dolmadan uyar
  - [`765c0a4`](https://github.com/grkmgoksel-jpg/Magfi/commit/765c0a4) 19.12.2026 · Ücretsiz API'den piyasa kuru çek, TCMB kuru eskirse yedek olarak kullan
  - [`bea7df0`](https://github.com/grkmgoksel-jpg/Magfi/commit/bea7df0) 25.12.2026 · Kur kaynağı ülke, amaç ve önceliğe göre atamadan seçiliyor, çapraz kurun bacakları saklanıyor (FR-15, FR-16, FR-17)
  - [`0a811f5`](https://github.com/grkmgoksel-jpg/Magfi/commit/0a811f5) 25.12.2026 · Canlı kullanım: gerçek havale, banka ödeme emirleri, resmî yaptırım listeleri ve merkez bankası kurları
  - [`f58d021`](https://github.com/grkmgoksel-jpg/Magfi/commit/f58d021) 26.12.2026 · FR-15, FR-17: "Kurları şimdi güncelle" bütün kaynakları doğrudan API'lerinden çekiyor, kaynaklar 15 dakikada bir denetleniyor
  - [`7a52336`](https://github.com/grkmgoksel-jpg/Magfi/commit/7a52336) 26.12.2026 · FR-15, FR-17 testi: düğme bekleme süresine bakmadan bütün kaynakları sorar, 15 dakika sonra kaynaklar yeniden denetlenir
- **Testi:** [test_fr_15.py](../tests/gereksinim/test_fr_15.py) · [`98af1d9`](https://github.com/grkmgoksel-jpg/Magfi/commit/98af1d9) Her gereksinim için ayrı test dosyası eklendi

### FR-16

**Kur kaynağı ataması**

- **Kod:** [010_reference.sql](../db/migrations/010_reference.sql), [610_fx_source_selection.sql](../db/migrations/610_fx_source_selection.sql), [730_fx_lookup_speed.sql](../db/migrations/730_fx_lookup_speed.sql)
- **Commit'ler:**
  - [`f90ab07`](https://github.com/grkmgoksel-jpg/Magfi/commit/f90ab07) 18.12.2026 · Projenin ilk yüklemesi: temel şema (001-110) ve ilk ekranlar (mesajı: "Add files via upload")
  - [`bea7df0`](https://github.com/grkmgoksel-jpg/Magfi/commit/bea7df0) 25.12.2026 · Kur kaynağı ülke, amaç ve önceliğe göre atamadan seçiliyor, çapraz kurun bacakları saklanıyor (FR-15, FR-16, FR-17)
  - [`ffd9a13`](https://github.com/grkmgoksel-jpg/Magfi/commit/ffd9a13) 26.12.2026 · Kur araması hızlandırıldı, harcama süresi yarıya indi (FR-16, NFR-08)
- **Testi:** [test_fr_16.py](../tests/gereksinim/test_fr_16.py) · [`98af1d9`](https://github.com/grkmgoksel-jpg/Magfi/commit/98af1d9) Her gereksinim için ayrı test dosyası eklendi

### FR-17

**Yedek kur kaynağı (fallback)**

- **Kod:** [220_market_rates.sql](../db/migrations/220_market_rates.sql), [app/services/fx_auto.py](../app/services/fx_auto.py)
- **Commit'ler:**
  - [`ee6823f`](https://github.com/grkmgoksel-jpg/Magfi/commit/ee6823f) 18.12.2026 · TCMB kurlarını otomatik çek, süresi dolmadan uyar
  - [`c5793da`](https://github.com/grkmgoksel-jpg/Magfi/commit/c5793da) 18.12.2026 · TCMB'nin tüm para birimlerini tanı, TCMB'de olmayanları (BRL) ECB'den al
  - [`765c0a4`](https://github.com/grkmgoksel-jpg/Magfi/commit/765c0a4) 19.12.2026 · Ücretsiz API'den piyasa kuru çek, TCMB kuru eskirse yedek olarak kullan
  - [`bea7df0`](https://github.com/grkmgoksel-jpg/Magfi/commit/bea7df0) 25.12.2026 · Kur kaynağı ülke, amaç ve önceliğe göre atamadan seçiliyor, çapraz kurun bacakları saklanıyor (FR-15, FR-16, FR-17)
  - [`f58d021`](https://github.com/grkmgoksel-jpg/Magfi/commit/f58d021) 26.12.2026 · FR-15, FR-17: "Kurları şimdi güncelle" bütün kaynakları doğrudan API'lerinden çekiyor, kaynaklar 15 dakikada bir denetleniyor
  - [`7a52336`](https://github.com/grkmgoksel-jpg/Magfi/commit/7a52336) 26.12.2026 · FR-15, FR-17 testi: düğme bekleme süresine bakmadan bütün kaynakları sorar, 15 dakika sonra kaynaklar yeniden denetlenir
- **Testi:** [test_fr_17.py](../tests/gereksinim/test_fr_17.py) · [`98af1d9`](https://github.com/grkmgoksel-jpg/Magfi/commit/98af1d9) Her gereksinim için ayrı test dosyası eklendi

### FR-18

**Gerçekleşen kur farkı**

- **Kod:** [370_realized_fx.sql](../db/migrations/370_realized_fx.sql)
- **Commit'ler:**
  - [`738196c`](https://github.com/grkmgoksel-jpg/Magfi/commit/738196c) 22.12.2026 · Gerçekleşen kur farkının fx_ledger'a ve deftere yazılması eklendi (FR-18, DR-13)
- **Testi:** [test_fr_18.py](../tests/gereksinim/test_fr_18.py) · [`98af1d9`](https://github.com/grkmgoksel-jpg/Magfi/commit/98af1d9) Her gereksinim için ayrı test dosyası eklendi

### FR-19

**Kur makası (spread)**

- **Kod:** [410_fx_spread.sql](../db/migrations/410_fx_spread.sql)
- **Commit'ler:**
  - [`04b802c`](https://github.com/grkmgoksel-jpg/Magfi/commit/04b802c) 22.12.2026 · Kur makası ve kambiyo geliri eklendi (FR-19)
- **Testi:** [test_fr_19.py](../tests/gereksinim/test_fr_19.py) · [`98af1d9`](https://github.com/grkmgoksel-jpg/Magfi/commit/98af1d9) Her gereksinim için ayrı test dosyası eklendi

### FR-20

**Dönem sonu kur değerlemesi**

- **Kod:** [360_fx_difference.sql](../db/migrations/360_fx_difference.sql), [440_fx_revaluation.sql](../db/migrations/440_fx_revaluation.sql), [835_period_close_scale.sql](../db/migrations/835_period_close_scale.sql)
- **Commit'ler:**
  - [`f3f84bf`](https://github.com/grkmgoksel-jpg/Magfi/commit/f3f84bf) 21.12.2026 · DR-13: Kambiyo farkı raporu eklendi
  - [`028ab3b`](https://github.com/grkmgoksel-jpg/Magfi/commit/028ab3b) 22.12.2026 · Dönem sonu kur değerlemesi kayda geçirildi (FR-20)
  - [`71522ea`](https://github.com/grkmgoksel-jpg/Magfi/commit/71522ea) 26.12.2026 · Dönem kapanışı büyük defterde ve uzun kur geçmişinde de tamamlanıyor (FR-20, FR-47, NFR-08)
- **Testi:** [test_fr_20.py](../tests/gereksinim/test_fr_20.py) · [`98af1d9`](https://github.com/grkmgoksel-jpg/Magfi/commit/98af1d9) Her gereksinim için ayrı test dosyası eklendi, [`c7446b1`](https://github.com/grkmgoksel-jpg/Magfi/commit/c7446b1) FR-20 testi: büyük defterde ve iki yıllık kur geçmişinde dönem kapanır (FR-47), [`fcbad57`](https://github.com/grkmgoksel-jpg/Magfi/commit/fcbad57) FR-20 testi: dönem sonu taşıma kuru doğru kurdan ve doğru hesaptan hesaplanır

### FR-21

**Vergi bağlantı noktalarının kaydı**

- **Kod:** [040_core_ledger.sql](../db/migrations/040_core_ledger.sql), [580_tax_connection_points.sql](../db/migrations/580_tax_connection_points.sql)
- **Commit'ler:**
  - [`f90ab07`](https://github.com/grkmgoksel-jpg/Magfi/commit/f90ab07) 18.12.2026 · Projenin ilk yüklemesi: temel şema (001-110) ve ilk ekranlar (mesajı: "Add files via upload")
  - [`8dc3550`](https://github.com/grkmgoksel-jpg/Magfi/commit/8dc3550) 24.12.2026 · Vergi bağlantı noktaları ve belediye düzeyinde vergi eklendi (FR-21, FR-24, FR-31)
- **Testi:** [test_fr_21.py](../tests/gereksinim/test_fr_21.py) · [`98af1d9`](https://github.com/grkmgoksel-jpg/Magfi/commit/98af1d9) Her gereksinim için ayrı test dosyası eklendi

### FR-22

**Kural tabanlı vergi belirleme**

- **Kod:** [030_entities_rules.sql](../db/migrations/030_entities_rules.sql), [210_country_taxes.sql](../db/migrations/210_country_taxes.sql), [600_advertiser_invoice.sql](../db/migrations/600_advertiser_invoice.sql), [615_tax_rule_scope.sql](../db/migrations/615_tax_rule_scope.sql), [705_country_value_fixes.sql](../db/migrations/705_country_value_fixes.sql)
- **Commit'ler:**
  - [`f90ab07`](https://github.com/grkmgoksel-jpg/Magfi/commit/f90ab07) 18.12.2026 · Projenin ilk yüklemesi: temel şema (001-110) ve ilk ekranlar (mesajı: "Add files via upload")
  - [`6937e33`](https://github.com/grkmgoksel-jpg/Magfi/commit/6937e33) 19.12.2026 · Vergiyi topluluğun ülkesine göre hesapla: KDV, ISS/PIS/COFINS, stopaj, DHV
  - [`4e5953f`](https://github.com/grkmgoksel-jpg/Magfi/commit/4e5953f) 25.12.2026 · Reklamveren faturası ve müşterinin kestiği stopaj eklendi (FR-22, FR-27)
  - [`a0776b3`](https://github.com/grkmgoksel-jpg/Magfi/commit/a0776b3) 25.12.2026 · Vergi rejimi, vergi doğum tarihi ve tüzel kişilik bazında dönemsel vergi eklendi (FR-22, FR-24, FR-25)
  - [`6b51355`](https://github.com/grkmgoksel-jpg/Magfi/commit/6b51355) 26.12.2026 · Kazakistan başvuru süresi ve Romanya KDV başlangıcı düzeltildi
- **Testi:** [test_fr_22.py](../tests/gereksinim/test_fr_22.py) · [`98af1d9`](https://github.com/grkmgoksel-jpg/Magfi/commit/98af1d9) Her gereksinim için ayrı test dosyası eklendi, [`c4eb964`](https://github.com/grkmgoksel-jpg/Magfi/commit/c4eb964) Vergi kaydı takibi raporun S4 senaryosuna göre tamamlandı

### FR-23

**Oran versiyonlama ve geçmişin korunması**

- **Kod:** [030_entities_rules.sql](../db/migrations/030_entities_rules.sql)
- **Commit'ler:**
  - [`f90ab07`](https://github.com/grkmgoksel-jpg/Magfi/commit/f90ab07) 18.12.2026 · Projenin ilk yüklemesi: temel şema (001-110) ve ilk ekranlar (mesajı: "Add files via upload")
- **Testi:** [test_fr_23.py](../tests/gereksinim/test_fr_23.py) · [`98af1d9`](https://github.com/grkmgoksel-jpg/Magfi/commit/98af1d9) Her gereksinim için ayrı test dosyası eklendi, [`c4eb964`](https://github.com/grkmgoksel-jpg/Magfi/commit/c4eb964) Vergi kaydı takibi raporun S4 senaryosuna göre tamamlandı

### FR-24

**Vergi tarihi ve saat dilimi**

- **Kod:** [040_core_ledger.sql](../db/migrations/040_core_ledger.sql), [580_tax_connection_points.sql](../db/migrations/580_tax_connection_points.sql), [615_tax_rule_scope.sql](../db/migrations/615_tax_rule_scope.sql)
- **Commit'ler:**
  - [`f90ab07`](https://github.com/grkmgoksel-jpg/Magfi/commit/f90ab07) 18.12.2026 · Projenin ilk yüklemesi: temel şema (001-110) ve ilk ekranlar (mesajı: "Add files via upload")
  - [`8dc3550`](https://github.com/grkmgoksel-jpg/Magfi/commit/8dc3550) 24.12.2026 · Vergi bağlantı noktaları ve belediye düzeyinde vergi eklendi (FR-21, FR-24, FR-31)
  - [`a0776b3`](https://github.com/grkmgoksel-jpg/Magfi/commit/a0776b3) 25.12.2026 · Vergi rejimi, vergi doğum tarihi ve tüzel kişilik bazında dönemsel vergi eklendi (FR-22, FR-24, FR-25)
- **Testi:** [test_fr_24.py](../tests/gereksinim/test_fr_24.py) · [`98af1d9`](https://github.com/grkmgoksel-jpg/Magfi/commit/98af1d9) Her gereksinim için ayrı test dosyası eklendi, [`c4eb964`](https://github.com/grkmgoksel-jpg/Magfi/commit/c4eb964) Vergi kaydı takibi raporun S4 senaryosuna göre tamamlandı

### FR-25

**Platform düzeyindeki vergiler (DHV, eşik)**

- **Kod:** [200_dst_and_retention_fix.sql](../db/migrations/200_dst_and_retention_fix.sql), [615_tax_rule_scope.sql](../db/migrations/615_tax_rule_scope.sql), [635_reporting_amounts.sql](../db/migrations/635_reporting_amounts.sql)
- **Commit'ler:**
  - [`e1b3896`](https://github.com/grkmgoksel-jpg/Magfi/commit/e1b3896) 19.12.2026 · DHV oranları ve saklama süreleri gereksinim raporuyla eşitlendi
  - [`a0776b3`](https://github.com/grkmgoksel-jpg/Magfi/commit/a0776b3) 25.12.2026 · Vergi rejimi, vergi doğum tarihi ve tüzel kişilik bazında dönemsel vergi eklendi (FR-22, FR-24, FR-25)
- **Testi:** [test_fr_25.py](../tests/gereksinim/test_fr_25.py) · [`98af1d9`](https://github.com/grkmgoksel-jpg/Magfi/commit/98af1d9) Her gereksinim için ayrı test dosyası eklendi, [`d18080e`](https://github.com/grkmgoksel-jpg/Magfi/commit/d18080e) Vergide beyan para birimi, defterde yerel karşılık ve dünya geneli hasılat eşiği eklendi

### FR-26

**Çift para biriminde tutar**

- **Kod:** [040_core_ledger.sql](../db/migrations/040_core_ledger.sql), [635_reporting_amounts.sql](../db/migrations/635_reporting_amounts.sql), [715_reporting_amount_source.sql](../db/migrations/715_reporting_amount_source.sql), [735_reporting_reference_rate.sql](../db/migrations/735_reporting_reference_rate.sql), [app/routes/finance.py](../app/routes/finance.py)
- **Commit'ler:**
  - [`f90ab07`](https://github.com/grkmgoksel-jpg/Magfi/commit/f90ab07) 18.12.2026 · Projenin ilk yüklemesi: temel şema (001-110) ve ilk ekranlar (mesajı: "Add files via upload")
  - [`b55369a`](https://github.com/grkmgoksel-jpg/Magfi/commit/b55369a) 26.12.2026 · Beyan para birimindeki tutar, yevmiye kaynağı ve topluluk para birimi seçimi eklendi (FR-03, FR-26, NFR-01)
  - [`848fc5f`](https://github.com/grkmgoksel-jpg/Magfi/commit/848fc5f) 26.12.2026 · FR-26: Beyan tutarı, alış kuru yayımlanmayan para çiftlerinde de yazılıyor
  - [`5e65d4d`](https://github.com/grkmgoksel-jpg/Magfi/commit/5e65d4d) 26.12.2026 · Tüm işlemler raporuna beyan para birimindeki tutar eklendi (FR-26)
- **Testi:** [test_fr_26.py](../tests/gereksinim/test_fr_26.py) · [`98af1d9`](https://github.com/grkmgoksel-jpg/Magfi/commit/98af1d9) Her gereksinim için ayrı test dosyası eklendi, [`d18080e`](https://github.com/grkmgoksel-jpg/Magfi/commit/d18080e) Vergide beyan para birimi, defterde yerel karşılık ve dünya geneli hasılat eşiği eklendi, [`c4eb964`](https://github.com/grkmgoksel-jpg/Magfi/commit/c4eb964) Vergi kaydı takibi raporun S4 senaryosuna göre tamamlandı, [`ab9bfb6`](https://github.com/grkmgoksel-jpg/Magfi/commit/ab9bfb6) FR-26 testi: her işlemin beyan para birimindeki tutarı ve kuru, [`0eb8148`](https://github.com/grkmgoksel-jpg/Magfi/commit/0eb8148) FR-26 testi: güncel kur yoksa merkez bankasının bilinen son kuru yazılır

### FR-27

**Stopaj satırı ve brüte iblağ**

- **Kod:** [210_country_taxes.sql](../db/migrations/210_country_taxes.sql), [595_wht_gross_up.sql](../db/migrations/595_wht_gross_up.sql), [600_advertiser_invoice.sql](../db/migrations/600_advertiser_invoice.sql), [685_report_v21_values.sql](../db/migrations/685_report_v21_values.sql), [700_report_scenario_defaults.sql](../db/migrations/700_report_scenario_defaults.sql)
- **Commit'ler:**
  - [`6937e33`](https://github.com/grkmgoksel-jpg/Magfi/commit/6937e33) 19.12.2026 · Vergiyi topluluğun ülkesine göre hesapla: KDV, ISS/PIS/COFINS, stopaj, DHV
  - [`33821a9`](https://github.com/grkmgoksel-jpg/Magfi/commit/33821a9) 24.12.2026 · Magfi'nin üstlendiği stopajda brüte iblağ eklendi (FR-27)
  - [`4e5953f`](https://github.com/grkmgoksel-jpg/Magfi/commit/4e5953f) 25.12.2026 · Reklamveren faturası ve müşterinin kestiği stopaj eklendi (FR-22, FR-27)
- **Testi:** [test_fr_27.py](../tests/gereksinim/test_fr_27.py) · [`98af1d9`](https://github.com/grkmgoksel-jpg/Magfi/commit/98af1d9) Her gereksinim için ayrı test dosyası eklendi, [`54f2807`](https://github.com/grkmgoksel-jpg/Magfi/commit/54f2807) Saklama süreleri ve stopaj oranları son rapora göre düzeltildi, [`c7463c7`](https://github.com/grkmgoksel-jpg/Magfi/commit/c7463c7) Rapordaki örnek değerler varsayılan yapıldı

### FR-28

**KDV oranı, sorumlusu ve gerekçesi**

- **Kod:** [040_core_ledger.sql](../db/migrations/040_core_ledger.sql), [210_country_taxes.sql](../db/migrations/210_country_taxes.sql)
- **Commit'ler:**
  - [`f90ab07`](https://github.com/grkmgoksel-jpg/Magfi/commit/f90ab07) 18.12.2026 · Projenin ilk yüklemesi: temel şema (001-110) ve ilk ekranlar (mesajı: "Add files via upload")
  - [`6937e33`](https://github.com/grkmgoksel-jpg/Magfi/commit/6937e33) 19.12.2026 · Vergiyi topluluğun ülkesine göre hesapla: KDV, ISS/PIS/COFINS, stopaj, DHV
- **Testi:** [test_fr_28.py](../tests/gereksinim/test_fr_28.py) · [`98af1d9`](https://github.com/grkmgoksel-jpg/Magfi/commit/98af1d9) Her gereksinim için ayrı test dosyası eklendi, [`918adc3`](https://github.com/grkmgoksel-jpg/Magfi/commit/918adc3) FR-28 testi: hizmet ihracı istisnası ve kapsam dışı gerekçeleri

### FR-29

**B2B vergi numarası doğrulaması**

- **Kod:** [020_parties.sql](../db/migrations/020_parties.sql), [210_country_taxes.sql](../db/migrations/210_country_taxes.sql), [620_vat_id_recheck.sql](../db/migrations/620_vat_id_recheck.sql), [695_country_parameters.sql](../db/migrations/695_country_parameters.sql), [app/services/vies.py](../app/services/vies.py)
- **Commit'ler:**
  - [`f90ab07`](https://github.com/grkmgoksel-jpg/Magfi/commit/f90ab07) 18.12.2026 · Projenin ilk yüklemesi: temel şema (001-110) ve ilk ekranlar (mesajı: "Add files via upload")
  - [`6937e33`](https://github.com/grkmgoksel-jpg/Magfi/commit/6937e33) 19.12.2026 · Vergiyi topluluğun ülkesine göre hesapla: KDV, ISS/PIS/COFINS, stopaj, DHV
  - [`490f32d`](https://github.com/grkmgoksel-jpg/Magfi/commit/490f32d) 25.12.2026 · KDV numarası sonradan doğrulanınca kesilen KDV geri veriliyor ve fatura yenileniyor (FR-29, FR-49)
- **Testi:** [test_fr_29.py](../tests/gereksinim/test_fr_29.py) · [`98af1d9`](https://github.com/grkmgoksel-jpg/Magfi/commit/98af1d9) Her gereksinim için ayrı test dosyası eklendi, [`8ee38d9`](https://github.com/grkmgoksel-jpg/Magfi/commit/8ee38d9) Ülke bazında KYC eşiği ve belge süreleri eklendi

### FR-30

**Çifte vergilendirmeyi önleme (DTT) oranı**

- **Kod:** [420_residency_dtt.sql](../db/migrations/420_residency_dtt.sql), [520_dtt_rate_admin.sql](../db/migrations/520_dtt_rate_admin.sql), [665_document_files.sql](../db/migrations/665_document_files.sql)
- **Commit'ler:**
  - [`72f3e9b`](https://github.com/grkmgoksel-jpg/Magfi/commit/72f3e9b) 23.12.2026 · Mukimlik belgesi takibi ve anlaşma oranı eklendi (FR-51, FR-30)
  - [`75a6dcf`](https://github.com/grkmgoksel-jpg/Magfi/commit/75a6dcf) 23.12.2026 · Alış KDV'si ve anlaşma oranı ekranları, vergi raporunda KDV ayrımı
- **Testi:** [test_fr_30.py](../tests/gereksinim/test_fr_30.py) · [`98af1d9`](https://github.com/grkmgoksel-jpg/Magfi/commit/98af1d9) Her gereksinim için ayrı test dosyası eklendi, [`d007649`](https://github.com/grkmgoksel-jpg/Magfi/commit/d007649) Mukimlik belgesi onayı, topluluk sahibi faturası, borç silme ve ekstre farkı kapatma eklendi

### FR-31

**Kod değişmeden yeni yargı alanı**

- **Kod:** [160_regions_and_platforms.sql](../db/migrations/160_regions_and_platforms.sql), [170_mexico.sql](../db/migrations/170_mexico.sql), [580_tax_connection_points.sql](../db/migrations/580_tax_connection_points.sql)
- **Commit'ler:**
  - [`2614e49`](https://github.com/grkmgoksel-jpg/Magfi/commit/2614e49) 19.12.2026 · Veri bölgesi, banka hesabı biçimi ve platformu sabit listeden tabloya taşı
  - [`403dcb1`](https://github.com/grkmgoksel-jpg/Magfi/commit/403dcb1) 19.12.2026 · Meksika'yı yalnız veriyle ekle: MXN, CLABE, limit, vergi ve saklama kuralları
  - [`8dc3550`](https://github.com/grkmgoksel-jpg/Magfi/commit/8dc3550) 24.12.2026 · Vergi bağlantı noktaları ve belediye düzeyinde vergi eklendi (FR-21, FR-24, FR-31)
- **Testi:** [test_fr_31.py](../tests/gereksinim/test_fr_31.py) · [`98af1d9`](https://github.com/grkmgoksel-jpg/Magfi/commit/98af1d9) Her gereksinim için ayrı test dosyası eklendi

### FR-32

**Kayıt eşiği ve yükümlülük takibi**

- **Kod:** [030_entities_rules.sql](../db/migrations/030_entities_rules.sql), [475_registration_threshold.sql](../db/migrations/475_registration_threshold.sql), [690_registration_rule.sql](../db/migrations/690_registration_rule.sql)
- **Commit'ler:**
  - [`f90ab07`](https://github.com/grkmgoksel-jpg/Magfi/commit/f90ab07) 18.12.2026 · Projenin ilk yüklemesi: temel şema (001-110) ve ilk ekranlar (mesajı: "Add files via upload")
  - [`39bbf7b`](https://github.com/grkmgoksel-jpg/Magfi/commit/39bbf7b) 22.12.2026 · Vergi kaydı eşiği uyarısı ve kayıtla devreye giren vergi kuralı eklendi (FR-32)
- **Testi:** [test_fr_32.py](../tests/gereksinim/test_fr_32.py) · [`98af1d9`](https://github.com/grkmgoksel-jpg/Magfi/commit/98af1d9) Her gereksinim için ayrı test dosyası eklendi, [`c4eb964`](https://github.com/grkmgoksel-jpg/Magfi/commit/c4eb964) Vergi kaydı takibi raporun S4 senaryosuna göre tamamlandı

### FR-33

**Tüzel kişilik ve yükümlülük tanımı**

- **Kod:** [030_entities_rules.sql](../db/migrations/030_entities_rules.sql), [570_edocuments.sql](../db/migrations/570_edocuments.sql)
- **Commit'ler:**
  - [`f90ab07`](https://github.com/grkmgoksel-jpg/Magfi/commit/f90ab07) 18.12.2026 · Projenin ilk yüklemesi: temel şema (001-110) ve ilk ekranlar (mesajı: "Add files via upload")
  - [`9c486af`](https://github.com/grkmgoksel-jpg/Magfi/commit/9c486af) 24.12.2026 · Ülke e-belge eklentileri ve beyan kuyruğu eklendi (FR-41, FR-33)
- **Testi:** [test_fr_33.py](../tests/gereksinim/test_fr_33.py) · [`98af1d9`](https://github.com/grkmgoksel-jpg/Magfi/commit/98af1d9) Her gereksinim için ayrı test dosyası eklendi

### FR-34

**CRM ve vergi profili (tarihçeli)**

- **Kod:** [020_parties.sql](../db/migrations/020_parties.sql), [390_data_subject_requests.sql](../db/migrations/390_data_subject_requests.sql), [650_customer_risk.sql](../db/migrations/650_customer_risk.sql)
- **Commit'ler:**
  - [`f90ab07`](https://github.com/grkmgoksel-jpg/Magfi/commit/f90ab07) 18.12.2026 · Projenin ilk yüklemesi: temel şema (001-110) ve ilk ekranlar (mesajı: "Add files via upload")
  - [`e4f27e2`](https://github.com/grkmgoksel-jpg/Magfi/commit/e4f27e2) 22.12.2026 · Veri sahibi başvurusu, anonimleştirme, veri ihlali kaydı ve saklama süresi koruması eklendi (FR-61, FR-46, FR-45)
- **Testi:** [test_fr_34.py](../tests/gereksinim/test_fr_34.py) · [`98af1d9`](https://github.com/grkmgoksel-jpg/Magfi/commit/98af1d9) Her gereksinim için ayrı test dosyası eklendi, [`ab1a581`](https://github.com/grkmgoksel-jpg/Magfi/commit/ab1a581) Müşteri yönetimi ekranı, risk puanı ve uyum ekibi rolü eklendi

### FR-35

**KYC eşiği**

- **Kod:** [280_kyc_withdrawal.sql](../db/migrations/280_kyc_withdrawal.sql), [640_withdrawal_kyc_hold.sql](../db/migrations/640_withdrawal_kyc_hold.sql), [695_country_parameters.sql](../db/migrations/695_country_parameters.sql), [700_report_scenario_defaults.sql](../db/migrations/700_report_scenario_defaults.sql), [710_offer_payment_kyc_period.sql](../db/migrations/710_offer_payment_kyc_period.sql), [815_kyc_total.sql](../db/migrations/815_kyc_total.sql)
- **Commit'ler:**
  - [`b7ba8f7`](https://github.com/grkmgoksel-jpg/Magfi/commit/b7ba8f7) 20.12.2026 · FR-29: Eşiği aşan çekimler için kimlik ve ikametgah belgesi doğrulaması eklendi *(mesajdaki FR-29 eski numaradır, bugünkü karşılığı FR-35)*
  - [`8ee38d9`](https://github.com/grkmgoksel-jpg/Magfi/commit/8ee38d9) 26.12.2026 · Ülke bazında KYC eşiği ve belge süreleri eklendi
  - [`1f8e313`](https://github.com/grkmgoksel-jpg/Magfi/commit/1f8e313) 26.12.2026 · Açık teklif varken doğrudan ödeme engellendi, çekim belge eşiği ve kapalı dönem kuralı düzeltildi (FR-05, FR-35, FR-47)
  - [`9f8491c`](https://github.com/grkmgoksel-jpg/Magfi/commit/9f8491c) 26.12.2026 · KYC eşiği doğrudan kuru olmayan para birimlerindeki çekimleri de sayıyor (FR-35)
- **Testi:** [test_fr_35.py](../tests/gereksinim/test_fr_35.py) · [`98af1d9`](https://github.com/grkmgoksel-jpg/Magfi/commit/98af1d9) Her gereksinim için ayrı test dosyası eklendi, [`39e6c9e`](https://github.com/grkmgoksel-jpg/Magfi/commit/39e6c9e) KYC eşiğini aşan çekim onay bekleyecek şekilde düzenlendi, [`c7463c7`](https://github.com/grkmgoksel-jpg/Magfi/commit/c7463c7) Rapordaki örnek değerler varsayılan yapıldı, [`501cdf3`](https://github.com/grkmgoksel-jpg/Magfi/commit/501cdf3) FR-35 testi: iptal edilen çekim ve eksik kur, [`c194803`](https://github.com/grkmgoksel-jpg/Magfi/commit/c194803) FR-35 testi: aralarında kur olmayan cüzdanların çekimi de KYC eşiğine sayılır

### FR-36

**Yaptırım ve AML taraması**

- **Kod:** [400_sanctions_screening.sql](../db/migrations/400_sanctions_screening.sql), [625_live_operations.sql](../db/migrations/625_live_operations.sql), [app/services/sanctions.py](../app/services/sanctions.py), [app/services/sanctions_lists.py](../app/services/sanctions_lists.py)
- **Commit'ler:**
  - [`58864fd`](https://github.com/grkmgoksel-jpg/Magfi/commit/58864fd) 22.12.2026 · Kayıt ve çekimde yaptırım listesi taraması eklendi (FR-36)
  - [`0a811f5`](https://github.com/grkmgoksel-jpg/Magfi/commit/0a811f5) 25.12.2026 · Canlı kullanım: gerçek havale, banka ödeme emirleri, resmî yaptırım listeleri ve merkez bankası kurları
  - [`891f6f8`](https://github.com/grkmgoksel-jpg/Magfi/commit/891f6f8) 26.12.2026 · Aynı anda yapılan para işlemleri sıraya alındı, artık birbirini geri aldırmıyor (NFR-03, NFR-08)
- **Testi:** [test_fr_36.py](../tests/gereksinim/test_fr_36.py) · [`98af1d9`](https://github.com/grkmgoksel-jpg/Magfi/commit/98af1d9) Her gereksinim için ayrı test dosyası eklendi

### FR-37

**Çekimde iki faktörlü doğrulama**

- **Kod:** [040_core_ledger.sql](../db/migrations/040_core_ledger.sql), [080_functions_triggers.sql](../db/migrations/080_functions_triggers.sql)
- **Commit'ler:**
  - [`f90ab07`](https://github.com/grkmgoksel-jpg/Magfi/commit/f90ab07) 18.12.2026 · Projenin ilk yüklemesi: temel şema (001-110) ve ilk ekranlar (mesajı: "Add files via upload")
- **Testi:** [test_fr_37.py](../tests/gereksinim/test_fr_37.py) · [`98af1d9`](https://github.com/grkmgoksel-jpg/Magfi/commit/98af1d9) Her gereksinim için ayrı test dosyası eklendi

### FR-38

**Sahtekârlık uyarısı**

- **Kod:** [290_card_fraud.sql](../db/migrations/290_card_fraud.sql), [480_fraud_topup_hold.sql](../db/migrations/480_fraud_topup_hold.sql), [700_report_scenario_defaults.sql](../db/migrations/700_report_scenario_defaults.sql)
- **Commit'ler:**
  - [`50d3c56`](https://github.com/grkmgoksel-jpg/Magfi/commit/50d3c56) 20.12.2026 · NFR-12: Aynı IP adresinden farklı ülke kartlarıyla yüklemede fraud uyarısı eklendi *(mesajdaki NFR-12 eski numaradır, bugünkü karşılığı FR-38)*
  - [`570a181`](https://github.com/grkmgoksel-jpg/Magfi/commit/570a181) 22.12.2026 · Sahtekârlık kuralı tetiklenince yükleme Beklemede tutuluyor (FR-38)
  - [`fa15715`](https://github.com/grkmgoksel-jpg/Magfi/commit/fa15715) 24.12.2026 · Ödemeyi yalnız sahibi sonuçlandırabilsin, geçersiz girdiler sunucu hatası vermesin
- **Testi:** [test_fr_38.py](../tests/gereksinim/test_fr_38.py) · [`98af1d9`](https://github.com/grkmgoksel-jpg/Magfi/commit/98af1d9) Her gereksinim için ayrı test dosyası eklendi, [`c7463c7`](https://github.com/grkmgoksel-jpg/Magfi/commit/c7463c7) Rapordaki örnek değerler varsayılan yapıldı

### FR-39

**Aktör bazlı finansal raporlama**

- **Kod:** [app/routes/finance.py](../app/routes/finance.py)
- **Commit'ler:**
  - [`f90ab07`](https://github.com/grkmgoksel-jpg/Magfi/commit/f90ab07) 18.12.2026 · Projenin ilk yüklemesi: temel şema (001-110) ve ilk ekranlar (mesajı: "Add files via upload")
- **Testi:** [test_fr_39.py](../tests/gereksinim/test_fr_39.py) · [`98af1d9`](https://github.com/grkmgoksel-jpg/Magfi/commit/98af1d9) Her gereksinim için ayrı test dosyası eklendi, [`a5d11c5`](https://github.com/grkmgoksel-jpg/Magfi/commit/a5d11c5) STR ve DAC7 dosyaları, işlem süresi alarmı ve şirketler arası işlem ekranı eklendi

### FR-40

**Tanımlı analitik sorgular**

- **Kod:** [090_views.sql](../db/migrations/090_views.sql), [340_report_matviews.sql](../db/migrations/340_report_matviews.sql), [505_input_vat_report.sql](../db/migrations/505_input_vat_report.sql)
- **Commit'ler:**
  - [`f90ab07`](https://github.com/grkmgoksel-jpg/Magfi/commit/f90ab07) 18.12.2026 · Projenin ilk yüklemesi: temel şema (001-110) ve ilk ekranlar (mesajı: "Add files via upload")
  - [`e2fd8bd`](https://github.com/grkmgoksel-jpg/Magfi/commit/e2fd8bd) 20.12.2026 · DR-06: Raporların materialized view üzerinden okunması ve kilitlemeden yenilenmesi eklendi *(mesajdaki DR-06 eski numaradır, bugünkü karşılığı DR-18)*
  - [`75a6dcf`](https://github.com/grkmgoksel-jpg/Magfi/commit/75a6dcf) 23.12.2026 · Alış KDV'si ve anlaşma oranı ekranları, vergi raporunda KDV ayrımı
- **Testi:** [test_fr_40.py](../tests/gereksinim/test_fr_40.py) · [`98af1d9`](https://github.com/grkmgoksel-jpg/Magfi/commit/98af1d9) Her gereksinim için ayrı test dosyası eklendi, [`d18080e`](https://github.com/grkmgoksel-jpg/Magfi/commit/d18080e) Vergide beyan para birimi, defterde yerel karşılık ve dünya geneli hasılat eşiği eklendi

### FR-41

**Beyana hazır veri ve outbox**

- **Kod:** [050_documents.sql](../db/migrations/050_documents.sql), [570_edocuments.sql](../db/migrations/570_edocuments.sql), [625_live_operations.sql](../db/migrations/625_live_operations.sql), [app/notify.py](../app/notify.py)
- **Commit'ler:**
  - [`f90ab07`](https://github.com/grkmgoksel-jpg/Magfi/commit/f90ab07) 18.12.2026 · Projenin ilk yüklemesi: temel şema (001-110) ve ilk ekranlar (mesajı: "Add files via upload")
  - [`9c486af`](https://github.com/grkmgoksel-jpg/Magfi/commit/9c486af) 24.12.2026 · Ülke e-belge eklentileri ve beyan kuyruğu eklendi (FR-41, FR-33)
  - [`0a811f5`](https://github.com/grkmgoksel-jpg/Magfi/commit/0a811f5) 25.12.2026 · Canlı kullanım: gerçek havale, banka ödeme emirleri, resmî yaptırım listeleri ve merkez bankası kurları
- **Testi:** [test_fr_41.py](../tests/gereksinim/test_fr_41.py) · [`98af1d9`](https://github.com/grkmgoksel-jpg/Magfi/commit/98af1d9) Her gereksinim için ayrı test dosyası eklendi

### FR-42

**DAC7 ve AB B2B raporlama verisi**

- **Kod:** [430_dac7_eu_b2b.sql](../db/migrations/430_dac7_eu_b2b.sql), [490_dac7_seller_details.sql](../db/migrations/490_dac7_seller_details.sql), [675_reporting_formats_latency.sql](../db/migrations/675_reporting_formats_latency.sql), [app/services/edoc/reporting.py](../app/services/edoc/reporting.py)
- **Commit'ler:**
  - [`666b226`](https://github.com/grkmgoksel-jpg/Magfi/commit/666b226) 22.12.2026 · DAC7 ve AB B2B raporlama verisi eklendi (FR-42)
  - [`a64e695`](https://github.com/grkmgoksel-jpg/Magfi/commit/a64e695) 22.12.2026 · DAC7 satıcı verisine tam adres, doğum tarihi, sicil no ve IBAN eklendi (FR-42)
- **Testi:** [test_fr_42.py](../tests/gereksinim/test_fr_42.py) · [`98af1d9`](https://github.com/grkmgoksel-jpg/Magfi/commit/98af1d9) Her gereksinim için ayrı test dosyası eklendi, [`a5d11c5`](https://github.com/grkmgoksel-jpg/Magfi/commit/a5d11c5) STR ve DAC7 dosyaları, işlem süresi alarmı ve şirketler arası işlem ekranı eklendi

### FR-43

**Fatura numaralandırma (boşluksuz)**

- **Kod:** [030_entities_rules.sql](../db/migrations/030_entities_rules.sql), [080_functions_triggers.sql](../db/migrations/080_functions_triggers.sql), [800_invoice_cancel.sql](../db/migrations/800_invoice_cancel.sql)
- **Commit'ler:**
  - [`f90ab07`](https://github.com/grkmgoksel-jpg/Magfi/commit/f90ab07) 18.12.2026 · Projenin ilk yüklemesi: temel şema (001-110) ve ilk ekranlar (mesajı: "Add files via upload")
  - [`7b86c9f`](https://github.com/grkmgoksel-jpg/Magfi/commit/7b86c9f) 26.12.2026 · Magfi'nin düzenlediği hatalı faturanın iptali eklendi, yerine yenisi düzenleniyor (FR-43, DR-25)
  - [`bc22d37`](https://github.com/grkmgoksel-jpg/Magfi/commit/bc22d37) 26.12.2026 · FR-43: iptal edilen faturanın yerine düzenlenenin numarası reklamveren ve topluluk sahibi ekranında da görünüyor
- **Testi:** [test_fr_43.py](../tests/gereksinim/test_fr_43.py) · [`98af1d9`](https://github.com/grkmgoksel-jpg/Magfi/commit/98af1d9) Her gereksinim için ayrı test dosyası eklendi, [`ae05f59`](https://github.com/grkmgoksel-jpg/Magfi/commit/ae05f59) FR-43 ve DR-25 testi: hatalı fatura iptal edilir, numarası kalır; iletilmiş fatura iptal edilemez, [`b4babc1`](https://github.com/grkmgoksel-jpg/Magfi/commit/b4babc1) FR-43 testi: iptal edilen fatura beyanda, DAC7'de ve vergi raporlarında sayılmaz, [`fa019f5`](https://github.com/grkmgoksel-jpg/Magfi/commit/fa019f5) FR-43 testi: fatura iptali Finans → e-Belge ekranından denenir

### FR-44

**Saklama politikası**

- **Kod:** [030_entities_rules.sql](../db/migrations/030_entities_rules.sql), [170_mexico.sql](../db/migrations/170_mexico.sql), [390_data_subject_requests.sql](../db/migrations/390_data_subject_requests.sql), [525_tr_retention_ten_years.sql](../db/migrations/525_tr_retention_ten_years.sql), [545_retention_longest_and_expiry.sql](../db/migrations/545_retention_longest_and_expiry.sql), [685_report_v21_values.sql](../db/migrations/685_report_v21_values.sql), [700_report_scenario_defaults.sql](../db/migrations/700_report_scenario_defaults.sql)
- **Commit'ler:**
  - [`f90ab07`](https://github.com/grkmgoksel-jpg/Magfi/commit/f90ab07) 18.12.2026 · Projenin ilk yüklemesi: temel şema (001-110) ve ilk ekranlar (mesajı: "Add files via upload")
  - [`403dcb1`](https://github.com/grkmgoksel-jpg/Magfi/commit/403dcb1) 19.12.2026 · Meksika'yı yalnız veriyle ekle: MXN, CLABE, limit, vergi ve saklama kuralları
  - [`e4f27e2`](https://github.com/grkmgoksel-jpg/Magfi/commit/e4f27e2) 22.12.2026 · Veri sahibi başvurusu, anonimleştirme, veri ihlali kaydı ve saklama süresi koruması eklendi (FR-61, FR-46, FR-45)
  - [`e997521`](https://github.com/grkmgoksel-jpg/Magfi/commit/e997521) 24.12.2026 · Türkiye finansal kayıt ve fatura saklama süresi 10 yıla çıkarıldı (FR-44, DR-19)
  - [`da28d3b`](https://github.com/grkmgoksel-jpg/Magfi/commit/da28d3b) 24.12.2026 · Saklama süresi raporla eşitlendi: en uzun süre ve süre sonunda anonimleştirme (FR-44, FR-46)
- **Testi:** [test_fr_44.py](../tests/gereksinim/test_fr_44.py) · [`98af1d9`](https://github.com/grkmgoksel-jpg/Magfi/commit/98af1d9) Her gereksinim için ayrı test dosyası eklendi, [`54f2807`](https://github.com/grkmgoksel-jpg/Magfi/commit/54f2807) Saklama süreleri ve stopaj oranları son rapora göre düzeltildi, [`c7463c7`](https://github.com/grkmgoksel-jpg/Magfi/commit/c7463c7) Rapordaki örnek değerler varsayılan yapıldı

### FR-45

**Saklama süresi koruması**

- **Kod:** [080_functions_triggers.sql](../db/migrations/080_functions_triggers.sql), [390_data_subject_requests.sql](../db/migrations/390_data_subject_requests.sql), [510_residency_in_export.sql](../db/migrations/510_residency_in_export.sql), [545_retention_longest_and_expiry.sql](../db/migrations/545_retention_longest_and_expiry.sql)
- **Commit'ler:**
  - [`f90ab07`](https://github.com/grkmgoksel-jpg/Magfi/commit/f90ab07) 18.12.2026 · Projenin ilk yüklemesi: temel şema (001-110) ve ilk ekranlar (mesajı: "Add files via upload")
  - [`e4f27e2`](https://github.com/grkmgoksel-jpg/Magfi/commit/e4f27e2) 22.12.2026 · Veri sahibi başvurusu, anonimleştirme, veri ihlali kaydı ve saklama süresi koruması eklendi (FR-61, FR-46, FR-45)
  - [`14a5574`](https://github.com/grkmgoksel-jpg/Magfi/commit/14a5574) 23.12.2026 · Mukimlik belgesini kişisel veri erişim dökümüne ekle
  - [`da28d3b`](https://github.com/grkmgoksel-jpg/Magfi/commit/da28d3b) 24.12.2026 · Saklama süresi raporla eşitlendi: en uzun süre ve süre sonunda anonimleştirme (FR-44, FR-46)
- **Testi:** [test_fr_45.py](../tests/gereksinim/test_fr_45.py) · [`98af1d9`](https://github.com/grkmgoksel-jpg/Magfi/commit/98af1d9) Her gereksinim için ayrı test dosyası eklendi

### FR-46

**Süre sonunda anonimleştirme**

- **Kod:** [390_data_subject_requests.sql](../db/migrations/390_data_subject_requests.sql), [545_retention_longest_and_expiry.sql](../db/migrations/545_retention_longest_and_expiry.sql)
- **Commit'ler:**
  - [`e4f27e2`](https://github.com/grkmgoksel-jpg/Magfi/commit/e4f27e2) 22.12.2026 · Veri sahibi başvurusu, anonimleştirme, veri ihlali kaydı ve saklama süresi koruması eklendi (FR-61, FR-46, FR-45)
  - [`da28d3b`](https://github.com/grkmgoksel-jpg/Magfi/commit/da28d3b) 24.12.2026 · Saklama süresi raporla eşitlendi: en uzun süre ve süre sonunda anonimleştirme (FR-44, FR-46)
- **Testi:** [test_fr_46.py](../tests/gereksinim/test_fr_46.py) · [`98af1d9`](https://github.com/grkmgoksel-jpg/Magfi/commit/98af1d9) Her gereksinim için ayrı test dosyası eklendi

### FR-47

**Dönem kapanışı ve kilitleme**

- **Kod:** [080_functions_triggers.sql](../db/migrations/080_functions_triggers.sql), [310_period_close_notice.sql](../db/migrations/310_period_close_notice.sql), [630_currency_period_partition.sql](../db/migrations/630_currency_period_partition.sql), [710_offer_payment_kyc_period.sql](../db/migrations/710_offer_payment_kyc_period.sql), [835_period_close_scale.sql](../db/migrations/835_period_close_scale.sql)
- **Commit'ler:**
  - [`f90ab07`](https://github.com/grkmgoksel-jpg/Magfi/commit/f90ab07) 18.12.2026 · Projenin ilk yüklemesi: temel şema (001-110) ve ilk ekranlar (mesajı: "Add files via upload")
  - [`e2f1c39`](https://github.com/grkmgoksel-jpg/Magfi/commit/e2f1c39) 20.12.2026 · FR-64: Dönem kapanışı hatırlatması ve kapanış bildirimi eklendi
  - [`1f8e313`](https://github.com/grkmgoksel-jpg/Magfi/commit/1f8e313) 26.12.2026 · Açık teklif varken doğrudan ödeme engellendi, çekim belge eşiği ve kapalı dönem kuralı düzeltildi (FR-05, FR-35, FR-47)
  - [`71522ea`](https://github.com/grkmgoksel-jpg/Magfi/commit/71522ea) 26.12.2026 · Dönem kapanışı büyük defterde ve uzun kur geçmişinde de tamamlanıyor (FR-20, FR-47, NFR-08)
  - [`c7446b1`](https://github.com/grkmgoksel-jpg/Magfi/commit/c7446b1) 26.12.2026 · FR-20 testi: büyük defterde ve iki yıllık kur geçmişinde dönem kapanır (FR-47)
- **Testi:** [test_fr_47.py](../tests/gereksinim/test_fr_47.py) · [`98af1d9`](https://github.com/grkmgoksel-jpg/Magfi/commit/98af1d9) Her gereksinim için ayrı test dosyası eklendi, [`8267866`](https://github.com/grkmgoksel-jpg/Magfi/commit/8267866) Para birimi, muhasebe dönemi ve bölüm yönetimi ile zorunlu değişiklik gerekçesi eklendi, [`c4eb964`](https://github.com/grkmgoksel-jpg/Magfi/commit/c4eb964) Vergi kaydı takibi raporun S4 senaryosuna göre tamamlandı, [`683b9c9`](https://github.com/grkmgoksel-jpg/Magfi/commit/683b9c9) FR-47 testi: kapalı döneme dengeli satır eklenemez

### FR-48

**Belge yönü ve alıcı adına belge (self-billing)**

- **Kod:** [050_documents.sql](../db/migrations/050_documents.sql), [465_self_billing.sql](../db/migrations/465_self_billing.sql), [670_owner_invoice_writeoff_recon.sql](../db/migrations/670_owner_invoice_writeoff_recon.sql)
- **Commit'ler:**
  - [`f90ab07`](https://github.com/grkmgoksel-jpg/Magfi/commit/f90ab07) 18.12.2026 · Projenin ilk yüklemesi: temel şema (001-110) ve ilk ekranlar (mesajı: "Add files via upload")
  - [`941e542`](https://github.com/grkmgoksel-jpg/Magfi/commit/941e542) 22.12.2026 · Alıcı adına belge ve belge yönü kuralı eklendi (FR-48)
- **Testi:** [test_fr_48.py](../tests/gereksinim/test_fr_48.py) · [`98af1d9`](https://github.com/grkmgoksel-jpg/Magfi/commit/98af1d9) Her gereksinim için ayrı test dosyası eklendi, [`d007649`](https://github.com/grkmgoksel-jpg/Magfi/commit/d007649) Mukimlik belgesi onayı, topluluk sahibi faturası, borç silme ve ekstre farkı kapatma eklendi

### FR-49

**Düzeltme belgesi (credit note)**

- **Kod:** [380_credit_notes.sql](../db/migrations/380_credit_notes.sql), [565_partial_corrections.sql](../db/migrations/565_partial_corrections.sql), [570_edocuments.sql](../db/migrations/570_edocuments.sql), [620_vat_id_recheck.sql](../db/migrations/620_vat_id_recheck.sql)
- **Commit'ler:**
  - [`7831d56`](https://github.com/grkmgoksel-jpg/Magfi/commit/7831d56) 22.12.2026 · Ters çevrilen ödemenin faturası için düzeltme belgesi (credit note) eklendi (FR-49)
  - [`32daf12`](https://github.com/grkmgoksel-jpg/Magfi/commit/32daf12) 24.12.2026 · Kısmi düzeltme ve ters ibrazda vergi düzeltmesi eklendi (FR-49, FR-11)
  - [`9c486af`](https://github.com/grkmgoksel-jpg/Magfi/commit/9c486af) 24.12.2026 · Ülke e-belge eklentileri ve beyan kuyruğu eklendi (FR-41, FR-33)
  - [`490f32d`](https://github.com/grkmgoksel-jpg/Magfi/commit/490f32d) 25.12.2026 · KDV numarası sonradan doğrulanınca kesilen KDV geri veriliyor ve fatura yenileniyor (FR-29, FR-49)
- **Testi:** [test_fr_49.py](../tests/gereksinim/test_fr_49.py) · [`98af1d9`](https://github.com/grkmgoksel-jpg/Magfi/commit/98af1d9) Her gereksinim için ayrı test dosyası eklendi

### FR-50

**Müşterinin kestiği stopaj belgesi takibi**

- **Kod:** [300_withholding_certificates.sql](../db/migrations/300_withholding_certificates.sql), [600_advertiser_invoice.sql](../db/migrations/600_advertiser_invoice.sql), [695_country_parameters.sql](../db/migrations/695_country_parameters.sql)
- **Commit'ler:**
  - [`305a65c`](https://github.com/grkmgoksel-jpg/Magfi/commit/305a65c) 20.12.2026 · FR-64: Stopaj belgesi takibi ve eksik belge bildirimi eklendi
  - [`4e5953f`](https://github.com/grkmgoksel-jpg/Magfi/commit/4e5953f) 25.12.2026 · Reklamveren faturası ve müşterinin kestiği stopaj eklendi (FR-22, FR-27)
- **Testi:** [test_fr_50.py](../tests/gereksinim/test_fr_50.py) · [`98af1d9`](https://github.com/grkmgoksel-jpg/Magfi/commit/98af1d9) Her gereksinim için ayrı test dosyası eklendi, [`8ee38d9`](https://github.com/grkmgoksel-jpg/Magfi/commit/8ee38d9) Ülke bazında KYC eşiği ve belge süreleri eklendi

### FR-51

**Mukimlik belgesi süre takibi**

- **Kod:** [420_residency_dtt.sql](../db/migrations/420_residency_dtt.sql), [510_residency_in_export.sql](../db/migrations/510_residency_in_export.sql), [665_document_files.sql](../db/migrations/665_document_files.sql)
- **Commit'ler:**
  - [`72f3e9b`](https://github.com/grkmgoksel-jpg/Magfi/commit/72f3e9b) 23.12.2026 · Mukimlik belgesi takibi ve anlaşma oranı eklendi (FR-51, FR-30)
  - [`14a5574`](https://github.com/grkmgoksel-jpg/Magfi/commit/14a5574) 23.12.2026 · Mukimlik belgesini kişisel veri erişim dökümüne ekle
  - [`d007649`](https://github.com/grkmgoksel-jpg/Magfi/commit/d007649) 25.12.2026 · Mukimlik belgesi onayı, topluluk sahibi faturası, borç silme ve ekstre farkı kapatma eklendi
- **Testi:** [test_fr_51.py](../tests/gereksinim/test_fr_51.py) · [`98af1d9`](https://github.com/grkmgoksel-jpg/Magfi/commit/98af1d9) Her gereksinim için ayrı test dosyası eklendi

### FR-52

**İşlemi yapan tüzel kişilik seçim kuralı**

- **Kod:** [455_entity_selection.sql](../db/migrations/455_entity_selection.sql)
- **Commit'ler:**
  - [`409b317`](https://github.com/grkmgoksel-jpg/Magfi/commit/409b317) 22.12.2026 · İşlemi yapan tüzel kişilik seçim kuralı eklendi (FR-52)
- **Testi:** [test_fr_52.py](../tests/gereksinim/test_fr_52.py) · [`98af1d9`](https://github.com/grkmgoksel-jpg/Magfi/commit/98af1d9) Her gereksinim için ayrı test dosyası eklendi

### FR-53

**Kur teklifi ve kur sapma kontrolü**

- **Kod:** [010_reference.sql](../db/migrations/010_reference.sql), [080_functions_triggers.sql](../db/migrations/080_functions_triggers.sql), [585_fx_quote.sql](../db/migrations/585_fx_quote.sql), [655_fx_review_payout_quote.sql](../db/migrations/655_fx_review_payout_quote.sql)
- **Commit'ler:**
  - [`f90ab07`](https://github.com/grkmgoksel-jpg/Magfi/commit/f90ab07) 18.12.2026 · Projenin ilk yüklemesi: temel şema (001-110) ve ilk ekranlar (mesajı: "Add files via upload")
  - [`c5793da`](https://github.com/grkmgoksel-jpg/Magfi/commit/c5793da) 18.12.2026 · TCMB'nin tüm para birimlerini tanı, TCMB'de olmayanları (BRL) ECB'den al
  - [`dea059e`](https://github.com/grkmgoksel-jpg/Magfi/commit/dea059e) 24.12.2026 · Süreyle kilitlenen kur teklifi eklendi (FR-53)
- **Testi:** [test_fr_53.py](../tests/gereksinim/test_fr_53.py) · [`98af1d9`](https://github.com/grkmgoksel-jpg/Magfi/commit/98af1d9) Her gereksinim için ayrı test dosyası eklendi, [`65d54c3`](https://github.com/grkmgoksel-jpg/Magfi/commit/65d54c3) Sapan kurun incelenmesi ve yayın ödemesinde kilitli kur teklifi eklendi

### FR-54

**Hakediş bekleme süresi, itiraz ve geri alma**

- **Kod:** [415_payout_hold.sql](../db/migrations/415_payout_hold.sql), [460_payout_alarm_notifications.sql](../db/migrations/460_payout_alarm_notifications.sql)
- **Commit'ler:**
  - [`d2a273c`](https://github.com/grkmgoksel-jpg/Magfi/commit/d2a273c) 22.12.2026 · Hakediş bekleme süresi ve itirazla geri alma eklendi (FR-54)
  - [`304b2b2`](https://github.com/grkmgoksel-jpg/Magfi/commit/304b2b2) 22.12.2026 · Hakediş ve eşik alarmı bildirimleri eklendi (FR-54, NFR-13)
- **Testi:** [test_fr_54.py](../tests/gereksinim/test_fr_54.py) · [`98af1d9`](https://github.com/grkmgoksel-jpg/Magfi/commit/98af1d9) Her gereksinim için ayrı test dosyası eklendi

### FR-55

**Ters ibraz itirazı, PSP ücretleri, alacak silme**

- **Kod:** [150_procedures_and_fixes.sql](../db/migrations/150_procedures_and_fixes.sql), [270_chargebacks.sql](../db/migrations/270_chargebacks.sql), [485_psp_fees.sql](../db/migrations/485_psp_fees.sql), [670_owner_invoice_writeoff_recon.sql](../db/migrations/670_owner_invoice_writeoff_recon.sql)
- **Commit'ler:**
  - [`3005485`](https://github.com/grkmgoksel-jpg/Magfi/commit/3005485) 19.12.2026 · Ters kayıt ve çift onaylı düzeltme için saklı yordamlar ekle, yuvarlamayı para birimine göre yap
  - [`4c32371`](https://github.com/grkmgoksel-jpg/Magfi/commit/4c32371) 20.12.2026 · FR-24: Kart ödemelerine gelen ters ibraz için bloke ve borç kaydı eklendi *(mesajdaki FR-24 eski numaradır, bugünkü karşılığı FR-11)*
  - [`32098fd`](https://github.com/grkmgoksel-jpg/Magfi/commit/32098fd) 22.12.2026 · PSP ücretleri ayrı gider kalemi olarak eklendi (FR-55)
- **Testi:** [test_fr_55.py](../tests/gereksinim/test_fr_55.py) · [`98af1d9`](https://github.com/grkmgoksel-jpg/Magfi/commit/98af1d9) Her gereksinim için ayrı test dosyası eklendi, [`d007649`](https://github.com/grkmgoksel-jpg/Magfi/commit/d007649) Mukimlik belgesi onayı, topluluk sahibi faturası, borç silme ve ekstre farkı kapatma eklendi

### FR-56

**Dış mutabakat (PSP ve banka)**

- **Kod:** [050_documents.sql](../db/migrations/050_documents.sql), [090_views.sql](../db/migrations/090_views.sql), [670_owner_invoice_writeoff_recon.sql](../db/migrations/670_owner_invoice_writeoff_recon.sql)
- **Commit'ler:**
  - [`f90ab07`](https://github.com/grkmgoksel-jpg/Magfi/commit/f90ab07) 18.12.2026 · Projenin ilk yüklemesi: temel şema (001-110) ve ilk ekranlar (mesajı: "Add files via upload")
- **Testi:** [test_fr_56.py](../tests/gereksinim/test_fr_56.py) · [`98af1d9`](https://github.com/grkmgoksel-jpg/Magfi/commit/98af1d9) Her gereksinim için ayrı test dosyası eklendi, [`d007649`](https://github.com/grkmgoksel-jpg/Magfi/commit/d007649) Mukimlik belgesi onayı, topluluk sahibi faturası, borç silme ve ekstre farkı kapatma eklendi

### FR-57

**Limit ve ücret yönetimi**

- **Kod:** [030_entities_rules.sql](../db/migrations/030_entities_rules.sql), [555_limit_fee_rules.sql](../db/migrations/555_limit_fee_rules.sql)
- **Commit'ler:**
  - [`f90ab07`](https://github.com/grkmgoksel-jpg/Magfi/commit/f90ab07) 18.12.2026 · Projenin ilk yüklemesi: temel şema (001-110) ve ilk ekranlar (mesajı: "Add files via upload")
  - [`eab9c0a`](https://github.com/grkmgoksel-jpg/Magfi/commit/eab9c0a) 24.12.2026 · Günlük ve aylık limitler ile işlem ücretleri kurala bağlandı (FR-57, FR-10)
- **Testi:** [test_fr_57.py](../tests/gereksinim/test_fr_57.py) · [`98af1d9`](https://github.com/grkmgoksel-jpg/Magfi/commit/98af1d9) Her gereksinim için ayrı test dosyası eklendi

### FR-58

**İndirilecek KDV (girdi KDV'si)**

- **Kod:** [425_input_vat.sql](../db/migrations/425_input_vat.sql), [505_input_vat_report.sql](../db/migrations/505_input_vat_report.sql), [515_supplier_tax_no_region.sql](../db/migrations/515_supplier_tax_no_region.sql), [605_input_vat_duplicate.sql](../db/migrations/605_input_vat_duplicate.sql)
- **Commit'ler:**
  - [`ef086ad`](https://github.com/grkmgoksel-jpg/Magfi/commit/ef086ad) 23.12.2026 · İndirilecek KDV satırı eklendi (FR-58)
  - [`a79a8f0`](https://github.com/grkmgoksel-jpg/Magfi/commit/a79a8f0) 23.12.2026 · Tedarikçi vergi numarasını bölge düğümüne yönlendir
  - [`75a6dcf`](https://github.com/grkmgoksel-jpg/Magfi/commit/75a6dcf) 23.12.2026 · Alış KDV'si ve anlaşma oranı ekranları, vergi raporunda KDV ayrımı
  - [`41fde7a`](https://github.com/grkmgoksel-jpg/Magfi/commit/41fde7a) 25.12.2026 · Aynı alış belgesinin ikinci kez kaydedilmesi düzeltildi (FR-58)
- **Testi:** [test_fr_58.py](../tests/gereksinim/test_fr_58.py) · [`98af1d9`](https://github.com/grkmgoksel-jpg/Magfi/commit/98af1d9) Her gereksinim için ayrı test dosyası eklendi

### FR-59

**Hizmetin yeri verisi**

- **Kod:** [040_core_ledger.sql](../db/migrations/040_core_ledger.sql), [210_country_taxes.sql](../db/migrations/210_country_taxes.sql), [590_place_of_supply.sql](../db/migrations/590_place_of_supply.sql)
- **Commit'ler:**
  - [`f90ab07`](https://github.com/grkmgoksel-jpg/Magfi/commit/f90ab07) 18.12.2026 · Projenin ilk yüklemesi: temel şema (001-110) ve ilk ekranlar (mesajı: "Add files via upload")
  - [`6937e33`](https://github.com/grkmgoksel-jpg/Magfi/commit/6937e33) 19.12.2026 · Vergiyi topluluğun ülkesine göre hesapla: KDV, ISS/PIS/COFINS, stopaj, DHV
  - [`274f721`](https://github.com/grkmgoksel-jpg/Magfi/commit/274f721) 24.12.2026 · Hizmetin yeri verisi ve DHV'de gösterim ülkesi eklendi (FR-59)
- **Testi:** [test_fr_59.py](../tests/gereksinim/test_fr_59.py) · [`98af1d9`](https://github.com/grkmgoksel-jpg/Magfi/commit/98af1d9) Her gereksinim için ayrı test dosyası eklendi

### FR-60

**Şüpheli işlem izleme ve bildirim verisi**

- **Kod:** [290_card_fraud.sql](../db/migrations/290_card_fraud.sql), [400_sanctions_screening.sql](../db/migrations/400_sanctions_screening.sql), [445_aml_rules_str.sql](../db/migrations/445_aml_rules_str.sql), [675_reporting_formats_latency.sql](../db/migrations/675_reporting_formats_latency.sql)
- **Commit'ler:**
  - [`50d3c56`](https://github.com/grkmgoksel-jpg/Magfi/commit/50d3c56) 20.12.2026 · NFR-12: Aynı IP adresinden farklı ülke kartlarıyla yüklemede fraud uyarısı eklendi *(mesajdaki NFR-12 eski numaradır, bugünkü karşılığı FR-38)*
  - [`58864fd`](https://github.com/grkmgoksel-jpg/Magfi/commit/58864fd) 22.12.2026 · Kayıt ve çekimde yaptırım listesi taraması eklendi (FR-36)
  - [`09ce348`](https://github.com/grkmgoksel-jpg/Magfi/commit/09ce348) 22.12.2026 · Şüpheli işlem kuralları ve STR verisi eklendi (FR-60)
- **Testi:** [test_fr_60.py](../tests/gereksinim/test_fr_60.py) · [`98af1d9`](https://github.com/grkmgoksel-jpg/Magfi/commit/98af1d9) Her gereksinim için ayrı test dosyası eklendi, [`a5d11c5`](https://github.com/grkmgoksel-jpg/Magfi/commit/a5d11c5) STR ve DAC7 dosyaları, işlem süresi alarmı ve şirketler arası işlem ekranı eklendi

### FR-61

**Veri sahibi hakları, rıza ve ihlal bildirimi**

- **Kod:** [020_parties.sql](../db/migrations/020_parties.sql), [390_data_subject_requests.sql](../db/migrations/390_data_subject_requests.sql), [540_dsr_rectification.sql](../db/migrations/540_dsr_rectification.sql), [660_privacy_notice.sql](../db/migrations/660_privacy_notice.sql), [705_country_value_fixes.sql](../db/migrations/705_country_value_fixes.sql)
- **Commit'ler:**
  - [`f90ab07`](https://github.com/grkmgoksel-jpg/Magfi/commit/f90ab07) 18.12.2026 · Projenin ilk yüklemesi: temel şema (001-110) ve ilk ekranlar (mesajı: "Add files via upload")
  - [`e4f27e2`](https://github.com/grkmgoksel-jpg/Magfi/commit/e4f27e2) 22.12.2026 · Veri sahibi başvurusu, anonimleştirme, veri ihlali kaydı ve saklama süresi koruması eklendi (FR-61, FR-46, FR-45)
  - [`ae583ac`](https://github.com/grkmgoksel-jpg/Magfi/commit/ae583ac) 24.12.2026 · Kişisel veri düzeltme talebi eklendi (FR-61)
  - [`6b51355`](https://github.com/grkmgoksel-jpg/Magfi/commit/6b51355) 26.12.2026 · Kazakistan başvuru süresi ve Romanya KDV başlangıcı düzeltildi
- **Testi:** [test_fr_61.py](../tests/gereksinim/test_fr_61.py) · [`98af1d9`](https://github.com/grkmgoksel-jpg/Magfi/commit/98af1d9) Her gereksinim için ayrı test dosyası eklendi, [`2dfbe33`](https://github.com/grkmgoksel-jpg/Magfi/commit/2dfbe33) Aydınlatma metni sayfası ve üretimde şifreli bağlantı zorunluluğu eklendi

### FR-62

**Şirketler arası işlemler**

- **Kod:** [435_intercompany.sql](../db/migrations/435_intercompany.sql)
- **Commit'ler:**
  - [`ea81b46`](https://github.com/grkmgoksel-jpg/Magfi/commit/ea81b46) 22.12.2026 · Şirketler arası işlemler ve transfer fiyatlandırma kuralı eklendi (FR-62)
- **Testi:** [test_fr_62.py](../tests/gereksinim/test_fr_62.py) · [`98af1d9`](https://github.com/grkmgoksel-jpg/Magfi/commit/98af1d9) Her gereksinim için ayrı test dosyası eklendi, [`a5d11c5`](https://github.com/grkmgoksel-jpg/Magfi/commit/a5d11c5) STR ve DAC7 dosyaları, işlem süresi alarmı ve şirketler arası işlem ekranı eklendi

### FR-63

**Telegram ile giriş (v3.0)**

- **Kod:** [020_parties.sql](../db/migrations/020_parties.sql), [530_telegram_login_token.sql](../db/migrations/530_telegram_login_token.sql), [535_telegram_login_confirm.sql](../db/migrations/535_telegram_login_confirm.sql), [app/auth.py](../app/auth.py)
- **Commit'ler:**
  - [`f90ab07`](https://github.com/grkmgoksel-jpg/Magfi/commit/f90ab07) 18.12.2026 · Projenin ilk yüklemesi: temel şema (001-110) ve ilk ekranlar (mesajı: "Add files via upload")
  - [`3d452f3`](https://github.com/grkmgoksel-jpg/Magfi/commit/3d452f3) 24.12.2026 · Telegram ile giriş birden çok işçi süreciyle çalışacak şekilde düzeltildi (FR-63, NFR-09)
  - [`983172d`](https://github.com/grkmgoksel-jpg/Magfi/commit/983172d) 24.12.2026 · Telegram ile girişte onay adımı: Başlat yalnız sorar, girişi Onayla tamamlar (FR-63)
- **Testi:** [test_fr_63.py](../tests/gereksinim/test_fr_63.py) · [`98af1d9`](https://github.com/grkmgoksel-jpg/Magfi/commit/98af1d9) Her gereksinim için ayrı test dosyası eklendi

### FR-64

**E-posta / Telegram bildirimleri (v3.0)**

- **Kod:** [070_integration.sql](../db/migrations/070_integration.sql), [300_withholding_certificates.sql](../db/migrations/300_withholding_certificates.sql), [310_period_close_notice.sql](../db/migrations/310_period_close_notice.sql), [320_report_exports.sql](../db/migrations/320_report_exports.sql), [405_notification_templates.sql](../db/migrations/405_notification_templates.sql), [645_email_notifications.sql](../db/migrations/645_email_notifications.sql), [app/notify.py](../app/notify.py)
- **Commit'ler:**
  - [`f90ab07`](https://github.com/grkmgoksel-jpg/Magfi/commit/f90ab07) 18.12.2026 · Projenin ilk yüklemesi: temel şema (001-110) ve ilk ekranlar (mesajı: "Add files via upload")
  - [`305a65c`](https://github.com/grkmgoksel-jpg/Magfi/commit/305a65c) 20.12.2026 · FR-64: Stopaj belgesi takibi ve eksik belge bildirimi eklendi
  - [`e2f1c39`](https://github.com/grkmgoksel-jpg/Magfi/commit/e2f1c39) 20.12.2026 · FR-64: Dönem kapanışı hatırlatması ve kapanış bildirimi eklendi
  - [`d61cec5`](https://github.com/grkmgoksel-jpg/Magfi/commit/d61cec5) 20.12.2026 · FR-64: Raporların arka planda hazırlanması ve "rapor hazır" bildirimi eklendi
  - [`a8252eb`](https://github.com/grkmgoksel-jpg/Magfi/commit/a8252eb) 22.12.2026 · Bildirim şablonları tabloya taşındı
  - [`84ecbe6`](https://github.com/grkmgoksel-jpg/Magfi/commit/84ecbe6) 24.12.2026 · Adlı yer tutuculu bildirimlerin çevirisi düzeltildi (FR-64)
- **Testi:** [test_fr_64.py](../tests/gereksinim/test_fr_64.py) · [`98af1d9`](https://github.com/grkmgoksel-jpg/Magfi/commit/98af1d9) Her gereksinim için ayrı test dosyası eklendi, [`1063f1c`](https://github.com/grkmgoksel-jpg/Magfi/commit/1063f1c) Önemli olaylarda Telegram'a ek olarak e-posta bildirimi eklendi

### FR-65

**Tek kullanımlık kod (v3.0)**

- **Kod:** [070_integration.sql](../db/migrations/070_integration.sql), [080_functions_triggers.sql](../db/migrations/080_functions_triggers.sql)
- **Commit'ler:**
  - [`f90ab07`](https://github.com/grkmgoksel-jpg/Magfi/commit/f90ab07) 18.12.2026 · Projenin ilk yüklemesi: temel şema (001-110) ve ilk ekranlar (mesajı: "Add files via upload")
- **Testi:** [test_fr_65.py](../tests/gereksinim/test_fr_65.py) · [`98af1d9`](https://github.com/grkmgoksel-jpg/Magfi/commit/98af1d9) Her gereksinim için ayrı test dosyası eklendi

### FR-66

**İçe aktarım: TCMB XML, PSP ekstresi (v3.0)**

- **Kod:** [080_functions_triggers.sql](../db/migrations/080_functions_triggers.sql)
- **Commit'ler:**
  - [`f90ab07`](https://github.com/grkmgoksel-jpg/Magfi/commit/f90ab07) 18.12.2026 · Projenin ilk yüklemesi: temel şema (001-110) ve ilk ekranlar (mesajı: "Add files via upload")
  - [`932c160`](https://github.com/grkmgoksel-jpg/Magfi/commit/932c160) 26.12.2026 · Havale dosyasında okunamayan tarih satır hatası oluyor (FR-66)
  - [`057e778`](https://github.com/grkmgoksel-jpg/Magfi/commit/057e778) 26.12.2026 · Yeni ekran metinleri altı dile çevrildi (FR-03, FR-05, FR-66)
- **Testi:** [test_fr_66.py](../tests/gereksinim/test_fr_66.py) · [`98af1d9`](https://github.com/grkmgoksel-jpg/Magfi/commit/98af1d9) Her gereksinim için ayrı test dosyası eklendi, [`6cf4eaf`](https://github.com/grkmgoksel-jpg/Magfi/commit/6cf4eaf) FR-66 testi: okunamayan ve boş tarih

### FR-67

**Dışa aktarım: xlsx, e-Fatura XML (v3.0)**

- **Kod:** [app/services/efatura.py](../app/services/efatura.py), [app/routes/finance.py](../app/routes/finance.py), [app/services/transfer.py](../app/services/transfer.py)
- **Commit'ler:**
  - [`f90ab07`](https://github.com/grkmgoksel-jpg/Magfi/commit/f90ab07) 18.12.2026 · Projenin ilk yüklemesi: temel şema (001-110) ve ilk ekranlar (mesajı: "Add files via upload")
- **Testi:** [test_fr_67.py](../tests/gereksinim/test_fr_67.py) · [`98af1d9`](https://github.com/grkmgoksel-jpg/Magfi/commit/98af1d9) Her gereksinim için ayrı test dosyası eklendi


## Fonksiyonel olmayan gereksinimler (NFR)

### NFR-01

**Uçtan uca izlenebilirlik**

- **Kod:** [090_views.sql](../db/migrations/090_views.sql), [715_reporting_amount_source.sql](../db/migrations/715_reporting_amount_source.sql)
- **Commit'ler:**
  - [`f90ab07`](https://github.com/grkmgoksel-jpg/Magfi/commit/f90ab07) 18.12.2026 · Projenin ilk yüklemesi: temel şema (001-110) ve ilk ekranlar (mesajı: "Add files via upload")
  - [`b55369a`](https://github.com/grkmgoksel-jpg/Magfi/commit/b55369a) 26.12.2026 · Beyan para birimindeki tutar, yevmiye kaynağı ve topluluk para birimi seçimi eklendi (FR-03, FR-26, NFR-01)
- **Testi:** [test_nfr_01.py](../tests/gereksinim/test_nfr_01.py) · [`98af1d9`](https://github.com/grkmgoksel-jpg/Magfi/commit/98af1d9) Her gereksinim için ayrı test dosyası eklendi, [`c5480e0`](https://github.com/grkmgoksel-jpg/Magfi/commit/c5480e0) NFR-01 testi: yevmiye kaydının kaynağı

### NFR-02

**Sayısal doğruluk ve yuvarlama**

- **Kod:** [150_procedures_and_fixes.sql](../db/migrations/150_procedures_and_fixes.sql), [575_rounding_commission.sql](../db/migrations/575_rounding_commission.sql)
- **Commit'ler:**
  - [`3005485`](https://github.com/grkmgoksel-jpg/Magfi/commit/3005485) 19.12.2026 · Ters kayıt ve çift onaylı düzeltme için saklı yordamlar ekle, yuvarlamayı para birimine göre yap
  - [`7ac7139`](https://github.com/grkmgoksel-jpg/Magfi/commit/7ac7139) 24.12.2026 · Yuvarlama kuralı ve reklamveren segmentine göre komisyon eklendi (NFR-02, FR-06)
- **Testi:** [test_nfr_02.py](../tests/gereksinim/test_nfr_02.py) · [`98af1d9`](https://github.com/grkmgoksel-jpg/Magfi/commit/98af1d9) Her gereksinim için ayrı test dosyası eklendi

### NFR-03

**ACID ve eşzamanlılık**

- **Kod:** [app/db.py](../app/db.py)
- **Commit'ler:**
  - [`f90ab07`](https://github.com/grkmgoksel-jpg/Magfi/commit/f90ab07) 18.12.2026 · Projenin ilk yüklemesi: temel şema (001-110) ve ilk ekranlar (mesajı: "Add files via upload")
  - [`5084c62`](https://github.com/grkmgoksel-jpg/Magfi/commit/5084c62) 26.12.2026 · pgTAP ve pgbench testleri eklendi
  - [`d3deebe`](https://github.com/grkmgoksel-jpg/Magfi/commit/d3deebe) 26.12.2026 · NFR-03: Farklı cüzdanlardan aynı anda yapılan ödemeler artık birbirini iptal etmiyor
  - [`891f6f8`](https://github.com/grkmgoksel-jpg/Magfi/commit/891f6f8) 26.12.2026 · Aynı anda yapılan para işlemleri sıraya alındı, artık birbirini geri aldırmıyor (NFR-03, NFR-08)
  - [`5bf616e`](https://github.com/grkmgoksel-jpg/Magfi/commit/5bf616e) 26.12.2026 · NFR-08 testi: aynı anda gelen para işlemleri ve büyük Excel raporu (NFR-03)
- **Testi:** [test_nfr_03.py](../tests/gereksinim/test_nfr_03.py) · [`98af1d9`](https://github.com/grkmgoksel-jpg/Magfi/commit/98af1d9) Her gereksinim için ayrı test dosyası eklendi, [`130911e`](https://github.com/grkmgoksel-jpg/Magfi/commit/130911e) NFR-03 testi: üst üste binen iki ödeme farklı cüzdanlardaysa ikisi de tamamlanır, [`cc7e18b`](https://github.com/grkmgoksel-jpg/Magfi/commit/cc7e18b) NFR-03 testi: ödeme ve dönem kapanışı başka sunucu sürecinin sırasını bekler

### NFR-04

**Değiştirilemezlik**

- **Kod:** [080_functions_triggers.sql](../db/migrations/080_functions_triggers.sql), [095_roles.sql](../db/migrations/095_roles.sql), [150_procedures_and_fixes.sql](../db/migrations/150_procedures_and_fixes.sql), [680_write_functions.sql](../db/migrations/680_write_functions.sql), [720_least_privilege.sql](../db/migrations/720_least_privilege.sql)
- **Commit'ler:**
  - [`f90ab07`](https://github.com/grkmgoksel-jpg/Magfi/commit/f90ab07) 18.12.2026 · Projenin ilk yüklemesi: temel şema (001-110) ve ilk ekranlar (mesajı: "Add files via upload")
  - [`3005485`](https://github.com/grkmgoksel-jpg/Magfi/commit/3005485) 19.12.2026 · Ters kayıt ve çift onaylı düzeltme için saklı yordamlar ekle, yuvarlamayı para birimine göre yap
  - [`a6ef91e`](https://github.com/grkmgoksel-jpg/Magfi/commit/a6ef91e) 26.12.2026 · Uygulama kullanıcısının tablolara doğrudan yazması kapatıldı (NFR-07, FR-08)
- **Testi:** [test_nfr_04.py](../tests/gereksinim/test_nfr_04.py) · [`98af1d9`](https://github.com/grkmgoksel-jpg/Magfi/commit/98af1d9) Her gereksinim için ayrı test dosyası eklendi, [`00e1c5f`](https://github.com/grkmgoksel-jpg/Magfi/commit/00e1c5f) Uygulamadaki doğrudan tablo yazmaları veritabanı fonksiyonlarına taşındı

### NFR-05

**Denetim izi**

- **Kod:** [060_compliance.sql](../db/migrations/060_compliance.sql), [080_functions_triggers.sql](../db/migrations/080_functions_triggers.sql), [630_currency_period_partition.sql](../db/migrations/630_currency_period_partition.sql)
- **Commit'ler:**
  - [`f90ab07`](https://github.com/grkmgoksel-jpg/Magfi/commit/f90ab07) 18.12.2026 · Projenin ilk yüklemesi: temel şema (001-110) ve ilk ekranlar (mesajı: "Add files via upload")
- **Testi:** [test_nfr_05.py](../tests/gereksinim/test_nfr_05.py) · [`98af1d9`](https://github.com/grkmgoksel-jpg/Magfi/commit/98af1d9) Her gereksinim için ayrı test dosyası eklendi, [`8267866`](https://github.com/grkmgoksel-jpg/Magfi/commit/8267866) Para birimi, muhasebe dönemi ve bölüm yönetimi ile zorunlu değişiklik gerekçesi eklendi

### NFR-06

**Veri koruma ve veri ikameti**

- **Kod:** [160_regions_and_platforms.sql](../db/migrations/160_regions_and_platforms.sql), [390_data_subject_requests.sql](../db/migrations/390_data_subject_requests.sql), [500_region_nodes.sql](../db/migrations/500_region_nodes.sql), [515_supplier_tax_no_region.sql](../db/migrations/515_supplier_tax_no_region.sql), [scripts/region_node.py](../scripts/region_node.py)
- **Commit'ler:**
  - [`2614e49`](https://github.com/grkmgoksel-jpg/Magfi/commit/2614e49) 19.12.2026 · Veri bölgesi, banka hesabı biçimi ve platformu sabit listeden tabloya taşı
  - [`e4f27e2`](https://github.com/grkmgoksel-jpg/Magfi/commit/e4f27e2) 22.12.2026 · Veri sahibi başvurusu, anonimleştirme, veri ihlali kaydı ve saklama süresi koruması eklendi (FR-61, FR-46, FR-45)
  - [`5abfed8`](https://github.com/grkmgoksel-jpg/Magfi/commit/5abfed8) 23.12.2026 · Veri ikameti için bölge düğümü eklendi (NFR-06)
  - [`a79a8f0`](https://github.com/grkmgoksel-jpg/Magfi/commit/a79a8f0) 23.12.2026 · Tedarikçi vergi numarasını bölge düğümüne yönlendir
- **Testi:** [test_nfr_06.py](../tests/gereksinim/test_nfr_06.py) · [`98af1d9`](https://github.com/grkmgoksel-jpg/Magfi/commit/98af1d9) Her gereksinim için ayrı test dosyası eklendi

### NFR-07

**Güvenlik ve yetkilendirme**

- **Kod:** [095_roles.sql](../db/migrations/095_roles.sql), [650_customer_risk.sql](../db/migrations/650_customer_risk.sql), [720_least_privilege.sql](../db/migrations/720_least_privilege.sql), [725_deferred_trigger_rights.sql](../db/migrations/725_deferred_trigger_rights.sql), [app/access.py](../app/access.py)
- **Commit'ler:**
  - [`f90ab07`](https://github.com/grkmgoksel-jpg/Magfi/commit/f90ab07) 18.12.2026 · Projenin ilk yüklemesi: temel şema (001-110) ve ilk ekranlar (mesajı: "Add files via upload")
  - [`208a525`](https://github.com/grkmgoksel-jpg/Magfi/commit/208a525) 19.12.2026 · Her role kendi alanını göster: menü ve erişim izni tek tablodan
  - [`ab1a581`](https://github.com/grkmgoksel-jpg/Magfi/commit/ab1a581) 25.12.2026 · Müşteri yönetimi ekranı, risk puanı ve uyum ekibi rolü eklendi
  - [`a6ef91e`](https://github.com/grkmgoksel-jpg/Magfi/commit/a6ef91e) 26.12.2026 · Uygulama kullanıcısının tablolara doğrudan yazması kapatıldı (NFR-07, FR-08)
  - [`0f73dcf`](https://github.com/grkmgoksel-jpg/Magfi/commit/0f73dcf) 26.12.2026 · Eski testlerin hazırlık satırları yetki daraltmaya uyarlandı (NFR-07)
  - [`4ac67a1`](https://github.com/grkmgoksel-jpg/Magfi/commit/4ac67a1) 26.12.2026 · İade PostgreSQL 16 ve 17'de yeniden çalışıyor (NFR-07)
- **Testi:** [test_nfr_07.py](../tests/gereksinim/test_nfr_07.py) · [`98af1d9`](https://github.com/grkmgoksel-jpg/Magfi/commit/98af1d9) Her gereksinim için ayrı test dosyası eklendi, [`2dfbe33`](https://github.com/grkmgoksel-jpg/Magfi/commit/2dfbe33) Aydınlatma metni sayfası ve üretimde şifreli bağlantı zorunluluğu eklendi, [`b8be5ca`](https://github.com/grkmgoksel-jpg/Magfi/commit/b8be5ca) NFR-07 testi: uygulama rolünün yetkileri (DR-15 ile birlikte), [`7476acb`](https://github.com/grkmgoksel-jpg/Magfi/commit/7476acb) NFR-07 testi: ertelenen tetikleyiciler sahibinin yetkisiyle çalışır

### NFR-08

**Performans**

- **Kod:** [250_transaction_indexes.sql](../db/migrations/250_transaction_indexes.sql), [495_journal_source_index.sql](../db/migrations/495_journal_source_index.sql), [730_fx_lookup_speed.sql](../db/migrations/730_fx_lookup_speed.sql), [825_ledger_scale.sql](../db/migrations/825_ledger_scale.sql), [830_cached_plans.sql](../db/migrations/830_cached_plans.sql), [835_period_close_scale.sql](../db/migrations/835_period_close_scale.sql), [app/db.py](../app/db.py), [app/summary.py](../app/summary.py), [app/services/transfer.py](../app/services/transfer.py)
- **Commit'ler:**
  - [`a30979e`](https://github.com/grkmgoksel-jpg/Magfi/commit/a30979e) 19.12.2026 · Bölümlü tablolarda sorgu planlama süresi azaltıldı, işlem tablosuna indeks eklendi
  - [`86539c5`](https://github.com/grkmgoksel-jpg/Magfi/commit/86539c5) 23.12.2026 · Hacim testi, kaynak işlem indeksi ve rapor ekranı sınırı eklendi (NFR-08, NFR-09)
  - [`5084c62`](https://github.com/grkmgoksel-jpg/Magfi/commit/5084c62) 26.12.2026 · pgTAP ve pgbench testleri eklendi
  - [`ffd9a13`](https://github.com/grkmgoksel-jpg/Magfi/commit/ffd9a13) 26.12.2026 · Kur araması hızlandırıldı, harcama süresi yarıya indi (FR-16, NFR-08)
  - [`17502f4`](https://github.com/grkmgoksel-jpg/Magfi/commit/17502f4) 26.12.2026 · NFR-08 testi: hacim ölçümünde kritik işlemler uygulamanın yazma ayarlarıyla çalışır
  - [`b17505a`](https://github.com/grkmgoksel-jpg/Magfi/commit/b17505a) 26.12.2026 · Bütün defteri okuyan rapor, mutabakat ve özetler büyük deftere uyarlandı (NFR-08, NFR-09)
  - [`142cc79`](https://github.com/grkmgoksel-jpg/Magfi/commit/142cc79) 26.12.2026 · Para işlemlerinde sık çağrılan küçük fonksiyonların planı saklanıyor (NFR-08)
  - [`891f6f8`](https://github.com/grkmgoksel-jpg/Magfi/commit/891f6f8) 26.12.2026 · Aynı anda yapılan para işlemleri sıraya alındı, artık birbirini geri aldırmıyor (NFR-03, NFR-08)
  - [`3f0ad0d`](https://github.com/grkmgoksel-jpg/Magfi/commit/3f0ad0d) 26.12.2026 · Büyük Excel raporları satırlar okundukça yazılıyor (NFR-08)
  - [`71522ea`](https://github.com/grkmgoksel-jpg/Magfi/commit/71522ea) 26.12.2026 · Dönem kapanışı büyük defterde ve uzun kur geçmişinde de tamamlanıyor (FR-20, FR-47, NFR-08)
  - [`b59551e`](https://github.com/grkmgoksel-jpg/Magfi/commit/b59551e) 26.12.2026 · Mutabakat ve finans özeti saat adımı kaba olan sistemlerde de her zaman canlı hesaplanıyor (NFR-08, NFR-09)
- **Testi:** [test_nfr_08.py](../tests/gereksinim/test_nfr_08.py) · [`98af1d9`](https://github.com/grkmgoksel-jpg/Magfi/commit/98af1d9) Her gereksinim için ayrı test dosyası eklendi, [`5bf616e`](https://github.com/grkmgoksel-jpg/Magfi/commit/5bf616e) NFR-08 testi: aynı anda gelen para işlemleri ve büyük Excel raporu (NFR-03)

### NFR-09

**Ölçeklenebilirlik**

- **Kod:** [040_core_ledger.sql](../db/migrations/040_core_ledger.sql), [250_transaction_indexes.sql](../db/migrations/250_transaction_indexes.sql), [350_lookup_indexes.sql](../db/migrations/350_lookup_indexes.sql), [495_journal_source_index.sql](../db/migrations/495_journal_source_index.sql), [825_ledger_scale.sql](../db/migrations/825_ledger_scale.sql), [app/summary.py](../app/summary.py)
- **Commit'ler:**
  - [`f90ab07`](https://github.com/grkmgoksel-jpg/Magfi/commit/f90ab07) 18.12.2026 · Projenin ilk yüklemesi: temel şema (001-110) ve ilk ekranlar (mesajı: "Add files via upload")
  - [`a30979e`](https://github.com/grkmgoksel-jpg/Magfi/commit/a30979e) 19.12.2026 · Bölümlü tablolarda sorgu planlama süresi azaltıldı, işlem tablosuna indeks eklendi
  - [`46c5ba4`](https://github.com/grkmgoksel-jpg/Magfi/commit/46c5ba4) 20.12.2026 · Çeviri önbelleği, denetim izi sayfalama ve hesap bazlı indeksler eklendi
  - [`86539c5`](https://github.com/grkmgoksel-jpg/Magfi/commit/86539c5) 23.12.2026 · Hacim testi, kaynak işlem indeksi ve rapor ekranı sınırı eklendi (NFR-08, NFR-09)
  - [`3d452f3`](https://github.com/grkmgoksel-jpg/Magfi/commit/3d452f3) 24.12.2026 · Telegram ile giriş birden çok işçi süreciyle çalışacak şekilde düzeltildi (FR-63, NFR-09)
  - [`b17505a`](https://github.com/grkmgoksel-jpg/Magfi/commit/b17505a) 26.12.2026 · Bütün defteri okuyan rapor, mutabakat ve özetler büyük deftere uyarlandı (NFR-08, NFR-09)
  - [`b59551e`](https://github.com/grkmgoksel-jpg/Magfi/commit/b59551e) 26.12.2026 · Mutabakat ve finans özeti saat adımı kaba olan sistemlerde de her zaman canlı hesaplanıyor (NFR-08, NFR-09)
- **Testi:** [test_nfr_09.py](../tests/gereksinim/test_nfr_09.py) · [`98af1d9`](https://github.com/grkmgoksel-jpg/Magfi/commit/98af1d9) Her gereksinim için ayrı test dosyası eklendi

### NFR-10

**Dış servis kesintilerine dayanıklılık**

- **Kod:** [450_circuit_breaker.sql](../db/migrations/450_circuit_breaker.sql), [app/services/breaker.py](../app/services/breaker.py)
- **Commit'ler:**
  - [`3e7859c`](https://github.com/grkmgoksel-jpg/Magfi/commit/3e7859c) 22.12.2026 · Dış servisler için devre kesici ve üstel geri çekilme eklendi (NFR-10)
- **Testi:** [test_nfr_10.py](../tests/gereksinim/test_nfr_10.py) · [`98af1d9`](https://github.com/grkmgoksel-jpg/Magfi/commit/98af1d9) Her gereksinim için ayrı test dosyası eklendi

### NFR-11

**Test edilebilirlik**

- **Kod:** [db/seed/demo.sql](../db/seed/demo.sql), [.github/workflows/testler.yml](../.github/workflows/testler.yml), [tests/gereksinim/ortak.py](../tests/gereksinim/ortak.py)
- **Commit'ler:**
  - [`f90ab07`](https://github.com/grkmgoksel-jpg/Magfi/commit/f90ab07) 18.12.2026 · Projenin ilk yüklemesi: temel şema (001-110) ve ilk ekranlar (mesajı: "Add files via upload")
  - [`f612a56`](https://github.com/grkmgoksel-jpg/Magfi/commit/f612a56) 18.12.2026 · Testleri GitHub'da her gönderimde Windows, macOS ve Linux'ta çalıştır
  - [`e8451db`](https://github.com/grkmgoksel-jpg/Magfi/commit/e8451db) 26.12.2026 · GitHub testleri: TCMB'ye ulaşılamayınca kullanılan yedek bülten 25.12.2026 bülteniyle yenilendi, dünün tarihiyle yükleniyor (NFR-11)
- **Testi:** [test_nfr_11.py](../tests/gereksinim/test_nfr_11.py) · [`98af1d9`](https://github.com/grkmgoksel-jpg/Magfi/commit/98af1d9) Her gereksinim için ayrı test dosyası eklendi, [`8b954c1`](https://github.com/grkmgoksel-jpg/Magfi/commit/8b954c1) NFR-11 testi: hacim ve yük testleri sabit tohumla üretir

### NFR-12

**Erişilebilirlik, yedekleme, felaket kurtarma**

- **Kod:** [scripts/backup_db.py](../scripts/backup_db.py), [scripts/restore_db.py](../scripts/restore_db.py), [scripts/wal_archive.py](../scripts/wal_archive.py)
- **Commit'ler:**
  - [`8e0dc43`](https://github.com/grkmgoksel-jpg/Magfi/commit/8e0dc43) 22.12.2026 · Yedekleme ve geri yükleme denemesi eklendi (NFR-12)
  - [`2622a03`](https://github.com/grkmgoksel-jpg/Magfi/commit/2622a03) 23.12.2026 · WAL arşivi ve zamana dönük kurtarma testi eklendi (NFR-12)
- **Testi:** [test_nfr_12.py](../tests/gereksinim/test_nfr_12.py) · [`98af1d9`](https://github.com/grkmgoksel-jpg/Magfi/commit/98af1d9) Her gereksinim için ayrı test dosyası eklendi

### NFR-13

**Gözlemlenebilirlik ve alarm**

- **Kod:** [418_threshold_alarms.sql](../db/migrations/418_threshold_alarms.sql), [460_payout_alarm_notifications.sql](../db/migrations/460_payout_alarm_notifications.sql), [675_reporting_formats_latency.sql](../db/migrations/675_reporting_formats_latency.sql), [app/services/alarms.py](../app/services/alarms.py)
- **Commit'ler:**
  - [`a79cef3`](https://github.com/grkmgoksel-jpg/Magfi/commit/a79cef3) 22.12.2026 · Eşik alarmları ve hata günlüğü maskesi eklendi (NFR-13)
  - [`304b2b2`](https://github.com/grkmgoksel-jpg/Magfi/commit/304b2b2) 22.12.2026 · Hakediş ve eşik alarmı bildirimleri eklendi (FR-54, NFR-13)
- **Testi:** [test_nfr_13.py](../tests/gereksinim/test_nfr_13.py) · [`98af1d9`](https://github.com/grkmgoksel-jpg/Magfi/commit/98af1d9) Her gereksinim için ayrı test dosyası eklendi, [`a5d11c5`](https://github.com/grkmgoksel-jpg/Magfi/commit/a5d11c5) STR ve DAC7 dosyaları, işlem süresi alarmı ve şirketler arası işlem ekranı eklendi

### NFR-14

**VTYS hata yönetimi (v3.0)**

- **Kod:** [070_integration.sql](../db/migrations/070_integration.sql), [080_functions_triggers.sql](../db/migrations/080_functions_triggers.sql), [app/db.py](../app/db.py)
- **Commit'ler:**
  - [`f90ab07`](https://github.com/grkmgoksel-jpg/Magfi/commit/f90ab07) 18.12.2026 · Projenin ilk yüklemesi: temel şema (001-110) ve ilk ekranlar (mesajı: "Add files via upload")
  - [`75a6dcf`](https://github.com/grkmgoksel-jpg/Magfi/commit/75a6dcf) 23.12.2026 · Alış KDV'si ve anlaşma oranı ekranları, vergi raporunda KDV ayrımı
- **Testi:** [test_nfr_14.py](../tests/gereksinim/test_nfr_14.py) · [`98af1d9`](https://github.com/grkmgoksel-jpg/Magfi/commit/98af1d9) Her gereksinim için ayrı test dosyası eklendi


## Veri gereksinimleri (DR)

### DR-01

**Referans tablolar ve standartlar**

- **Kod:** [010_reference.sql](../db/migrations/010_reference.sql), [805_iso_country.sql](../db/migrations/805_iso_country.sql)
- **Commit'ler:**
  - [`f90ab07`](https://github.com/grkmgoksel-jpg/Magfi/commit/f90ab07) 18.12.2026 · Projenin ilk yüklemesi: temel şema (001-110) ve ilk ekranlar (mesajı: "Add files via upload")
  - [`95d6005`](https://github.com/grkmgoksel-jpg/Magfi/commit/95d6005) 26.12.2026 · Bütün ülke sütunları ISO 3166-1 ülke listesine bağlandı (DR-01)
- **Testi:** [test_dr_01.py](../tests/gereksinim/test_dr_01.py) · [`98af1d9`](https://github.com/grkmgoksel-jpg/Magfi/commit/98af1d9) Her gereksinim için ayrı test dosyası eklendi, [`93787ec`](https://github.com/grkmgoksel-jpg/Magfi/commit/93787ec) DR-01 testi: uydurma ülke kodu reddedilir, ülke sütunlarındaki istisnalar kalktı

### DR-02

**Yargı alanı tablosu**

- **Kod:** [010_reference.sql](../db/migrations/010_reference.sql)
- **Commit'ler:**
  - [`f90ab07`](https://github.com/grkmgoksel-jpg/Magfi/commit/f90ab07) 18.12.2026 · Projenin ilk yüklemesi: temel şema (001-110) ve ilk ekranlar (mesajı: "Add files via upload")
- **Testi:** [test_dr_02.py](../tests/gereksinim/test_dr_02.py) · [`98af1d9`](https://github.com/grkmgoksel-jpg/Magfi/commit/98af1d9) Her gereksinim için ayrı test dosyası eklendi

### DR-03

**Tüzel kişilik tabloları**

- **Kod:** [030_entities_rules.sql](../db/migrations/030_entities_rules.sql)
- **Commit'ler:**
  - [`f90ab07`](https://github.com/grkmgoksel-jpg/Magfi/commit/f90ab07) 18.12.2026 · Projenin ilk yüklemesi: temel şema (001-110) ve ilk ekranlar (mesajı: "Add files via upload")
- **Testi:** [test_dr_03.py](../tests/gereksinim/test_dr_03.py) · [`98af1d9`](https://github.com/grkmgoksel-jpg/Magfi/commit/98af1d9) Her gereksinim için ayrı test dosyası eklendi

### DR-04

**Kur tabloları**

- **Kod:** [010_reference.sql](../db/migrations/010_reference.sql), [610_fx_source_selection.sql](../db/migrations/610_fx_source_selection.sql)
- **Commit'ler:**
  - [`f90ab07`](https://github.com/grkmgoksel-jpg/Magfi/commit/f90ab07) 18.12.2026 · Projenin ilk yüklemesi: temel şema (001-110) ve ilk ekranlar (mesajı: "Add files via upload")
  - [`bea7df0`](https://github.com/grkmgoksel-jpg/Magfi/commit/bea7df0) 25.12.2026 · Kur kaynağı ülke, amaç ve önceliğe göre atamadan seçiliyor, çapraz kurun bacakları saklanıyor (FR-15, FR-16, FR-17)
- **Testi:** [test_dr_04.py](../tests/gereksinim/test_dr_04.py) · [`98af1d9`](https://github.com/grkmgoksel-jpg/Magfi/commit/98af1d9) Her gereksinim için ayrı test dosyası eklendi

### DR-05

**Versiyonlu vergi kuralı tablosu**

- **Kod:** [030_entities_rules.sql](../db/migrations/030_entities_rules.sql), [615_tax_rule_scope.sql](../db/migrations/615_tax_rule_scope.sql)
- **Commit'ler:**
  - [`f90ab07`](https://github.com/grkmgoksel-jpg/Magfi/commit/f90ab07) 18.12.2026 · Projenin ilk yüklemesi: temel şema (001-110) ve ilk ekranlar (mesajı: "Add files via upload")
  - [`a0776b3`](https://github.com/grkmgoksel-jpg/Magfi/commit/a0776b3) 25.12.2026 · Vergi rejimi, vergi doğum tarihi ve tüzel kişilik bazında dönemsel vergi eklendi (FR-22, FR-24, FR-25)
- **Testi:** [test_dr_05.py](../tests/gereksinim/test_dr_05.py) · [`98af1d9`](https://github.com/grkmgoksel-jpg/Magfi/commit/98af1d9) Her gereksinim için ayrı test dosyası eklendi

### DR-06

**Parametrik yapı**

- **Kod:** [030_entities_rules.sql](../db/migrations/030_entities_rules.sql)
- **Commit'ler:**
  - [`f90ab07`](https://github.com/grkmgoksel-jpg/Magfi/commit/f90ab07) 18.12.2026 · Projenin ilk yüklemesi: temel şema (001-110) ve ilk ekranlar (mesajı: "Add files via upload")
- **Testi:** [test_dr_06.py](../tests/gereksinim/test_dr_06.py) · [`98af1d9`](https://github.com/grkmgoksel-jpg/Magfi/commit/98af1d9) Her gereksinim için ayrı test dosyası eklendi

### DR-07

**Çift taraflı kayıt**

- **Kod:** [040_core_ledger.sql](../db/migrations/040_core_ledger.sql)
- **Commit'ler:**
  - [`f90ab07`](https://github.com/grkmgoksel-jpg/Magfi/commit/f90ab07) 18.12.2026 · Projenin ilk yüklemesi: temel şema (001-110) ve ilk ekranlar (mesajı: "Add files via upload")
- **Testi:** [test_dr_07.py](../tests/gereksinim/test_dr_07.py) · [`98af1d9`](https://github.com/grkmgoksel-jpg/Magfi/commit/98af1d9) Her gereksinim için ayrı test dosyası eklendi

### DR-08

**Commit anında denge kontrolü**

- **Kod:** [080_functions_triggers.sql](../db/migrations/080_functions_triggers.sql)
- **Commit'ler:**
  - [`f90ab07`](https://github.com/grkmgoksel-jpg/Magfi/commit/f90ab07) 18.12.2026 · Projenin ilk yüklemesi: temel şema (001-110) ve ilk ekranlar (mesajı: "Add files via upload")
- **Testi:** [test_dr_08.py](../tests/gereksinim/test_dr_08.py) · [`98af1d9`](https://github.com/grkmgoksel-jpg/Magfi/commit/98af1d9) Her gereksinim için ayrı test dosyası eklendi

### DR-09

**Mutabakat sorguları**

- **Kod:** [090_views.sql](../db/migrations/090_views.sql)
- **Commit'ler:**
  - [`f90ab07`](https://github.com/grkmgoksel-jpg/Magfi/commit/f90ab07) 18.12.2026 · Projenin ilk yüklemesi: temel şema (001-110) ve ilk ekranlar (mesajı: "Add files via upload")
- **Testi:** [test_dr_09.py](../tests/gereksinim/test_dr_09.py) · [`98af1d9`](https://github.com/grkmgoksel-jpg/Magfi/commit/98af1d9) Her gereksinim için ayrı test dosyası eklendi

### DR-10

**Kesin veri tipleri**

- **Kod:** [635_reporting_amounts.sql](../db/migrations/635_reporting_amounts.sql), [db/migrations/040_core_ledger.sql](../db/migrations/040_core_ledger.sql)
- **Commit'ler:**
  - [`f90ab07`](https://github.com/grkmgoksel-jpg/Magfi/commit/f90ab07) 18.12.2026 · Projenin ilk yüklemesi: temel şema (001-110) ve ilk ekranlar (mesajı: "Add files via upload")
- **Testi:** [test_dr_10.py](../tests/gereksinim/test_dr_10.py) · [`98af1d9`](https://github.com/grkmgoksel-jpg/Magfi/commit/98af1d9) Her gereksinim için ayrı test dosyası eklendi, [`d18080e`](https://github.com/grkmgoksel-jpg/Magfi/commit/d18080e) Vergide beyan para birimi, defterde yerel karşılık ve dünya geneli hasılat eşiği eklendi

### DR-11

**Çift para birimli tutar sütunları**

- **Kod:** [040_core_ledger.sql](../db/migrations/040_core_ledger.sql), [635_reporting_amounts.sql](../db/migrations/635_reporting_amounts.sql), [715_reporting_amount_source.sql](../db/migrations/715_reporting_amount_source.sql)
- **Commit'ler:**
  - [`f90ab07`](https://github.com/grkmgoksel-jpg/Magfi/commit/f90ab07) 18.12.2026 · Projenin ilk yüklemesi: temel şema (001-110) ve ilk ekranlar (mesajı: "Add files via upload")
  - [`b55369a`](https://github.com/grkmgoksel-jpg/Magfi/commit/b55369a) 26.12.2026 · Beyan para birimindeki tutar, yevmiye kaynağı ve topluluk para birimi seçimi eklendi (FR-03, FR-26, NFR-01)
- **Testi:** [test_dr_11.py](../tests/gereksinim/test_dr_11.py) · [`98af1d9`](https://github.com/grkmgoksel-jpg/Magfi/commit/98af1d9) Her gereksinim için ayrı test dosyası eklendi, [`d18080e`](https://github.com/grkmgoksel-jpg/Magfi/commit/d18080e) Vergide beyan para birimi, defterde yerel karşılık ve dünya geneli hasılat eşiği eklendi, [`c4eb964`](https://github.com/grkmgoksel-jpg/Magfi/commit/c4eb964) Vergi kaydı takibi raporun S4 senaryosuna göre tamamlandı

### DR-12

**Vergi satırı tablosu**

- **Kod:** [040_core_ledger.sql](../db/migrations/040_core_ledger.sql)
- **Commit'ler:**
  - [`f90ab07`](https://github.com/grkmgoksel-jpg/Magfi/commit/f90ab07) 18.12.2026 · Projenin ilk yüklemesi: temel şema (001-110) ve ilk ekranlar (mesajı: "Add files via upload")
- **Testi:** [test_dr_12.py](../tests/gereksinim/test_dr_12.py) · [`98af1d9`](https://github.com/grkmgoksel-jpg/Magfi/commit/98af1d9) Her gereksinim için ayrı test dosyası eklendi

### DR-13

**Kur farkı tablosu (fx_ledger)**

- **Kod:** [040_core_ledger.sql](../db/migrations/040_core_ledger.sql), [360_fx_difference.sql](../db/migrations/360_fx_difference.sql), [370_realized_fx.sql](../db/migrations/370_realized_fx.sql)
- **Commit'ler:**
  - [`f90ab07`](https://github.com/grkmgoksel-jpg/Magfi/commit/f90ab07) 18.12.2026 · Projenin ilk yüklemesi: temel şema (001-110) ve ilk ekranlar (mesajı: "Add files via upload")
  - [`f3f84bf`](https://github.com/grkmgoksel-jpg/Magfi/commit/f3f84bf) 21.12.2026 · DR-13: Kambiyo farkı raporu eklendi
  - [`738196c`](https://github.com/grkmgoksel-jpg/Magfi/commit/738196c) 22.12.2026 · Gerçekleşen kur farkının fx_ledger'a ve deftere yazılması eklendi (FR-18, DR-13)
- **Testi:** [test_dr_13.py](../tests/gereksinim/test_dr_13.py) · [`98af1d9`](https://github.com/grkmgoksel-jpg/Magfi/commit/98af1d9) Her gereksinim için ayrı test dosyası eklendi

### DR-14

**CRM ve profil tabloları**

- **Kod:** [020_parties.sql](../db/migrations/020_parties.sql), [390_data_subject_requests.sql](../db/migrations/390_data_subject_requests.sql)
- **Commit'ler:**
  - [`f90ab07`](https://github.com/grkmgoksel-jpg/Magfi/commit/f90ab07) 18.12.2026 · Projenin ilk yüklemesi: temel şema (001-110) ve ilk ekranlar (mesajı: "Add files via upload")
  - [`e4f27e2`](https://github.com/grkmgoksel-jpg/Magfi/commit/e4f27e2) 22.12.2026 · Veri sahibi başvurusu, anonimleştirme, veri ihlali kaydı ve saklama süresi koruması eklendi (FR-61, FR-46, FR-45)
- **Testi:** [test_dr_14.py](../tests/gereksinim/test_dr_14.py) · [`98af1d9`](https://github.com/grkmgoksel-jpg/Magfi/commit/98af1d9) Her gereksinim için ayrı test dosyası eklendi

### DR-15

**Silinmez denetim izi tablosu**

- **Kod:** [060_compliance.sql](../db/migrations/060_compliance.sql)
- **Commit'ler:**
  - [`f90ab07`](https://github.com/grkmgoksel-jpg/Magfi/commit/f90ab07) 18.12.2026 · Projenin ilk yüklemesi: temel şema (001-110) ve ilk ekranlar (mesajı: "Add files via upload")
  - [`b8be5ca`](https://github.com/grkmgoksel-jpg/Magfi/commit/b8be5ca) 26.12.2026 · NFR-07 testi: uygulama rolünün yetkileri (DR-15 ile birlikte)
- **Testi:** [test_dr_15.py](../tests/gereksinim/test_dr_15.py) · [`98af1d9`](https://github.com/grkmgoksel-jpg/Magfi/commit/98af1d9) Her gereksinim için ayrı test dosyası eklendi

### DR-16

**Dış bildirim kuyruğu**

- **Kod:** [050_documents.sql](../db/migrations/050_documents.sql), [545_retention_longest_and_expiry.sql](../db/migrations/545_retention_longest_and_expiry.sql), [570_edocuments.sql](../db/migrations/570_edocuments.sql)
- **Commit'ler:**
  - [`f90ab07`](https://github.com/grkmgoksel-jpg/Magfi/commit/f90ab07) 18.12.2026 · Projenin ilk yüklemesi: temel şema (001-110) ve ilk ekranlar (mesajı: "Add files via upload")
  - [`da28d3b`](https://github.com/grkmgoksel-jpg/Magfi/commit/da28d3b) 24.12.2026 · Saklama süresi raporla eşitlendi: en uzun süre ve süre sonunda anonimleştirme (FR-44, FR-46)
  - [`9c486af`](https://github.com/grkmgoksel-jpg/Magfi/commit/9c486af) 24.12.2026 · Ülke e-belge eklentileri ve beyan kuyruğu eklendi (FR-41, FR-33)
- **Testi:** [test_dr_16.py](../tests/gereksinim/test_dr_16.py) · [`98af1d9`](https://github.com/grkmgoksel-jpg/Magfi/commit/98af1d9) Her gereksinim için ayrı test dosyası eklendi

### DR-17

**Bölümlendirme**

- **Kod:** [040_core_ledger.sql](../db/migrations/040_core_ledger.sql), [630_currency_period_partition.sql](../db/migrations/630_currency_period_partition.sql)
- **Commit'ler:**
  - [`f90ab07`](https://github.com/grkmgoksel-jpg/Magfi/commit/f90ab07) 18.12.2026 · Projenin ilk yüklemesi: temel şema (001-110) ve ilk ekranlar (mesajı: "Add files via upload")
- **Testi:** [test_dr_17.py](../tests/gereksinim/test_dr_17.py) · [`98af1d9`](https://github.com/grkmgoksel-jpg/Magfi/commit/98af1d9) Her gereksinim için ayrı test dosyası eklendi, [`8267866`](https://github.com/grkmgoksel-jpg/Magfi/commit/8267866) Para birimi, muhasebe dönemi ve bölüm yönetimi ile zorunlu değişiklik gerekçesi eklendi

### DR-18

**Raporlama veri modeli**

- **Kod:** [340_report_matviews.sql](../db/migrations/340_report_matviews.sql)
- **Commit'ler:**
  - [`e2fd8bd`](https://github.com/grkmgoksel-jpg/Magfi/commit/e2fd8bd) 20.12.2026 · DR-06: Raporların materialized view üzerinden okunması ve kilitlemeden yenilenmesi eklendi *(mesajdaki DR-06 eski numaradır, bugünkü karşılığı DR-18)*
- **Testi:** [test_dr_18.py](../tests/gereksinim/test_dr_18.py) · [`98af1d9`](https://github.com/grkmgoksel-jpg/Magfi/commit/98af1d9) Her gereksinim için ayrı test dosyası eklendi

### DR-19

**Saklama politikası tablosu**

- **Kod:** [030_entities_rules.sql](../db/migrations/030_entities_rules.sql), [390_data_subject_requests.sql](../db/migrations/390_data_subject_requests.sql), [525_tr_retention_ten_years.sql](../db/migrations/525_tr_retention_ten_years.sql)
- **Commit'ler:**
  - [`f90ab07`](https://github.com/grkmgoksel-jpg/Magfi/commit/f90ab07) 18.12.2026 · Projenin ilk yüklemesi: temel şema (001-110) ve ilk ekranlar (mesajı: "Add files via upload")
  - [`e4f27e2`](https://github.com/grkmgoksel-jpg/Magfi/commit/e4f27e2) 22.12.2026 · Veri sahibi başvurusu, anonimleştirme, veri ihlali kaydı ve saklama süresi koruması eklendi (FR-61, FR-46, FR-45)
  - [`e997521`](https://github.com/grkmgoksel-jpg/Magfi/commit/e997521) 24.12.2026 · Türkiye finansal kayıt ve fatura saklama süresi 10 yıla çıkarıldı (FR-44, DR-19)
- **Testi:** [test_dr_19.py](../tests/gereksinim/test_dr_19.py) · [`98af1d9`](https://github.com/grkmgoksel-jpg/Magfi/commit/98af1d9) Her gereksinim için ayrı test dosyası eklendi

### DR-20

**Durum makinesi tabloları**

- **Kod:** [040_core_ledger.sql](../db/migrations/040_core_ledger.sql), [810_state_guard.sql](../db/migrations/810_state_guard.sql)
- **Commit'ler:**
  - [`f90ab07`](https://github.com/grkmgoksel-jpg/Magfi/commit/f90ab07) 18.12.2026 · Projenin ilk yüklemesi: temel şema (001-110) ve ilk ekranlar (mesajı: "Add files via upload")
  - [`585f203`](https://github.com/grkmgoksel-jpg/Magfi/commit/585f203) 26.12.2026 · Yükleme ve çekim durumu yönetici bağlantısıyla da kural dışı değiştirilemiyor (FR-08, DR-20)
- **Testi:** [test_dr_20.py](../tests/gereksinim/test_dr_20.py) · [`98af1d9`](https://github.com/grkmgoksel-jpg/Magfi/commit/98af1d9) Her gereksinim için ayrı test dosyası eklendi, [`384a2d2`](https://github.com/grkmgoksel-jpg/Magfi/commit/384a2d2) FR-08 ve DR-20 testi: yönetici bağlantısı da kural dışı durum değişikliği yapamaz, [`446bb95`](https://github.com/grkmgoksel-jpg/Magfi/commit/446bb95) DR-20 testi: yöneticinin durum değişikliği tarihçeye kendi adıyla ve gerekçesiyle yazılır

### DR-21

**Idempotency kısıtı**

- **Kod:** [040_core_ledger.sql](../db/migrations/040_core_ledger.sql)
- **Commit'ler:**
  - [`f90ab07`](https://github.com/grkmgoksel-jpg/Magfi/commit/f90ab07) 18.12.2026 · Projenin ilk yüklemesi: temel şema (001-110) ve ilk ekranlar (mesajı: "Add files via upload")
- **Testi:** [test_dr_21.py](../tests/gereksinim/test_dr_21.py) · [`98af1d9`](https://github.com/grkmgoksel-jpg/Magfi/commit/98af1d9) Her gereksinim için ayrı test dosyası eklendi

### DR-22

**Veri ikamet bölgesi**

- **Kod:** [160_regions_and_platforms.sql](../db/migrations/160_regions_and_platforms.sql), [500_region_nodes.sql](../db/migrations/500_region_nodes.sql), [515_supplier_tax_no_region.sql](../db/migrations/515_supplier_tax_no_region.sql)
- **Commit'ler:**
  - [`2614e49`](https://github.com/grkmgoksel-jpg/Magfi/commit/2614e49) 19.12.2026 · Veri bölgesi, banka hesabı biçimi ve platformu sabit listeden tabloya taşı
  - [`5abfed8`](https://github.com/grkmgoksel-jpg/Magfi/commit/5abfed8) 23.12.2026 · Veri ikameti için bölge düğümü eklendi (NFR-06)
  - [`a79a8f0`](https://github.com/grkmgoksel-jpg/Magfi/commit/a79a8f0) 23.12.2026 · Tedarikçi vergi numarasını bölge düğümüne yönlendir
- **Testi:** [test_dr_22.py](../tests/gereksinim/test_dr_22.py) · [`98af1d9`](https://github.com/grkmgoksel-jpg/Magfi/commit/98af1d9) Her gereksinim için ayrı test dosyası eklendi, [`dea3c99`](https://github.com/grkmgoksel-jpg/Magfi/commit/dea3c99) DR-22 testi: kişisel veri tablolarının bölgeye bağı

### DR-23

**Hesap planı**

- **Kod:** [040_core_ledger.sql](../db/migrations/040_core_ledger.sql), [575_rounding_commission.sql](../db/migrations/575_rounding_commission.sql)
- **Commit'ler:**
  - [`f90ab07`](https://github.com/grkmgoksel-jpg/Magfi/commit/f90ab07) 18.12.2026 · Projenin ilk yüklemesi: temel şema (001-110) ve ilk ekranlar (mesajı: "Add files via upload")
  - [`7ac7139`](https://github.com/grkmgoksel-jpg/Magfi/commit/7ac7139) 24.12.2026 · Yuvarlama kuralı ve reklamveren segmentine göre komisyon eklendi (NFR-02, FR-06)
- **Testi:** [test_dr_23.py](../tests/gereksinim/test_dr_23.py) · [`98af1d9`](https://github.com/grkmgoksel-jpg/Magfi/commit/98af1d9) Her gereksinim için ayrı test dosyası eklendi

### DR-24

**Çekirdek varlık tabloları**

- **Kod:** [040_core_ledger.sql](../db/migrations/040_core_ledger.sql)
- **Commit'ler:**
  - [`f90ab07`](https://github.com/grkmgoksel-jpg/Magfi/commit/f90ab07) 18.12.2026 · Projenin ilk yüklemesi: temel şema (001-110) ve ilk ekranlar (mesajı: "Add files via upload")
- **Testi:** [test_dr_24.py](../tests/gereksinim/test_dr_24.py) · [`98af1d9`](https://github.com/grkmgoksel-jpg/Magfi/commit/98af1d9) Her gereksinim için ayrı test dosyası eklendi

### DR-25

**Fatura ve seri tabloları**

- **Kod:** [050_documents.sql](../db/migrations/050_documents.sql), [380_credit_notes.sql](../db/migrations/380_credit_notes.sql), [800_invoice_cancel.sql](../db/migrations/800_invoice_cancel.sql)
- **Commit'ler:**
  - [`f90ab07`](https://github.com/grkmgoksel-jpg/Magfi/commit/f90ab07) 18.12.2026 · Projenin ilk yüklemesi: temel şema (001-110) ve ilk ekranlar (mesajı: "Add files via upload")
  - [`7831d56`](https://github.com/grkmgoksel-jpg/Magfi/commit/7831d56) 22.12.2026 · Ters çevrilen ödemenin faturası için düzeltme belgesi (credit note) eklendi (FR-49)
  - [`7b86c9f`](https://github.com/grkmgoksel-jpg/Magfi/commit/7b86c9f) 26.12.2026 · Magfi'nin düzenlediği hatalı faturanın iptali eklendi, yerine yenisi düzenleniyor (FR-43, DR-25)
- **Testi:** [test_dr_25.py](../tests/gereksinim/test_dr_25.py) · [`98af1d9`](https://github.com/grkmgoksel-jpg/Magfi/commit/98af1d9) Her gereksinim için ayrı test dosyası eklendi, [`ae05f59`](https://github.com/grkmgoksel-jpg/Magfi/commit/ae05f59) FR-43 ve DR-25 testi: hatalı fatura iptal edilir, numarası kalır; iletilmiş fatura iptal edilemez

### DR-26

**Dönem tablosu**

- **Kod:** [030_entities_rules.sql](../db/migrations/030_entities_rules.sql)
- **Commit'ler:**
  - [`f90ab07`](https://github.com/grkmgoksel-jpg/Magfi/commit/f90ab07) 18.12.2026 · Projenin ilk yüklemesi: temel şema (001-110) ve ilk ekranlar (mesajı: "Add files via upload")
- **Testi:** [test_dr_26.py](../tests/gereksinim/test_dr_26.py) · [`98af1d9`](https://github.com/grkmgoksel-jpg/Magfi/commit/98af1d9) Her gereksinim için ayrı test dosyası eklendi

### DR-27

**Belge takip tabloları**

- **Kod:** [020_parties.sql](../db/migrations/020_parties.sql), [050_documents.sql](../db/migrations/050_documents.sql), [420_residency_dtt.sql](../db/migrations/420_residency_dtt.sql), [510_residency_in_export.sql](../db/migrations/510_residency_in_export.sql), [665_document_files.sql](../db/migrations/665_document_files.sql)
- **Commit'ler:**
  - [`f90ab07`](https://github.com/grkmgoksel-jpg/Magfi/commit/f90ab07) 18.12.2026 · Projenin ilk yüklemesi: temel şema (001-110) ve ilk ekranlar (mesajı: "Add files via upload")
  - [`72f3e9b`](https://github.com/grkmgoksel-jpg/Magfi/commit/72f3e9b) 23.12.2026 · Mukimlik belgesi takibi ve anlaşma oranı eklendi (FR-51, FR-30)
  - [`14a5574`](https://github.com/grkmgoksel-jpg/Magfi/commit/14a5574) 23.12.2026 · Mukimlik belgesini kişisel veri erişim dökümüne ekle
- **Testi:** [test_dr_27.py](../tests/gereksinim/test_dr_27.py) · [`98af1d9`](https://github.com/grkmgoksel-jpg/Magfi/commit/98af1d9) Her gereksinim için ayrı test dosyası eklendi, [`d007649`](https://github.com/grkmgoksel-jpg/Magfi/commit/d007649) Mukimlik belgesi onayı, topluluk sahibi faturası, borç silme ve ekstre farkı kapatma eklendi

### DR-28

**Dış mutabakat tabloları**

- **Kod:** [050_documents.sql](../db/migrations/050_documents.sql), [670_owner_invoice_writeoff_recon.sql](../db/migrations/670_owner_invoice_writeoff_recon.sql)
- **Commit'ler:**
  - [`f90ab07`](https://github.com/grkmgoksel-jpg/Magfi/commit/f90ab07) 18.12.2026 · Projenin ilk yüklemesi: temel şema (001-110) ve ilk ekranlar (mesajı: "Add files via upload")
  - [`d007649`](https://github.com/grkmgoksel-jpg/Magfi/commit/d007649) 25.12.2026 · Mukimlik belgesi onayı, topluluk sahibi faturası, borç silme ve ekstre farkı kapatma eklendi
- **Testi:** [test_dr_28.py](../tests/gereksinim/test_dr_28.py) · [`98af1d9`](https://github.com/grkmgoksel-jpg/Magfi/commit/98af1d9) Her gereksinim için ayrı test dosyası eklendi

### DR-29

**AML vaka tablosu**

- **Kod:** [060_compliance.sql](../db/migrations/060_compliance.sql), [290_card_fraud.sql](../db/migrations/290_card_fraud.sql), [400_sanctions_screening.sql](../db/migrations/400_sanctions_screening.sql), [445_aml_rules_str.sql](../db/migrations/445_aml_rules_str.sql)
- **Commit'ler:**
  - [`f90ab07`](https://github.com/grkmgoksel-jpg/Magfi/commit/f90ab07) 18.12.2026 · Projenin ilk yüklemesi: temel şema (001-110) ve ilk ekranlar (mesajı: "Add files via upload")
  - [`50d3c56`](https://github.com/grkmgoksel-jpg/Magfi/commit/50d3c56) 20.12.2026 · NFR-12: Aynı IP adresinden farklı ülke kartlarıyla yüklemede fraud uyarısı eklendi *(mesajdaki NFR-12 eski numaradır, bugünkü karşılığı FR-38)*
  - [`58864fd`](https://github.com/grkmgoksel-jpg/Magfi/commit/58864fd) 22.12.2026 · Kayıt ve çekimde yaptırım listesi taraması eklendi (FR-36)
  - [`09ce348`](https://github.com/grkmgoksel-jpg/Magfi/commit/09ce348) 22.12.2026 · Şüpheli işlem kuralları ve STR verisi eklendi (FR-60)
- **Testi:** [test_dr_29.py](../tests/gereksinim/test_dr_29.py) · [`98af1d9`](https://github.com/grkmgoksel-jpg/Magfi/commit/98af1d9) Her gereksinim için ayrı test dosyası eklendi

### DR-30

**Gizlilik kayıt tabloları**

- **Kod:** [020_parties.sql](../db/migrations/020_parties.sql), [060_compliance.sql](../db/migrations/060_compliance.sql), [390_data_subject_requests.sql](../db/migrations/390_data_subject_requests.sql)
- **Commit'ler:**
  - [`f90ab07`](https://github.com/grkmgoksel-jpg/Magfi/commit/f90ab07) 18.12.2026 · Projenin ilk yüklemesi: temel şema (001-110) ve ilk ekranlar (mesajı: "Add files via upload")
  - [`e4f27e2`](https://github.com/grkmgoksel-jpg/Magfi/commit/e4f27e2) 22.12.2026 · Veri sahibi başvurusu, anonimleştirme, veri ihlali kaydı ve saklama süresi koruması eklendi (FR-61, FR-46, FR-45)
- **Testi:** [test_dr_30.py](../tests/gereksinim/test_dr_30.py) · [`98af1d9`](https://github.com/grkmgoksel-jpg/Magfi/commit/98af1d9) Her gereksinim için ayrı test dosyası eklendi

### DR-31

**Kimlik ve oturum tabloları (v3.0)**

- **Kod:** [020_parties.sql](../db/migrations/020_parties.sql)
- **Commit'ler:**
  - [`f90ab07`](https://github.com/grkmgoksel-jpg/Magfi/commit/f90ab07) 18.12.2026 · Projenin ilk yüklemesi: temel şema (001-110) ve ilk ekranlar (mesajı: "Add files via upload")
- **Testi:** [test_dr_31.py](../tests/gereksinim/test_dr_31.py) · [`98af1d9`](https://github.com/grkmgoksel-jpg/Magfi/commit/98af1d9) Her gereksinim için ayrı test dosyası eklendi

### DR-32

**İletişim, bildirim ve kod tabloları (v3.0)**

- **Kod:** [020_parties.sql](../db/migrations/020_parties.sql), [070_integration.sql](../db/migrations/070_integration.sql), [405_notification_templates.sql](../db/migrations/405_notification_templates.sql)
- **Commit'ler:**
  - [`f90ab07`](https://github.com/grkmgoksel-jpg/Magfi/commit/f90ab07) 18.12.2026 · Projenin ilk yüklemesi: temel şema (001-110) ve ilk ekranlar (mesajı: "Add files via upload")
  - [`a8252eb`](https://github.com/grkmgoksel-jpg/Magfi/commit/a8252eb) 22.12.2026 · Bildirim şablonları tabloya taşındı
- **Testi:** [test_dr_32.py](../tests/gereksinim/test_dr_32.py) · [`98af1d9`](https://github.com/grkmgoksel-jpg/Magfi/commit/98af1d9) Her gereksinim için ayrı test dosyası eklendi

### DR-33

**İçe / dışa aktarım tabloları (v3.0)**

- **Kod:** [070_integration.sql](../db/migrations/070_integration.sql)
- **Commit'ler:**
  - [`f90ab07`](https://github.com/grkmgoksel-jpg/Magfi/commit/f90ab07) 18.12.2026 · Projenin ilk yüklemesi: temel şema (001-110) ve ilk ekranlar (mesajı: "Add files via upload")
- **Testi:** [test_dr_33.py](../tests/gereksinim/test_dr_33.py) · [`98af1d9`](https://github.com/grkmgoksel-jpg/Magfi/commit/98af1d9) Her gereksinim için ayrı test dosyası eklendi

### DR-34

**Hata yönetimi tabloları (v3.0)**

- **Kod:** [070_integration.sql](../db/migrations/070_integration.sql)
- **Commit'ler:**
  - [`f90ab07`](https://github.com/grkmgoksel-jpg/Magfi/commit/f90ab07) 18.12.2026 · Projenin ilk yüklemesi: temel şema (001-110) ve ilk ekranlar (mesajı: "Add files via upload")
- **Testi:** [test_dr_34.py](../tests/gereksinim/test_dr_34.py) · [`98af1d9`](https://github.com/grkmgoksel-jpg/Magfi/commit/98af1d9) Her gereksinim için ayrı test dosyası eklendi


## Eski numarayla yazılmış commit mesajları

20.12.2026 tarihli şu commit'lerin mesajı raporun önceki sürümündeki numarayı taşır. Yukarıdaki listede güncel numaralarının altındadırlar.

| Commit | Mesajdaki kod | Güncel kod | Konu |
|---|---|---|---|
| [`33a7fc0`](https://github.com/grkmgoksel-jpg/Magfi/commit/33a7fc0) | FR-23 | [FR-10](#fr-10) | Reklamverenin harcanmamış bakiyesini iade talebi eklendi |
| [`4c32371`](https://github.com/grkmgoksel-jpg/Magfi/commit/4c32371) | FR-24 | [FR-11](#fr-11) | Kart ödemelerine gelen ters ibraz için bloke ve borç kaydı eklendi |
| [`b7ba8f7`](https://github.com/grkmgoksel-jpg/Magfi/commit/b7ba8f7) | FR-29 | [FR-35](#fr-35) | Eşiği aşan çekimler için kimlik ve ikametgah belgesi doğrulaması eklendi |
| [`50d3c56`](https://github.com/grkmgoksel-jpg/Magfi/commit/50d3c56) | NFR-12 | [FR-38](#fr-38) | Aynı IP adresinden farklı ülke kartlarıyla yüklemede fraud uyarısı eklendi |
| [`ffac896`](https://github.com/grkmgoksel-jpg/Magfi/commit/ffac896) | FR-06 | [FR-07](#fr-07) | Kazancın seçilen para biriminde çekilmesi eklendi |
| [`e2fd8bd`](https://github.com/grkmgoksel-jpg/Magfi/commit/e2fd8bd) | DR-06 | [DR-18](#dr-18) | Raporların materialized view üzerinden okunması ve kilitlemeden yenilenmesi eklendi |
| [`f90ab07`](https://github.com/grkmgoksel-jpg/Magfi/commit/f90ab07) | – | – | Projenin ilk yüklemesi ("Add files via upload") |
