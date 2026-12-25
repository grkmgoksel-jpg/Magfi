"""Gereksinim testlerinin hepsini çalıştırır ve gereksinim bazında özet verir.

Kullanım:  python tests/gereksinim/calistir.py            # 115 gereksinim
           python tests/gereksinim/calistir.py fr_01 dr   # adında bunlar geçenler
Önkoşul:   demo verisi olmayan bir veritabanı: python scripts/setup_db.py (bkz. ortak.py)
"""
import os
import pathlib
import re
import subprocess
import sys

if hasattr(sys.stdout, "reconfigure"):
    sys.stdout.reconfigure(encoding="utf-8", errors="replace")

HERE = pathlib.Path(__file__).resolve().parent
# Rapordaki gereksinimler: v2.1 (62 FR, 13 NFR, 30 DR) + v3.0 (FR-63–67, NFR-14, DR-31–34)
EXPECTED = {f"test_{p}_{i:02d}.py" for p, n in (("fr", 67), ("nfr", 14), ("dr", 34)) for i in range(1, n + 1)}

files = {f.name: f for f in HERE.glob("test_*.py")}
missing_files, extra = EXPECTED - set(files), set(files) - EXPECTED
if missing_files or extra:
    sys.exit(f"Dosya listesi raporla uyuşmuyor. Eksik: {sorted(missing_files)}  Fazla: {sorted(extra)}")

wanted = sys.argv[1:]
order = sorted((n for n in files if not wanted or any(w in n for w in wanted)),
               key=lambda n: (["fr", "nfr", "dr"].index(n.split("_")[1]), n))
total = [0, 0, 0]
failed, gaps = [], []
for name in order:
    r = subprocess.run([sys.executable, str(files[name])], capture_output=True, text=True, encoding="utf-8", errors="replace",
                       env={**os.environ, "PYTHONUTF8": "1"})
    print(r.stdout, end="")
    m = re.search(r"^SONUÇ (\S+) ok=(\d+) eksik=(\d+) hata=(\d+)$", r.stdout, re.M)
    if not m or r.returncode:
        failed.append(name)
        print(r.stderr[-3000:])
    if m:
        total = [a + int(b) for a, b in zip(total, m.groups()[1:])]
        gaps += [f"{m[1]}: {t}" for t in re.findall(r"^  EKSİK (.+)$", r.stdout, re.M)]

print(f"\n{len(order)} gereksinim: {total[0]} sınama geçti, {total[1]} eksik, {total[2]} hata")
if gaps:
    print("\nRaporda olup uygulamada olmayanlar:")
    print("\n".join(f"  {g}" for g in gaps))
if failed:
    sys.exit("\nBaşarısız dosyalar: " + ", ".join(failed))
