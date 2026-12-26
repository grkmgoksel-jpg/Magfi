"""Yönetim paneli: platform özeti, topluluk doğrulama, hata günlüğü, denetim izi (denetçi de okur)."""
from decimal import Decimal

from fastapi import APIRouter, Form, Request
from fastapi.responses import HTMLResponse, Response

from .. import db
from ..config import settings
from ..services import documents, edoc, transfer
from ..summary import Summary
from ..web import parse_amount, redirect, render, require_page

router = APIRouter(prefix="/yonetim")


@router.get("", response_class=HTMLResponse)
def dashboard(request: Request):
    require_page(request, "/yonetim")
    stats = db.one("""SELECT (SELECT count(*) FROM crm_account WHERE role='ADVERTISER') AS advertisers,
                             (SELECT count(*) FROM crm_account WHERE role='COMMUNITY_OWNER') AS owners,
                             (SELECT count(*) FROM community WHERE is_active) AS communities,
                             (SELECT count(*) FROM community WHERE verification_status='PENDING') AS pending,
                             (SELECT count(*) FROM campaign WHERE status='ACTIVE') AS campaigns,
                             (SELECT count(*) FROM error_log WHERE occurred_at > now() - interval '24 hours') AS errors24""")
    users = db.query("""SELECT c.display_name, c.role, c.b2b_status, j.name AS country
                          FROM crm_account c JOIN jurisdiction j ON j.jurisdiction_id = c.country_id
                         ORDER BY c.crm_account_id DESC LIMIT 10""")
    errors = db.query("SELECT * FROM v_error_summary_24h ORDER BY occurrences DESC LIMIT 8")
    return render(request, "admin/dashboard.html", stats=stats, users=users, errors=errors)


# ---------- Topluluk sahipliği doğrulaması (botla doğrulanamayan platformlar) ----------
@router.get("/topluluklar", response_class=HTMLResponse)
def communities(request: Request):
    require_page(request, "/yonetim/topluluklar")
    rows = db.query("""SELECT c.*, o.display_name AS owner, r.display_name AS reviewer, j.name AS country,
                              split_part(p.post_url_example, '{id}', 1) || c.external_id AS url
                         FROM community c JOIN platform p USING (platform_code) JOIN crm_account o ON o.crm_account_id = c.owner_id
                         JOIN jurisdiction j ON j.jurisdiction_id = c.country_id
                         LEFT JOIN crm_account r ON r.crm_account_id = c.reviewed_by
                        WHERE p.ownership_check = 'CODE' AND (c.verification_status = 'PENDING' OR c.reviewed_at IS NOT NULL)
                        ORDER BY COALESCE(c.reviewed_at, c.requested_at) DESC LIMIT 200""")
    return render(request, "admin/communities.html", pending=[r for r in rows if r["verification_status"] == "PENDING"][::-1],
                  done=[r for r in rows if r["verification_status"] != "PENDING"][:30])


# ---------- Şüpheli işlemler (FR-38, FR-60) ----------
@router.get("/supheli", response_class=HTMLResponse)
def aml_cases(request: Request):
    require_page(request, "/yonetim/supheli")
    rows = db.query("""SELECT a.*, host(a.client_ip) AS ip, c.display_name, r.display_name AS reviewer,
                              (SELECT string_agg(x, ', ') FROM jsonb_array_elements_text(a.details -> 'countries') x) AS countries,
                              jsonb_array_length(COALESCE(a.details -> 'topups', '[]')) AS attempts,
                              (SELECT string_agg(m ->> 'ref', ', ') FROM jsonb_array_elements(COALESCE(a.details -> 'matches', '[]')) m) AS refs,
                              a.details ->> 'list' AS list_version,
                              jsonb_array_length(COALESCE(a.details -> 'held_withdrawals', '[]')) AS held,
                              (a.details ->> 'withdrawn')::numeric AS withdrawn, (a.details ->> 'inflow')::numeric AS inflow,
                              a.details ->> 'currency' AS cycle_currency, a.details ->> 'accounts' AS bank_accounts,
                              (SELECT count(*) FROM topup t WHERE t.hold_case_id = a.aml_case_id AND t.status = 'ON_HOLD') AS held_topups,
                              q.status AS str_status, q.external_ref AS str_ref, q.prepared_at IS NOT NULL AS str_ready
                         FROM aml_case a JOIN crm_account c USING (crm_account_id)
                         LEFT JOIN crm_account r ON r.crm_account_id = a.reviewed_by
                         LEFT JOIN external_compliance_queue q ON q.queue_id = a.str_queue_id
                        ORDER BY (a.status IN ('OPEN','UNDER_REVIEW')) DESC, a.opened_at DESC LIMIT 100""")
    lists = db.query("""SELECT provider, version, published_at, seen_at, rescreened_at, rescreened_count
                          FROM sanctions_list_version ORDER BY seen_at DESC LIMIT 3""")
    sources = {r["source_code"]: r for r in db.query("SELECT source_code, entry_count, checked_at, checked_at < now() - INTERVAL '3 days' AS stale "
                                                     "FROM sanctions_source")}
    return render(request, "admin/aml.html", rows=rows, lists=lists, sources=sources,
                  public_lists=not settings.sanctions_url and settings.sanctions_source != "test")


