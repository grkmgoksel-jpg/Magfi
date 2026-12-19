# Magfi — Ekip İçin Değişiklik Özeti (`CHANGES_FOR_TEAM.md`)

Bu belge, ESOGÜ Veritabanı Yönetim Sistemleri dersi Final Raporu ve Final Sunumu (`VTYS_ProjeIsleyis_v1.0`) değerlendirme kriterlerini eksiksiz karşılamak amacıyla depo üzerine eklenen iyileştirmeleri, düzeltilen hataları ve izole Docker ortamında (`-p magfi_team`) **canlı olarak doğrulanmış** test kanıtlarını özetler. GitHub PR açıklaması veya ekip içi paylaşım mesajı olarak doğrudan kullanılabilir.

> [!CAUTION]
> **GitHub'a EKLENMEMESİ Gereken Dosya Uyarısı:**
> `docker-compose.local.yml` dosyası yalnızca yerel geliştirme makinesindeki port çakışmalarını (`56432`, `18000`, `18125`, `11125`) izole etmek için oluşturulmuştur. **GitHub deposuna ve `grp_B_4_codes.zip` teslim paketine KESİNLİKLE eklenmemelidir.** Repo kökündeki standart `docker-compose.yml` dosyasına dokunulmamıştır.

---

## 1. Kapatılan Değerlendirme Kriterleri ve Düzeltilen Hatalar

| # | Konu / Kriter | Tespit Edilen Eksik veya Hata | Yapılan İyileştirme |
|---|---|---|---|
| 1 | **Gerçek Saklı Yordam (`CREATE PROCEDURE` + `CALL`)** | Önceki sürümde tüm PL/pgSQL rutinleri `CREATE FUNCTION` (`prokind = 'f'`) olarak tanımlıydı; hocanın yönergedeki gerçek `PROCEDURE` / `CALL` beklentisi ve `FR-11`/`FR-12`/`FR-55` arayüz akışı eksikti. | `150_procedures_and_fixes.sql` ile 2 gerçek `PROCEDURE` (`sp_reverse_journal_entry` ve `sp_create_manual_adjustment`) yazıldı, `/finans/yevmiye` ekranından doğrudan `CALL` ile çağrılacak şekilde bağlandı. |
| 2 | **Bağımsız Denetçi (`AUDITOR`) Demo ve Salt-Okunur RBAC** | `AUDITOR` rolü kodda tanımlıydı ancak `demo.sql` içinde test edilebilir demo hesabı yoktu. | `demo.sql` içine `denetci` / `demo1234` (`denetci@magfi.local`, rol: `AUDITOR`) hesabı eklendi; tüm finans/rapor/denetim ekranlarını görebildiği, yazma (`POST`) isteklerinin HTTP `403` ile reddedildiği canlı doğrulandı. |
| 3 | **Gerçek UBL-TR 1.2 XSD Şema Doğrulaması (`FR-67`, `S33`)** | `efatura.py` yalnızca temel alan varlığı ve tutar toplamını kontrol ediyordu; gerçek W3C XSD şema doğrulaması yoktu. | `ubl_tr_invoice.xsd`, `ubl_tr_cac.xsd`, `ubl_tr_cbc.xsd` yerel XSD şemaları oluşturuldu ve `efatura.py` içinde `lxml.etree.XMLSchema` (`no_network=True`, `resolve_entities=False`) ile gerçek şema doğrulaması etkinleştirildi. |
| 4 | **Çift `/saglik` Rotası Bug'ı** | `app/main.py` içinde iki farklı `@app.get("/saglik")` tanımı bulunuyordu (ikincisi ölü kod oluşturuyordu). | Fazla olan ikinci `@app.get("/saglik")` rotası temizlendi; bağlantı havuzu sağlığını kontrol eden tek `/saglik` uç noktası korundu. |
| 5 | **`tests/db/00_fixture.sql` SMS Kanalı Bug'ı** | `110_app_core.sql` ile `'SMS'` kanalı kaldırıldığı halde `00_fixture.sql` satır 58'de `'SMS'` kullanıldığı için DB test fixture'ı hata veriyordu. | Satır 58 `'EMAIL'` kanalı ve `'topluluk4@magfi.local'` adresiyle düzeltildi; fixture hatasız çalışıyor. |
| 6 | **`10_tests.sql` `QAR` → `OMR` Regresyonu** | `120_more_currencies.sql` ile `QAR` aktif para birimlerine eklendiği için `S31` tanımsız para birimi testi yanlış pozitif veriyordu. | Testteki tanımsız para birimi örneği `OMR` olarak güncellendi ve yeni prosedür/mutabakat test blokları (`150-REV`, `150-ADJ`, `150-PROC`) eklendi. |
| 7 | **`fn_payout_quote` Para Birimi Hassasiyeti (`NFR-02`)** | `130_payout_quote.sql` içinde sabit `round(..., 2)` kullanılıyordu; 0 veya 3 ondalıklı para birimleri (`JPY`, `KRW`, `KWD`) için `currency.minor_unit` dikkate alınmıyordu. | `150_procedures_and_fixes.sql` içinde mevcut imza (%100 aynı `OUT` parametre sırası) korunarak `currency.minor_unit` tabanlı `half-up` yuvarlama uygulandı (`share := p_gross - commission`). |
| 8 | **5 Ülke Yasal Saklama Politikaları (`FR-44`, `DR-19`)** | `retention_policy` tablosu demo kurulumunda boş kalıyordu. | `demo.sql` içine 5 ülke (`TR`, `BR`, `RO`, `KZ`, `SA`) × 5 kayıt türü = 25 yasal saklama politikası (`EXCLUDE USING gist` çakışma korumalı, idempotent) eklendi. |
| 9 | **Partition Pruning Kanıtı (`DR-17`, `EXPLAIN ANALYZE`)** | 3 bölümlü tablonun (`financial_transaction`, `ledger_line`, `tax_line` — toplam 111 fiziksel partition) tek bölüm taradığına dair otomatik kanıt betiği yoktu. | `tests/db/20_explain_partition.sql` eklendi; `2026-12` aralığında her 3 tabloda yalnızca `*_202612` partition'ının tarandığı `EXPLAIN (ANALYZE, BUFFERS)` + JSON plan assertion ile doğrulandı. |

