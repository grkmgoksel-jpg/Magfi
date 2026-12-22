"""Yaptırım listesi taraması (FR-36, S17). Tarama dış servistedir; burada yalnız servisle konuşulur.

Sonuç CLEAR / MATCH / UNAVAILABLE'dır ve fn_sanctions_record ile yazılır. Sonucun etkisine (uyum vakası, çekimin
Onay Bekliyor'a alınması, çekimin işlenememesi) veritabanı karar verir.

SANCTIONS_URL tanımlı değilse **test modu**: gerçek sağlayıcı yerine aşağıdaki yerleşik test listesi kullanılır
(services/vies.py testlerindeki taklit gibi; ağ gerekmez). Gerçek sağlayıcı bağlanacaksa iki uç beklenir:
    GET  {SANCTIONS_URL}/version → {"version": "...", "published_at": "ISO-8601", "entries": 1234}
    POST {SANCTIONS_URL}/screen  {"name": "...", "country": "TR"} → {"version": "...", "matches": [{"ref", "name", "score", "program"}]}
Servis yanıt vermezse sonuç UNAVAILABLE olur; çekim bekletilir ve yeniden tarama işi servis dönünce tarar.
"""
import logging
import re
import time
import unicodedata

import httpx

from .. import db
from ..config import settings

log = logging.getLogger("magfi.sanctions")
EVERY_SECONDS = 900   # liste sürümü 15 dakikada bir sorulur; yeni sürümde bütün müşteri hesapları yeniden taranır
_last_run = 0.0

# Test listesi: kişiler kurgusaldır. Testler sürümü ve kayıtları değiştirerek "liste güncellendi" durumunu canlandırır.
TEST_LIST = {
    "provider": "TEST",
    "version": "TEST-2026-12",
    "published_at": "2026-12-01T00:00:00+00:00",
    "entries": [
        {"ref": "TEST-SDN-0001", "name": "Test Yaptırım Kişisi", "country": None, "program": "TEST"},
        {"ref": "TEST-SDN-0002", "name": "Örnek Yasaklı Ticaret Ltd", "country": None, "program": "TEST"},
    ],
}
_FOLD = str.maketrans({"ı": "i", "İ": "i", "ş": "s", "ğ": "g", "ç": "c", "ö": "o", "ü": "u", "â": "a", "î": "i", "û": "u"})


def tokens(name: str) -> frozenset:
    """'Test Yaptırım KİŞİSİ' → {'test', 'yaptirim', 'kisisi'}: büyük/küçük harf, Türkçe harf ve noktalama farkı yok sayılır."""
    s = (name or "").translate(_FOLD).lower().translate(_FOLD)
    s = "".join(c for c in unicodedata.normalize("NFKD", s) if not unicodedata.combining(c))
    return frozenset(t for t in re.split(r"[^a-z0-9]+", s) if len(t) > 1)


def _match_test(name: str, country: str | None) -> list:
    have = tokens(name)
    out = []
    for e in TEST_LIST["entries"]:
        want = tokens(e["name"])
        if e.get("country") and country and e["country"] != country:
            continue
        # Bütün liste adı geçmeli (ör. ikinci ad eklenmiş olabilir); tek kelimelik eşleşme sayılmaz
        if len(want) >= 2 and want <= have:
            out.append({"ref": e["ref"], "name": e["name"], "program": e["program"],
                        "score": round(len(want) / len(have | want), 2)})
    return out


def current_list() -> dict | None:
    """Sağlayıcının güncel liste sürümü; ulaşılamazsa None."""
    if not settings.sanctions_url:
        return {"provider": TEST_LIST["provider"], "version": TEST_LIST["version"],
                "published_at": TEST_LIST["published_at"], "entries": len(TEST_LIST["entries"])}
    try:
        r = httpx.get(f"{settings.sanctions_url}/version", timeout=10, headers=_headers())
        r.raise_for_status()
        j = r.json()
        return {"provider": "API", "version": str(j["version"]), "published_at": j.get("published_at"),
                "entries": j.get("entries")}
    except (httpx.HTTPError, ValueError, KeyError, TypeError):
        return None