@router.post("/supheli/yaptirim-tara")
def sanctions_rescreen(request: Request):
    """FR-36: güncel liste sürümüyle taranmamış hesapları ve taranamamış bekleyen çekimleri hemen tarar."""
    from ..services import sanctions
    u = require_page(request, "/yonetim/supheli", write=True)
    out = sanctions.rescreen(actor=u["id"])
    if out["version"] is None:
        return redirect("/yonetim/supheli", "warning", "Yaptırım listesi servisine şu an ulaşılamıyor; daha sonra yeniden deneyin.")
    if out["matches"]:
        return redirect("/yonetim/supheli", "danger", "Yaptırım taraması tamamlandı; eşleşen hesaplar için uyum vakası açıldı.")
    return redirect("/yonetim/supheli", "success", "Yaptırım taraması tamamlandı; yeni eşleşme yok.")


@router.post("/supheli/{cid}/karar")
def aml_case_review(request: Request, cid: int, action: str = Form(...), note: str = Form("")):
    u = require_page(request, "/yonetim/supheli", write=True)
    db.run("aml_case_review", lambda cur: cur.execute("SELECT fn_aml_case_review(%s,%s,%s,%s)",
                                                       (cid, action, note[:500], u["id"])), u["id"], str(cid))
    msg = {"REVIEW": "Vaka incelemeye alındı.", "CLOSE": "Vaka kapatıldı: işlem gerekmiyor.",
           "REPORT": "Vaka şüpheli işlem bildirimi olarak kuyruğa alındı."}.get(action, "")
    return redirect("/yonetim/supheli", "danger" if action == "REPORT" else "success", msg)


@router.get("/supheli/{cid}/bildirim.xml")
def aml_report_file(request: Request, cid: int):
    """FR-60: mali istihbarat birimine verilecek dosya. Kişisel veri içerir ve gizlidir; yalnız uyum ekibi ve yönetici indirir."""
    u = require_page(request, "/yonetim/supheli", write=True)
    r = db.one("SELECT str_queue_id AS q FROM aml_case WHERE aml_case_id = %s", (cid,))
    if not r or not r["q"]:
        return redirect("/yonetim/supheli", "warning", "Bu vaka için bildirim yok.")
    out, problems = edoc.build("STR-XML", edoc.job(r["q"]))
    if not out or problems:
        return redirect("/yonetim/supheli", "warning", problems[0])
    transfer.log_export("EDOCUMENT", f"STR_{cid}.xml", 1, u["id"])
    return Response(out, media_type="application/xml", headers={"Content-Disposition": f"attachment; filename=STR_{cid}.xml", "Cache-Control": "no-store"})


@router.post("/supheli/{cid}/bildirim")
def aml_report_result(request: Request, cid: int, result: str = Form(...), value: str = Form(...)):
    """Kuruma elle verilen bildirimin sonucu (canlı kullanım)."""
    u = require_page(request, "/yonetim/supheli", write=True)
    ok = result == "ok"
    db.run("edocument_result", lambda cur: cur.execute(
        "SELECT fn_edocument_manual_result((SELECT str_queue_id FROM aml_case WHERE aml_case_id = %s), %s::boolean, %s::text, %s::text, %s::bigint)",
        (cid, ok, value if ok else None, None if ok else value, u["id"])), u["id"], str(cid))
    return redirect("/yonetim/supheli", "success" if ok else "warning", "Bildirimin sonucu kaydedildi.")


