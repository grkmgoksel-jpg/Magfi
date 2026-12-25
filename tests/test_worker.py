"""Arka plan işçisi (notify.run_jobs / process_notifications) için birim testi.

Bir işin hatası diğerlerini, özellikle otomatik kur çekimini, durdurmamalı.
Veritabanı ve gönderim taklit edilir; ağ veya sunucu gerekmez.
Kullanım:  python tests/test_worker.py
"""
import logging
import pathlib
import sys

for _s in (sys.stdout, sys.stderr):
    if hasattr(_s, "reconfigure"):
        _s.reconfigure(encoding="utf-8", errors="replace")

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent.parent))
from app import notify  # noqa: E402

logging.disable(logging.CRITICAL)  # beklenen hataların yığın izi çıktıyı kirletmesin
results = []


def check(name, cond, info=""):
    results.append(bool(cond))
    print(("  OK  " if cond else "  HATA") + f"  {name}" + ("" if cond else f"  [{info}]"))


def boom():
    raise RuntimeError("kalıcı hata")


# --- run_jobs: önceki işler hata verse de kur çekimi ve hatırlatma çalışır ---
calls = []
notify.process_notifications = boom
notify.process_outbox = boom
notify.fx_auto.maybe_fetch = lambda: calls.append("kur")
notify.bank.settle_pending = lambda: calls.append("çekim")
notify.reminders.maybe_run = lambda: calls.append("hatırlatma")
notify.sanctions.maybe_rescreen = lambda: calls.append("yaptırım")
notify.vies.maybe_recheck = lambda: calls.append("KDV no")
notify.alarms.maybe_check = lambda: calls.append("alarm")
notify.run_jobs()
check("bildirim ve e-Fatura çökse de kur çekilir", "kur" in calls, calls)
check("bildirim ve e-Fatura çökse de hatırlatma çalışır", "hatırlatma" in calls, calls)

notify.fx_auto.maybe_fetch = boom
calls.clear()
notify.run_jobs()
check("kur çekimi çökse de sonraki işler çalışır", calls == ["çekim", "hatırlatma", "yaptırım", "KDV no", "alarm"], calls)

# --- process_notifications: metni üretilemeyen bildirim kuyruğu kilitlemez ---
import importlib  # noqa: E402

notify = importlib.reload(notify)
notify.breaker.allow = lambda service: True
notify.breaker.record = lambda *a, **k: None
rows = [{"notification_id": 1, "channel": "EMAIL", "template_code": "BOZUK", "template_params": {}, "attempts": 0,
         "crm_account_id": 7, "related_type": None, "related_id": None, "address": "a@b", "lang": "tr"},
        {"notification_id": 2, "channel": "EMAIL", "template_code": "IYI", "template_params": {}, "attempts": 0,
         "crm_account_id": 7, "related_type": None, "related_id": None, "address": "a@b", "lang": "tr"}]
updates, errors, sent = [], [], []
notify.db.query = lambda sql, params=None, actor=None: \
    rows if sql.lstrip().startswith("SELECT n.") else updates.append((sql, params))
notify.db.log_error = lambda *a, **k: errors.append(a)
notify.render = lambda template, params, lang="tr": boom() if template == "BOZUK" else "metin"
notify.send = lambda *a, **k: sent.append(a) or "SMTP"
try:
    notify.process_notifications()
    raised = False
except Exception:  # noqa: BLE001
    raised = True
check("metni üretilemeyen bildirim işçiyi düşürmez", not raised)
check("sonraki bildirim yine gönderilir", len(sent) == 1, sent)
check("bozuk bildirimin deneme sayısı artar (üstel geri çekilme, 5'te elle incelemeye düşer)",
      any("fn_notification_result(%s, FALSE" in s and p[0] == 1 for s, p in updates), updates)
check("sonraki bildirim gönderildi olarak işlenir", any("fn_notification_result(%s, TRUE" in s and p[0] == 2 for s, p in updates),
      updates)

# --- NFR-10: kanalın devresi açıkken bildirim denenmez, deneme hakkı harcanmaz ---
updates.clear(); sent.clear()
notify.breaker.allow = lambda service: service != "EMAIL"
notify.process_notifications()
check("devre açıkken gönderim yapılmaz", sent == [], sent)
check("devre açıkken deneme sayısı artmaz", not any("fn_notification_result" in s for s, p in updates), updates)
check("hata günlüğe yazılır", len(errors) == 1, errors)

print(f"\n{sum(results)}/{len(results)} kontrol geçti")
sys.exit(0 if all(results) else 1)