---

## 2. Eklenen ve Güncellenen Dosyalar Listesi

### Yeni Eklenen Dosyalar (7 dosya)
| Dosya | Amaç |
|---|---|
| `db/migrations/150_procedures_and_fixes.sql` | 2 gerçek `PROCEDURE` (`sp_reverse_journal_entry`, `sp_create_manual_adjustment`), `fn_apply_account_balance_delta`, `minor_unit` duyarlı `fn_payout_quote`, `magfi_app` `GRANT EXECUTE` ve `error_code` güvence kayıtları. Yeni tablo eklenmez (`54 + 1 ad_offer = 55` korunur). |
| `app/services/ubl_tr_invoice.xsd` | UBL-TR 1.2 `Invoice-2` kök şeması (W3C XSD 1.0). |
| `app/services/ubl_tr_cac.xsd` | UBL-TR 1.2 `CommonAggregateComponents-2` (`cac`) bileşen şeması. |
| `app/services/ubl_tr_cbc.xsd` | UBL-TR 1.2 `CommonBasicComponents-2` (`cbc`) temel tip şeması (`xs:date`, `xs:decimal`, 3 harfli `currencyID`). |
| `app/templates/fin/journal.html` | Bootstrap 5 Türkçe Yevmiye Defteri ekranı (`FINANCE`/`PLATFORM_ADMIN` için Ters Kayıt ve Maker-Checker Manuel Düzeltme formları; `AUDITOR` için salt-okunur görünüm). |
| `tests/test_efatura_xsd.py` | Veritabanı gerektirmeyen 9 maddelik UBL-TR 1.2 XML üretim, XSD doğrulama ve tutar tutarlılık birim testi. |
| `tests/db/20_explain_partition.sql` | `financial_transaction`, `ledger_line` ve `tax_line` için tek ay (`2026-12`) `EXPLAIN (ANALYZE, BUFFERS)` ve otomatik partition pruning doğrulama betiği. |

### Güncellenen Mevcut Dosyalar (10 dosya)
| Dosya | Yapılan Değişiklik |
|---|---|
| `db/seed/demo.sql` | `denetci` (`AUDITOR`) demo kullanıcısı ve 5 ülke × 5 tür = 25 `retention_policy` kaydı eklendi. |
| `app/main.py` | Çift tanımlı ölü `@app.get("/saglik")` rotası kaldırıldı. |
| `app/services/efatura.py` | `get_schema()` (`lru_cache` + `lxml.etree.XMLSchema`) ve DB bağımsız `render_invoice_xml()` eklendi; `validate(xml)` gerçek XSD + toplam tutarlılık kontrolü yapacak şekilde güncellendi. |
| `app/routes/finance.py` | `GET /finans/yevmiye`, `POST /finans/yevmiye/{je_id}/ters-kayit` (`CALL sp_reverse_journal_entry`), `POST /finans/yevmiye/duzeltme` (`CALL sp_create_manual_adjustment`) uç noktaları eklendi (`AUDITOR` yazmada HTTP `403`, yalnız `Decimal`). |
| `app/templates/base.html` | Finans yan menüsüne `Yevmiye` (`/finans/yevmiye`) bağlantısı eklendi. |
| `app/i18n/en.json` | Yeni Yevmiye ekranı ve flash mesajları için 28 yeni İngilizce çeviri anahtarı eklendi. |
| `app/i18n/ar.json` | Aynı 28 anahtar için Arapça (RTL uyumlu) çeviriler eklendi (`en.json` ile %100 anahtar eşleşmesi). |
| `tests/db/00_fixture.sql` | Bozuk `'SMS'` iletişim kanalı `'EMAIL'` (`topluluk4@magfi.local`) olarak düzeltildi. |
| `tests/db/10_tests.sql` | `S31` `QAR` → `OMR` düzeltildi; `150-REV`, `150-ADJ` ve `150-PROC` test blokları eklendi. |
| `tests/smoke_test.py` | `denetci` (`AUDITOR`) salt-okunur RBAC kontrolleri ile `sp_create_manual_adjustment` → `sp_reverse_journal_entry` → çifte tersleme reddi → defter mutabakatı (`0` satır) uçtan uca testleri eklendi. |