# ---------- Kimlik onayı (FR-35) ----------
@router.get("/kimlik", response_class=HTMLResponse)
def kyc_queue(request: Request):
    require_page(request, "/yonetim/kimlik")
    pending = db.query("""SELECT c.crm_account_id, c.display_name, j.name AS country, c.kyc_status,
                                 (SELECT max(h.changed_at) FROM kyc_status_history h WHERE h.crm_account_id = c.crm_account_id) AS since
                            FROM crm_account c JOIN jurisdiction j ON j.jurisdiction_id = c.country_id
                           WHERE c.kyc_status = 'PENDING' ORDER BY since NULLS LAST LIMIT 50""")
    docs = db.query("""SELECT kyc_document_id, crm_account_id, doc_type, file_name, mime_type, size_bytes, uploaded_at
                         FROM kyc_document WHERE status = 'PENDING' AND crm_account_id = ANY(%s) ORDER BY doc_type""",
                    ([p["crm_account_id"] for p in pending],))
    recent = db.query("""SELECT h.*, c.display_name, r.display_name AS reviewer FROM kyc_status_history h
                           JOIN crm_account c ON c.crm_account_id = h.crm_account_id
                           LEFT JOIN crm_account r ON r.crm_account_id = h.changed_by
                          WHERE h.new_status IN ('VERIFIED','REJECTED') ORDER BY h.changed_at DESC LIMIT 15""")
    residency = db.query("""SELECT r.residency_certificate_id, r.document_ref, r.document_file_id, lower(r.valid_period) AS valid_from, upper(r.valid_period) - 1 AS valid_to,
                                   j.iso_country_code, c.display_name, c.crm_account_id FROM residency_certificate r
                              JOIN jurisdiction j ON j.jurisdiction_id = r.country_id JOIN crm_account c USING (crm_account_id)
                             WHERE r.review_status = 'PENDING' ORDER BY r.residency_certificate_id LIMIT 50""")
    thresholds = db.query("""SELECT k.*, j.name FROM kyc_country_threshold k JOIN jurisdiction j USING (jurisdiction_id) ORDER BY j.name""")
    general = db.query("SELECT currency_code, amount FROM kyc_withdrawal_threshold ORDER BY currency_code")
    countries = db.query("SELECT jurisdiction_id, name FROM jurisdiction WHERE level = 'COUNTRY' AND is_active ORDER BY name")
    currencies = [r["currency_code"] for r in db.query("SELECT currency_code FROM currency WHERE is_active ORDER BY currency_code")]
    return render(request, "admin/kyc.html", residency=residency, pending=pending, docs=docs, recent=recent, thresholds=thresholds,
                  general=general, countries=countries, currencies=currencies)


@router.post("/kimlik/esik")
def kyc_threshold(request: Request, jurisdiction_id: int = Form(...), currency: str = Form("USD"), amount: str = Form(""),
                  window_days: int = Form(30), reason: str = Form("")):
    """FR-35: ülkeye özel KYC çekim eşiği. Tutar boşsa ülkenin eşiği kalkar, genel eşik geçerli olur."""
    u = require_page(request, "/yonetim/kimlik", write=True)
    value = parse_amount(amount) if amount.strip() else None
    if amount.strip() and (value is None or value <= 0):
        return redirect("/yonetim/kimlik#thresholds", "warning", "Eşik sıfırdan büyük bir tutar olmalı.")
    db.run("kyc_country_threshold", lambda cur: cur.execute("SELECT fn_kyc_country_threshold_set(%s::bigint, %s::text, %s::numeric, %s::int, %s::bigint)",
           (jurisdiction_id, currency, value, window_days, u["id"])), u["id"], reason=reason)
    return redirect("/yonetim/kimlik#thresholds", "success", "KYC eşiği kaydedildi; yalnız sonraki çekimleri etkiler.")


