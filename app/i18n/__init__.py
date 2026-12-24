"""Arayüz dili: Türkçe (asıl), faaliyet gösterilen ülkelerin dilleri ve İngilizce. Arapça sağdan soladır.

Şablonlar Türkçe yazılır. Sayfa üretildikten sonra metin düğümleri ve placeholder/title/aria-label
öznitelikleri seçilen dilin kataloğundan (app/i18n/<dil>.json, anahtar = Türkçe metin) çevrilir.
Böylece 40 şablonun her satırını ayrı ayrı sarmalamak gerekmez; yeni bir Türkçe metin eklendiğinde
kataloğa da eklenmesi yeterlidir. Katalogda olmayan metin Türkçe kalır (sayfa asla bozulmaz).

Katalogdaki anahtarlar:
  - düz metin:            "Kampanyalar": "Campaigns"
  - kalıp ({} = değişken): "Merhaba, {}": "Hello, {}"  — değişkenin kendisi de ayrıca çevrilmeye çalışılır.
    Kelime sırası değişiyorsa hedefte {1}, {2} … kullanılır: "\"{}\" kampanyasına {} bütçe ayrıldı." → "{2} allocated to \"{1}\"."
Ayrıca şu kalıplar kendiliğinden tanınır: "48.200 üye", "Ayrılmamış 300,00 USD", "Yayın bedeli (USD)",
"Satır 5" ve " · ", " — ", " → " ile birleştirilmiş parçalar.

Çevrilmeyen yerler: <script>, <style>, <textarea> içleri ve form değerleri (kullanıcı verisi).
"""
import contextvars
import functools
import html
import json
import pathlib
import re

DEFAULT = "tr"
# kod → (kendi dilinde adı, yazı yönü)
LANGS = {"tr": ("Türkçe", "ltr"), "en": ("English", "ltr"), "es": ("Español", "ltr"), "pt": ("Português", "ltr"),
         "ro": ("Română", "ltr"), "kk": ("Қазақша", "ltr"), "ar": ("العربية", "rtl")}
# kod → (tarayıcı yereli, binlik ayracı, ondalık ayracı). Meksika İspanyolcası nokta ondalık kullanır; Kazakçada binlik bölünmez boşluktur.
FORMATS = {"tr": ("tr-TR", ".", ","), "en": ("en-US", ",", "."), "es": ("es-MX", ",", "."), "pt": ("pt-BR", ".", ","),
           "ro": ("ro-RO", ".", ","), "kk": ("kk-KZ", "\u00a0", ","), "ar": ("en-US", ",", ".")}
COOKIE = "lang"

# Tarih biçimi: (tarih, tarih+saat, gün+ay+saat). Saat her dilde 24 saatlik.
DATES = {"tr": ("%d.%m.%Y", "%d.%m.%Y %H:%M", "%d.%m %H:%M"), "ro": ("%d.%m.%Y", "%d.%m.%Y %H:%M", "%d.%m %H:%M"),
         "kk": ("%d.%m.%Y", "%d.%m.%Y %H:%M", "%d.%m %H:%M"), "en": ("%d {mon} %Y", "%d {mon} %Y %H:%M", "%d {mon} %H:%M"),
         "es": ("%d/%m/%Y", "%d/%m/%Y %H:%M", "%d/%m %H:%M"), "pt": ("%d/%m/%Y", "%d/%m/%Y %H:%M", "%d/%m %H:%M"),
         "ar": ("%d/%m/%Y", "%d/%m/%Y %H:%M", "%d/%m %H:%M")}
# Ay adları işletim sisteminin yerel ayarına bırakılmaz (strftime %B sunucuda İngilizce çıkar).
MONTHS = {
    "tr": "Ocak Şubat Mart Nisan Mayıs Haziran Temmuz Ağustos Eylül Ekim Kasım Aralık",
    "en": "January February March April May June July August September October November December",
    "es": "enero febrero marzo abril mayo junio julio agosto septiembre octubre noviembre diciembre",
    "pt": "janeiro fevereiro março abril maio junho julho agosto setembro outubro novembro dezembro",
    "ro": "ianuarie februarie martie aprilie mai iunie iulie august septembrie octombrie noiembrie decembrie",
    "kk": "қаңтар ақпан наурыз сәуір мамыр маусым шілде тамыз қыркүйек қазан қараша желтоқсан",
    "ar": "يناير فبراير مارس أبريل مايو يونيو يوليو أغسطس سبتمبر أكتوبر نوفمبر ديسمبر",
}
MONTHS_SHORT = {
    "tr": "Oca Şub Mar Nis May Haz Tem Ağu Eyl Eki Kas Ara",
    "en": "Jan Feb Mar Apr May Jun Jul Aug Sep Oct Nov Dec",
    "es": "ene feb mar abr may jun jul ago sept oct nov dic",
    "pt": "jan fev mar abr mai jun jul ago set out nov dez",
    "ro": "ian feb mar apr mai iun iul aug sept oct nov dec",
    "kk": "қаң ақп нау сәу мам мау шіл там қыр қаз қар жел",
    "ar": "يناير فبراير مارس أبريل مايو يونيو يوليو أغسطس سبتمبر أكتوبر نوفمبر ديسمبر",
}
MONTHS = {k: v.split() for k, v in MONTHS.items()}
MONTHS_SHORT = {k: v.split() for k, v in MONTHS_SHORT.items()}