def check(name: str, country: str | None) -> dict:
    """{'result': CLEAR|MATCH|UNAVAILABLE, 'list': current_list() çıktısı ya da None, 'matches': [...]}"""
    if not settings.sanctions_url:
        m = _match_test(name, country)
        return {"result": "MATCH" if m else "CLEAR", "list": current_list(), "matches": m}
    from .breaker import Open, guard
    try:
        with guard("SANCTIONS"):   # NFR-10: sağlayıcı yanıt vermiyorsa açık devrede beklenmez
            r = httpx.post(f"{settings.sanctions_url}/screen", json={"name": name, "country": country}, timeout=10,
                           headers=_headers())
            r.raise_for_status()
            j = r.json()
        matches = [{"ref": str(x["ref"]), "name": x.get("name"), "program": x.get("program"), "score": x.get("score")}
                   for x in j.get("matches", [])]
        lst = {"provider": "API", "version": str(j["version"]), "published_at": j.get("published_at"), "entries": j.get("entries")}
    except (Open, httpx.HTTPError, ValueError, KeyError, TypeError):
        return {"result": "UNAVAILABLE", "list": None, "matches": []}
    return {"result": "MATCH" if matches else "CLEAR", "list": lst, "matches": matches}


def _headers():
    return {"Authorization": f"Bearer {settings.sanctions_api_key}"} if settings.sanctions_api_key else {}


def _list_id(cur, lst):
    if not lst:
        return None
    cur.execute("SELECT list_version_id FROM fn_sanctions_list_seen(%s, %s, %s::timestamptz, %s)",
                (lst["provider"], lst["version"], lst.get("published_at"), lst.get("entries")))
    return cur.fetchone()["list_version_id"]


def screen(cur, account: int, trigger: str, withdrawal: int | None = None, actor: int | None = None) -> str:
    """Hesabı tarar ve sonucu çağıranın transaction'ında yazar (çekimle aynı işlemde: eşleşme çekimi bekletir)."""
    cur.execute("SELECT full_name, country FROM fn_sanctions_subject(%s)", (account,))
    subj = cur.fetchone()
    if subj is None:   # anonimleştirilmiş hesap taranmaz
        return "CLEAR"
    res = check(subj["full_name"], subj["country"])
    cur.execute("SELECT fn_sanctions_record(%s, %s, %s, %s, %s::jsonb, %s, %s) AS r",
                (account, trigger, _list_id(cur, res["list"]), res["result"], _json(res["matches"]), withdrawal, actor))
    return cur.fetchone()["r"]


def _json(v):
    import json
    return json.dumps(v, ensure_ascii=False)


def rescreen(limit: int = 500, actor: int | None = None) -> dict:
    """Liste sürümünde henüz taranmamış hesapları ve taranamamış bekleyen çekimleri tarar."""
    lst = current_list()
    if lst is None:
        return {"version": None, "screened": 0, "matches": 0}
    with db.tx() as cur:
        vid = _list_id(cur, lst)
        cur.execute("SELECT crm_account_id, withdrawal_id FROM fn_sanctions_rescreen_targets(%s, %s)", (vid, limit))
        targets = cur.fetchall()
    n = hits = 0
    for t in targets:
        trigger = "WITHDRAWAL" if t["withdrawal_id"] else ("MANUAL" if actor else "LIST_UPDATE")
        r = db.run("sanctions_rescreen", lambda cur, t=t, trigger=trigger: screen(cur, t["crm_account_id"], trigger, t["withdrawal_id"], actor),
                   actor, str(t["crm_account_id"]), serializable=False)
        n += 1
        hits += r == "MATCH"
    with db.tx() as cur:
        cur.execute("SELECT fn_sanctions_rescreen_done(%s, %s)", (vid, n))
    return {"version": lst["version"], "screened": n, "matches": hits}


def maybe_rescreen():
    """Bildirim işçisi her turda çağırır; 15 dakikada bir sürüm sorulur, yalnız taranmamış hesap varsa iş yapılır."""
    global _last_run
    if _last_run and time.monotonic() - _last_run < EVERY_SECONDS:
        return
    _last_run = time.monotonic()
    try:
        out = rescreen()
        if out["screened"]:
            log.info("yaptırım yeniden taraması: %s", out)
    except Exception:  # noqa: BLE001 — tarama hatası bildirim işçisini durdurmasın
        log.exception("yaptırım taraması çalıştırılamadı")