> **Dokunulmayanlar:** `db/migrations/001`–`140` mevcut migration dosyaları, `docker-compose.yml`, `Dockerfile` ve mevcut iş akışları (reklamveren, topluluk, teklif/vitrin, Telegram, Mailpit, TCMB/ECB) geriye dönük tam uyumlulukla korundu.

---

## 3. Canlı Doğrulama Sonuçları (İzole Docker `-p magfi_team`)

Tüm birim, veritabanı, partition pruning ve uçtan uca duman testleri canlı Docker ortamında çalıştırılmış ve **%100 PASS** alınmıştır:

| Test Paketi | Sonuç | Doğrulanan Kapsam |
|---|---|---|
| `tests/test_fx_auto.py` | **17 / 17 PASS** | TCMB iş günü 15:45 takvimi, yeniden deneme ve ECB çapraz kur mantığı |
| `tests/test_telegram_verify.py` | **6 / 6 PASS** | Telegram grup/kanal sahipliği ve yönetici doğrulama kontrolleri |
| `tests/test_guard.py` | **9 / 9 PASS** | Eşzamanlı istek sınırı (`503`), giriş hız sınırı (`429`), PostgreSQL advisory lock liderlik seçimi |
| `tests/test_i18n.py` | **31 / 31 PASS** | TR/EN/AR katalog anahtar eşitliği (yeni 28 Yevmiye anahtarı dahil), biçimlendirme, RTL CSS |
| `tests/test_efatura_xsd.py` | **9 / 9 PASS** | UBL-TR 1.2 XML üretimi, gerçek `lxml.etree.XMLSchema` doğrulaması, bozuk şema/tutar reddi |
| `tests/smoke_test.py` | **TÜM KONTROLLER PASS** | Reklamveren, Topluluk (2FA OTP + e-Fatura), Finans, Yevmiye (`CALL` prosedürleri), Mutabakat (`0` satır), Denetçi (`AUDITOR` `403`), TR/EN/AR+RTL |
| `tests/db/00_fixture.sql` + `10_tests.sql` | **TÜM SENARYOLAR PASS** | `S7`, `S10` (`23P01`, `MG005`), `S28` (`42501`), `S21` (`MG002`), `S15` (`23514`), `S14` (`MG003`), `FR-43` (boşluksuz numara), `S12` (`0` FLOAT/REAL), `S30` (`MG009`), `S31` (`23505`/`MANUAL_REVIEW`), `S32` (`MG001`), `150-REV`, `150-ADJ`, `150-PROC` (2 gerçek `PROCEDURE`) |
| `tests/db/20_explain_partition.sql` | **PASS** | `financial_transaction_202612` (`0.010 ms`), `ledger_line_202612` (`0.008 ms`), `tax_line_202612` (`0.004 ms`) — 3 tabloda da tek bölüm taraması doğrulandı |

---

## 4. GitHub'a Aktarırken Kontrol Listesi

1. **Dahil ET:** Yukarıdaki 7 yeni ve 10 güncellenen dosya + isteğe bağlı bu `CHANGES_FOR_TEAM.md` dosyası.
2. **Dahil ETME:** `docker-compose.local.yml`, `.env`, `__pycache__/`, `.pytest_cache/`, yerel volume/log dosyaları.
3. **CI Kontrolü:** PR açıldığında `.github/workflows/testler.yml` akışının Windows/macOS/Linux üzerinde birim + PostgreSQL uçtan uca testleri yeşil geçtiğini doğrulayın.
4. **Demo Hesapları (`demo1234`):** `reklamveren`, `topluluk`, `bucharest`, `finans`, `admin`, **`denetci` (yeni — `AUDITOR`)**.
