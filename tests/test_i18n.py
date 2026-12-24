"""Arayüz dili birim testleri (sunucu ve veritabanı gerekmez).

Kullanım:  python tests/test_i18n.py
"""
import json
import pathlib
import re
import sys

for _s in (sys.stdout, sys.stderr):
    if hasattr(_s, "reconfigure"):
        _s.reconfigure(encoding="utf-8", errors="replace")

ROOT = pathlib.Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT))
from app import i18n  # noqa: E402
from scripts import make_rtl_css  # noqa: E402

results = []


def check(name, cond, info=""):
    results.append(bool(cond))
    print(f"  {'OK  ' if cond else 'HATA'}  {name}" + (f"  [{info}]" if info and not cond else ""))


# ---------- Kataloglar ----------
en = json.loads((ROOT / "app/i18n/en.json").read_text(encoding="utf-8"))
ar = json.loads((ROOT / "app/i18n/ar.json").read_text(encoding="utf-8"))
for name in i18n.CATALOGS:
    cat = json.loads((ROOT / f"app/i18n/{name}.json").read_text(encoding="utf-8"))
    check(f"{name}: İngilizce katalogla aynı anahtarlara sahip", set(cat) == set(en), list(set(en) ^ set(cat))[:3])
    bad = [k for k, v in cat.items() if k.count("{}") != max(v.count("{}"), len(re.findall(r"\{\d\}", v)))]
    check(f"{name}: kalıplardaki yer tutucu sayısı eşleşiyor", not bad, bad[:3])
    empty = [k for k, v in cat.items() if not v.strip()]
    check(f"{name}: boş çeviri yok", not empty, empty[:3])
arabic = re.compile(r"[\u0600-\u06FF]")
latin_only = [k for k, v in ar.items() if not arabic.search(v) and re.search(r"[a-zçğıöşü]{4}", v)]
kk = json.loads((ROOT / "app/i18n/kk.json").read_text(encoding="utf-8"))
no_cyrillic = [k for k, v in kk.items() if not re.search(r"[\u0400-\u04FF]", v) and re.search(r"[a-zçğıöşü]{4}", v)]
check("kk: çeviriler Kiril alfabesiyle yazılmış", len(no_cyrillic) < 10, no_cyrillic[:5])
check("ar: çeviriler Arap alfabesiyle yazılmış", len(latin_only) < 10, latin_only[:5])

# ---------- Metin çevirisi ----------
check("düz metin", i18n.text("en", "Kampanyalar") == "Campaigns")
check("baştaki/sondaki boşluk korunur", i18n.text("en", "  Kampanyalar\n") == "  Campaigns\n")
check("katalogda olmayan metin olduğu gibi kalır", i18n.text("ar", "Kuzey Kahve A.Ş.") == "Kuzey Kahve A.Ş.")
check("Türkçe seçiliyken hiçbir şey değişmez", i18n.text("tr", "Kampanyalar") == "Kampanyalar")
check("sayı önekli: 48.200 üye", i18n.text("en", "48.200 üye") == "48.200 members")
check("tutar sonekli: Ayrılmamış 300,00 USD", i18n.text("en", "Ayrılmamış 300,00 USD") == "Unallocated 300,00 USD")
check("para birimi sonekli: Yayın bedeli (USD)", i18n.text("ar", "Yayın bedeli (USD)") == "سعر المنشور (USD)")
check("· ile birleşik parçalar", i18n.text("en", "Türkiye · 48.200 üye · 2 yayın") == "Türkiye · 48.200 members · 2 posts")
check("kalıp: Merhaba, {}", i18n.text("en", "Merhaba, Ayşe") == "Hello, Ayşe")
check("kalıpta kelime sırası değişebilir ({1}, {2})",
      i18n.text("en", '"Kış" kampanyasına 2.000,00 USD bütçe ayrıldı.') == '2.000,00 USD allocated to campaign "Kış".')
check("Arapça kalıpta Latin değer yön yalıtımıyla sarılır", "\u2068Ayşe\u2069" in i18n.text("ar", "Merhaba, Ayşe"))
check("hata referansı eki çevrilir",
      i18n.text("en", "Kampanya aktif değil. (Hata ref: #42)") == "The campaign is not active. (Error ref: #42)")