_DIR = pathlib.Path(__file__).parent
_SLOT = re.compile(r"\{([a-z_]*)\}")


def _load(code):
    raw = json.loads((_DIR / f"{code}.json").read_text(encoding="utf-8"))
    plain = {k: v for k, v in raw.items() if "{}" not in k}
    patterns = []
    for k, v in raw.items():
        slots = _SLOT.findall(k)
        if not slots:
            continue
        # "{}" sırayla, "{amount}" (bildirim şablonu) adıyla eşleşir; adlılar çeviride numaralı yer tutucuya döner
        rx, parts = "", _SLOT.split(k)
        for n, part in enumerate(parts):
            rx += re.escape(part) if n % 2 == 0 else "(.+?)"
        if any(slots):
            unnamed = iter([n for n, name in enumerate(slots, 1) if not name])
            v = _SLOT.sub(lambda m: "{%d}" % (slots.index(m[1]) + 1 if m[1] else next(unnamed)), v)
        patterns.append((re.compile("^" + rx + "$", re.S), v))
    # Uzun kalıp önce denensin (daha özgül olan kazansın)
    patterns.sort(key=lambda p: -len(p[0].pattern))
    return plain, patterns


CATALOGS = {code: _load(code) for code in LANGS if code != DEFAULT}

# Tek geçiş: atlanacak blok | metin düğümü | çevrilecek öznitelik
_PAGE = re.compile(r"(?P<skip><(?P<tag>script|style)\b.*?</(?P=tag)\s*>)"
                   r"|(?P<ta><textarea\b[^>]*>)(?P<tabody>.*?</textarea\s*>)"  # açılış etiketi çevrilir, içerik (veri) değil
                   r"|>(?P<text>[^<>]+)(?=<)"
                   r'|\b(?P<attr>placeholder|title|aria-label)="(?P<val>[^"]*)"', re.S | re.I)
# Tutarlar sağdan sola sayfada görünmez yön işaretleriyle (U+2066…U+2069) sarılı gelebilir
_ISO = "\u2066-\u2069"
_NUM_PREFIX = re.compile(rf"([{_ISO}]*[\d.,%+\-−\u00a0]*[\d.,%+\-−](?:\s+[A-Z]{{3}})?[{_ISO}]*\s+)(.+)", re.S)
_NUM_SUFFIX = re.compile(rf"(.+?)(\s+[{_ISO}]*[\d.,%+\-−][\d.,%+\-−\u00a0]*(?:\s+[A-Z]{{3}})?[{_ISO}]*)", re.S)
_CUR_SUFFIX = re.compile(r"(.+?)(\s*\([A-Z]{3}\))", re.S)
_EDGE = re.compile(r"^([\s·:—→,;]*)(.*?)([\s·:—→,;]*)$", re.S)
_SEPS = (" · ", " — ", " → ", " − ")
_ATTR = re.compile(r'\b(placeholder|title|aria-label)="([^"]*)"')
_WS = re.compile(r"[^\S\u00a0]+")  # sayıların içindeki bölünmez boşluk korunur


# O an üretilen sayfanın dili (web.render ayarlar). Sayfa dışı kullanımlarda (Excel, bildirim) Türkçe kalır.
CURRENT: contextvars.ContextVar[str] = contextvars.ContextVar("magfi_lang", default=DEFAULT)


def current() -> str:
    return CURRENT.get()


def number(v, digits=0, code=None) -> str:
    """Sayıyı dilin binlik ve ondalık ayracıyla yazar (kod verilmezse o anki sayfanın dili)."""
    _, group, point = FORMATS[code or current()]
    return f"{v:,.{digits}f}".translate({ord(","): group, ord("."): point})