@router.get("/kimlik/belge/{did}")
def kyc_document(request: Request, did: int):
    u = require_page(request, "/yonetim/kimlik")
    d = db.one("""SELECT file_name, mime_type, pgp_sym_decrypt_bytea(fn_pii(content_enc), fn_data_key()) AS content
                    FROM kyc_document WHERE kyc_document_id=%s""", (did,), actor=u["id"])
    if d is None:
        return redirect("/yonetim/kimlik", "warning", "Belge bulunamadı.")
    return documents.response(f"kyc-{did}", d["mime_type"], bytes(d["content"]))


@router.get("/kimlik/dosya/{fid}")
def document_file(request: Request, fid: int):
    u = require_page(request, "/yonetim/kimlik")
    return documents.open_file(fid, u["id"]) or redirect("/yonetim/kimlik", "warning", "Belge bulunamadı.")


@router.post("/kimlik/mukimlik/{cid}/karar")
def residency_review(request: Request, cid: int, approve: str = Form(...), note: str = Form("")):
    """FR-30: mukimlik belgesi onaylanınca anlaşma (DTT) oranı uygulanır."""
    u = require_page(request, "/yonetim/kimlik", write=True)
    ok = approve == "1"
    db.run("residency_review", lambda cur: cur.execute("SELECT fn_residency_review(%s::bigint, %s::boolean, %s::text, %s::bigint)", (cid, ok, note[:300], u["id"])), u["id"], str(cid))
    return redirect("/yonetim/kimlik#residency", "success" if ok else "info",
                    "Mukimlik belgesi onaylandı; sonraki ödemelerde anlaşma oranı uygulanır." if ok else "Belge reddedildi; kullanıcıya gerekçe bildirildi.")


@router.post("/kimlik/{acct}/karar")
def kyc_review(request: Request, acct: int, approve: str = Form(...), note: str = Form("")):
    u = require_page(request, "/yonetim/kimlik", write=True)
    ok = approve == "1"
    db.run("kyc_review", lambda cur: cur.execute("SELECT fn_kyc_review(%s,%s,%s,%s)", (acct, ok, note[:300], u["id"])), u["id"])
    return redirect("/yonetim/kimlik", "success" if ok else "info",
                    "Kimlik belgeleri onaylandı; hesap eşik üzerinde çekim yapabilir." if ok else "Belgeler reddedildi; kullanıcıya gerekçe bildirildi.")


# ---------- Müşteriler (FR-34, FR-06): segment, vergi profili, risk puanı ve değişiklik tarihçesi ----------
KYC_FILTER = ("NONE", "PENDING", "VERIFIED", "REJECTED")


@router.get("/musteriler", response_class=HTMLResponse)
def customers(request: Request):
    require_page(request, "/yonetim/musteriler")
    q = request.query_params
    f = {"ara": q.get("ara", "").strip()[:80], "segment": q.get("segment", "")[:40],
         "kyc": q.get("kyc") if q.get("kyc") in KYC_FILTER else "", "rol": q.get("rol") if q.get("rol") in ("ADVERTISER", "COMMUNITY_OWNER") else ""}
    rows = db.query("""SELECT c.crm_account_id, c.display_name, c.role, c.b2b_status, c.segment, c.kyc_status, c.risk_score, j.name AS country,
                              count(*) OVER () AS total
                         FROM crm_account c JOIN jurisdiction j ON j.jurisdiction_id = c.country_id
                        WHERE c.role IN ('ADVERTISER','COMMUNITY_OWNER') AND c.anonymized_at IS NULL
                          AND (%(ara)s = '' OR c.display_name ILIKE '%%' || %(ara)s || '%%' OR c.crm_account_id::text = %(ara)s)
                          AND (%(segment)s = '' OR c.segment = %(segment)s) AND (%(kyc)s = '' OR c.kyc_status = %(kyc)s)
                          AND (%(rol)s = '' OR c.role = %(rol)s)
                        ORDER BY c.risk_score DESC NULLS LAST, c.crm_account_id DESC LIMIT 100""", f)
    segments = [r["segment"] for r in db.query("SELECT DISTINCT segment FROM crm_account WHERE role IN ('ADVERTISER','COMMUNITY_OWNER') ORDER BY 1")]
    return render(request, "admin/customers.html", rows=rows, f=f, segments=segments, rules=db.query("SELECT * FROM risk_rule ORDER BY points DESC, factor"),
                  factors=RISK_TR, total=rows[0]["total"] if rows else 0)