check("her dilin sayı biçimi tanımlı", set(i18n.FORMATS) == set(i18n.LANGS))
check("sayı biçimi dile göre", [i18n.number(1234567.5, 2, c) for c in ("tr", "en", "es", "pt", "ro", "kk")]
      == ["1.234.567,50", "1,234,567.50", "1,234,567.50", "1.234.567,50", "1.234.567,50", "1\u00a0234\u00a0567,50"])
check("vergi dökümü çevrilir", [i18n.text("en", t) for t in ("· içindeki KDV (%20)", "Stopaj (%15)", "Magfi komisyonu (%15, vergiler dahil)")]
      == ["· VAT included (20%)", "Withholding tax (15%)", "Magfi commission (15%, taxes included)"])
check("kk: bölünmez boşluklu sayı korunarak çevrilir",
      i18n.text("kk", "48\u00a0200 üye") == "48\u00a0200 мүше" and i18n.text("kk", "Ayrılmamış 1\u00a0300,00 KZT") == "Бөлінбеген 1\u00a0300,00 KZT")
check("es: kalıpta sıra değişir", i18n.text("es", '"Kış" kampanyasına 20 USD bütçe ayrıldı.') == 'Se asignaron 20 USD a la campaña "Kış".')

# ---------- Sayfa çevirisi ----------
page = ('<title>Kampanyalar · Magfi</title><a title="Kapat" aria-label="Menü">Özet</a>'
        '<textarea placeholder="Seçin">Kampanyalar</textarea><script>x="Kampanyalar"</script>'
        '<p>Telegram&#39;ı bağla</p><input value="Kampanyalar">')
out = i18n.translate_html(page, "ar")
check("metin düğümü çevrilir", "<a title=\"إغلاق\" aria-label=\"القائمة\">نظرة عامة</a>" in out, out)
check("<title> çevrilir", "<title>الحملات · Magfi</title>" in out, out)
check("textarea örnek yazısı çevrilir, içeriği (kullanıcı verisi) değişmez",
      'placeholder="اختر">Kampanyalar</textarea>' in out, out)
check("<script> içeriği değişmez", '<script>x="Kampanyalar"</script>' in out)
check("form değeri değişmez", '<input value="Kampanyalar">' in out)
check("HTML kaçışlı metin de çevrilir (&#39;)", "<p>ربط تيليجرام</p>" in out, out)
check("Türkçe sayfaya dokunulmaz", i18n.translate_html(page, "tr") == page)

# ---------- Yön ----------
check("Arapça sağdan sola", i18n.direction("ar") == "rtl" and i18n.direction("en") == "ltr")


class Req:
    def __init__(self, cookies):
        self.cookies = cookies


check("bilinmeyen dil çerezi Türkçeye düşer", i18n.pick(Req({"lang": "xx"})) == "tr" and i18n.pick(Req({})) == "tr")
check("geçerli dil çerezi okunur", i18n.pick(Req({"lang": "ar"})) == "ar")

# ---------- Sağdan sola Bootstrap ----------
css = make_rtl_css.convert(".a{margin-left:1rem;text-align:left;padding:1px 2px 3px 4px;border-top-left-radius:3px}"
                           "[data-popper-placement^=left]{left:0;transform:translateX(-100%)}")
check("RTL dönüştürücü: özellik adları, değerler ve kısaltmalar aynalanır",
      ".a{margin-right:1rem;text-align:right;padding:1px 4px 3px 2px;border-top-right-radius:3px}" in css, css)
check("RTL dönüştürücü: seçicilere dokunmaz, translateX işaretini çevirir",
      "[data-popper-placement^=left]{right:0;transform:translateX(100%)}" in css, css)
src = (ROOT / "app/static/vendor/bootstrap.min.css").read_text(encoding="utf-8")
committed = (ROOT / "app/static/vendor/bootstrap.rtl.min.css").read_text(encoding="utf-8")
fresh = make_rtl_css.convert(src)
check("bootstrap.rtl.min.css güncel (scripts/make_rtl_css.py ile yeniden üretin)",
      committed.split("*/", 2)[-1].strip() == fresh.split("*/", 1)[-1].strip())

# ---------- Tarih biçimleri ----------
import datetime as _dt  # noqa: E402
when = _dt.datetime(2026, 12, 19, 14, 5)
want = {"tr": "19.12.2026", "ro": "19.12.2026", "kk": "19.12.2026", "en": "19 Dec 2026", "es": "19/12/2026",
        "pt": "19/12/2026", "ar": "19/12/2026"}
