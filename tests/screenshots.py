"""Rapor ve firma onayı için ekran görüntüleri (Playwright).

Kullanım:  python tests/screenshots.py [http://localhost:8000]   → docs/ekran/*.png
"""
import pathlib
import sys

from playwright.sync_api import sync_playwright

# Windows konsolu/borusu varsayılan olarak cp1252/cp1254 kullanır; '→' gibi karakterler çökme yaratmasın.
for _s in (sys.stdout, sys.stderr):
    if hasattr(_s, "reconfigure"):
        _s.reconfigure(encoding="utf-8", errors="replace")

BASE = sys.argv[1] if len(sys.argv) > 1 else "http://localhost:8000"
OUT = pathlib.Path(__file__).resolve().parent.parent / "docs" / "ekran"
OUT.mkdir(parents=True, exist_ok=True)

SHOTS = {
    None: [("01_giris", "/giris"), ("02_kayit", "/kayit")],
    "reklamveren": [("10_reklamveren_ozet", "/reklamveren"), ("11_bakiye_yukle", "/reklamveren/bakiye-yukle"),
                    ("12_kampanyalar", "/reklamveren/kampanyalar"), ("13_kampanya_detay", "/reklamveren/kampanyalar/1"),
                    ("14_islemler", "/reklamveren/islemler"), ("15_faturalar", "/reklamveren/faturalar")],
    "topluluk": [("20_topluluk_ozet", "/topluluk"), ("21_para_cek", "/topluluk/cekim"), ("22_faturalar", "/topluluk/faturalar"),
                 ("23_profil_telegram", "/profil"), ("24_bildirimler", "/bildirimler")],
    "finans": [("30_finans_ozet", "/finans"), ("31_kurlar", "/finans/kurlar"), ("32_kurallar", "/finans/kurallar"),
               ("32b_alis_kdv", "/finans/alis-kdv"), ("33_mutabakat", "/finans/mutabakat"),
               ("34_donemler", "/finans/donemler"), ("35_raporlar", "/finans/raporlar"),
               ("36_efatura", "/finans/e-belge"), ("37b_banka", "/finans/banka")],
    "admin": [("37_hatalar", "/yonetim/hatalar"), ("38_denetim", "/yonetim/denetim"), ("39_yonetim_ozet", "/yonetim")],
    "uyum": [("40_musteriler", "/yonetim/musteriler"), ("41_kimlik_onayi", "/yonetim/kimlik"), ("42_supheli", "/yonetim/supheli")],
}

with sync_playwright() as p:
    browser = p.chromium.launch()
    for user, shots in SHOTS.items():
        ctx = browser.new_context(viewport={"width": 1440, "height": 900}, device_scale_factor=1, locale="tr-TR")
        page = ctx.new_page()
        if user:
            page.goto(BASE + "/giris")
            page.fill("input[name=username]", user)
            page.fill("input[name=password]", "demo1234")
            page.click("button[type=submit], form[action='/giris'] button")
            page.wait_for_load_state("networkidle")
        for name, path in shots:
            page.goto(BASE + path)
            page.wait_for_load_state("networkidle")
            if name == "13_kampanya_detay":
                page.fill("input[name=amount] >> nth=1", "200")
                page.wait_for_timeout(900)
            page.screenshot(path=str(OUT / f"{name}.png"), full_page=True)
            print("✓", name)
        ctx.close()
    browser.close()