RISK_TR = {"KYC_NONE": "Kimliği doğrulanmamış topluluk sahibi", "KYC_REJECTED": "Kimlik belgesi reddedilmiş", "NEW_ACCOUNT": "Hesap 30 günden yeni",
           "AML_OPEN": "Açık şüpheli işlem vakası", "AML_REPORTED": "Bildirilmiş şüpheli işlem", "SANCTIONS": "Yaptırım listesi eşleşmesi",
           "CHARGEBACK": "Son bir yılda ters ibraz", "DEBT": "Magfi'ye borç"}


@router.get("/musteriler/{acct}", response_class=HTMLResponse)
def customer(request: Request, acct: int):
    u = require_page(request, "/yonetim/musteriler")
    c = db.one("""SELECT c.crm_account_id, c.display_name, c.role, c.party_type, c.b2b_status, c.segment, c.kyc_status, c.risk_score, c.residency_region,
                         c.created_at, j.name AS country, t.name AS tax_residence, c.tax_number_hash IS NOT NULL AS has_tax_no,
                         (SELECT h.result FROM tax_id_validation_history h WHERE h.crm_account_id = c.crm_account_id ORDER BY h.checked_at DESC LIMIT 1) AS tax_check
                    FROM crm_account c JOIN jurisdiction j ON j.jurisdiction_id = c.country_id
                    LEFT JOIN jurisdiction t ON t.jurisdiction_id = c.tax_residence_country_id
                   WHERE c.crm_account_id = %s AND c.role IN ('ADVERTISER','COMMUNITY_OWNER')""", (acct,))
    if not c:
        return redirect("/yonetim/musteriler", "warning", "Müşteri bulunamadı.")
    wallets = db.query("SELECT currency_code, available_balance, held_balance, receivable_balance FROM wallet WHERE crm_account_id = %s ORDER BY 1", (acct,))
    history = db.query("""SELECT h.*, r.display_name AS actor FROM v_customer_history h LEFT JOIN crm_account r ON r.crm_account_id = h.changed_by
                           WHERE h.crm_account_id = %s ORDER BY h.changed_at DESC LIMIT 50""", (acct,))
    segments = [r["segment"] for r in db.query("SELECT DISTINCT segment FROM commission_rule WHERE valid_period @> current_date ORDER BY 1")]
    return render(request, "admin/customer.html", c=c, wallets=wallets, history=history, segments=segments, labels=RISK_TR,
                  factors=db.query("SELECT * FROM fn_risk_factors(%s)", (acct,)), can_segment=u["role"] in ("PLATFORM_ADMIN", "FINANCE"))


@router.post("/musteriler/{acct}/segment")
def customer_segment(request: Request, acct: int, segment: str = Form(...), reason: str = Form("")):
    u = require_page(request, "/yonetim/musteriler", write=True)
    back = f"/yonetim/musteriler/{acct}"
    if len(reason.strip()) < 3:
        return redirect(back, "warning", db.user_message("MG084"))
    db.run("customer_segment", lambda cur: cur.execute("SELECT fn_account_set_segment(%s::bigint, %s::text, %s::bigint)", (acct, segment, u["id"])),
           u["id"], str(acct), reason=reason)
    return redirect(back, "success", "Segment değişti; sonraki işlemlerde bu segmentin komisyon kuralı uygulanır.")


@router.post("/musteriler/{acct}/risk")
def customer_risk(request: Request, acct: int):
    u = require_page(request, "/yonetim/musteriler", write=True)
    db.run("customer_risk", lambda cur: cur.execute("SELECT fn_risk_refresh(%s::bigint)", (acct,)), u["id"], str(acct))
    return redirect(f"/yonetim/musteriler/{acct}", "success", "Risk puanı yeniden hesaplandı.")


@router.post("/risk-kurali/{factor}")
def risk_rule(request: Request, factor: str, points: str = Form(...), max_points: str = Form(...), reason: str = Form("")):
    u = require_page(request, "/yonetim/musteriler", write=True)

    def work(cur):
        cur.execute("SELECT fn_risk_rule_set(%s::text, %s::numeric, %s::numeric, %s::bigint)", (factor, parse_amount(points), parse_amount(max_points), u["id"]))
        cur.execute("SELECT fn_risk_refresh()")
    db.run("risk_rule_set", work, u["id"], factor, reason=reason)
    return redirect("/yonetim/musteriler#risk-rules", "success", "Risk kuralı kaydedildi ve puanlar yeniden hesaplandı.")


