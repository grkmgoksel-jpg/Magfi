"""Yönetim paneli: platform özeti, topluluk doğrulama, hata günlüğü, denetim izi (denetçi de okur)."""
from fastapi import APIRouter, Form, Request
from fastapi.responses import HTMLResponse

from .. import db
from ..config import settings
from ..web import redirect, render, require_page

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


@router.post("/topluluklar/{cmid}/karar")
def community_review(request: Request, cmid: int, approve: str = Form(...), note: str = Form("")):
    u = require_page(request, "/yonetim/topluluklar", write=True)
    ok = approve == "1"
    db.run("community_review", lambda cur: cur.execute("SELECT fn_community_review(%s,%s,%s,%s)", (cmid, ok, note, u["id"])), u["id"])
    return redirect("/yonetim/topluluklar", "success" if ok else "info", "Topluluk onaylandı." if ok else "Başvuru reddedildi.")


@router.get("/hatalar", response_class=HTMLResponse)
def errors(request: Request):
    require_page(request, "/yonetim/hatalar")
    rows = db.query("""SELECT e.*, c.name, c.message_tr, a.display_name FROM error_log e LEFT JOIN error_code c USING (sqlstate)
                         LEFT JOIN crm_account a ON a.crm_account_id = e.crm_account_id ORDER BY e.error_log_id DESC LIMIT 200""")
    summary = db.query("SELECT * FROM v_error_summary_24h ORDER BY occurrences DESC")
    codes = db.query("SELECT * FROM error_code ORDER BY sqlstate")
    return render(request, "admin/errors.html", rows=rows, summary=summary, codes=codes)


@router.get("/denetim", response_class=HTMLResponse)
def audit(request: Request):
    require_page(request, "/yonetim/denetim")
    rows = db.query("""SELECT a.audit_log_id, a.table_name, a.record_id, a.action, a.changed_at, a.reason, c.display_name,
                              fn_try_decrypt(a.new_value_enc, %s) AS new_value,
                              fn_try_decrypt(a.old_value_enc, %s) AS old_value
                         FROM audit_log a LEFT JOIN crm_account c ON c.crm_account_id = a.changed_by
                        WHERE a.table_name <> 'error_code' ORDER BY a.audit_log_id DESC LIMIT 100""",
                    (settings.audit_key, settings.audit_key))
    return render(request, "admin/audit.html", rows=rows)
