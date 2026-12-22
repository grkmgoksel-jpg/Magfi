"""Rapor xlsx çıktısındaki toplamlar kaynak tablolarla tutuyor mu — S33'ün rapor kısmı (FR-67).

Finans kullanıcısıyla giriş yapılır, rapor özeti /finans/raporlar/yenile ile tazelenir, xlsx gerçek
report_xlsx rotasından indirilir (transfer.to_xlsx üretir). Sütun toplamları, özet görünümden değil
kaynak tablolardan hesaplanan toplamlarla para birimi başına karşılaştırılır:
  vergi    → tax_line (vergi tutarı, satır sayısı)
  komisyon → ledger_line, COMMISSION_INCOME hesapları (alacak − borç)
Böylece kaynak → materialized view → xlsx zincirinin tamamı sınanır. Veritabanına yazmaz.
Kullanım (sunucu çalışırken, demo verisiyle):  python tests/test_report_totals.py [http://localhost:8000]
"""
import io
import pathlib
import sys
from collections import defaultdict
from decimal import Decimal

import httpx
from openpyxl import load_workbook

for _s in (sys.stdout, sys.stderr):
    if hasattr(_s, "reconfigure"):
        _s.reconfigure(encoding="utf-8", errors="replace")

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent.parent))
from app import db  # noqa: E402
from app.routes.finance import REPORTS  # noqa: E402

BASE = sys.argv[1] if len(sys.argv) > 1 else "http://localhost:8000"
Q = Decimal("0.0001")          # tutar sütunları NUMERIC(20,4)
results = []


def check(name, cond, info=""):
    results.append(bool(cond))
    print(f"  {'OK  ' if cond else 'HATA'}  {name}" + (f"  [{info}]" if info and not cond else ""))


def xlsx_totals(content, report, group_key, value_keys):
    """xlsx'teki satırları okur; group_key sütununa göre value_keys sütunlarının toplamını döner."""
    labels = dict(REPORTS[report][2])
    ws = load_workbook(io.BytesIO(content), read_only=True).active
    rows = list(ws.iter_rows(values_only=True))
    head = list(rows[0])
    gi = head.index(labels[group_key])
    vi = {k: head.index(labels[k]) for k in value_keys}
    out = defaultdict(lambda: defaultdict(Decimal))
    for r in rows[1:]:
        for k, i in vi.items():
            # to_xlsx tutarları float yazar; float'ın kendi gösterimi üzerinden Decimal'e çevrilir
            out[r[gi]][k] += Decimal(str(r[i])) if r[i] is not None else Decimal(0)
    return {g: {k: v.quantize(Q) for k, v in d.items()} for g, d in out.items()}, len(rows) - 1


def compare(name, got, want):
    missing = sorted(set(want) ^ set(got))
    diff = {g: (got.get(g), want.get(g)) for g in want if got.get(g) != want.get(g)}
    check(name, not missing and not diff, f"eksik/fazla para birimi: {missing}; fark: {diff}")


db.pool.open(wait=True, timeout=10)
try:
    fin = httpx.Client(base_url=BASE, follow_redirects=False, timeout=30, cookies={"lang": "tr"})
    r = fin.post("/giris", data={"username": "finans", "password": "demo1234"})
    check("finans giriş", r.status_code == 303, r.status_code)
    r = fin.post("/finans/raporlar/yenile", data={"r": "vergi"})
    check("rapor özeti yenilendi", r.status_code == 303)

    # --- vergi toplamları ---
    r = fin.get("/finans/raporlar/vergi.xlsx")
    check("vergi raporu xlsx olarak iner", r.status_code == 200 and r.content[:2] == b"PK", r.status_code)
    got, n = xlsx_totals(r.content, "vergi", "currency_code", ["tax_amount", "line_count"])
    src = db.query("SELECT currency_code, sum(tax_amount) AS tax_amount, count(*) AS line_count FROM tax_line GROUP BY 1")
    want = {x["currency_code"]: {"tax_amount": Decimal(x["tax_amount"]).quantize(Q),
                                 "line_count": Decimal(x["line_count"]).quantize(Q)} for x in src}
    check("vergi xlsx satır sayısı rapor sorgusuyla aynı", n == len(db.query(REPORTS["vergi"][1])), n)
    check("vergi raporunda veri var (demo)", len(want) > 0)
    compare("vergi xlsx: para birimi başına vergi tutarı ve satır sayısı tax_line ile aynı", got, want)

    # --- segment bazında komisyon ---
    r = fin.get("/finans/raporlar/komisyon.xlsx")
    check("komisyon raporu xlsx olarak iner", r.status_code == 200 and r.content[:2] == b"PK", r.status_code)
    got, n = xlsx_totals(r.content, "komisyon", "currency_code", ["commission_income"])
    src = db.query("""SELECT l.currency_code, sum(l.credit - l.debit) AS commission_income
                        FROM ledger_line l JOIN account a ON a.account_id = l.account_id AND a.account_type = 'COMMISSION_INCOME'
                       GROUP BY 1""")
    want = {x["currency_code"]: {"commission_income": Decimal(x["commission_income"]).quantize(Q)} for x in src}
    check("komisyon xlsx satır sayısı rapor sorgusuyla aynı", n == len(db.query(REPORTS["komisyon"][1])), n)
    compare("komisyon xlsx: para birimi başına komisyon geliri defterle aynı", got, want)
finally:
    db.pool.close()

print(f"\n{sum(results)}/{len(results)} kontrol geçti")
sys.exit(0 if all(results) else 1)