@router.post("/topluluklar/{cmid}/karar")
def community_review(request: Request, cmid: int, approve: str = Form(...), note: str = Form("")):
    u = require_page(request, "/yonetim/topluluklar", write=True)
    ok = approve == "1"
    db.run("community_review", lambda cur: cur.execute("SELECT fn_community_review(%s,%s,%s,%s)", (cmid, ok, note, u["id"])), u["id"])
    return redirect("/yonetim/topluluklar", "success" if ok else "info", "Topluluk onaylandı." if ok else "Başvuru reddedildi.")


# ---------- Veri koruma: veri sahibi başvuruları, anonimleştirme, ihlal kaydı (FR-61, FR-46, FR-45) ----------
@router.get("/veri-koruma", response_class=HTMLResponse)
def privacy(request: Request):
    u = require_page(request, "/yonetim/veri-koruma")
    requests_ = db.query("""SELECT * FROM v_dsr_queue
                             ORDER BY (status IN ('RECEIVED','IN_PROGRESS')) DESC, due_at LIMIT 100""")
    # İstenen yeni değer yalnız karar verecek kişiye gösterilir (denetçi görmez)
    wanted = [r["data_subject_request_id"] for r in requests_ if r["request_type"] == "RECTIFICATION" and r["status"] == "RECEIVED"]
    values = {}
    if wanted and u["role"] in ("PLATFORM_ADMIN", "COMPLIANCE"):
        values = {r["id"]: r["v"] for r in db.run("dsr_rectify_read", lambda cur: cur.execute(
            "SELECT id, fn_dsr_rectify_value(id, %s) AS v FROM unnest(%s::bigint[]) AS id", (u["id"], wanted)).fetchall(),
            u["id"], serializable=False)}
    breaches = db.query("SELECT * FROM v_breach_status ORDER BY (status <> 'CLOSED') DESC, detected_at DESC LIMIT 50")
    countries = db.query("""SELECT jurisdiction_id, name, breach_notify_hours FROM jurisdiction
                             WHERE level = 'COUNTRY' AND breach_notify_hours IS NOT NULL ORDER BY name""")
    return render(request, "admin/privacy.html", requests=requests_, rectify_values=values, breaches=breaches, countries=countries)


@router.post("/veri-koruma/basvuru/{rid}/karar")
def dsr_review(request: Request, rid: int, decision: str = Form(...), note: str = Form("")):
    u = require_page(request, "/yonetim/veri-koruma", write=True)
    r = db.run("dsr_review", lambda cur: cur.execute(
        """SELECT fn_dsr_review(%s,%s,%s,%s) AS s,
                  (SELECT request_type FROM data_subject_request WHERE data_subject_request_id = %s) AS kind""",
        (rid, "APPROVE" if decision == "1" else "REJECT", note[:500], u["id"], rid)).fetchone(), u["id"])
    st = "RECTIFIED" if r["s"] == "COMPLETED" and r["kind"] == "RECTIFICATION" else r["s"]
    msg = {"COMPLETED": "Başvuru tamamlandı; veri dökümü hazırlandı ve kişiye bildirildi.",
           "RECTIFIED": "Düzeltme talebi onaylandı ve kişiye bildirildi.",
           "IN_PROGRESS": "Silme başvurusu onaylandı. Anonimleştirmeyi ayrıca başlatın.",
           "REJECTED": "Başvuru reddedildi; gerekçe kişiye bildirildi."}[st]
    return redirect("/yonetim/veri-koruma", "info" if st == "REJECTED" else "success", msg)


@router.post("/veri-koruma/basvuru/{rid}/anonimlestir")
def dsr_anonymize(request: Request, rid: int, confirm: str = Form("")):
    u = require_page(request, "/yonetim/veri-koruma", write=True)
    if confirm != "ANONIMLESTIR":
        return redirect("/yonetim/veri-koruma", "warning", "Onay için kutuya ANONIMLESTIR yazın; bu işlem geri alınamaz.")
    st = db.run("dsr_anonymize", lambda cur: cur.execute("SELECT fn_dsr_anonymize(%s,%s) AS s", (rid, u["id"])).fetchone()["s"], u["id"])
    return redirect("/yonetim/veri-koruma", "success",
                    "Kişisel veriler anonimleştirildi." if st == "COMPLETED"
                    else "Kişisel veriler anonimleştirildi; yasal saklama süresindeki finansal kayıtlar takma adla korunuyor.")


