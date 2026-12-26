<div align="center">

<img src="app/static/logo.svg" width="88" alt="Magfi logosu">

# Magfi

**Çok para birimli reklam pazaryeri ve finans uygulaması**

Telegram ve WhatsApp topluluklarında reklam veren firmalarla topluluk sahiplerini buluşturur.

[![Testler](https://github.com/grkmgoksel-jpg/Magfi/actions/workflows/testler.yml/badge.svg)](https://github.com/grkmgoksel-jpg/Magfi/actions/workflows/testler.yml)
![Python 3.11+](https://img.shields.io/badge/python-3.11%2B-3776AB?logo=python&logoColor=white)
![PostgreSQL 16](https://img.shields.io/badge/PostgreSQL-16-4169E1?logo=postgresql&logoColor=white)
![FastAPI](https://img.shields.io/badge/FastAPI-009688?logo=fastapi&logoColor=white)
![Windows · macOS · Linux](https://img.shields.io/badge/sistem-Windows%20%C2%B7%20macOS%20%C2%B7%20Linux-4F46E5)
![115/115 gereksinim](https://img.shields.io/badge/gereksinim-115%2F115-16A34A)

[Hızlı başlangıç](#hızlı-başlangıç) · [Ekranlar](#ekranlar) · [Demo akışı](#3-demo-akışı) · [Testler](#4-testler) · [Gereksinimler](#8-gereksinimlerin-karşılığı) · [Sınırlar](#9-sınırlar)

<img src="docs/ekran/10_reklamveren_ozet.png" width="820" alt="Reklamveren özeti">

</div>

Reklamveren istediği para biriminde bütçe yükler; topluluk sahibi kazancını kendi para biriminde, komisyonu ve
vergisi kesilmiş olarak alır. Her kuruş çift taraflı kayıtla izlenir; iş kuralları PostgreSQL içinde çalışır.

```mermaid
flowchart LR
    A["Reklamveren<br/>cüzdanı"] -->|bütçe ayırır| B["Kampanya<br/>emaneti"]
    B -->|yayın onaylanır| C["Ödeme hesabı<br/>komisyon · vergi · kur"]
    C -->|kendi para biriminde| D["Topluluk sahibi<br/>cüzdanı"]
    C -->|komisyon ve vergi| E["Magfi<br/>hesapları"]
    D -->|doğrulama koduyla çekim| F["Banka<br/>hesabı"]
```

## Öne çıkanlar

| Özellik | Ne sağlar |
|---|---|
| 💱 **Çok para birimi** | TCMB, ECB, BCB, BNR ve NBK kurları otomatik gelir, süresi dolarsa yedek kaynak devreye girer; kur farkı ve makas ayrı kalemde izlenir |
| 📒 **Çift taraflı defter** | Kayıt silinmez, ters kayıtla düzeltilir; ekstre mutabakatı ve farkın iki kişinin onayıyla kapatılması, dönem kapanışı ve şifreli, gerekçeli denetim izi vardır |
| 🧾 **Ülkeye göre vergi** | KDV, stopaj, dijital hizmet vergisi ve ters yükümlülük; kurallar geçerlilik tarihli veridir; beş ülkenin e-belgesi, stopaj beyanı ve SAF-T verisi üretilir |
| 📣 **Reklam teklifi ve takip** | Vitrinden topluluk seçme, teklif, kabul, yayın ve tıklama sayımı; ödeme onayla emanetten yapılır |
| 🤖 **Telegram botu** | Bildirim, teklife düğmeyle karar, yayın doğrulama ve onaylı şifresiz giriş |
| 🏦 **Banka işlemleri** | Havale koduyla yükleme, ekstreyle eşleştirme, çekimler için toplu ödeme dosyası (ISO 20022 pain.001 ve Excel) |
| 🛡️ **Güvenlik ve uyum** | Çekimde doğrulama kodu, kimlik belgesi eşiği, müşteri risk puanı, BM / OFAC / AB yaptırım listeleri, şüpheli işlem kontrolü ve bildirim dosyası, sürümlü aydınlatma metni, kişisel veri başvuruları |
| 🌍 **Yedi dil** | Türkçe, İngilizce, İspanyolca, Portekizce, Rumence, Kazakça ve sağdan sola Arapça |
| 📱 **Arayüz** | Telefona uyumlu, aydınlık / karanlık tema, grafikler ve süzgeçler; dış CDN yok, internetsiz ağda da çalışır |

**Teknoloji:** PostgreSQL 16 (PL/pgSQL, pgcrypto, btree_gist) · Python 3.11+ · FastAPI · Jinja2 + HTMX · Bootstrap 5 · Telegram Bot API · SMTP (Mailpit) · openpyxl / lxml · Docker Compose

> [!NOTE]
> Kurulum **test modunda** açılır: ödeme ve banka taklittir, sol menüde *Test modu* yazar. Gerçek banka havalesiyle çalışmak için
> `LIVE_MODE=1` kullanın ([canlı kullanım](#canlı-kullanım)). Kartla ödeme ve otoritelere otomatik gönderim yoktur ([bölüm 9](#9-sınırlar)).

## Hızlı başlangıç

```bash
git clone https://github.com/grkmgoksel-jpg/Magfi.git
cd Magfi
docker compose up --build
```

Tarayıcıda **http://localhost:8000** adresini açın; `reklamveren` / `demo1234` ile girin.
Diğer hesaplar [demo hesaplar](#demo-hesaplar) tablosunda, Docker'sız kurulum [bölüm 1](#1-çalıştırma)'dedir.

## Ekranlar

<table>
<tr>
<td width="50%"><img src="docs/ekran/14_islemler.png" alt="Reklamveren işlemleri"><br><b>Reklamveren:</b> işlemler, süzgeçler ve tutarlar</td>
<td width="50%"><img src="docs/ekran/20_topluluk_ozet.png" alt="Topluluk sahibi özeti"><br><b>Topluluk sahibi:</b> kazançlar, teklifler ve çekimler</td>
</tr>
<tr>
<td><img src="docs/ekran/30_finans_ozet.png" alt="Finans özeti"><br><b>Finans:</b> defter mutabakatı ve platform hesapları</td>
<td><img src="docs/ekran/35_raporlar.png" alt="Raporlar"><br><b>Raporlar:</b> vergi, komisyon, kur ve Excel'e aktarma</td>
</tr>
<tr>
<td><img src="docs/ekran/37b_banka.png" alt="Banka işlemleri"><br><b>Banka:</b> gelen havaleler, ödeme emirleri ve şirket hesapları</td>
<td><img src="docs/ekran/11b_havale.png" alt="Havale bilgileri"><br><b>Havale:</b> reklamverenin göreceği hesap ve açıklama kodu (canlı kullanım)</td>
</tr>
</table>

Bütün ekranlar [`docs/ekran/`](docs/ekran) klasöründedir.

## İçindekiler

| Kullanım | Teknik | Proje |
|---|---|---|
| [1. Çalıştırma](#1-çalıştırma) | [4. Testler](#4-testler) | [7. Proje yapısı](#7-proje-yapısı) |
| [2. Telegram botu](#2-telegram-botu) | [5. Arayüz dili](#5-arayüz-dili) | [8. Gereksinimlerin karşılığı](#8-gereksinimlerin-karşılığı) |
| [3. Demo akışı](#3-demo-akışı) | [6. Yük, veri ikameti ve yedekleme](#6-yük-veri-ikameti-ve-yedekleme) | [9. Sınırlar](#9-sınırlar) |

---

## 1. Çalıştırma

### A) Docker ile (önerilen, tek komut)

```bash
docker compose up --build
```

| Adres | Ne |
|---|---|
| http://localhost:8000 | Uygulama |
| http://localhost:8025 | Mailpit: gönderilen e-postalar (doğrulama kodları dahil) |

İlk açılışta veritabanı kurulur ve demo verisi yüklenir. Sıfırdan başlamak için: `docker compose down -v`.

> Döviz kurları sahte değildir: demo kurulumu ve uygulama kurları doğrudan TCMB'den çeker, bu yüzden
> kurulum sırasında internet bağlantısı gerekir.

Docker Desktop Windows, macOS (Intel ve Apple Silicon) ve Linux'ta aynı şekilde çalışır; başka bir şey kurmak gerekmez.

### B) Docker olmadan

Gerekenler: Python 3.11 veya üstü, PostgreSQL 16 veya üstü. Uygulama Windows, macOS ve Linux'ta
aynı kodla çalışır; yalnız kurulum komutları farklıdır.

**1. PostgreSQL'i kurun ve `magfi` veritabanını açın**

| Sistem | Kurulum | Veritabanı |
|---|---|---|
| Windows | [postgresql.org/download/windows](https://www.postgresql.org/download/windows/) yükleyicisi (kurulumda bir `postgres` şifresi belirlersiniz) | pgAdmin'den "magfi" veritabanı ya da `"C:\Program Files\PostgreSQL\16\bin\createdb.exe" -U postgres magfi` |
| macOS | `brew install postgresql@16 && brew services start postgresql@16` | `createdb magfi` |
| Linux (Debian/Ubuntu) | `sudo apt install postgresql` | `sudo -u postgres createdb magfi` |

**2. Uygulamayı kurun ve çalıştırın**

macOS ve Linux:

```bash
cp .env.example .env                      # DB_ADMIN_PASSWORD'ü kendi postgres şifrenizle değiştirin
python3 -m venv .venv
source .venv/bin/activate
pip install -r requirements.txt
python scripts/setup_db.py --demo         # şema + demo verisi
uvicorn app.main:app --reload             # http://localhost:8000
```

Windows (PowerShell):

```powershell
Copy-Item .env.example .env               # DB_ADMIN_PASSWORD'ü kendi postgres şifrenizle değiştirin
py -m venv .venv
.venv\Scripts\Activate.ps1                # "betik çalıştırma devre dışı" derse: Set-ExecutionPolicy -Scope CurrentUser RemoteSigned
pip install -r requirements.txt
python scripts\setup_db.py --demo
uvicorn app.main:app --reload
```

Veritabanını baştan kurmak için: `python scripts/setup_db.py --reset --demo`

Var olan veritabanını yeni sürüme yükseltmek için (veriler korunur, yalnız eksik migration'lar uygulanır):

```bash
python scripts/backup_db.py               # önce yedek: yedekler/
git pull
pip install -r requirements.txt
python scripts/setup_db.py                # --reset ve --demo olmadan
```

Yükseltme demo verisini yeniden yüklemez: demo verisine sonradan eklenen hesaplar (ör. `uyum`) eski kurulumda bulunmaz,
`--reset --demo` ile gelir.

> **Linux'ta parola:** Debian/Ubuntu'da `postgres` kullanıcısının parolası yoktur. `.env` içindeki
> `DB_ADMIN_PASSWORD` için bir kez `sudo -u postgres psql -c "ALTER USER postgres PASSWORD 'yeni-sifre'"` çalıştırın.
>
> **Saat dilimi:** Kurlar İstanbul saatine göre hesaplanır. Windows'ta saat dilimi verisi işletim sisteminde
> bulunmadığı için `requirements.txt` içindeki `tzdata` paketi gereklidir (pip ile otomatik kurulur).

### Canlı kullanım

`LIVE_MODE` iki akıştan birini seçer. `DEV_MODE=1` iken varsayılan 0, `DEV_MODE=0` iken 1'dir; üretimde 0 kabul edilmez.

| | `LIVE_MODE=0` (test) | `LIVE_MODE=1` (canlı) |
|---|---|---|
| Bakiye yükleme | Test ödeme sayfasında sonucu kullanıcı seçer | Reklamveren hesap bilgisini ve kodunu görür, havaleyi yapar; bakiyeyi yalnız finans onayı ya da ekstre eşleşmesi yükler |
| Kart | Taklit | Kapalı (sağlayıcı bağlı değil) |
| Çekim | Test bankası hemen sonuçlandırır | Ödeme emri olur; finans dosyayı bankaya yükler ve sonucu girer |
| İade | Hemen tamamlanmış sayılır | Ödeme emri olur; para gidince bildirilir |
| e-Belge | `TEST-…` numarasıyla kabul edilmiş sayılır | Dosya hazırlanır; finans portala yükler ve aldığı numarayı girer |

Üretim için `.env`:

```bash
DEV_MODE=0
MAGFI_AUDIT_KEY=…            # her biri en az 16 karakter, birbirinden farklı
MAGFI_DATA_KEY=…
APP_DB_PASSWORD=…
DB_SSLMODE=verify-full       # uzak veritabanı; en az require
DB_SSLROOTCERT=/yol/kok.crt
PUBLIC_URL=https://…
SMTP_HOST=smtp.saglayici.com
SMTP_PORT=587
SMTP_TLS=starttls            # 465 için ssl
SMTP_USER=…
SMTP_PASSWORD=…
```

İlk iş olarak `finans` rolüyle **Finans → Banka** sayfasından her para birimi için şirket hesabını girin. Uygulama eksik ya da
güvensiz ayarla açılmaz ve nedenini yazar: uzak veritabanına şifresiz bağlantı ve `http://` ile başlayan `PUBLIC_URL` kabul edilmez.

Yaptırım listeleri (BM, OFAC, AB) her iki modda da açılışta ve günde bir kez kendiliğinden indirilir (yaklaşık 45 MB, bir dakikadan
kısa). İlk indirme bitene kadar yapılan çekim *Onay bekliyor*'da kalır. İnternetsiz geliştirmede ve testlerde `SANCTIONS_SOURCE=test`
kullanın.

### Demo hesaplar

Hepsinin şifresi `demo1234`.

| Kullanıcı | Rol | Ne görür |
|---|---|---|
| `reklamveren` | Reklamveren (Kuzey Kahve A.Ş., TR) | Cüzdanlar, bakiye yükleme, kampanyalar, topluluk vitrini ve teklifler, tıklama sayıları, yayın onayı, faturalar |
| `topluluk` | Topluluk sahibi (TR, TRY) | Kazançlar, reklam teklifleri (kabul / red / yayın), para çekme (2FA), faturalar |
| `bucharest` | Topluluk sahibi (Romanya, RON) | Kur dönüşümüyle gelen kazanç |
| `mexico` | Topluluk sahibi (Meksika, MXN) | WhatsApp kanalı, kodla doğrulama, CLABE ile çekim |
| `finans` | Finans | Kurlar ve para birimleri, vergi ve komisyon, banka, yevmiye, mutabakat, dönemler, raporlar, e-Belge, müşteriler |
| `uyum` | Uyum ekibi | Kimlik onayı, müşteri profili ve risk puanı, şüpheli işlemler, veri koruma |
| `admin` | Platform yöneticisi | Yönetim özeti, topluluk doğrulama, hata günlüğü, denetim izi ve tüm finans ekranları (yevmiye düzeltmesi dışında salt okunur) |
| `denetci` | Denetçi (salt okunur) | Finans ekranları ve denetim izi; hiçbir kaydı değiştiremez (403) |

Her rol yalnız kendi alanını görür. Menü ve erişim izni aynı tablodan (`app/access.py`) gelir; başka rolün sayfası adresi yazılarak da açılmaz (403).

---

## 2. Telegram botu

Bildirim, hesap bağlama ve Telegram ile giriş için isteğe bağlı kurulum.

1. Telegram'da **@BotFather**'a `/newbot` yazın, bir ad ve `..._bot` ile biten kullanıcı adı verin.
2. Verilen token'ı ve bot kullanıcı adını `.env`'e yazın:
   ```
   TELEGRAM_BOT_TOKEN=123456:ABC...
   TELEGRAM_BOT_USERNAME=magfi_demo_bot
   PUBLIC_URL=https://magfi.ornek.com    # reklam takip bağlantıları bu adresle verilir (varsayılan http://localhost:8000)
   ```
3. Uygulamayı yeniden başlatın. Bot, uygulamanın içinde çalışır (long polling); alan adı gerekmez.
4. Uygulamada **Profil → Telegram'ı bağla** → açılan bağlantıda **Başlat**.
5. Artık:
   - bildirimler ve çekim doğrulama kodları Telegram'a gelir,
   - botta `/bakiye` yazınca cüzdan bakiyeleri görünür,
   - giriş ekranında **Telegram ile giriş** şifresiz girişi sağlar: **Başlat**'a basınca bot isteğin zamanını, IP'sini ve
     cihazını gösterip sorar, girişi yalnız **Onayla** tamamlar. Girişi siz başlatmadıysanız ya da bağlantıyı başkası
     gönderdiyse **Reddet**'e basın,
   - topluluk eklerken sahiplik doğrulanır: bot gruba/kanala yönetici olarak eklenmiş, bağlı Telegram
     hesabınız da o sohbetin kurucusu veya yöneticisi olmalıdır. Bot ayarlı değilse topluluk yalnız
     geliştirme modunda (`DEV_MODE=1`) "doğrulanmadı" uyarısıyla eklenir; üretimde reddedilir,
   - yeni reklam teklifi bildirimi **Kabul et / Reddet** düğmeleriyle gelir; düğmeye basmak teklifi karara bağlar
     (yalnız teklifin topluluğunun sahibi; yetkiyi veritabanı denetler) ve düğmeler mesajdan kalkar,
   - bot yönetici olduğu kanal veya grupta Magfi takip bağlantısı (`/r/<kod>`) içeren gönderiyi görünce kabul
     edilmiş teklif kendiliğinden **yayınlandı** olur, gönderi bağlantısı yazılır ve "Bot doğruladı" işareti çıkar.
     Bağlantı düz metinde, fotoğraf açıklamasında veya gizli bağlantı olarak yazılabilir. Başka bir sohbette
     paylaşılan bağlantı teklifi değiştirmez. Bot gruplarda komut dışı mesajlara yanıt vermez.

<details>
<summary><b>Gerçek botla deneme listesi</b></summary>

**Gerçek botla deneme listesi.** Otomatik testler Telegram'ı taklit eder; canlıdan ya da sunumdan önce bir kez elle deneyin:

- [ ] Aynı token'la yalnız **tek kurulum** çalışıyor (başka bilgisayardaki ya da Docker'daki kopya kapalı). İki kurulum aynı
      anda `getUpdates` çağırırsa Telegram 409 hatası verir ve mesajlar kaybolabilir.
- [x] Hesap bağlama: Profil → **Telegram'ı bağla** → **Başlat**; bot "hesabı bağlandı" der. *(25.12.2026'da denendi)*
- [x] Onayla: Giriş → **Telegram ile giriş** → **Başlat**. Bot zamanı, IP'yi ve cihazı gösterip sorar, tarayıcı beklemeye
      devam eder; **Onayla**'ya basınca giriş tamamlanır ve düğmeler kalkar. *(25.12.2026'da denendi)*
- [x] Reddet: yeni bir girişte **Reddet**'e basın; tarayıcıda "Giriş reddedildi" görünür. *(25.12.2026'da denendi)*
- [x] Süre: giriş sayfasını açıp 5 dakikadan uzun bekleyin, sonra **Başlat**'a basın; bot sürenin dolduğunu söyler. *(25.12.2026'da denendi)*
- [x] Kanal ve teklif: botu kanala yönetici yapıp kanalı ekleyin; gelen teklifi Telegram'dan **Kabul et** ile kabul edin, takip bağlantılı
      gönderiyi kanalda paylaşın; teklif kendiliğinden **yayınlandı** olur ve "Bot doğruladı" yazar. *(25.12.2026'da denendi)*
- [ ] Bağlı olmayan hesap: giriş bağlantısını Magfi'ye bağlı olmayan başka bir telefondaki Telegram'da açın; bot "bağlı değil"
      der, giriş olmaz.
- [ ] İki süreç: uygulamayı `WEB_CONCURRENCY=2` ile (Docker'da varsayılan) yeniden başlatıp Onayla ve Reddet adımlarını
      birkaç kez tekrarlayın.

</details>

Bot ayarlı değilse mesajlar **Geliştirici gelen kutusu** sayfasına düşer (menüde **Geliştirici → Gelen kutusu**; sunumda kodu buradan okuyabilirsiniz).

---

## 3. Demo akışı

Sunum ya da video için, yaklaşık 6 dakika.

1. **Giriş** (`reklamveren`). Yanlış şifreyle bir kez deneyin → "Kullanıcı adı veya şifre hatalı" (hata günlüğüne düşer).
2. **Bakiye yükle** → 1.000 USD → test ödeme sayfası → *Ödemeyi onayla*. Özet'te bakiye ve %2 hizmet bedeli.
   Aynı sayfadaki **Ödemelerim** → bir ödemeden *İade iste* (kısmi ya da tamamı; hizmet bedeli iade edilmez).
3. **Kampanyalar** → "Bahar Kampanyası", 1.500 USD → **Bütçe ayır** 1.000 USD.
4. **Yayını onayla ve öde** → "Bucharest Tech" seç, 200 yaz: komisyon, Romanya KDV'si (%21) ve USD→RON kuru canlı hesaplanır → *Onayla ve öde*.
5. Çıkış → `topluluk` ile giriş → **Para çek** → yeni IBAN → doğrulama kodu (Telegram / Mailpit / Geliştirici → Gelen kutusu) → kod → çekim tamamlanır. **Faturalar** → e-Fatura XML indir.
   Son 30 günde 50.000 TRY'yi aşan bir çekim denerseniz kimlik ve ikametgah belgesi istenir: **Kimlik doğrulama**'dan
   iki belgeyi (PDF/JPEG/PNG) yükleyin, `admin` ile **Kimlik onayı**'ndan açıp onaylayın; eşik kalkar.
6. Çıkış → `finans`:
   - **Kurlar** → *Kurları şimdi güncelle* bütün kaynakları (TCMB, ECB, piyasa, BCB, BNR, NBK) o anda API'lerinden çeker; kendiliğinden de 15 dakikada bir denetlenir → her kaynağın son kuru ve son denetim saati → tanımsız para birimleri için satır raporu.
   - **Vergi ve komisyon** → TR-KDV için 2025 başlangıçlı yeni bir sürüm ekleyin → "geçerlilik tarihleri çakışıyor" (veritabanı reddeder).
   - **Yevmiye** → bir kaydı gerekçeyle ters çevirin; *Manuel düzeltme*yi `admin` şifresiyle onaylatın.
   - **Mutabakat** → *Örnek ekstre indir* → yükle → tutar farkı ve defterde olmayan satır yakalanır; cüzdan = defter kontrolleri yeşil.
   - **Dönemler** → kapalı döneme kayıt eklenemez; gerekçesiz yeniden açma reddedilir.
   - **Stopaj belgeleri** → topluluk sahibinin aylık stopajına belge no girin; sahip **Stopaj belgeleri**'nden yazdırır.
     Ertesi ayın 26'sına kadar belge girilmezse sahibe ve finans ekibine "eksik stopaj belgesi" bildirimi gider.
   - **Ters ibraz** → reklamverenin bir kart ödemesine ters ibraz işleyin: bakiye düşer, yetmeyen kısım borç olur ve
     bu paradan kazanan topluluk sahiplerinin payı bloke edilir. *Kazanıldı* hepsini geri açar; *Kaybedildi* blokeyi
     platforma geçirir.
   - **Raporlar** → Excel'e aktar. **Hata günlüğü** → az önceki hatalar, kodları ve kullanıcıya gösterilen mesaj.
7. `admin` → **Denetim izi**: kural değişikliğinin şifresi çözülmüş eski/yeni değeri.
   **Şüpheli işlemler**: reklamveren olarak iki küçük yükleme yapın, test ödeme sayfasında birinde kart ülkesi
   Türkiye, diğerinde ABD seçin → vaka açılır; gerekçeyle kapatın ya da STR olarak bildirin.
8. Arayüz: menünün altındaki düğmeyle **karanlık tema**; tarayıcıyı daraltın ya da telefondan açın → menü
   önce simge şeridine, sonra soldan açılan panele dönüşür; telefonda sığmayan tablolar kart olur. `reklamveren` → **İşlemler** → yalnız "Yayın ödemesi" süzün, Excel'e aktarın.
9. **Reklam teklifi ve takip:** `reklamveren` → kampanyada reklam metni ve bağlantısı → vitrinden teklif. `topluluk` →
   teklifi kabul et (Telegram bağlıysa bildirimdeki **Kabul et / Reddet** düğmeleriyle de olur). Reklam metninde
   reklamverenin adresi yerine Magfi takip bağlantısı (`/r/<kod>`) görünür: tıklamalar sayılır, reklamveren teklif
   satırında "N tıklama · M tekil" görür. Bot yönetici olduğu kanalda bu bağlantılı gönderiyi görünce teklif
   kendiliğinden **yayınlandı** olur ve "Bot doğruladı" işareti çıkar; sahip bağlantıyı elle yapıştırırsa da bot
   gönderiyi görünce doğrular. Takip bağlantılarının dışarıdan açılan adresi `PUBLIC_URL` ile ayarlanır. Tıklamalarda
   IP veya tarayıcı bilgisi saklanmaz; ziyaretçi günlük değişen tuzlu bir özetle ayırt edilir, önizleme botları sayılmaz.

---

## 4. Testler

```bash
python tests/smoke_test.py          # 534 uçtan uca kontrol (sunucu SANCTIONS_SOURCE=test ile çalışırken, demo verisiyle)
python tests/gereksinim/calistir.py # 115 gereksinimin her biri için ayrı dosya; raporda olup uygulamada olmayanları sonda listeler (demo verisi olmadan, sunucu gerekmez)
python tests/gereksinim/test_fr_01.py  # tek gereksinim: test_fr_01…67, test_nfr_01…14, test_dr_01…34
python -m pytest -k "S17 or fr_35"  # aynı sınamalar pytest ile (pip install -r requirements-dev.txt); -k olmadan hepsi
python tests/test_pgtap.py          # pgTAP: şema ve S7, S9, S10, S21, S30–S32 (sunucuda postgresql-16-pgtap paketi ya da PGTAP_SQL gerekir)
python tests/test_pgbench.py        # pgbench: saniyede 100 eşzamanlı harcama; p95, çakışma, çifte harcama ve mutabakat (PGBIN gerekebilir)
python tests/test_i18n.py           # arayüz dili: kataloglar, çeviri kalıpları, sağdan sola CSS (sunucu gerekmez)
python tests/test_perf.py           # performans: statik önbellek ve gzip, sorgu planı ve ısıtma, TCMB süre bütçesi (sunucu gerekmez)
python tests/test_telegram_offers.py  # bot: Kabul/Reddet ve giriş onayı düğmeleri, takip bağlantılı gönderi, tıklama sayımında bot ayrımı
python tests/test_telegram_verify.py  # topluluk sahipliği doğrulaması (Telegram taklit edilir, sunucu gerekmez)
python tests/test_telegram_login.py   # S29 Telegram ile giriş: imza ve 24 saat sınırı (ağ ve veritabanı gerekmez)
python tests/test_telegram_workers.py # Telegram ile giriş ve onay adımı iki sunucu sürecinde (Telegram taklit edilir; veritabanı gerekir, sunucu kapalıyken)
python tests/test_fx_auto.py        # otomatik kur çekme takvimi ve tekrar deneme (ağ ve veritabanı gerekmez)
python tests/test_efatura_xsd.py    # e-Fatura XSD doğrulaması (sunucu ve veritabanı gerekmez)
python tests/test_edoc.py           # ülke e-belge eklentileri, kuyruk işçisi S8 ve S13 (sunucu ve veritabanı gerekmez)
python tests/test_live.py           # banka dosyaları, resmî yaptırım listeleri, merkez bankası kurları, SMTP, üretim ayarları (ağ gerekmez)
python tests/live_test.py           # canlı kullanım uçtan uca: havale, ödeme emri, iade, e-belge sonucu (sunucuyu kendi açar; demo verisiyle)
python tests/test_vies.py           # KDV numarası doğrulaması (VIES taklit edilir, ağ gerekmez)
python tests/test_sanctions.py      # FR-36 yaptırım taraması (sağlayıcı taklit edilir, ağ gerekmez)
python tests/test_cookies.py        # çerezler: http'de Secure yok, https'te var (ağ ve veritabanı gerekmez)
python tests/test_worker.py         # arka plan işçisi: bir işin hatası kur çekimini durdurmaz (ağ ve veritabanı gerekmez)
python tests/test_guard.py          # yük koruması: eşzamanlı istek sınırı, giriş sınırı, tek lider
python tests/test_backup_restore.py  # NFR-12, S28(d): yedek al, boş veritabanına geri yükle, mutabakat 0 satır (demo verisiyle, sunucu gerekmez)
python tests/test_pitr.py           # NFR-12: WAL arşivi ve zamana dönük kurtarma (geçici küme; initdb gerekir)
python tests/test_volume.py --steps 20000,200000 --repeat 10   # NFR-08, NFR-09: defter büyüdükçe işlem ve rapor süresi
python tests/test_region_node.py    # NFR-06: Kazakistan ve Suudi Arabistan bölge düğümü (demo verisiyle)
python tests/test_report_totals.py # S33: rapor xlsx toplamları kaynak tablolarla aynı (sunucu çalışırken, demo verisiyle)
python tests/load_test.py --users 300 --seconds 20   # yük testi (sunucu çalışırken)
python tests/screenshots.py         # docs/ekran/*.png ekran görüntüleri (playwright gerekir)
```

<details>
<summary><b>Veritabanı (SQL) testlerini elle çalıştırma</b></summary>

Veritabanı birim testleri: `tests/db/` (S6 kısmen, S7, S8, S10, S12, S14, S15, S21, S28, S30–S32, 150-*).
Diğer senaryolar: S6 tek bacak (TRY → USD) duman testinde, S33'ün XML kısmı `tests/test_efatura_xsd.py`'de, rapor toplamı kısmı `tests/test_report_totals.py`'de. Demo verisi olmayan **boş** bir
veritabanında, migration'lardan sonra sırayla çalıştırılır:

```bash
createdb -U postgres magfi_test
DB_NAME=magfi_test python scripts/setup_db.py      # --demo olmadan (PowerShell: $env:DB_NAME='magfi_test')
psql -U postgres -d magfi_test -f tests/db/00_fixture.sql
psql -U postgres -d magfi_test -f tests/db/10_tests.sql
psql -U postgres -d magfi_test -f tests/db/15_regions_platforms.sql   # yeni ülke ve platform yalnız veriyle
psql -U postgres -d magfi_test -f tests/db/20_explain_partition.sql   # EXPLAIN ANALYZE: yalnız ilgili ay bölümü taranır
psql -U postgres -d magfi_test -f tests/db/30_country_taxes.sql       # ülkeye göre vergi, ters yükümlülük, stopaj
psql -U postgres -d magfi_test -f tests/db/40_fx_fallback.sql         # TCMB kurunun süresi dolunca yedek kur
psql -U postgres -d magfi_test -f tests/db/50_refunds.sql             # FR-10 kısmi ve tam iade
psql -U postgres -d magfi_test -f tests/db/60_chargebacks.sql         # FR-11 ters ibraz, bloke ve borç
psql -U postgres -d magfi_test -f tests/db/70_kyc.sql                 # FR-35 çekimde kimlik belgesi eşiği
psql -U postgres -d magfi_test -f tests/db/80_fraud.sql               # FR-38 aynı IP'den farklı ülke kartları
psql -U postgres -d magfi_test -f tests/db/90_withholding.sql         # stopaj belgesi beklentisi, gecikme bildirimi
psql -U postgres -d magfi_test -f tests/db/95_period_close.sql        # dönem kapanışı hatırlatması ve bildirimi
psql -U postgres -d magfi_test -f tests/db/96_withdrawal_currency.sql # kazancı başka para biriminde çekme
psql -U postgres -d magfi_test -f tests/db/97_report_matviews.sql     # rapor özetleri (materialized view) ve yenileme
psql -U postgres -d magfi_test -f tests/db/98_fx_difference.sql       # kambiyo farkı raporu
psql -U postgres -d magfi_test -f tests/db/99_1_realized_fx.sql       # FR-18 gerçekleşen kur farkı (fx_ledger)
psql -U postgres -d magfi_test -f tests/db/99_2_credit_note.sql       # FR-49 ters çevrilen ödemenin düzeltme belgesi
psql -U postgres -d magfi_test -f tests/db/99_3_data_subject_requests.sql  # FR-61 başvuru ve ihlal, FR-46 anonimleştirme, FR-45 saklama
psql -U postgres -d magfi_test -f tests/db/99_4_sanctions.sql          # FR-36 yaptırım taraması (S17)
psql -U postgres -d magfi_test -f tests/db/99_5_fx_spread.sql             # FR-19 kur makası
psql -U postgres -d magfi_test -f tests/db/99_5_payout_hold.sql           # FR-54 hakediş bekleme süresi ve itiraz
psql -U postgres -d magfi_test -f tests/db/99_5_threshold_alarms.sql      # NFR-13 eşik alarmları
psql -U postgres -d magfi_test -f tests/db/99_6_1_residency_dtt.sql       # FR-51, FR-30 mukimlik belgesi ve anlaşma oranı (S18, S23)
psql -U postgres -d magfi_test -f tests/db/99_6_2_input_vat.sql           # FR-58 indirilecek KDV (S18)
psql -U postgres -d magfi_test -f tests/db/99_6_3_input_vat_report.sql    # FR-40, FR-58 raporda girdi KDV ayrımı (S18)
psql -U postgres -d magfi_test -f tests/db/99_6_4_dtt_rate_admin.sql      # FR-30 anlaşma oranının yönetimi (S18)
psql -U postgres -d magfi_test -f tests/db/99_6_5_residency_export.sql    # FR-45, FR-51 belge kişisel veri dökümünde (S23)
psql -U postgres -d magfi_test -f tests/db/99_6_6_input_vat_duplicate.sql # FR-58 mükerrer alış belgesi (S18)
psql -U postgres -d magfi_test -f tests/db/99_7_1_dac7_eu_b2b.sql         # FR-42 DAC7 ve AB B2B raporu (S3)
psql -U postgres -d magfi_test -f tests/db/99_7_2_intercompany.sql        # FR-62 şirketler arası işlemler (S22)
psql -U postgres -d magfi_test -f tests/db/99_8_0_notification_templates.sql  # FR-64 bildirim şablonları
psql -U postgres -d magfi_test -f tests/db/99_8_1_fx_revaluation.sql   # FR-20 dönem sonu kur değerlemesi (S11)
psql -U postgres -d magfi_test -f tests/db/99_8_2_aml_rules_str.sql    # FR-60 şüpheli işlem kuralları ve STR verisi (S17)
psql -U postgres -d magfi_test -f tests/db/99_9_circuit_breaker.sql       # NFR-10 dış servis kesintisi: devre kesici (S3, S13)
psql -U postgres -d magfi_test -f tests/db/99_9_country_values.sql        # FR-22, FR-61 resmî kaynaklarla karşılaştırılan ülke verileri
psql -U postgres -d magfi_test -f tests/db/99_9_dac7_seller_details.sql   # FR-42 DAC7 satıcı bilgileri
psql -U postgres -d magfi_test -f tests/db/99_9_entity_selection.sql      # FR-52 tüzel kişilik seçim kuralı (S22)
psql -U postgres -d magfi_test -f tests/db/99_9_fraud_topup_hold.sql      # FR-38 yüklemenin Beklemede tutulması
psql -U postgres -d magfi_test -f tests/db/99_9_limit_fee_rules.sql   # FR-57 limit ve ücret kuralı, FR-10 iade ücreti (S20)
psql -U postgres -d magfi_test -f tests/db/99_9_partial_corrections.sql  # FR-49, FR-11 kısmi düzeltme, ters ibrazda vergi (S20)
psql -U postgres -d magfi_test -f tests/db/99_9_edocuments.sql  # FR-41, FR-33 e-belge ve beyan kuyruğu, yükümlülük (S8, S13)
psql -U postgres -d magfi_test -f tests/db/99_9_rounding_commission.sql  # NFR-02 yuvarlama, FR-06 komisyon (S12)
psql -U postgres -d magfi_test -f tests/db/99_9_tax_connection_points.sql  # FR-21, FR-24, FR-31 (S27)
psql -U postgres -d magfi_test -f tests/db/99_9_live_operations.sql  # FR-01, FR-09, FR-10, FR-36, FR-41 havale, ödeme emri, resmî liste, e-belge sonucu
psql -U postgres -d magfi_test -f tests/db/99_9_fx_quote.sql  # FR-53 kur teklifi (S24)
psql -U postgres -d magfi_test -f tests/db/99_9_fx_sources.sql  # FR-15, FR-16, FR-17 kur kaynağı ataması ve çapraz kur
psql -U postgres -d magfi_test -f tests/db/99_9_tax_rule_scope.sql  # FR-22, FR-24, FR-25 rejim, vergi tarihi, dönemsel vergi
psql -U postgres -d magfi_test -f tests/db/99_9_vat_id_recheck.sql  # FR-29, FR-49 VIES kesintisi ve KDV düzeltmesi (S3)
psql -U postgres -d magfi_test -f tests/db/99_9_place_of_supply.sql  # FR-59 hizmetin yeri (S27)
psql -U postgres -d magfi_test -f tests/db/99_9_wht_gross_up.sql  # FR-27 brüte iblağ
psql -U postgres -d magfi_test -f tests/db/99_9_advertiser_invoice.sql  # FR-22, FR-27 reklamveren faturası (S2, S3, S5, S27)
psql -U postgres -d magfi_test -f tests/db/99_9_payout_alarm_notifications.sql  # FR-54, NFR-13 hakediş ve alarm bildirimleri
psql -U postgres -d magfi_test -f tests/db/99_9_open_offer_payment.sql   # FR-05 açık teklif varken doğrudan ödeme yapılamaz
psql -U postgres -d magfi_test -f tests/db/99_9_psp_fees.sql              # FR-55 PSP ücretleri
psql -U postgres -d magfi_test -f tests/db/99_9_refund_credit_notes.sql   # FR-10, FR-49 iadenin düzeltme belgesi
psql -U postgres -d magfi_test -f tests/db/99_9_region_nodes.sql          # NFR-06 bölge düğümü
psql -U postgres -d magfi_test -f tests/db/99_9_registration_threshold.sql  # FR-32 vergi kaydı eşiği
psql -U postgres -d magfi_test -f tests/db/99_9_retention_expiry.sql  # FR-44, FR-46, FR-61 en uzun süre, süre sonu, düzeltme (S16)
psql -U postgres -d magfi_test -f tests/db/99_9_self_billing.sql          # FR-48 alıcı adına belge (S22)
psql -U postgres -d magfi_test -f tests/db/99_9_telegram_login.sql     # FR-63 Telegram giriş anahtarı: onay, ret, tek kullanım, süre, yetki
psql -U postgres -d magfi_test -f tests/db/99_9_withdrawal_failed.sql   # FR-09 bankanın geri çevirdiği çekim (S20)
```

</details>

**Otomatik testler (GitHub Actions):** her gönderimde `.github/workflows/testler.yml` çalışır. Birim testleri
Windows ve Linux'ta Python 3.11 ve 3.13 ile (macOS'ta otomatik test koşmaz); `tests/db/` altındaki SQL testleri Linux'ta demo verisi olmayan
boş bir veritabanında yukarıdaki sırayla (`psql -v ON_ERROR_STOP=1`); pytest, pgTAP ve pgbench Linux'ta ayrı bir işte; uçtan uca test (şema + demo verisi + 534 kontrol) Linux ve
Windows'ta gerçek PostgreSQL ile. Sonuç README'nin başındaki rozette görünür.

> Duman testi Telegram botunu da sınar: kanal gönderisi botun kendi koduyla (`telegram_bot.handle_post`) gerçek
> veritabanında işlenir; gerçek bir bot anahtarı gerekmez.
>
> Duman testi temiz demo verisi ister: her çalıştırma test kampanyaları, toplulukları ve o günün tarihiyle kurallar
> ekler, aynı gün ikinci kez çalıştırılırsa kural tarihleri çakışır. Tekrar çalıştırmadan ve sunumdan önce
> `python scripts/setup_db.py --reset --demo` ile temiz demo verisine dönün.

---

## 5. Arayüz dili

Türkçe · English · Español · Português · Română · Қазақша · العربية

Menünün altındaki (giriş ekranında sağ üstteki) seçiciyle dil değiştirilir; seçim tarayıcıda bir yıl saklanır,
giriş yapmış kullanıcının hesabına da yazılır (`crm_account.preferred_language`): başka bir cihazdan girişte de o dil
açılır. Dil seçmemiş kullanıcı girişte ülkesinin diliyle karşılanır (`jurisdiction.default_language`): Türkiye Türkçe,
Meksika İspanyolca, Brezilya Portekizce, Romanya Rumence, Kazakistan Kazakça, Suudi Arabistan Arapça.

- **Nasıl çalışır:** şablonlar Türkçe yazılır. Sayfa üretildikten sonra metinler `app/i18n/<dil>.json`
  kataloğundan çevrilir; anahtar Türkçe metnin kendisidir. Katalogda olmayan metin Türkçe kalır, sayfa bozulmaz.
  Kullanıcı verisi (kampanya, topluluk, şirket adları; form değerleri) çevrilmez.
- **Değişken içeren metinler:** `"Merhaba, {}": "Hello, {}"` gibi kalıplar; kelime sırası farklı dillerde
  `{1}`, `{2}` kullanılır. "48.200 üye", "Ayrılmamış 300,00 USD", "Yayın bedeli (USD)" gibi sayı ve para birimi
  içeren metinler kendiliğinden tanınır.
- **Arapça (sağdan sola):** `<html dir="rtl">`, Bootstrap'in aynalanmış sürümü (`scripts/make_rtl_css.py`
  projedeki Bootstrap'ten üretir, internet gerekmez), yön bildiren simgeler aynalanır. Tutarlar ve sayılar
  Arapça metnin içinde de soldan sağa okunur (Unicode yön yalıtımı); Latin harfli adlar cümleyi bozmaz.
- **Biçim:** Türkçe, Portekizce ve Rumencede `1.234,56`; İngilizce, İspanyolca (Meksika) ve Arapçada `1,234.56`;
  Kazakçada `1 234,56` (`FORMATS`). Tarihler de dile göre yazılır: Türkçe, Rumence ve Kazakçada `19.12.2026`,
  İspanyolca, Portekizce ve Arapçada `19/12/2026`, İngilizcede `19 Dec 2026`; ay adları dilin kendisinden gelir
  (`Aralık 2026`, `diciembre de 2026`). Şablonlarda `strftime` yerine `|d`, `|dt`, `|dm`, `|my` süzgeçleri kullanılır.
- **Bildirimler:** Telegram ve e-posta bildirimleri, doğrulama kodları ve e-posta konuları alıcının diliyle gider:
  hesapta seçtiği dil, yoksa ülkesinin dili. Tutarlar o dilin sayı biçimiyle yazılır.
- **Yeni metin eklerken:** Türkçe metni şablona yazın, aynı metni `app/i18n/` altındaki altı kataloğa ekleyin;
  `python tests/test_i18n.py` katalogların aynı anahtarlara sahip olduğunu denetler.

---

## 6. Yük, veri ikameti ve yedekleme

### Yük altında dayanıklılık

Uygulama yoğunlukta çökmez, kontrollü yavaşlar (`app/guard.py`):

| Önlem | Ne yapar |
|---|---|
| Eşzamanlı istek sınırı (`MAX_INFLIGHT`, `QUEUE_WAIT`) | Aynı anda en fazla 48 istek işlenir; fazlası 3 sn sırada bekler, yer açılmazsa **503 + Retry-After** ile "Şu an çok yoğunuz" sayfası döner ve sayfa kendiliğinden yenilenir. Kuyruk sonsuz büyümez, bağlantılar reddedilmez, yük kalkınca sistem hemen normale döner. Yarım kalan işlem olmaz: para hareketleri tek transaction'dır. |
| Veritabanı havuzu (`DB_POOL_MAX`, `DB_POOL_TIMEOUT`) | Havuz doluysa 500 hatası yerine yine 503. Para işlemi yapan kullanıcı da "beklenmeyen hata" değil bu sayfayı görür. |
| Sorgu zaman aşımı (`DB_STATEMENT_TIMEOUT_MS`) | Kaçak bir sorgu bağlantıyı tutup havuzu tüketemez. Bütün defteri okuyan rapor ve mutabakatın sınırı ayrıdır (`heavy`, `app/db.py`): ekranda 60 sn, arka planda 30 dk. |
| Giriş sınırı (`LOGIN_PER_MINUTE`) | IP başına dakikada 30 giriş denemesi, fazlası 429. Hesap başına 15 dakikada 5 hatalı deneme kilidi ayrıca vardır. |
| Çoklu işçi süreci (`--workers` / `WEB_CONCURRENCY`) | Kapasite çekirdek sayısıyla büyür. Bildirim, e-belge, kur ve Telegram işleri PostgreSQL danışma kilidiyle seçilen **tek lider süreçte** çalışır; bildirimler çift gitmez, lider düşerse diğeri devralır. |
| Olay döngüsü | Her istekteki oturum sorgusu iş parçacığı havuzunda çalışır; sunucunun tek olay döngüsünü kilitlemez. |
| Statik dosyalar | Adresler içerik özetiyle sürümlenir (`?v=…`); tarayıcı bir yıl önbellekte tutar, dosya değişince adres de değişir. Sayfa, CSS ve JS gzip ile sıkıştırılır (Bootstrap CSS 227 KB → ~31 KB). |
| Veritabanı gidiş-dönüşü | Denetim/şifreleme anahtarları bağlantı açılırken bir kez yazılır. Kullanıcısız okumalar autocommit çalışır: BEGIN/COMMIT yok, bağlantı yalnız sorgu süresince tutulur. Finans özetindeki mutabakat sayımı 30 sn önbellekte. Defter büyüyüp hesap 1 saniyeyi aşınca finans özeti ve mutabakat sayfası beklemez: son sonucu saatiyle gösterir, arkada yeniler (`app/summary.py`). Hata mesajları önbellekte. |
| Sorgu planı (bölümlü tablolar) | İşlem, defter ve vergi tabloları 37 aylık bölüme ayrılı; PostgreSQL bunlarda her sorguyu yeniden planlarken (~6 ms) sorgunun kendisi ~0,6 ms sürüyordu. Sorgular ilk çalıştırmada hazırlanır ve genel plan (`plan_cache_mode = force_generic_plan`) kullanılır; ay budaması çalışma anında yine yapılır. Yeni bağlantı açılırken bölümlerin meta verisi arka planda yüklenir (ilk sorgu ~50 ms → ~7 ms). Reklamveren, kampanya, topluluk ve sahip sütunlarında indeks var (migration 250). Sayfalar 30–55 ms'den 6–17 ms'ye indi. |
| Dış servis bekleme | "Kurları şimdi güncelle" bütün kaynakları aynı anda çeker; TCMB en çok 12 sn beklenir, süre kalmazsa ECB tamamlayıcısı otomatik çekime bırakılır. |
| Eşzamanlı ödemeler | Yazma işlemleri tabloyu baştan sona taramaz, yalnız indeksle okur (`WRITE_SETTINGS`, `app/db.py`). Tam tarama SERIALIZABLE'da bütün tabloya okuma kilidi koyuyordu: istatistikler güncellendikten sonra aynı anda ödeme yapan 20 kullanıcıdan 7–9'u "tekrar deneyin" hatası alıyordu, şimdi almıyor. Fonksiyonların planı bağlantıda saklandığı için, fonksiyonu o bağlantıda önce bir ekran çağırdıysa bu ayar yetişmiyordu; bütün bağlantılarda planlayıcıya indeksi yeğleten maliyetler verilir (`PLANNER_COSTS`). |
| Para işlemi sırası | Yükleme ve havale onayı, harcama, yayın ve teklif ödemesi ile çekim talebi sıraya girer (`QUEUED`, `app/db.py`). Aynı anda çalışınca aynı belge numarası satırını ve defterin aynı son sayfasını okuyup yazıyor, SERIALIZABLE yalnız birini tamamlatıp ötekileri geri alıyordu. Bir işlem 3–10 ms sürer; sıra beklemek, çakışıp yeniden denemekten kısadır. Dönem kapanışı da sıradadır: bütün defteri okur, o sırada tamamlanan bir ödeme onu geri aldırırdı. Süreç başına ayrı bir bağlantı kullanılır, süreçler arasında sırayı PostgreSQL danışma kilidi korur. Sıra çok uzarsa 503 döner. Dış yaptırım servisi sıraya girmeden sorulur, yavaş servis başkasını bekletmez. |
| Büyük raporlar | Excel dosyası satırlar okundukça yazılır; süre satır sayısıyla doğru orantılıdır ve rapor belleğe toplanmaz. Excel'in sayfa sınırını (1.048.576 satır) aşan rapor yeni sayfada sürer. |
| Sağlık kontrolü `GET /saglik` | Yük dengeleyici ve Docker için; veritabanına ulaşılamıyorsa 503. Docker imajında `HEALTHCHECK` tanımlı. |

Üretimde çalıştırma (çekirdek sayısı kadar işçi):

```bash
uvicorn app.main:app --host 0.0.0.0 --port 8000 --workers 4
```

**HTTPS ve çerezler:** `PUBLIC_URL` `https://` ile başlıyorsa oturum, dil ve bildirim çerezleri `Secure` olarak yazılır;
tarayıcı bunları yalnız HTTPS'te gönderir. `COOKIE_SECURE=1` ya da `0` bu seçimi ezer. `PUBLIC_URL` https iken siteye http
adresinden girerseniz oturum açılmaz: ya https adresini kullanın ya da o kurulumda `COOKIE_SECURE=0` verin.

Toplam veritabanı bağlantısı ≈ işçi sayısı × (`DB_POOL_MAX` + 1), artı 1 para işlemi sırasıdır; PostgreSQL'in `max_connections` değerinin altında
kalmalıdır (Docker Compose'da 200'e çıkarıldı). Daha fazla kapasite için aynı imaj birden çok makinede bir yük
dengeleyicinin arkasında çalıştırılabilir; durum veritabanında tutulduğu için ek ayar gerekmez.

<details>
<summary><b>Yük ve hacim ölçümleri</b></summary>

**Ölçüm** (`tests/load_test.py`, tek bilgisayarda, sanal kullanıcılar 0,05–0,3 sn arayla istek atar):

| Durum | Sonuç |
|---|---|
| Önce, 800 kullanıcı | 44 bağlantı reddedildi, ortalama yanıt 10 sn |
| Sonra, 800 kullanıcı | reddedilen bağlantı 0, 500 hatası 0; fazlası düzgün "yoğunuz" sayfası (503) aldı |
| Sonra, 2 işçi, 100 kullanıcı | 1.128 isteğin hepsi 200, yük sonrası ilk istek normal |
| Sorgu planı ayarından sonra, 2 işçi, 100 kullanıcı (15 sn) | 1.440 istek, saniyede 91 istek, hepsi 200; ortanca 673 ms (önce 78 istek/sn, 814 ms) |
| Sorgu planı ayarından sonra, 2 işçi, 200 kullanıcı (20 sn) | 1.639 istek, saniyede 76 istek, hepsi 200, çökme yok; ortanca 1,8 sn (sınır veritabanı değil, 2 işçi) |

**200 eşzamanlı işlem** (NFR-08; uygulamanın kendi havuzu, 20 bağlantı, PostgreSQL 16). 200 kullanıcı ayrı cüzdanlarda durmadan
işlem yapar; bağlantılar önce ekran sorgularını çalıştırmıştır. "Kaybolan", üç denemeden sonra da "tekrar deneyin" alan işlemdir.
Bütün ölçümlerde defter mutabakatı 0 satırdır.

| Yük | Önce | Sonra (`PLANNER_COSTS`, `QUEUED`, migration 825 ve 830) | Sonra, 1 milyon satırlık defterde |
|---|---|---|---|
| Harcama, yükleme, yayın ödemesi ve çekim karışık | %50–71 kaybolan, saniyede 67–135 işlem | kaybolan yok, saniyede 233 işlem, her türde p95 ≤ 0,95 sn | kaybolan yok, saniyede 177 işlem, her türde p95 ≤ 1,3 sn |
| Yalnız harcama | %2–3 kaybolan, saniyede 667–749 işlem, p95 0,8 sn | kaybolan yok, saniyede 299 işlem, p95 0,7 sn | kaybolan yok, saniyede 225 işlem, p95 1,0 sn |

Yalnız harcama yükünde saniyedeki işlem sayısı düşer, çünkü para işlemleri artık sırayla çalışır; karşılığında hiçbiri geri çevrilmez.

**Hacim** (`tests/test_volume.py`, NFR-08/09): demo veritabanının kopyasına 24 aya yayılmış dengeli sentetik defter
yüklenir; her adımda kritik işlemler (transaction içinde, geri alınarak) 30 kez, raporlar 3 kez ölçülür. Ölçüm PostgreSQL 16'dadır
(`shared_buffers` 1 GB).

| Defter satırı | Bakiye yükleme p95 | Harcama p95 | Çekim talebi p95 | En yavaş rapor ekranı | Tam rapor (arka plan) |
|---|---|---|---|---|---|
| 100 bin | 16 ms | 32 ms | 9 ms | 35 ms | 0,1 sn |
| 1 milyon (10 kat) | 7 ms | 16 ms | 8 ms | 94 ms (Tüm işlemler) | 0,6 sn (Tüm işlemler) |
| 50 milyon (ölçülmedi, doğrusal tahmin) | — | — | — | ≈ 5 sn (hedef 30 sn) | ≈ 30 sn, sayfayı tutmaz |

Kritik işlemler hacimle büyümez: hesap ve tarih indeksleri ile aylık bölümler yalnız ilgili satırlara bakar. Ölçüm
üç şeyi düzeltti: yevmiye kaydını kaynak işlemden bulan aramalar (ters kayıt, şüpheli işlem kontrolü) tüm yevmiyeyi
tarıyordu, çekim talebi 250 bin → 1 milyon satırda 4,2 kat yavaşlıyordu; migration 495'teki indeksle sabitlendi. "Tüm
işlemler" raporu ekranda sınırsız satır basıyordu; artık en yeni 500 satır görünür, tamamı "Hazırla ve bildir" ile
arka planda xlsx olarak üretilir. Bu dosyanın yazılması satır sayısının karesiyle uzuyordu (8 bin satır 30 sn, 250 bin satır
280 saniyede bitmemişti); artık doğrusaldır (1,2 sn ve 23 sn). 50 milyon satırın kendisi ~35 GB disk ister: `python tests/test_volume.py --steps
1000000,10000000,50000000`.

Yukarıdaki tablo yerel ölçümdür. CI aynı testi çok daha küçük hacimde (`--steps 20000,200000 --repeat 10`) koşar;
orada 50 milyona izdüşüm **kontrol edilmez, yalnız bilgi olarak yazılır**. Sebebi: 200 bin satırdan 50 milyona çarpan
250'dir ve o hacimde sabit sorgu maliyeti baskın olduğu için birkaç milisaniyelik ölçüm sapması izdüşümü saniyelerce
kaydırır (142 ms → 35,5 sn ile hedefi aşar, 120 ms → 30 sn ile geçer). İzdüşüm ancak taban 1 milyon satıra ulaştığında
(`PROJECTABLE`) anlamlıdır ve orada kontrol edilir. NFR-08'in asıl hedefleri (kritik işlem p95 ≤ 3 sn, rapor ekranı
≤ 30 sn) her hacimde kontrol edilir.

Yük yokken sayfalar 6–17 ms'de açılır (sorgu planı ayarından önce 30–55 ms). Bu ölçümlerde veritabanı ve sunucu
aynı dizüstü bilgisayarda çalıştı; 200 kullanıcıda bekleme süresini işçi sayısı belirler. Gerçek kullanıcılar
sayfalar arasında birkaç saniye geçirdiği için 4 işçi aynı anda yaklaşık 1.000–1.500 etkin kullanıcıya yeter.

</details>

### Veri ikameti: bölge düğümü (NFR-06)

Her kayıt bir veri ikamet bölgesi taşır (`residency_region`: hesap, cüzdan, belge, dış sistem kuyruğu). Yerelleştirme
kısıtı olan bölgenin kişisel verisi o bölgenin veritabanında tutulabilir (migration 500):

```bash
python scripts/region_node.py --region KZ                                # Kazakistan: bütün kişisel veri tabloları
python scripts/region_node.py --region SA --tables external_compliance_queue   # Suudi Arabistan: e-belge yükleri
```

Betik bölge veritabanını açar (üretimde `--node-host … --no-create` ile o bölgedeki sunucu verilir), postgres_fdw ile
bağlar ve bölgenin mevcut verisini taşır. Sonra şifreli kişisel sütunlar (ad, vergi no, adres, doğum tarihi, sicil no,
iletişim adresi, KYC belgesi, IBAN, veri sahibi dökümü, e-belge/bildirim yükü; liste `pii_column` tablosunda) yazılırken
tetikleyici değeri düğüme yazar, merkezde `MGNODE|KZ|<uuid>` işareti kalır. Okuyan fonksiyonlar `fn_pii` ile düğümden
getirir; değer değişince ya da satır silinince (anonimleştirme, saklama süresi) düğümdeki eski değer de silinir, geri
alınan işlem düğümde artık bırakmaz. Düğüme ulaşılamazsa işlem MG064 ile durur, veri boş görünmez. Defter ve finans
tabloları kişisel veri taşımaz (takma adlı hesap kimliği, DR-22), merkezde kalır. Merkez yedeği düğümdeki veriyi içermez;
düğüm bölgede ayrıca yedeklenir. `tests/test_region_node.py` uçtan uca dener (25 kontrol).

### Yedekleme ve felaket kurtarma (NFR-12)

| Hedef (öneri, şirketle kesinleşecek) | Değer | Bu depodaki durum |
|---|---|---|
| Erişilebilirlik | %99,9 | Ölçülmedi; üretim kurulumu yok |
| RPO (en çok veri kaybı) | ≤ 5 dakika | WAL arşiviyle: son işlem `archive_timeout` içinde arşive geçer; `tests/test_pitr.py` ölçer (yerelde 10 sn). Yalnız `pg_dump` ile kayıp son yedeğe kadardır |
| RTO (geri dönüş süresi) | ≤ 1 saat | `pg_dump` geri yüklemesi ve zamana dönük kurtarma CI'da her gönderimde denenir; demo verisiyle birkaç saniye (PITR yerelde 10,6 sn) |

```bash
python scripts/backup_db.py                                                    # yedekler/magfi_<tarih>.dump + .json
python scripts/restore_db.py yedekler/magfi_<tarih>.dump --target magfi_deneme # boş veritabanına geri yükler, doğrular
```

Bilgisayarda PostgreSQL araçları yoksa ikisine de `--docker magfi-db-1` ekleyin (kapsayıcının adı: `docker compose ps`).
Araçlar PATH'te değilse `PGBIN` ile klasörlerini verin. Geri yükleme dolu bir veritabanının üzerine yazmaz. Satır
sayılarını yedek anındakiyle karşılaştırır, DR-09 mutabakatını çalıştırır ve süreyi RTO ile karşılaştırır; biri tutmazsa
hata koduyla biter. Canlı yedekte açık outbox ve PSP kalemleri uyarı olarak yazılır, `--strict` ile hata sayılır.

> `MAGFI_DATA_KEY` ve `MAGFI_AUDIT_KEY` yedeğe girmez. Bunlar ayrı ve güvenli bir yerde saklanmazsa geri yüklenen
> şifreli alanlar (IBAN, e-posta, denetim izi) açılamaz.

<details>
<summary><b>WAL arşivi ve zamana dönük kurtarma (PITR)</b></summary>

**RPO ≤ 5 dakika: WAL arşivi ve zamana dönük kurtarma (PITR).** `postgresql.conf`:

```ini
wal_level = replica
archive_mode = on
archive_timeout = 60          # az işlem olsa da WAL parçası en geç dakikada bir arşive gider
archive_command = 'python scripts/wal_archive.py push "%p" "/arsiv/%f"'   # /arsiv ayrı bir makine ya da depolama alanı olmalı
```

`scripts/wal_archive.py` Windows, Linux ve macOS'ta aynı çalışır: önce geçici dosyaya yazar, diske zorlar, sonra adını
değiştirir; aynı adla farklı içerik gelirse reddeder. Buna haftalık `pg_basebackup` ve günlük `backup_db.py` eklenir.
Kurtarmada temel yedek açılır, `recovery.signal` konur ve WAL istenen ana kadar oynatılır:

```ini
restore_command = 'python scripts/wal_archive.py pull "/arsiv/%f" "%p"'
recovery_target_time = '2026-12-22 14:05:00+03'   # ör. yanlışlıkla silmeden hemen önce
recovery_target_action = 'promote'
```

`tests/test_pitr.py` bunu uçtan uca dener: geçici bir kümede (initdb, ayrı port) demo yedeğini yükler, temel yedek alır,
işlem yapar, hedef andan sonra "yanlışlıkla" kayıt siler, kümeyi silip temel yedek + WAL arşivinden hedef ana döner.
Korunacak işlemler gelir, hatalı silme gelmez, DR-09 defter mutabakatı 0 satırdır; RPO ve RTO ölçülür. CI'da Windows
uçtan uca işinde çalışır (Linux işinde PostgreSQL kapsayıcıda olduğu için initdb yoktur). Erişilebilirlik (%99,9) ancak
üretimde, yedekli sunucu ve izleme ile ölçülebilir; bu depoda ölçülmedi.

</details>

## 7. Proje yapısı

```
app/
  main.py            giriş, kayıt, profil, Telegram ile giriş, reklam takip bağlantısı (/r/<kod>)
  routes/            advertiser.py · owner.py · finance.py · banking.py · admin.py
  access.py          rol → sayfa tablosu (menü ve erişim izni buradan)
  services/          edoc/ (ülke e-belge ve beyan eklentileri) · efatura.py (UBL-TR XML + ubl_tr_*.xsd doğrulaması) · transfer.py (TCMB XML, PSP ekstresi, xlsx)
                     fx_auto.py (TCMB + ECB kurları ve Frankfurter API piyasa kurunun otomatik çekilmesi) · fx_central.py (BCB, BNR, NBK)
                     bank.py (çekimin bankaya iletilmesi) · bank_files.py (pain.001, ekstre eşleştirme)
                     sanctions.py (tarama) · sanctions_lists.py (BM, OFAC, AB listelerinin indirilmesi)
  notify.py          bildirim + e-belge outbox çalışanı (+ otomatik kur)
  telegram_bot.py    bot: hesap bağlama, /bakiye, Telegram ile giriş, topluluk sahipliği doğrulama,
                     teklif Kabul/Reddet düğmeleri, takip bağlantılı gönderiden yayın doğrulama
  db.py              transaction, SERIALIZABLE + 3 kez yeniden deneme, SQLSTATE → Türkçe mesaj, hata günlüğü,
                     bağlantı havuzu (hazırlanan sorgular, genel plan, bölümlü tabloların ısıtılması)
  guard.py           yük koruması: eşzamanlı istek sınırı, giriş sınırı, arka plan işleri için liderlik
  summary.py         bütün defteri okuyan özetler: küçük defterde canlı, büyük defterde saklanan son sonuç
  templates/ static/ Jinja2 şablonları, Bootstrap/HTMX (çevrimdışı), app.js (tema, kutucuklar, "İşleniyor…")
  web.py             şablon yardımcıları, durum etiketleri, aylık grafik verisi
  i18n/              arayüz dili: dil başına bir katalog (en, es, pt, ro, kk, ar; anahtar = Türkçe metin) ve sayfa çevirici
db/
  migrations/        sırayla uygulanan numaralı şema dosyaları (liste aşağıda)
  seed/demo.sql      demo verisi (kurlar hariç; kurlar TCMB'den gelir)
scripts/setup_db.py  migration çalıştırıcı + kısıtlı uygulama kullanıcısı (magfi_web) + demo kurulumu
scripts/backup_db.py · restore_db.py  yedek alma ve geri yükleme (ortak kısım: pg_backup.py) · wal_archive.py  WAL arşivi
scripts/region_node.py  veri ikameti için bölge düğümü kurulumu (NFR-06)
scripts/make_rtl_css.py  Arapça için Bootstrap'in sağdan sola sürümünü üretir (bootstrap.rtl.min.css)
tests/               duman testi, birim testleri, tests/db (VTYS testleri), tests/gereksinim (gereksinim başına bir test), screenshots.py
.github/workflows/   testler.yml: Windows ve Linux üzerinde otomatik testler
docs/ekran/          ekran görüntüleri
docs/izlenebilirlik.md  gereksinim izlenebilirlik tablosu (115 gereksinim)
docs/commit-haritasi.md  gereksinim → dosya, commit ve test eşlemesi
```

<details>
<summary><b>Migration listesi</b></summary>

```
001…099 şema, kısıtlar, tetikleyiciler, görünümler · 110 uygulama fonksiyonları
120 ek para birimleri + ECB · 130 fn_payout_quote (ödeme hesabı tek yerde)
140 reklam teklifleri (vitrin, teklif, kabul, yayın, ödeme)
150 saklı yordamlar (ters kayıt, düzeltme) + para birimine göre yuvarlama
160 veri bölgesi, banka hesabı biçimi ve platform tabloları · 170 Meksika (yalnız veri)
180 WhatsApp kanalları ve kodla sahiplik doğrulaması · 190 ülkenin varsayılan dili
200 DHV oranları ve saklama süreleri (eski demo kurulumlarını düzeltir)
210 ülkeye göre vergi: KDV, ISS/PIS/COFINS, ters yükümlülük, stopaj, dönemsel DHV
220 piyasa kuru (Frankfurter API) ve TCMB kurunun süresi dolunca yedek kur
230 kullanıcının seçtiği arayüz dili (bildirimler bu dille gider)
240 reklam tıklama takibi (/r/<kod>) ve gönderinin bot tarafından doğrulanması
250 işlem tablosunda reklamveren, kampanya, topluluk ve sahip indeksleri
260 FR-10 kısmi ve tam iade (fn_topup_refund)
270 FR-11 ters ibraz: reklamveren borcu, sahip kazancının blokesi (fn_topup_chargeback, fn_chargeback_resolve)
280 FR-35 çekimde KYC eşiği, şifreli kimlik/ikametgah belgesi, uyum incelemesi (fn_kyc_upload, fn_kyc_review)
290 FR-38 kart ülkesi + IP kuralı, otomatik aml_case, STR kuyruğu (fn_card_attempt, fn_aml_case_review)
300 stopaj belgeleri: stopaj satırından belge beklentisi, gecikme ve hazır bildirimleri (fn_wht_mark_overdue)
310 dönem kapanışı: ay sonu hatırlatması ve kapanış bildirimi (fn_period_close_reminders)
320 arka planda hazırlanan rapor ve "rapor hazır" bildirimi (report_export); DR-12 para birimi FK
330 çekimde ödeme para birimi seçimi: kur talepte sabitlenir, ödeme iki para biriminde dengeli (FR-07)
340 vergi, komisyon ve kur raporları materialized view'dan; CONCURRENTLY yenileme (DR-18)
350 hesaba göre süzülen listelerin indeksleri (kampanya, topluluk, fatura, bildirim)
360 kambiyo farkı raporu: FX_CLEARING bakiyelerinin güncel kurla değeri (v_fx_difference)
370 gerçekleşen kur farkı: fx_ledger kaydı ve FX_REVALUATION / FX_GAIN_LOSS satırları (fn_fx_realize, v_fx_result)
380 düzeltme belgesi: ters kayıtta faturaya bağlı credit note, CREDIT_NOTE serisi (fn_credit_note_issue)
390 veri koruma: veri sahibi başvurusu, anonimleştirme, ihlal kaydı, saklama süresi koruması, segment tarihçesi
400 yaptırım taraması: liste sürümü, tarama kaydı, eşleşmede vaka ve çekim bekletme (fn_sanctions_*)
405 bildirim şablonları tabloda (FR-64) · 410 kur makası (FR-19)
415 hakediş bekleme süresi ve itiraz (FR-54) · 418 eşik alarmları (NFR-13)
420 mukimlik belgesi takibi, tarihçesi ve anlaşma oranı (FR-51, FR-30) · 425 indirilecek KDV (FR-58)
430 DAC7 ve AB B2B raporlama verisi (FR-42) · 435 şirketler arası işlemler (FR-62)
440 dönem sonu kur değerlemesi: kapanışta UNREALIZED kayıt, izleyen ayın ilk günü ters kayıt (fn_fx_revalue)
445 şüpheli işlem kuralları (yükleme–çekim döngüsü, çok hesaba çekim) ve yapılı STR yükü (fn_aml_str_payload)
450 dış servisler için devre kesici ve geri çekilme (NFR-10) · 455 tüzel kişilik seçim kuralı (FR-52)
460 hakediş ve alarm bildirimleri (FR-54, NFR-13) · 465 belge yönü ve alıcı adına belge (FR-48)
470 iadenin düzeltme belgesi (FR-10, FR-49) · 475 vergi kaydı eşiği (FR-32)
480 sahtekârlık kuralında yüklemeyi Beklemede tutma, vaka kararıyla onay ya da ret (FR-38)
485 PSP ücret tarifesi ve ücretin ayrı gider kaydı (FR-55)
490 DAC7 satıcı verisi: şifreli adres, doğum tarihi, sicil no, IBAN (FR-42)
495 yevmiye kaydında kaynak işlem indeksi (NFR-08, NFR-09)
500 veri ikameti: bölge düğümü, kişisel verinin postgres_fdw ile bölge veritabanında tutulması (NFR-06)
505 vergi toplamı raporunda satış vergisi / indirilecek KDV / indirilemeyen KDV ayrımı (FR-40, FR-58)
510 mukimlik belgesi ve tarihçesi kişisel veri dökümünde (FR-45, FR-51)
515 tedarikçi vergi no'sunun bölge düğümüne yargı çevresi üzerinden yönlendirilmesi (NFR-06, DR-22)
520 anlaşma (DTT) oranının ekrandan yönetilmesi: yeni sürüm, geçerlilik sonu, denetim izi (FR-30)
525 Türkiye finansal kayıt ve fatura saklama süresi 10 yıl (FR-44, DR-19)
530 Telegram ile giriş anahtarları veritabanında: birden çok işçi süreciyle çalışır (FR-63, NFR-09)
535 Telegram ile girişte onay adımı: Başlat yalnız sorar, girişi Onayla tamamlar (FR-63)
540 kişisel veri düzeltme talebi (FR-61)
545 en uzun saklama süresi, süre sonunda anonimleştirme, dış bildirim yükünde satır anahtarı (FR-44, FR-46)
550 bot anahtarı hata günlüğünde maskelenir (NFR-09)
555 günlük/aylık limit, ülke ve segmente göre kural seçimi, çekim ve iade ücreti (FR-57, FR-10)
560 bankanın geri çevirdiği çekim: Başarısız durumu, ters kayıt, bildirim (FR-09)
565 kısmi düzeltme, ters ibrazda vergi ve fatura düzeltmesi, borcun yeni hakedişten mahsubu (FR-49, FR-11)
570 ülke e-belge biçimleri, yükümlülüğe göre kuyruk, stopaj beyanı ve SAF-T verisi, yükümlülük tanımı (FR-41, FR-33)
575 yuvarlama modu ve düzeyi, yuvarlama hesabı, reklamveren segmentine ve hacme göre komisyon (NFR-02, FR-06)
580 işlemde tarafların ülkesi ve statüsü, vergi tarihi ülkenin gününden, belediye düzeyinde vergi kuralı (FR-21, FR-24, FR-31)
585 süreyle kilitlenen kur teklifi (FR-53)
590 hedef ülkeler, gösterimlerin ülke dağılımı, DHV'de hizmetin yeri (FR-59)
595 Magfi'nin üstlendiği stopajda brüte iblağ (FR-27)
600 Reklamveren faturası: ISS'li matrah, gömülü PIS/COFINS, müşterinin kestiği stopaj (FR-22, FR-27)
605 aynı alış belgesi ikinci kez kaydedilemez (FR-58)
610 kur kaynağı ülke, amaç, öncelik ve yaş sınırına göre atamadan seçilir; çapraz kurun ara para birimi ve iki bacağı (FR-15, FR-16, FR-17)
615 vergi rejimi, vergi doğum tarihi (ödeme, ifa, fatura), tüzel kişilik bazında dönemsel vergi, kurumlar vergisi (FR-22, FR-24, FR-25, DR-05)
620 KDV numarası doğrulama kuyruğu; numara sonradan doğrulanınca KDV düzeltmesi ve yeni fatura; bütçe eksiği uyarısı (FR-29, FR-49, S3)
625 canlı kullanım: şirket hesapları, havale onayı, banka ödeme emirleri, resmî yaptırım listeleri, e-belgede elle sonuç (FR-01, FR-09, FR-10, FR-36, FR-41)
630 para birimi ekleme ve kapatma, dönem açma, ileri ay bölümleri, zorunlu değişiklik gerekçesi (FR-01, FR-14, FR-47, NFR-05, DR-17)
635 verginin beyan para birimindeki tutarı, defterin yerel karşılığı, dünya geneli hasılat eşiği (FR-25, FR-26, DR-10, DR-11)
640 eşik üstü çekim reddedilmez, belge onayını bekler (FR-35)
645 önemli olaylarda Telegram'a ek olarak e-posta (FR-64)
650 müşteri risk puanı ve uyum rolünün yetkileri (FR-34, NFR-07)
655 sapan kurun incelenmesi, yayın ödemesinde kilitli kur teklifi (FR-53)
660 sürümlü aydınlatma metni (FR-61)
665 mukimlik ve stopaj belgelerinin dosyası, mukimlik belgesinin onayı (DR-27, FR-30, FR-51)
670 topluluk sahibinin faturası, borç silme, bütün hareketlerle ekstre mutabakatı ve farkın kapatılması (FR-48, FR-55, FR-56, DR-28)
675 STR ve DAC7 dosya biçimleri, kritik işlem süresi ve p95 alarmı (FR-60, FR-42, NFR-13)
680 uygulamanın kalan tablo yazmaları fonksiyonlara taşındı (NFR-04, v3.0 §3.2)
685 son rapordaki (v2.1) değerler: SA saklama 6 yıl, RO mali tablo 10 yıl, KZ stopajı %20, SA reklam stopajı %5, TR'de dar mükellef kuruma %15 (FR-22, FR-27, FR-44)
690 vergi kaydı: KZ ve SA'da ilk B2C ödemesi, kayda bağlı KDV, uyarı oranı, kuralın başlangıcı, uyum ekibine yükseltme (FR-32, S4)
695 ülke bazında KYC eşiği, vergi numarası doğrulamasının ve stopaj belgesinin süresi (FR-29, FR-35, FR-50)
700 rapordaki örnek değerler varsayılan: KYC eşiği 1.000 USD (S6), 10 dakikada 3'ten fazla ülke kartı (S17); ödeme türüne göre stopaj, SA sermaye varlığı 15 yıl (FR-27, FR-44)
705 resmî kaynaklarla karşılaştırılan ülke verileri: KZ veri başvurusu 3 gün, RO reklamveren faturasında %21 KDV 01.08.2025'ten (FR-22, FR-61)
710 açık teklif varken doğrudan ödeme engeli, KYC eşiği hesabın bütün cüzdanlarına, kapalı dönemdeki kayda satır eklenemez (FR-05, FR-35, FR-47)
715 topluluğun para birimi seçimi, her işlemin beyan para birimindeki tutarı, yevmiye kaydının kaynağı (FR-03, FR-26, NFR-01, DR-11)
720 en az yetki: uygulama rolü tablolara yazamaz, yalnız çağırdığı fonksiyonları çalıştırır (FR-08, NFR-04, NFR-07)
725 işlem sonunda çalışan tetikleyiciler sahibinin yetkisiyle çalışır (PostgreSQL 16 ve 17 için gerekli; NFR-07)
730 kur araması hızlandırıldı, seçilen kur değişmedi (FR-16, NFR-08)
735 beyan tutarı, alış kuru yayımlanmayan para çiftlerinde de yazılır (USD → RON, KZT, BRL, MXN; FR-26)
800 Magfi'nin düzenlediği belgenin iptali: numara kalır, yerine yenisi düzenlenir (FR-43, DR-25)
805 ISO 3166-1 ülke tablosu; bütün ülke sütunları ona bağlı (DR-01)
810 tanımsız durum değişikliği yönetici bağlantısında da reddedilir, her değişiklik tarihçeye yazılır (FR-08, DR-20)
815 KYC eşiğinde çekim toplamı doğrudan kuru olmayan para birimlerinde de ölçülür (FR-35, S6)
825 yüklemenin işlemi indeksten bulunur, yevmiye denetimi bölüm bölüm toplanır (NFR-08, NFR-09)
830 her para işleminde çağrılan 13 küçük fonksiyonun planı saklanır, sonuçları değişmez (NFR-08)
835 verilen andaki kur dizinden bulunur, dönem sonu değerlemesi defteri bir kez okur (FR-20, FR-47, NFR-08)
```

</details>

## 8. Gereksinimlerin karşılığı

115 gereksinimin (62 FR, 13 NFR, 30 DR ve v3.0'ın 10 gereksinimi) tamamı için durum, yer ve doğrulayan test
[`docs/izlenebilirlik.md`](docs/izlenebilirlik.md) dosyasındadır. Bir gereksinimin kodunun ve testinin hangi commit ile geldiği
[`docs/commit-haritasi.md`](docs/commit-haritasi.md) dosyasındadır. Aşağıdaki tablo ekrandan izlenebilen başlıca karşılıkları özetler.

Durum: **115 gereksinimin 115'i Karşılanıyor.** Prototipin sınırları bölüm 9'dadır.

<details>
<summary><b>Başlıca karşılıklar tablosu</b></summary>

| Gereksinim | Nerede |
|---|---|
| NFR-07 kullanıcı girişi (şifre, bcrypt) + 5 hatalı denemede 15 dk kilit | `fn_login`, Giriş ekranı |
| FR-63 Telegram ile giriş / hesap bağlama | Profil → Telegram'ı bağla, Giriş → Telegram ile giriş, bot (Onayla / Reddet) |
| NFR-12 yedekleme ve geri yükleme denemesi; WAL arşivi ve zamana dönük kurtarma, RPO ve RTO ölçümü (erişilebilirlik üretimde ölçülür) | `scripts/backup_db.py`, `scripts/restore_db.py`, `scripts/wal_archive.py`, `tests/test_backup_restore.py`, `tests/test_pitr.py`, CI |
| FR-64 bildirimler (Telegram, bağlı değilse e-posta; önemli olaylarda ikisi birden); şablon kodları tabloda, yeni şablon tek satırla eklenir | `fn_notify`, `notify.py`, `notification_template`, Bildirimler, `tests/db/99_8_0_notification_templates.sql` |
| FR-65 / FR-37 çekimde tek kullanımlık kod; yeni banka hesabına kodsuz çekim veritabanında reddedilir | Para çek → doğrulama, `fn_withdrawal_complete` → MG015, `tests/db/10_tests.sql` S30 |
| FR-01, FR-08 yükleme, durum makinesi; canlıda havale kodu, finans onayı ve ekstreyle eşleştirme. Yükleme ve çekimin durumu yönetici bağlantısıyla da kural dışı değiştirilemez (DR-20) | Bakiye yükle, Finans → Banka, `fn_topup_*`, `fn_state_guard`, `tests/live_test.py`, `tests/gereksinim/test_fr_08.py`, `tests/gereksinim/test_dr_20.py` |
| FR-09, FR-10 çekim ve iade ödeme emirleri, toplu ödeme dosyası | Finans → Banka, `bank_order`, `app/services/bank_files.py`, `tests/db/99_9_live_operations.sql` |
| FR-57 yükleme, çekim ve iade için asgari/azami tutar, günlük/aylık limit (MG068) ve ücret: ülke, segment, para birimi ve geçerlilik tarihine göre; işlem kural sürümünü ve ücreti taşır | Finans → Kurallar → Limit, `fn_limit_rule`, `fn_limit_apply`, `tests/db/99_9_limit_fee_rules.sql` |
| FR-10 kısmi ve tam iade (hizmet bedeli düşülür), FR-08 iade durumları | Bakiye yükle → Ödemelerim, `fn_topup_refund`, `tests/db/50_refunds.sql` |
| FR-64 "rapor hazır" bildirimi: rapor arka planda hazırlanır, saklanır, hazır olunca bildirilir | Finans → Raporlar → *Hazırla ve bildir*, `report_export` |
| FR-64 "dönem kapanışı" bildirimi: ay sonuna üç gün kala finansa hatırlatma, kapatılınca finans ve yönetime bilgi | Finans → Dönemler (son kapanış günü), `fn_period_close_reminders`, `fn_period_closed_notice`, `tests/db/95_period_close.sql` |
| FR-64 "eksik stopaj belgesi" bildirimi; sahip panelinde stopaj belgeleri | Topluluk → Stopaj belgeleri, Finans → Stopaj belgeleri, `fn_wht_mark_overdue` (bildirim işçisi saatte bir), `tests/db/90_withholding.sql` |
| FR-38 aynı IP'den 10 dakikada 3'ten fazla farklı ülke kartıyla yükleme denemesi (S17) → otomatik fraud vakası ve yönetici bildirimi; ilgili yükleme Beklemede tutulur, vaka kapanınca bakiyeye geçer, STR'ye bildirilince reddedilir | Yönetim → Şüpheli işlemler, `fn_card_attempt`, `fraud_rule`, `tests/db/80_fraud.sql`, `tests/db/99_9_fraud_topup_hold.sql` |
| FR-36 yaptırım taraması: kayıt ve çekim anında BM, OFAC ve AB listelerinde tarama; eşleşmede uyum vakası, bekleyen çekimler Onay Bekliyor, vaka açıkken çekim işlenemez (MG046); liste sürümü değişince yeniden tarama işi | `app/services/sanctions.py`, Yönetim → Şüpheli işlemler, `fn_sanctions_record`, `tests/db/99_4_sanctions.sql`, `tests/test_sanctions.py` |
| FR-34 / DR-14 segment değişikliği `fn_account_set_segment` ile ve `segment_history`'ye tarihçeli yazılır | `tests/db/99_3_data_subject_requests.sql` 390-f |
| FR-35 son 30 günde eşiği aşan çekimde kimlik ve ikametgah belgesi zorunlu, hesabın bütün cüzdanlarındaki çekimler toplanır; FR-34 KYC durum tarihçesi | Topluluk → Kimlik doğrulama, Yönetim → Kimlik onayı, ülkeye özel eşik Yönetim → Kimlik onayı'ndan (695), `fn_kyc_required`, `tests/db/70_kyc.sql`, `tests/gereksinim/test_fr_35.py` |
| FR-11 ters ibraz: önce reklamverenin bakiyesi, yetmezse borç; o paradan kazanan sahibin payı bloke, bakiyesi yetmezse borç; kaybedilince harcamanın vergi satırı ve faturası da düzeltilir, sahibin borcu sonraki hakedişten mahsup edilir; FR-55 itiraz sonucu | Finans → Ters ibraz, `fn_topup_chargeback`, `fn_chargeback_resolve`, `fn_wallet_debt_offset`, `tests/db/60_chargebacks.sql`, 565-d, f |
| FR-04, FR-05, FR-13 kampanya, emanet, idempotency | Kampanyalar, `fn_campaign_fund`, `fn_wallet_spend` |
| DR-18 raporlar materialized view'dan okunur, canlı tablolar kilitlenmez (saatte bir ve elle CONCURRENTLY yenileme) | Finans → Raporlar (son yenileme zamanı, *Yenile*), `fn_refresh_report_views`, `tests/db/97_report_matviews.sql` |
| FR-07 kazancı seçilen tek para biriminde çekme (kur, onaylanan teklifte kilitlenir; FX_CLEARING üzerinden dengeli kayıt) | Topluluk → Çekim → *Ödeme para birimi*, `fn_withdrawal_apply_quote`, `tests/db/96_withdrawal_currency.sql`, `tests/db/99_9_fx_quote.sql` |
| FR-18 / DR-13 gerçekleşen kur farkı: çapraz kurlu yayın ödemesi ve çekimde, paranın cüzdana girdiği kurla dönüşüm kuru arasındaki fark fonksiyonel para biriminde ayrı muhasebe kalemi olarak (FX_REVALUATION / FX_GAIN_LOSS) aynı yevmiye kaydına ve `fx_ledger`'a yazılır; ters kayıtta eksiyle geri alınır | Finans → Raporlar → *Kambiyo sonucu*, `fn_fx_realize`, `v_fx_result`, `tests/db/99_1_realized_fx.sql` |
| FR-19 kur makası: referans kurun üzerine ülke ve/veya segment bazında geçerlilik tarihli makas (en özel kural seçilir, çakışan aralık reddedilir); yayın ödemesinde ve çekimde topluluk sahibi makaslı kurla alır, fark `FX_SPREAD_INCOME` hesabına ve `fx_ledger`'a SPREAD satırı olarak gerçekleşen kur farkından ayrı yazılır; önizlemede ve çekim listesinde görünür | Finans → Kurallar → *Kur makası*, Finans → Raporlar → *Kambiyo sonucu* (makas geliri sütunu), `fn_fx_spread`, `fn_fx_spread_rule_set`, `tests/db/99_5_fx_spread.sql` |
| FR-54 hakediş bekleme süresi: yargı alanı ve/veya segment bazında geçerlilik tarihli süre (en özel kural); süre içinde yayın ödemesi topluluk sahibinin bloke bakiyesinde bekler ve çekilemez, saatlik iş süresi dolanı kullanılabilir bakiyeye geçirir; süre içinde kısmi ya da tam itiraz gerekçesiyle, yeni ters yönlü kayıtla kampanya emanetine döner (farklı para biriminde ödemedeki dönüşümle orantılı) | Finans → Kurallar → *Hakediş bekleme süresi*, Finans → Ters ibraz → *Bekleyen hakedişler*, Topluluk paneli → *Bekleyen hakedişler*, `fn_payout_dispute`, `fn_payout_release_due`, `tests/db/99_5_payout_hold.sql` |
| NFR-13 eşik alarmları: outbox birikimi, bildirim gecikmesi, sistem hatası sayısı, son kur çekiminin yaşı ve mutabakat sapması beş dakikada bir ölçülür; eşik (veri, denetim izli) aşılınca alarm açılır ve hata günlüğüne *Alarm* olarak yazılır, değer düşünce kapanır; hata günlüğü denetim izinden ayrıdır ve yazılırken IBAN, kart, e-posta, telefon, kimlik numarası maskelenir | Yönetim → Hata günlüğü → *Eşik alarmları*, `app/services/alarms.py`, `fn_alarm_check`, `fn_metric_value`, `fn_mask_sensitive`, `tests/db/99_5_threshold_alarms.sql` |
| FR-20 dönem sonu kur değerlemesi: dönem kapatılırken yabancı para cüzdan, emanet ve nakit bakiyeleri kapanış kuruyla değerlenir; kâr ve zarar ayrı satırlarda deftere ve `fx_ledger`'a yazılır, izleyen dönemin ilk günü ters kayıt; dönem bir kez değerlenir | Finans → Dönemler, `fn_fx_revalue`, `v_fx_revaluation`, `tests/db/99_8_1_fx_revaluation.sql`, `tests/gereksinim/test_fr_20.py` |
| DR-13 / FR-20 gerçekleşmemiş kambiyo farkı (açık FX_CLEARING pozisyonunun güncel kurla değeri; yalnız rapor, deftere yazılmaz) | Finans → Raporlar → *Kambiyo farkı*, `v_fx_difference`, `tests/db/98_fx_difference.sql` |
| FR-06, FR-15–17, FR-22, FR-28 komisyon, kur, KDV | Yayını onayla, `fn_payout_quote` (önizleme ve ödeme aynı hesap), `fn_campaign_payout`, `fn_fx_rate` |
| FR-60 şüpheli işlem kuralları: 72 saatte yüklenen paranın çekilmesi (doğrudan ya da tek sahip üzerinden, eşik 0,80), 24 saatte 3 farklı banka hesabına çekim → vaka ve uyum ekibine bildirim; STR yükü yapılı ve şifreli | Yönetim → Şüpheli işlemler, `fraud_rule`, `fn_aml_check_withdrawal`, `fn_aml_str_payload`, `tests/db/99_8_2_aml_rules_str.sql` |
| FR-43, FR-67 boşluksuz fatura, hatalı belgenin iptali ve yerine yenisi (iptal edilen belge beyanda, DAC7'de ve vergi raporlarında sayılmaz; alıcı da yenisinin numarasını görür), e-Fatura XML | Faturalar, Finans → e-Belge, `fn_invoice_cancel`, `tests/gereksinim/test_fr_43.py`, `tests/smoke_test.py` |
| FR-41, S8, S13 beyana hazır veri ve outbox: TR e-Fatura/e-Arşiv ve stopaj beyanı, BR NFS-e, RO e-Factura ve SAF-T, KZ ESF, SA FATOORA. Fatura ve düzeltme belgesi, yükümlülük olan ülkenin kuyruğuna ödemeyle aynı işlemde yazılır; yükümlülük yoksa veri yalnız indirilir. Her biçim ayrı eklentidir; eklentisi olmayan biçim kuyrukta bekler | Finans → e-Belge, `app/services/edoc/`, `edocument_format`, `fn_edocument_data`, `fn_declaration_enqueue`, `tests/test_edoc.py`, 570-a…f |
| FR-33 tüzel kişiliğin ülkedeki yükümlülükleri (vergi acentesi, stopaj, yerel temsilci, e-belge, gecikme bedeli), geçerlilik tarihli | Finans → Kurallar → Yükümlülükler, `fn_obligation_set`, 570-a |
| FR-49 / DR-25 düzeltme belgesi: yayın ödemesi ters çevrilince faturaya ve ters kayda bağlı credit note, `fn_next_document_number` ile boşluksuz numara; ödemenin bir kısmı da düzeltilir (S20: 10.000'in 2.000'i), vergi oranı kadar ters satırla düzelir, özgün belge değişmez | Finans → Yevmiye → *Kısmi düzeltme*, Topluluk → Faturalar (Düzeltme belgesi), `fn_payout_correct`, `fn_credit_note_issue`, `tests/db/99_2_credit_note.sql`, `tests/db/99_9_partial_corrections.sql` |
| FR-66 TCMB XML, PSP ekstresi xlsx/csv | Kurlar, Mutabakat |
| Kurların otomatik güncellenmesi (bütün kaynaklar açılışta ve 15 dakikada bir; TCMB bülteni iş günleri 15:30'da yayımlanır; süre dolmadan uyarı) | `services/fx_auto.py`, `services/fx_central.py`, Finans özeti, Kurlar |
| FR-17 yedek kur: TCMB kurunun süresi dolarsa Frankfurter API (ücretsiz, anahtarsız) | Kurlar, `fn_fx_rate`, `services/fx_auto.py`, `tests/db/40_fx_fallback.sql` |
| TCMB'nin yayımlamadığı para birimleri (ör. BRL): ECB referans kuru × TCMB EUR/TRY | `services/fx_auto.py`, migration 120 |
| FR-39/40 raporlar + xlsx | Raporlar |
| FR-42 DAC7: yıl bazında kapsam kararı (gerekçeli, denetim izinde); AB'de yerleşik topluluk sahiplerinin çeyrek bazında kazancı ve işlem sayısı (ad ve vergi no şifreli alandan), 30 işlem / 2.000 EUR alt sınırı; gönderim kuyruğuna `DAC7` (şifreli yük, satıcı yoksa boş beyan, yıl başına bir kez, MG054); AB B2B ters yükümlülük raporu (S3) | Finans → Raporlar → *DAC7 satıcı verisi* (yıl seçimi, *Kapsamı aç*, *DAC7'ye gönder*), *AB B2B ters yükümlülük*; `fn_dac7_sellers`, `fn_dac7_enqueue`, `v_eu_b2b_reverse_charge`, `tests/db/99_7_1_dac7_eu_b2b.sql` |
| FR-62 şirketler arası işlemler: geçerlilik tarihli, sürümlü transfer fiyatlandırma kuralı (OECD yöntemi, oran, belge); işlem o tarihteki sürümle hesaplanır ve iki tüzel kişilikte de dengeli yevmiyeye yazılır; kural değişince eski işlemler eski sürümde kalır, kural değiştirilemez (MG005), kural yoksa MG055 (S22) | Finans → Raporlar → *Şirketler arası işlemler*, *Transfer fiyatlandırma kuralları*; `fn_tp_rule_add`, `fn_intercompany_post`, `v_intercompany`, `tests/db/99_7_2_intercompany.sql` |
| NFR-04 / DR-07 ters kayıt: özgün kayda dokunulmaz, yevmiye, defter, vergi, kur defteri ve denetim izi yalnız eklenir (MG005) | Yevmiye, `CALL sp_reverse_journal_entry`, `fn_append_only`, `tests/db/10_tests.sql` S10, 150-REV |
| FR-12, FR-55 çift onaylı manuel düzeltme | Yevmiye, `CALL sp_create_manual_adjustment` |
| FR-55 PSP kart işlem ve ters ibraz ücreti ayrı gider kalemi: tarife finansça tanımlanır, ücret olayla aynı işlemde PSP ücret gideri / PSP takas kaydıyla yazılır; reklamverene yansımaz | Finans → Kurallar (PSP ücretleri), Ters ibraz (PSP ücret gideri), `fn_psp_fee_post`, `tests/db/99_9_psp_fees.sql` |
| FR-44 / DR-19 yasal saklama süreleri (ülke × kayıt türü, örnek değerler) | `retention_policy`, migration 390 (önceden `db/seed/demo.sql`), 170, 525 (TR finansal kayıt ve fatura 10 yıl: TTK m. 82, VUK m. 253'ün 5 yılından uzun), 685 (SA 6 yıl, RO mali tablo 10 yıl); kayıt birden fazla yargı alanına bağlıysa en uzun süre: `fn_account_retention_until`, 545-b |
| FR-45 saklama süresi dolmamış hesap ve KYC belgesi silinemez (MG042) | `fn_retention_until`, `fn_account_retention_until`, `fn_retention_guard`, 390-e |
| FR-61 veri sahibi başvurusu (erişim, düzeltme, silme, taşınabilirlik): süre ve yasal dayanak ülkeden, gerekçeli yönetici kararı, şifreli JSON döküm; kişisel veri ihlali kaydı ve ülkenin bildirim süresi (KVKK/GDPR 72 s, KZ 24 s) | Profil → Kişisel verilerim, Yönetim → Veri koruma, `fn_dsr_*`, `fn_breach_*`, `v_dsr_queue`, `v_breach_status`, 390-a, b, g, 540-a, b |
| FR-46 onaylı silme başvurusunda anonimleştirme: ad, vergi no, iletişim, giriş ve oturumlar geri döndürülemez kapatılır, `anonymized_at` dolar; bakiye veya açık çekim varsa reddedilir (MG043) | `fn_dsr_anonymize`, 390-c, d |
| FR-46 / S16(b) saklama süresi dolunca başvuru beklemeden: hesap anonimleşir; KYC belgesi, banka hesabı, IP ve vaka ayrıntısı kapatılır, dış bildirim yükünün anahtarı silinir; her işlem denetim izinde | `fn_retention_expire` (saatlik iş, `app/services/reminders.py`), `outbox_payload_key`, 545-c…f |
| FR-23, FR-24 S1 DHV oranı işlem tarihine göre (%7,5 → %5 → %2,5) | Vergi ve komisyon, `tax_rule`, `tests/db/15_regions_platforms.sql` |
| FR-21, FR-22, FR-27, FR-28, FR-33, S2–S5 ülkeye göre vergi, ters yükümlülük, stopaj ve brüte iblağ | Vergi ve komisyon, `fn_applicable_taxes`, `fn_payout_quote`, `fn_sale_quote`, `tests/db/30_country_taxes.sql`, `tests/db/99_9_advertiser_invoice.sql` |
| FR-32 vergi kaydı eşiği: eşiğe (ya da tanımlı oranına) ulaşılınca veya ilk B2C ödemesinde son tarihli uyarı; tarih geçerse uyum ekibine yükseltilir; kayıtla devreye giren kural kayıt ya da tetikleyici tarihinden uygulanır, geçmişe dönük fark düzeltme vergi satırıyla yazılır | Finans → Kurallar (Ülkeye göre vergi), `fn_registration_record`, `tests/db/99_9_registration_threshold.sql` |
| FR-29, S3 KDV numarası doğrulaması (AB VIES): servis yanıt vermezse standart KDV kesilir, numara kuyrukta yeniden sorulur; doğrulanınca kesilen KDV geri verilir, düzeltme belgesi ve ters yükümlülüklü yeni fatura kesilir | Profil (AB'deki kurumsal hesap), `services/vies.py`, `fn_tax_id_record`, `fn_reverse_charge_correct`, `tests/db/99_9_vat_id_recheck.sql` |
| FR-15, FR-16 kur kaynağı ataması (ülke, amaç, öncelik, azami yaş) ve çapraz kurun bacakları | Kurlar → Kur kaynağı atamaları, `fn_fx_source_set`, `fn_fx_pick`, `tests/db/99_9_fx_sources.sql` |
| FR-30, FR-51 mukimlik belgesi: geçerli belge ve anlaşma oranı varsa stopaj anlaşma oranından, süresi dolunca iç mevzuat oranından; bitişe 30 gün kala uyarı; değişiklik tarihçesi; belge kişisel veri dökümünde | Topluluk → Mukimlik belgesi, Finans → Vergi ve komisyon (anlaşma oranı), `fn_residency_save`, `fn_dtt_apply`, `fn_dtt_rate_set`, `tests/db/99_6_1_residency_dtt.sql`, `tests/db/99_6_4_dtt_rate_admin.sql`, `tests/db/99_6_5_residency_export.sql` |
| FR-58 indirilecek KDV: alınan hizmette ödenen ya da sorumlu sıfatıyla beyan edilen KDV ayrı girdi vergi satırı; indirilebilirlik, gerekçe, alış belgesi, şifreli tedarikçi vergi no; raporda satış vergisinden ayrı | Finans → Alış KDV'si, `fn_input_vat_record`, `v_input_vat`, `tests/db/99_6_2_input_vat.sql`, `tests/db/99_6_3_input_vat_report.sql`, `tests/db/99_6_6_input_vat_duplicate.sql` |
| FR-25 dönemsel vergiler, faturayı kesen tüzel kişilik bazında: DHV (aylık hasılat, 20 milyon TL eşiği) ve kurumlar vergisi (yılbaşından biriken kazanç) | Raporlar → Dönemsel vergiler, `v_periodic_tax`, `v_entity_profit`, `tests/db/99_9_tax_rule_scope.sql` |
| FR-31 / S8 yeni ülke kod değişmeden, yalnız veriyle eklenir | migration 170, `tests/db/15_regions_platforms.sql` |
| WhatsApp kanalı: kod + yönetici onayıyla sahiplik doğrulama | Yönetim → Topluluk doğrulama, `fn_community_add`, `fn_community_review` |
| Ülkeye göre banka hesabı (IBAN, denetim haneli CLABE) | Para çek, `bank_account_format`, `fn_bank_account_ok` |
| NFR-02, DR-23 para birimine göre yuvarlama (JPY 0, USD 2, KWD 3 hane); mod ülke kuralından (varsayılan yarım yukarı), vergi yuvarlamasının düzeyi vergi kuralından (satır / fatura toplamı); kalan kuruş `ROUNDING` hesabına | Finans → Kurallar → Yuvarlama, `fn_round_money`, `fn_payout_quote`, 575-a, d, e |
| FR-06, S12 komisyon kuralı: tarafı (reklamveren ya da topluluk sahibi), segmenti, ülkesi ve işlem hacmi veridir; reklamverenin segmentine tanımlı kural önce gelir | Finans → Kurallar, `fn_commission_rule_set`, 575-b, c |
| DR-17 aylık bölümleme | `tests/db/20_explain_partition.sql` |
| FR-47 / DR-26 dönem kilidi | Dönemler |
| DR-05 çakışmayan kural sürümleri | Vergi ve komisyon |
| DR-08 commit anında denge, DR-09 mutabakat | Mutabakat, Finans özeti |
| NFR-07 kısıtlı DB kullanıcısı ve rol tabanlı sayfa izinleri | `magfi_web` (magfi_app rolü tablolara yazamaz, yalnız kendisine açılan fonksiyonları çalıştırır: `720_least_privilege.sql`), `app/access.py` |
| NFR-05 şifreli denetim izi; kural, oran ve eşik gerekçe yazılmadan değiştirilemez (MG084) | Denetim izi, `fn_reason_guard` |
| NFR-04 uygulama tablolara doğrudan yazmaz, yalnız `fn_*` / `api_*` fonksiyonlarını çağırır | `680_write_functions.sql`, `tests/gereksinim/test_nfr_04.py` |
| FR-01, FR-14 para birimi ekleme ve kapatma; FR-47 dönem açma | Finans → Kurlar, Finans → Dönemler |
| FR-34 müşteri profili: segment, risk puanı ve etkenleri, vergi profili, tarihçe | Yönetim → Müşteriler, `risk_rule` |
| FR-48 topluluk sahibinin kestiği fatura (dosyasıyla) | Topluluk → Faturalar, Finans → e-Belge, `fn_owner_invoice_record` |
| FR-53 sapan kurun kabulü ya da reddi; yayın ödemesinde süreyle kilitli kur | Finans → Kurlar, yayın önizlemesi, `payout_fx_quote` |
| FR-55 mahsup edilemeyen borcun, FR-56 ekstre farkının iki kişinin onayıyla kapatılması | Finans → Ters ibraz, Finans → Mutabakat, `fn_debt_write_off`, `fn_recon_resolve` |
| FR-60 şüpheli işlem bildirimi dosyası (XML) ve sonucu; FR-42 DAC7 dosyası | Yönetim → Şüpheli işlemler, Finans → e-Belge, `app/services/edoc/reporting.py` |
| FR-61 sürümlü aydınlatma metni ve kullanıcının onayı | `/aydinlatma`, Profil |
| NFR-06 / NFR-07 kişisel ve hassas veri şifreleme | pgcrypto: ad, vergi no, iletişim adresi, IBAN, KYC belgesi, Telegram chat id, denetim izi değerleri (`*_enc`) |
| NFR-06 veri ikameti: bölge düğümü | Bölüm 6, `scripts/region_node.py`, migration 500, `tests/test_region_node.py`, `tests/db/99_9_region_nodes.sql` |
| NFR-11 sabit tohumlu sentetik veriyle tekrarlanabilir test | `db/seed/demo.sql`, `tests/db/00_fixture.sql`, duman testi |
| DR-04 kur tablosu: kaynak ve hedef para birimi, oran, sağlayıcı, zaman damgası | `fx_rate` (`base_currency`, `quote_currency`, `rate`, `fx_provider_id`, `valid_from`, `fetched_at`) |
| NFR-14 VTYS hata yönetimi | `db.run`, `error_code`, Hata günlüğü |
| NFR-03 para işlemleri ve dönem kapanışı sırayla çalışır, birbirini geri aldırmaz; sıra sunucu süreçleri arasında da geçerlidir | Bölüm 6, `QUEUED` (`app/db.py`), `tests/gereksinim/test_nfr_03.py`, `tests/gereksinim/test_nfr_08.py` |
| NFR-08 yanıt süresi, NFR-09 ölçeklenebilirlik | Bölüm 6, `tests/test_volume.py`, `tests/load_test.py`, `tests/test_perf.py`, `tests/gereksinim/test_nfr_08.py`, migration 250, 495, 825, 830, 835 |
| DR-01 para birimi ve ülke kodları ISO listelerinden gelir; listede olmayan ülke kodu kartta, e-belge biçiminde ve ülke tanımında reddedilir | `currency`, `iso_country` (migration 805), `tests/gereksinim/test_dr_01.py` |
| Reklam teklifi: vitrin, teklif, kabul / red, yayın, ödeme | Kampanya detayı → Topluluk vitrini, Topluluk → Reklam teklifleri, `fn_offer_*` |
| Reklam tıklama takibi (kişisel veri tutmadan) | `/r/<kod>`, `ad_click`, `fn_ad_click`, kampanyada "N tıklama · M tekil" |
| Yayının bot tarafından doğrulanması, teklife Telegram'dan karar | `telegram_bot.py`, `fn_offer_seen_post`, `fn_offer_decide` |

</details>

## 9. Sınırlar

Prototipin neyi yapmadığını açıkça yazıyoruz; konu başlığına tıklayınca ayrıntı açılır.

<details>
<summary><b>Ödeme, belge ve iade</b></summary>

- **Kartla ödeme yoktur.** Test modundaki kart sayfası taklittir; canlıda kart seçeneği gizlidir. Eklemek için bir ödeme kuruluşuyla
  sözleşme ve API anahtarı gerekir. FR-11 ters ibraz ve FR-38 kart ülkesi kuralı bu yüzden yalnız test modunda denenebilir.
- Banka bağlantısı dosya iledir, API ile değildir: ödeme dosyasını bankaya finans yükler, sonucu finans girer; gelen havale ekstre
  dosyasıyla ya da elle eşleşir. `pain.001` dosyası gerçek bir bankanın sistemine yüklenerek denenmedi; bankanızla küçük bir ödemeyle deneyin.
- Gelen havalenin gönderen adı reklamverenle karşılaştırılmaz ve gönderenin hesabı saklanmaz; iadeyi finans, özgün dekonttaki hesaba gönderir.
- Magfi'nin aracı mı asıl satıcı mı olduğu açık sorudur (AS-6), bu yüzden veriyle seçilir. Kurulumda aracıdır: fatura, komisyon için topluluk
  sahibine kesilir. Finans → Kurallar'da hizmetin yeri "reklamverenin ülkesi" olan bir KDV, ISS, PIS, COFINS ya da stopaj kuralı eklenince o
  ülkenin reklamverenlerine harcamanın tamamı faturalanır, komisyon faturası kesilmez. Raporun S2, S3, S5 ve S27 tutarları bu biçimde birebir
  çıkar (600). Demo verisinde BR, RO ve SA için bu kurallar örnek olarak yüklüdür; demosuz kurulumda ve önceden kurulmuş veritabanında
  yoktur. Oranları ve biçimi mali müşavir belirlemelidir.
- Reklamveren faturası her yayın ödemesinde kesilir. PIS ve COFINS Magfi'nin gideridir, faturaya yazılmaz. Vergi kaydı geriye dönük girilirse
  geçmiş faturaların vergisi müşteriden istenmez, düzeltme satırıyla Magfi'nin gideri olur.
- Gösterimlerin ülke dağılımını topluluğun sahibi (ya da veritabanından finans) girer; platformdan otomatik alınmaz ve doğrulanmaz. Girilmemişse DHV
  için topluluğun ülkesi kullanılır. İşlemden kesilen vergilerde hizmetin yeri topluluğun ya da reklamverenin ülkesidir; gösterim ülkesi yalnız dönemsel vergilerde seçilir.
- e-Fatura XML'i UBL-TR yapısında **temel alanlarla** üretilir ve bu alanları kapsayan yerel XSD ile doğrulanır (resmî GİB şema paketi değildir); GİB'e otomatik gönderim yoktur: canlıda finans dosyayı portala yükleyip aldığı numarayı girer, test modunda kabul referansı `TEST-…` ile başlar. Otomatik gönderim mali mühür ve entegratör hesabı ister.
- Diğer ülkelerin belgeleri de imzalanmaz ve otomatik gönderilmez. NFS-e (DPS ve iptal olayı), SAF-T ve UBL çıktıları geliştirme sırasında resmî XSD
  şemalarıyla doğrulandı; şemalar depoda değildir, testler yapıyı denetler. RO e-Factura'nın CIUS-RO iş kuralları, FATOORA'nın imza ve
  clearance adımı ile IS ESF alan adları resmî bir araçla doğrulanmadı. Stopaj beyanı beyana hazır XML'dir, GİB'in beyanname dosyası değildir;
  SAF-T'de hesap ve vergi kodları ANAF listelerine eşlenmez; NFS-e'de IBS/CBS alanları yazılmaz.
- Yayın ödemesi ters çevrildiğinde defter, bakiye ve vergi satırı düzelir; kesilmiş komisyon faturası için düzeltme belgesi (credit note, MGI serisi) otomatik ve boşluksuz numarayla düzenlenir. Kısmi düzeltmede belge yalnız o kısım içindir ve parçaların toplamı faturayı aşamaz (565). Düzeltme belgesi de ülkenin e-belge kuyruğuna yazılır (570): Türkiye'de özgün faturaya bağlı iade faturası, Brezilya'da iptal olayı ya da yerine geçen NFS-e. Her onaylı yüklemeye bakiye yükleme belgesi (MGB serisi) düzenlenir; bakiye iadesinde (FR-10) bu belgeye bağlı düzeltme belgesi (MGI serisi) her kısmi iade için ayrıca düzenlenir. Bakiye kısmında KDV yoktur (ön ödeme); hizmet bedeli için ayrıca KDV hesaplanmaz. Çekim kayıtları ters çevrilemez, kendi iptal akışını kullanır.
- Hakediş itirazı (FR-54) yalnız topluluk sahibinin payını geri alır: komisyon, komisyon faturası, KDV ve stopaj değişmez
  (gerekirse ayrıca ters kayıt ve düzeltme belgesi gerekir). Geri alınan tutar kampanya emanetine döner; kampanya bitmişse
  reklamverene iadesi emanet kapanış akışına kalır. Hakediş serbest kalınca ve itirazla geri alınınca topluluk sahibine
  tutarla bildirim gider (460, `PAYOUT_RELEASED`, `PAYOUT_DISPUTED`); itirazın gerekçesi bildirimde yazmaz. Demo verisinde
  bekleme süresi tanımlı değildir; Finans → Kurallar'dan eklenir.
- Alıcı adına belge (FR-48): gider pusulası ve alıcı adına fatura kampanya para biriminde, sahibin brüt payı üzerinden
  düzenlenir; stopaj satır açıklamasında yazar, KDV hesaplanmaz. Bu belgeler e-Fatura/e-SMM kuyruğuna gönderilmez ve
  XML'i üretilmez. "Belge yok" kuralında faturayı sahip keser ve dosyasıyla Topluluk → Faturalar'dan yükler (670); faturanın
  içeriği otomatik okunmaz. Demo verisinde kural tanımlı değildir; Finans → Kurallar'dan eklenir.

</details>

<details>
<summary><b>Vergi</b></summary>

- Prototipte tek tüzel kişilik (Magfi Teknoloji A.Ş., TR) vardır. Vergi, topluluğun ülkesine göre seçilir; oranlar gereksinim raporundan (Meksika hariç, raporda yok) alınmış **örnek** değerlerdir ve canlı kullanımdan önce mali müşavirle doğrulanmalıdır.
- Stopajı Magfi yalnız Türkiye ve Suudi Arabistan'da keser (varsayım; *Vergi ve komisyon* sayfasından ülke bazında değiştirilir). Türkiye'de vergi mukimi olan B2B hesap tam mükellef kurum sayılır (%0), yurt dışında mukim olana %15 uygulanır (KVK m. 30); şahıs şirketi ayrımı yoktur. Suudi Arabistan'da oran ödeme türüne göre %5, %15 ya da %20'dir; reklam hizmeti için %5 (S5) uygulanır, hangi sınıfa girdiği mali müşavirle doğrulanmalıdır. Gayrimaddi hak ve yönetim ücreti oranları (700) tanımlıdır ama Magfi böyle ödeme yapmadığı için hiçbir işlemde kullanılmaz.
- Kazakistan ve Suudi Arabistan KDV'si yalnız vergi kaydı girilmişse uygulanır (690). Kayıt süresi raporda yalnız Kazakistan için yazar (bir ay); Suudi Arabistan'da son tarih ilk satış günüdür.
- Mukimlik belgesi (FR-51) dosyasıyla yüklenir ve anlaşma oranı ancak uyum ekibi onaylayınca uygulanır (665); belgenin gerçekliği
  veren kurumdan otomatik sorgulanmaz. Anlaşma oranları
  (TR → RO, KZ, SA %10) **örnek** değerlerdir ve anlaşma metninden doğrulanmalıdır; oran Finans → Vergi ve komisyon
  sayfasından geçerlilik tarihiyle girilir (520, `dtt_rate`), eski sürüm kapanır ve değişiklik denetim izine yazılır.
- İndirilecek KDV (FR-58) Finans → Alış KDV'si sayfasından girilir. Yalnız KDV tutarı deftere yazılır, hizmet
  bedelinin kendisi yazılmaz (gider kaydı ayrıdır); oran (TR %20) örnektir ve **KDV beyannamesi üretilmez**.
  Vergi toplamı raporu satış vergisini, indirilecek KDV'yi ve indirilemeyen KDV'yi ayrı satırlarda gösterir
  (505, `vat_direction`); üçünü tek toplamda birleştiren bir ekran yoktur, netleştirmeyi mali müşavir yapar.
  Tedarikçi vergi numarası şifrelidir ve bölge düğümüne yargı çevresi üzerinden yönlendirilir (515); `tax_line`
  yalnız eklemeye açık olduğu için düğüm bağlanmadan **önce** yazılmış satırların şifreli metni merkezde kalır.
- Dönemsel vergi raporu (DHV, kurumlar vergisi) hesap gösterir, beyan veya defter kaydı oluşturmaz. Kurumlar vergisi defterdeki kazançtan hesaplanan bir tahmindir; istisna, kanunen kabul edilmeyen gider ve geçmiş yıl zararı hesaba katılmaz. DHV'nin dünya geneli eşiği (750 milyon avro) için grup hasılatını finans elle girer; girilmemişse eşik aşılmamış sayılır (635). Meksika CFDI e-faturası ve Meksika stopajı yoktur.
- Stopaj belgesi bu sürümde muhtasar tahakkuk numarasıyla elle işlenir; GİB'den otomatik alınmaz.

</details>

<details>
<summary><b>Kur ve raporlama</b></summary>

- Suudi Arabistan (SAMA) ve Meksika (Banxico) merkez bankalarından kur çekilmez: SAMA'nın programla okunan yayını yoktur, Banxico API
  anahtarı ister. Bu ülkelerde atamadaki sıradaki kaynak kullanılır.
- Gerçekleşen kur farkında taşıma kuru, paranın cüzdana girdiği tarihlerdeki kurların **ağırlıklı ortalamasıdır** (FIFO değil).
  O tarihte kur kaydı yoksa ilk kayıtlı kur alınır. `v_fx_difference` yalnız rapordur ve dönüşümlerin açık
  pozisyonunu gösterir; dönem sonu değerlemesi (FR-20) ondan ayrı hesaplanır, ikisi toplanmamalıdır.
- Kur değerlemesi (FR-20) dönem kapanışında bir kez yapılır: yeniden açılan döneme sonradan eklenen kayıtlar yeniden
  değerlenmez, bitmeden kapatılan dönem değerlenmez. Ters kayıt izleyen döneme yazıldığı için o dönem açık olmalıdır.
  Kapanış kuru olarak dönem sonundan önceki en son alış kuru (en çok 10 gün geriye) kullanılır; yalnız para birimi →
  fonksiyonel para birimi kuru doğrudan varsa çalışır (çapraz kur hesaplanmaz). `Kambiyo sonucu` raporuna girmez.
- DAC7 (FR-42) verisinde ad, vergi numarası, adres ülkesi, vergi mukimliği, çeyrek bazında kazanç ve işlem sayısı, kesilen
  komisyon ve vergi, ayrıca tam adres, doğum tarihi (bireysel) ya da sicil numarası (tüzel) ve IBAN vardır. Adres, doğum
  tarihi ve sicil numarasını satıcı Profil → DAC7 satıcı bilgileri'nden girer (şifreli; erişim dökümünde yer alır,
  anonimleştirmede silinir). IBAN ayrı tutulmaz, son tamamlanan çekimin banka hesabından alınır; çekimi olmayan satıcının
  satırı "Eksik" görünür ve yine raporlanır. Kazanç işlemin para birimindedir; EUR karşılığı yalnız alt sınır için yıl sonu TCMB kurlarıyla
  hesaplanır, kur bulunamazsa satıcı ihtiyatla raporlanır. Ters çevrilmiş yayın ödemeleri kazanca girmez; gönderilmiş
  beyanın düzeltilmesi yoktur. `DAC7` dosyası OECD DPI öğe adlarıyla üretilir (675) ama resmî şemayla doğrulanmadı ve otomatik gönderilmez.
  AB B2B raporu müşterinin AB ülkesinde olmasına bakar; Magfi'nin tüzel kişiliği Türkiye'de olduğundan iki tarafın da
  AB'de olduğu "AB içi" ayrımı yapılmaz.
- Şirketler arası işlem (FR-62) tek para biriminde kaydedilir; iki tüzel kişiliğin fonksiyonel para birimi farklıysa
  kur dönüşümü ve kambiyo farkı (FR-18) bu işlemde hesaplanmaz. Bedel = matrah × (1 + oran); yöntem (CUP, maliyet artı,
  TNMM…) kayıt ve rapor içindir, hesabı değiştirmez. Şirketler arası KDV, stopaj ve fatura yoktur; transfer
  fiyatlandırma belgesi (OECD) yalnız kuraldaki belge referansıyla izlenir. Kural ve işlem Finans → Raporlar'dan girilir; tek
  tüzel kişilikle kurulumda bu raporlar boş açılır.

</details>

<details>
<summary><b>Uyum ve kişisel veri</b></summary>

- Yaptırım taraması BM, OFAC SDN ve AB konsolide listelerindeki **adlarla** yapılır (takma adlar dahil; Türkçe harf, büyük/küçük harf ve
  sözcük sırası farkı yok sayılır). Listedeki adın bütün sözcükleri geçmelidir: yazım farkı (Mohamed / Muhammed) yakalanmaz, yaygın adlarda
  yanlış eşleşme olur ve uyum ekibi karar verir. Doğum tarihi karşılaştırılmaz; OFAC'ın SDN dışı listeleri, MASAK ve Birleşik Krallık
  listeleri yoktur. Yeni liste inince hesaplar 15 dakikada 500'er yeniden taranır. Başka bir sağlayıcı için `SANCTIONS_URL` ile
  `/version` ve `/screen` uçlarını sunan bir servis verilebilir. Listelerden biri hiç inmemişse çekim temiz sayılmaz, Onay Bekliyor'da kalır.
- Şüpheli işlem kurallarında (FR-38, FR-60) kartın ülkesini test ödeme sayfası sorar, gerçek sağlayıcıda BIN sorgusundan
  gelir. FR-60 eşikleri (72 saat / 0,80 ve 24 saat / 3 hesap) varsayımdır, gerçek veriyle ayarlanmadı: bütçesinin çoğunu
  tek topluluğa harcayan olağan bir reklamveren de vaka açtırabilir, bu yüzden kurallar çekimi durdurmaz. Hakediş bekleme
  süresi 72 saatten uzunsa sahip üzerinden dönen döngü pencere dışında kalır; pencere en çok 7 gün olabilir. Eşikleri
  değiştirmek için arayüz yoktur (`fraud_rule` tablosu). İki kişiden uzun zincirler ve ayrı hesapların aynı banka hesabını
  kullanması aranmaz. STR dosyası kendi XML biçimimizdir, resmî bir otorite şeması değildir: uyum ekibi dosyayı indirip kurumun
  portalından bildirir ve sonucu girer.
- Anonimleştirme (FR-46): dış bildirim yükleri (DAC7, STR, e-belge) satır başına anahtarla şifrelenir ve süre dolunca **anahtarı silinir** (crypto-shredding); yedeklerdeki kopya için de geçerlidir, ancak anahtar tablosunun kendisi o tarihten eski yedeklerde yedek saklama süresi boyunca kalır. Diğer kişisel alanların **şifreli metni silinir** (hesap başına anahtar yoktur; `data_key_ref` imha tarihini tutar); bunların eski şifreli metni de yedek saklama süresi boyunca yedeklerde kalır. Süresi dolan hesapta bakiye, açık borç veya bekleyen çekim varsa hesap anonimleştirilmez; açık şüpheli işlem vakasının verisi vaka kapanana kadar korunur. Saklama kuralının başlangıcından (2025) önceki kayıtlar kural eklenene kadar silinmez. Finansal kayıtlar, defter ve denetim izi DR-22 gereği yalnız `crm_account_id` ile bağlı olduğu için bozulmaz. İhlalin otoriteye ve kişilere gerçek bildirimi yapılmaz; sistem yalnız süreyi ve referansı izler.
- Saklama süreleri ve yasal dayanakları örnektir; canlı kullanımdan önce hukuken doğrulanmalıdır. Ülke verilerinin çoğu (vergi
  oranları, saklama, başvuru ve ihlal süreleri) 26.12.2026'da resmî ya da mesleki kaynaklarla karşılaştırıldı; bu, danışman onayının yerine geçmez.
  Karşılaştırılmayan ya da kesinleşmeyenler: TR, BR, RO ve KZ'nin AML/KYC saklama süreleri, KZ'de reklama %20 stopaj, MX'te %16 IVA ve 5 yıllık saklama.
- **Brezilya'da 01.03.2027'de vergi değişiyor, kuralı henüz girilmedi (rapora eklenecek).** PIS ve COFINS kalkar; yerine CBS %10,4 (referans oran %10,5, Resolução do Senado
  61/2026) ve IBS %0,1 gelir. Tarih STF'nin 21.12.2026 kararına dayanır ve Genel Kurul onayı beklenir (ADI 8.053, 8.071). CBS fiyatın üstüne eklenir,
  matrahına ISS girmez (LC 214/2025 m. 12); `base_method` bu birleşimi henüz desteklemez. STF'nin ISS'yi PIS/COFINS matrahından çıkaran
  kararı (Tema 118, 21.10.2026) da demo kurallarına yansıtılmadı: kararın hangi tarihten uygulanacağı belli değildir.
- Kazakistan'da yerleşik tüzel kişiliğin KDV kayıt eşiği 2027'de 46.930.000 KZT olur (10.000 AHE × 4.693); 690 yalnız 2026 tutarını yazar.

</details>

<details>
<summary><b>Telegram ve WhatsApp</b></summary>

- WhatsApp'ta yalnız **kanallar** desteklenir; sahiplik botla değil, kanal açıklamasındaki kodu yöneticinin görmesiyle doğrulanır. WhatsApp üzerinden bildirim ve giriş yoktur. Gönderi bağlantısı biçimi gerçek bir kanalla doğrulanmalıdır.
- Telegram ile giriş taklit edilen bir Telegram sunucusuyla, iki sunucu sürecinde denendi (`tests/test_telegram_workers.py`);
  gerçek botla hesap bağlama, girişte Onayla ve Reddet tek süreçte denendi, iki süreçle denenmedi.
- Gönderinin botla doğrulanması yalnız Telegram'da vardır (WhatsApp kanalları bot API'si sunmaz). Bot kanala yönetici
  olarak eklenmemişse gönderiyi göremez; topluluk sahibi bağlantıyı elle girer. Tıklama sayımı tarayıcı bilgisine
  bakarak önizleme botlarını ayırır; bilerek sahte tıklama üreten birini engellemez.

</details>

<details>
<summary><b>İşletim</b></summary>

- Eşik alarmı (NFR-13) Yönetim → Hata günlüğünde ve sunucu günlüğünde (uyarı) görünür; alarm açılınca bütün yöneticilere
  Telegram/e-posta bildirimi gider (460, `ALARM_RAISED`; sorun sürerken tekrarlanmaz, kapanınca ayrıca bildirim gitmez).
  Dışarıya (Prometheus, PagerDuty vb.) aktarım yoktur.
  Kritik işlem gecikmesi yükleme, harcama ve çekim işlemlerinin süresidir (675); sayfa açılış süreleri ölçülmez. Hata günlüğü
  maskesi kalıp tabanlıdır (IBAN, 11+ haneli sayı, e-posta, uluslararası telefon); serbest metindeki ad soyad maskelenmez.
- Yedekleme (NFR-12): mantıksal yedek (`pg_dump`) elle ya da zamanlayıcıyla çalıştırılır; depoda zamanlanmış görev yoktur.
  WAL arşivi ve zamana dönük kurtarma geçici bir kümede denenir (`tests/test_pitr.py`); üretim sunucusunda arşivin ayrı bir
  makineye yazılması kurulum işidir. %99,9 erişilebilirlik ölçülmedi. RPO/RTO küçük demo verisiyle ölçülür; gerçek veri
  hacminde ayrıca denenmelidir.

</details>