def date(v, kind=0, code=None) -> str:
    """Tarihi dilin biçimiyle yazar. kind: 0 tarih, 1 tarih+saat, 2 gün+ay+saat, 3 gün+ay+saat:saniye. None → '–'."""
    if v is None:
        return "–"
    code = code if code in DATES else current()
    fmt = DATES.get(code, DATES[DEFAULT])[min(kind, 2)] + (":%S" if kind == 3 else "")
    if "{mon}" in fmt:
        fmt = fmt.replace("{mon}", MONTHS_SHORT[code][v.month - 1])
    return v.strftime(fmt)


def month_year(v, code=None) -> str:
    """'Aralık 2026', 'December 2026', 'diciembre de 2026' gibi: ay adı dilin kendi adıyla."""
    if v is None:
        return "–"
    code = code if code in MONTHS else current()
    name = MONTHS.get(code, MONTHS[DEFAULT])[v.month - 1]
    return f"{name} de {v.year}" if code in ("es", "pt") else f"{name} {v.year}"


def month_short(month: int, code=None) -> str:
    code = code if code in MONTHS_SHORT else current()
    return MONTHS_SHORT.get(code, MONTHS_SHORT[DEFAULT])[month - 1]


def pick(request) -> str:
    """İstekteki dil: çerez, yoksa varsayılan Türkçe."""
    code = request.cookies.get(COOKIE, DEFAULT)
    return code if code in LANGS else DEFAULT


def direction(code: str) -> str:
    return LANGS.get(code, LANGS[DEFAULT])[1]


def _lookup(cat, s, depth=0):
    """Metni çevirir; çevrilemezse None."""
    plain, patterns = cat
    if s in plain:
        return plain[s]
    if depth > 3:
        return None
    for rx, target in patterns:
        m = rx.match(s)
        if m:
            parts = [(_lookup(cat, g, depth + 1) or g) for g in m.groups()]
            if cat is CATALOGS.get("ar"):
                # Arapça cümle içindeki Latin değerler (şirket adı, tutar) yön karışıklığı yaratmasın: Unicode yalıtımı
                parts = [f"\u2068{p}\u2069" for p in parts]
            out = target
            if re.search(r"\{\d\}", target):  # sıra değişen dillerde {1}, {2} … numaralı yer tutucu
                for i, p in enumerate(parts, 1):
                    out = out.replace("{%d}" % i, p)
            else:
                for p in parts:
                    out = out.replace("{}", p, 1)
            return out
    for rx in (_NUM_PREFIX, _NUM_SUFFIX, _CUR_SUFFIX):
        m = rx.fullmatch(s)
        if m:
            a, b = m.groups()
            if rx is _NUM_PREFIX and b in plain:
                return a + plain[b]
            if rx is not _NUM_PREFIX and a in plain:
                return plain[a] + b
    m = _EDGE.match(s)  # "· serbest", "Durum:" gibi uçlarında noktalama olanlar
    if m and (m.group(1) or m.group(3)) and m.group(2):
        inner = _lookup(cat, m.group(2), depth + 1)
        if inner is not None:
            return m.group(1) + inner + m.group(3)
    for sep in _SEPS:
        if sep in s:
            pieces = s.split(sep)
            done = [_lookup(cat, p.strip(), depth + 1) if p.strip() else None for p in pieces]
            if any(d is not None for d in done):
                return sep.join(d if d is not None else p for d, p in zip(done, pieces))
    return None


@functools.lru_cache(maxsize=20000)  # aynı etiketler her sayfada yeniden çevrilmesin
def text(code: str, s: str) -> str:
    """Tek bir metni çevirir; bulunamazsa olduğu gibi döner. Baştaki/sondaki boşluk korunur."""
    cat = CATALOGS.get(code)
    if not cat:
        return s
    core = _WS.sub(" ", s).strip()
    if not core:
        return s
    out = _lookup(cat, core)
    if out is None:
        return s
    return s[: len(s) - len(s.lstrip())] + out + s[len(s.rstrip()):]


def translate_html(page: str, code: str) -> str:
    if code not in CATALOGS:
        return page

    def sub(m):
        if m.group("skip"):
            return m.group(0)
        if m.group("ta"):
            return _ATTR.sub(lambda a: attr_sub(a.group(1), a.group(2)), m.group("ta")) + m.group("tabody")
        if m.group("text") is not None:
            raw = m.group("text")
            if not raw.strip():
                return m.group(0)
            plain = html.unescape(raw)
            done = text(code, plain)
            return m.group(0) if done == plain else ">" + html.escape(done, quote=False)
        return attr_sub(m.group("attr"), m.group("val"))

    def attr_sub(name, val):
        plain = html.unescape(val)
        done = text(code, plain)
        return f'{name}="{val}"' if done == plain else f'{name}="{html.escape(done)}"'

    return _PAGE.sub(sub, page)