@router.get("/veri-koruma/basvuru/{rid}.json")
def dsr_export_admin(request: Request, rid: int):
    u = require_page(request, "/yonetim/veri-koruma", write=True)
    return _dsr_json(rid, u["id"])


def _dsr_json(rid: int, actor: int) -> Response:
    data = db.run("dsr_export", lambda cur: cur.execute("SELECT fn_dsr_export_get(%s,%s)::text AS j", (rid, actor)).fetchone()["j"],
                  actor, serializable=False)
    return Response(data, media_type="application/json",
                    headers={"Content-Disposition": f'attachment; filename="magfi-veri-dokumu-{rid}.json"', "Cache-Control": "no-store",
                             "X-Content-Type-Options": "nosniff"})


@router.post("/veri-koruma/ihlal")
def breach_open(request: Request, jurisdiction_id: int = Form(...), detected_at: str = Form(...),
                description: str = Form(""), affected: int = Form(0)):
    u = require_page(request, "/yonetim/veri-koruma", write=True)
    db.run("breach_open", lambda cur: cur.execute(
        "SELECT fn_breach_open(%s, (%s::timestamp AT TIME ZONE 'Europe/Istanbul'), %s, %s, %s)",
        (jurisdiction_id, detected_at, description[:1000], max(affected, 0), u["id"])), u["id"])
    return redirect("/yonetim/veri-koruma", "success", "İhlal kaydı açıldı; bildirim süresi işlemeye başladı.")


@router.post("/veri-koruma/ihlal/{bid}/bildirildi")
def breach_notified(request: Request, bid: int, reference: str = Form("")):
    u = require_page(request, "/yonetim/veri-koruma", write=True)
    in_time = db.run("breach_notified", lambda cur: cur.execute("SELECT fn_breach_notified(%s,%s,%s) AS t",
                                                                 (bid, reference[:100], u["id"])).fetchone()["t"], u["id"])
    return redirect("/yonetim/veri-koruma", "success" if in_time else "warning",
                    "Otoriteye bildirim kaydedildi." if in_time else "Bildirim kaydedildi; yasal süre aşılmıştı.")


@router.post("/veri-koruma/ihlal/{bid}/kapat")
def breach_close(request: Request, bid: int, note: str = Form("")):
    u = require_page(request, "/yonetim/veri-koruma", write=True)
    db.run("breach_close", lambda cur: cur.execute("SELECT fn_breach_close(%s,%s,%s)", (bid, note[:500], u["id"])), u["id"])
    return redirect("/yonetim/veri-koruma", "success", "İhlal kaydı kapatıldı.")


def _metric_values():
    """Alarm ölçütlerinin şu anki değerleri. Mutabakat ölçütü bütün defteri okur."""
    return {r["metric_code"]: r["value"] for r in
            db.query("SELECT metric_code, fn_metric_value(metric_code, window_minutes) AS value FROM alarm_threshold", heavy=db.JOB)}


METRICS = Summary("alarm", _metric_values)


@router.get("/hatalar", response_class=HTMLResponse)
def errors(request: Request):
    require_page(request, "/yonetim/hatalar")
    rows = db.query("""SELECT e.*, c.name, c.message_tr, a.display_name FROM error_log e LEFT JOIN error_code c USING (sqlstate)
                         LEFT JOIN crm_account a ON a.crm_account_id = e.crm_account_id ORDER BY e.error_log_id DESC LIMIT 200""")
    summary = db.query("SELECT * FROM v_error_summary_24h ORDER BY occurrences DESC")
    codes = db.query("SELECT * FROM error_code ORDER BY sqlstate")
    values = METRICS.get() or {}
    alarms = [{**a, "value": values.get(a["metric_code"])} for a in
              db.query("SELECT * FROM v_alarm_status ORDER BY (alarm_id IS NULL), metric_code")]
    history = db.query("SELECT * FROM alarm ORDER BY alarm_id DESC LIMIT 20")
    breakers = db.query("SELECT * FROM v_breaker_status ORDER BY (state = 'CLOSED'), service_code")
    return render(request, "admin/errors.html", rows=rows, summary=summary, codes=codes, alarms=alarms, history=history,
                  metric_tr=METRIC_TR, breakers=breakers, operation_tr=OPERATION_TR,
                  latency=db.query("SELECT * FROM v_operation_latency ORDER BY operation"))