got = {c: i18n.date(when, 0, c) for c in want}
check("tarih her dilin kendi biçimiyle yazılır", got == want, got)
check("saatli tarih ve gün+ay+saat", i18n.date(when, 1, "tr") == "19.12.2026 14:05" and i18n.date(when, 2, "en") == "19 Dec 14:05",
      (i18n.date(when, 1, "tr"), i18n.date(when, 2, "en")))
check("boş tarih '–' olur", i18n.date(None) == "–")
check("ay adı işletim sisteminden değil dilden gelir", i18n.month_year(when, "tr") == "Aralık 2026"
      and i18n.month_year(when, "es") == "diciembre de 2026" and i18n.month_year(when, "kk") == "желтоқсан 2026",
      (i18n.month_year(when, "tr"), i18n.month_year(when, "es")))
check("her dilde 12 ay adı ve 12 kısa ad var", all(len(v) == 12 for v in i18n.MONTHS.values())
      and all(len(v) == 12 for v in i18n.MONTHS_SHORT.values()) and set(i18n.MONTHS) == set(i18n.LANGS))
token = i18n.CURRENT.set("pt")
check("dil verilmezse sayfanın dili kullanılır", i18n.date(when) == "19/12/2026" and i18n.month_short(12) == "dez")
i18n.CURRENT.reset(token)
templates_dir = ROOT / "app/templates"
left = [f.name for f in templates_dir.rglob("*.html")
        if re.search(r"strftime\('%d[./]%m|strftime\('%B", f.read_text(encoding="utf-8"))]
check("şablonlarda dile bağlı strftime kalmadı (|d |dt |dm |my kullanılır)", not left, left)

# ---------- Bildirimler alıcının dilinde ----------
from app import notify  # noqa: E402
params = {"community": "Tekno", "amount": 1234.5, "currency": "USD"}
tr_text = notify.render("PAYOUT_RECEIVED", params, "tr")
check("Türkçe bildirim Türkçe sayı biçimiyle", "1.234,50 USD" in tr_text and "cüzdanınıza" in tr_text, tr_text)
en_text = notify.render("PAYOUT_RECEIVED", params, "en")
check("İngilizce bildirim çevrilir ve 1,234.50 biçimini kullanır", "1,234.50 USD" in en_text and "cüzdan" not in en_text, en_text)
es_text = notify.render("PAYOUT_RECEIVED", params, "es")
check("İspanyolca bildirim çevrilir", es_text != tr_text and "Tekno" in es_text and "1,234.50" in es_text, es_text)
check("bilinmeyen dil Türkçeye düşer", notify.render("PAYOUT_RECEIVED", params, "xx") == tr_text)
check("render sayfanın dilini değiştirmez", i18n.current() == i18n.DEFAULT)
sample = {"amount": 12.5, "fee": 1, "currency": "USD", "title": "Kış", "community": "Tekno", "campaign": "Kış",
          "url": "https://t.me/x/1", "reason": "uygun değil"}
sample |= {n: "7" for t in notify.TEMPLATES.values() for n in re.findall(r"\{([a-z_]+)\}", t) if n not in sample}


def _words(t):   # sayı biçimi dile göre değişir; yalnız sözcükler karşılaştırılır
    return re.sub(r"[\d.,\s\u2066-\u2069]+", " ", t)


missing = [(c, k) for c in i18n.LANGS if c != "tr" for k in notify.TEMPLATES
           if _words(notify.render(k, sample, c)) == _words(notify.render(k, sample, "tr"))]
check("her bildirim şablonunun her dilde çevirisi var", not missing, missing[:4])
otp = "Magfi çekim doğrulama kodunuz: 123456. 5 dakika geçerlidir. Kimseyle paylaşmayın."
check("doğrulama kodu mesajı çevrilir, kod korunur", all("123456" in notify.localize(otp, c) and notify.localize(otp, c) != otp
                                                          for c in i18n.LANGS if c != "tr"))
check("e-posta konuları çevrilir", all(notify.localize(x, c) != x for c in i18n.LANGS if c != "tr"
                                       for x in ("Magfi bildirimi", "Magfi doğrulama kodu")))

print(f"\n{sum(results)}/{len(results)} kontrol geçti")
sys.exit(0 if all(results) else 1)
