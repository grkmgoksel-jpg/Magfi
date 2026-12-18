"""Bootstrap'in sağdan sola (RTL) stil dosyasını mevcut bootstrap.min.css'ten üretir.

Arapça arayüz için gerekir. Dosyayı internetten indirmek yerine proje içindeki (zaten kullanılan) Bootstrap'ten
RTLCSS'in temel kurallarıyla üretiriz:
  - özellik adlarında left ↔ right (margin-left, border-top-right-radius, left/right konumları …)
  - text-align / float / clear / background-position değerlerinde left ↔ right
  - 4 değerli kısaltmalarda (margin, padding, border-width …) 2. ve 4. değer yer değiştirir
  - border-radius köşeleri aynalanır, translateX işareti çevrilir
Seçicilere dokunulmaz (ör. popper'ın [data-popper-placement^=left] seçicisi aynen kalır).

Kullanım:  python scripts/make_rtl_css.py   →  app/static/vendor/bootstrap.rtl.min.css
"""
import pathlib
import re

ROOT = pathlib.Path(__file__).resolve().parents[1]
SRC = ROOT / "app" / "static" / "vendor" / "bootstrap.min.css"
DST = ROOT / "app" / "static" / "vendor" / "bootstrap.rtl.min.css"

SWAP_VALUE_PROPS = {"text-align", "float", "clear", "background-position", "background-position-x", "transform-origin"}
FOUR = {"margin", "padding", "border-width", "border-color", "border-style", "inset", "scroll-margin", "scroll-padding"}


def swap_lr(s: str) -> str:
    return re.sub(r"\b(left|right)\b", lambda m: "right" if m.group(1) == "left" else "left", s)


def split_top(s: str, sep: str):
    """Ayracı yalnız parantez ve tırnak dışında böler (data: URI'leri bozulmasın)."""
    out, buf, depth, quote = [], [], 0, None
    for ch in s:
        if quote:
            buf.append(ch)
            if ch == quote:
                quote = None
            continue
        if ch in "\"'":
            quote = ch
        elif ch == "(":
            depth += 1
        elif ch == ")":
            depth -= 1
        elif ch == sep and depth == 0:
            out.append("".join(buf)); buf = []
            continue
        buf.append(ch)
    out.append("".join(buf))
    return out


def flip_translate(v: str) -> str:
    def neg(x: str) -> str:
        x = x.strip()
        if x in ("0", "0px", "0%"):
            return x
        return x[1:] if x.startswith("-") else "-" + x
    v = re.sub(r"translateX\(([^)]+)\)", lambda m: f"translateX({neg(m.group(1))})", v)
    v = re.sub(r"translate\(([^,()]+),", lambda m: f"translate({neg(m.group(1))},", v)
    return v


def flip_decl(decl: str) -> str:
    if ":" not in decl:
        return decl
    prop, val = decl.split(":", 1)
    p = prop.strip().lower()
    important = ""
    if val.rstrip().endswith("!important"):
        val, important = val.rstrip()[: -len("!important")], "!important"
    if not p.startswith("--"):
        prop = swap_lr(prop)
    if p in SWAP_VALUE_PROPS:
        val = swap_lr(val)
    parts = val.split()
    if p in FOUR and len(parts) == 4:
        val = " ".join([parts[0], parts[3], parts[2], parts[1]])
    elif p == "border-radius" and "/" not in val:
        if len(parts) == 4:
            val = " ".join([parts[1], parts[0], parts[3], parts[2]])
        elif len(parts) == 3:
            val = " ".join([parts[1], parts[0], parts[1], parts[2]])
        elif len(parts) == 2:
            val = " ".join([parts[1], parts[0]])
    if "translate" in val:
        val = flip_translate(val)
    return f"{prop}:{val}{important}"


def convert(css: str) -> str:
    def block(m):
        return "{" + ";".join(flip_decl(d) for d in split_top(m.group(1), ";")) + "}"
    return re.sub(r"\{([^{}]*)\}", block, css)


if __name__ == "__main__":
    css = SRC.read_text(encoding="utf-8")
    out = convert(css)
    out = out.replace("*/", "*/\n/* Bu dosya scripts/make_rtl_css.py ile bootstrap.min.css'ten üretildi; elle düzenlemeyin. */\n", 1)
    DST.write_text(out, encoding="utf-8")
    print(f"{DST.relative_to(ROOT)} yazıldı ({len(out) // 1024} KB)")