# NFR-13: ölçüt adları ve birimleri
METRIC_TR = {"OUTBOX_PENDING": ("Outbox birikimi", "kayıt"), "NOTIFY_LAG": ("Bildirim gecikmesi", "dakika"),
             "ERROR_RATE": ("Sistem hatası", "adet"), "FX_RATE_AGE": ("Son kur çekimi", "dakika"),
             "RECON_ROWS": ("Mutabakat sapması", "satır"), "BREAKER_OPEN": ("Açık devre kesici", "servis"),
             "LATENCY_P95": ("Kritik işlem süresi (p95)", "ms")}
OPERATION_TR = {"TOPUP": "Yükleme", "SPEND": "Harcama", "WITHDRAWAL": "Çekim"}


@router.post("/hatalar/devre/{service}")
def breaker_reset(request: Request, service: str):
    """NFR-10: servis düzeldiyse yönetici devreyi beklemeden kapatır."""
    u = require_page(request, "/yonetim/hatalar", write=True)
    db.run("breaker_reset", lambda cur: cur.execute("SELECT fn_breaker_reset(%s,%s)", (service, u["id"])), u["id"])
    return redirect("/yonetim/hatalar#breakers", "success", "Devre kapatıldı; servis bir sonraki turda yeniden denenecek.")


@router.post("/hatalar/esik/{metric}")
def alarm_threshold(request: Request, metric: str, threshold: Decimal = Form(...), window: int = Form(0), active: str = Form(""),
                    reason: str = Form("")):
    """NFR-13: eşik veridir; değişiklik denetim izine yazılır."""
    u = require_page(request, "/yonetim/hatalar", write=True)
    db.run("alarm_threshold", lambda cur: cur.execute(
        "SELECT fn_alarm_threshold_set(%s::text, %s::numeric, %s::int, %s::boolean, %s::bigint)",
        (metric, threshold, window, active == "1", u["id"])), u["id"], reason=reason)
    return redirect("/yonetim/hatalar", "success", "Eşik güncellendi; değişiklik denetim izine yazıldı.")


@router.post("/hatalar/kontrol")
def alarm_check(request: Request):
    u = require_page(request, "/yonetim/hatalar", write=True)
    # Mutabakat ölçütü bütün defteri okur: SERIALIZABLE olsaydı o sıradaki ödemelerle çakışırdı (NFR-03)
    db.run("alarm_check", lambda cur: cur.execute("SELECT fn_alarm_check()"), u["id"], serializable=False, heavy=db.SCREEN)
    return redirect("/yonetim/hatalar", "success", "Eşikler ölçüldü.")


AUDIT_PAGE = 50  # her satırın şifresi tek tek çözülür; sayfa kısa tutulursa hızlı açılır


@router.get("/denetim", response_class=HTMLResponse)
def audit(request: Request, sayfa: str = "1"):
    require_page(request, "/yonetim/denetim")
    page = max(1, int(sayfa)) if sayfa.isdecimal() and len(sayfa) <= 6 else 1
    rows = db.query("""SELECT a.audit_log_id, a.table_name, a.record_id, a.action, a.changed_at, a.reason, c.display_name,
                              fn_try_decrypt(a.new_value_enc, %s) AS new_value
                         FROM (SELECT * FROM audit_log WHERE table_name <> 'error_code'
                                ORDER BY audit_log_id DESC LIMIT %s OFFSET %s) a
                         LEFT JOIN crm_account c ON c.crm_account_id = a.changed_by ORDER BY a.audit_log_id DESC""",
                    (settings.audit_key, AUDIT_PAGE + 1, (page - 1) * AUDIT_PAGE))
    return render(request, "admin/audit.html", rows=rows[:AUDIT_PAGE], page=page, has_next=len(rows) > AUDIT_PAGE)
