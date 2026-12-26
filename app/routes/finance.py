"""Finans paneli: özet, kurlar (TCMB), kurallar, yevmiye, dönemler, mutabakat, ekstre, raporlar, e-belge. Denetçi salt okur."""
import datetime as dt
import io
import json
import logging
import threading
import zipfile
from decimal import Decimal, InvalidOperation

from fastapi import APIRouter, File, Form, Request, UploadFile
from fastapi.responses import HTMLResponse, Response

from .. import db
from ..access import can
from ..services import documents, edoc, fx_auto, fx_central, reminders, transfer, withholding
from ..summary import Summary
from ..web import TXN_TR, monthly_chart, parse_amount, redirect, render, require_page

log = logging.getLogger("magfi.finance")

router = APIRouter(prefix="/finans")
XLSX = "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet"


RECON_CACHE_SECONDS = 30   # ana sayfada bu kadar saniyelik mutabakat yeter; mutabakat sayfası her açılışta yeniden denetler
LEDGER_VIEWS = {"wallet": "v_recon_wallet_ledger", "escrow": "v_recon_escrow", "journal": "v_recon_journal_balance"}


def _ledger_checks():
    """DR-09: bütün defteri okuyan mutabakatlar, her birinden en çok 1.000 sapan satır. Sınır denetimden sonra uygulanır:
    içeride olsa planlayıcı ilk satırları bulmaya göre plan seçer, sapma yokken bütün defteri satır satır gezerdi."""
    with db.tx(heavy=db.JOB) as cur:
        return {k: cur.execute(f"WITH x AS MATERIALIZED (SELECT * FROM {v}) SELECT * FROM x LIMIT 1000").fetchall()
                for k, v in LEDGER_VIEWS.items()}


def _totals():
    """Ana sayfanın bütün işlemlerden ve defterden topladığı sayılar."""
    with db.tx(heavy=db.JOB) as cur:
        return {
            "kpi": cur.execute("""SELECT currency_code,
                             sum(amount) FILTER (WHERE transaction_type='TOPUP') AS topup,
                             sum(amount - corrected_amount) FILTER (WHERE transaction_type='PAYOUT') AS payout,
                             count(*) AS txns FROM financial_transaction WHERE status='POSTED' GROUP BY 1 ORDER BY 1""").fetchall(),
            "balances": cur.execute("""SELECT a.account_type, a.currency_code, sum(l.credit - l.debit) AS bal
                             FROM ledger_line l JOIN account a USING (account_id)
                            WHERE a.account_type IN ('COMMISSION_INCOME','FEE_INCOME','TAX_PAYABLE','ESCROW')
                            GROUP BY 1, 2 ORDER BY 1, 2""").fetchall(),
            "monthly": cur.execute("""SELECT date_trunc('month', occurred_at) AS m, count(*) AS v FROM financial_transaction
                           WHERE occurred_at >= date_trunc('month', now()) - INTERVAL '5 months' GROUP BY 1""").fetchall()}


LEDGER_CHECKS, TOTALS = Summary("mutabakat", _ledger_checks), Summary("finans", _totals)


@router.get("", response_class=HTMLResponse)
def dashboard(request: Request):
    require_page(request, "/finans")
    checks = LEDGER_CHECKS.get(RECON_CACHE_SECONDS)
    totals = TOTALS.get() or {"kpi": [], "balances": [], "monthly": []}
    stats = db.one("""SELECT (SELECT count(*) FROM campaign WHERE status='ACTIVE') AS campaigns,
                             (SELECT count(*) FROM accounting_period WHERE status='OPEN' AND period @> current_date) AS open_period,
                             (SELECT count(*) FROM external_compliance_queue WHERE status IN ('PENDING','SENT')) AS outbox""")
    recent = db.query("""SELECT f.occurred_at, f.transaction_type, f.amount, f.currency_code, a.display_name AS adv, o.display_name AS own
                           FROM financial_transaction f LEFT JOIN crm_account a ON a.crm_account_id=f.advertiser_id
                           LEFT JOIN crm_account o ON o.crm_account_id=f.community_owner_id ORDER BY f.occurred_at DESC LIMIT 10""")
    bank = db.one("SELECT (SELECT count(*) FROM topup WHERE payment_method = 'BANK_TRANSFER' AND status = 'PENDING') AS incoming, "
                  "(SELECT count(*) FROM bank_order WHERE status IN ('READY','EXPORTED')) AS orders")
    return render(request, "fin/dashboard.html", bank=bank, kpi=totals["kpi"], balances=totals["balances"], totals_at=TOTALS.as_of, stats=stats,
                  drift=None if checks is None else sum(map(len, checks.values())), checks_at=LEDGER_CHECKS.as_of, recent=recent,
                  fx=fx_auto.staleness(), chart=monthly_chart("Aylık işlem sayısı", totals["monthly"], "işlem", digits=0))


# ---------- Kurlar (FR-15–17, FR-53, FR-66) ----------
# Kurlar sayfasında Türkçe arayüzde gösterilen ve aramada eşleşen Türkçe para birimi adları.
CURRENCY_TR = {"AED": "BAE Dirhemi", "AUD": "Avustralya Doları", "AZN": "Azerbaycan Manatı", "BRL": "Brezilya Reali",
               "CAD": "Kanada Doları", "CHF": "İsviçre Frangı", "CNY": "Çin Yuanı", "DKK": "Danimarka Kronu", "EUR": "Euro",
               "GBP": "İngiliz Sterlini", "JPY": "Japon Yeni", "KRW": "Güney Kore Wonu", "KWD": "Kuveyt Dinarı",
               "KZT": "Kazakistan Tengesi", "MXN": "Meksika Pesosu", "NOK": "Norveç Kronu", "PKR": "Pakistan Rupisi", "QAR": "Katar Riyali",
               "RON": "Rumen Leyi", "RUB": "Rus Rublesi", "SAR": "Suudi Arabistan Riyali", "SEK": "İsveç Kronu",
               "USD": "ABD Doları", "TRY": "Türk Lirası"}

@router.post("/kurlar/inceleme/{rate_id}")
def fx_review(request: Request, rate_id: int, accept: str = Form(...), reason: str = Form("")):
    """FR-53: önceki kurdan fazla sapan kur finansın kararıyla kullanıma alınır ya da reddedilir."""
    u = require_page(request, "/finans/kurlar", write=True)
    ok = accept == "1"
    db.run("fx_review", lambda cur: cur.execute("SELECT fn_fx_rate_review(%s::bigint, %s::boolean, %s::text, %s::bigint)", (rate_id, ok, reason, u["id"])),
           u["id"], str(rate_id), reason=reason)
    return redirect("/finans/kurlar#fx-review", "success" if ok else "info",
                    "Kur kabul edildi; dönüşümlerde kullanılacak." if ok else "Kur reddedildi; önceki geçerli kur kullanılmaya devam eder.")


@router.get("/kurlar", response_class=HTMLResponse)
def rates(request: Request):
    require_page(request, "/finans/kurlar")
    # Her kur çifti tek satır: güncel alış/satış, bir önceki bültenin alışı (değişim için), kaynak ve inceleme durumu.
    pairs = db.query("""WITH r AS (
                          SELECT r.*, p.provider_code, row_number() OVER (PARTITION BY r.base_currency, r.quote_currency, r.rate_type
                                                                          ORDER BY r.valid_from DESC) AS n
                            FROM fx_rate r JOIN fx_provider p USING (fx_provider_id) WHERE r.rate_type IN ('BUY','SELL') AND r.quote_currency = 'TRY')
                        SELECT r.base_currency, r.quote_currency, c.name,
                               max(r.rate) FILTER (WHERE r.rate_type='BUY' AND n=1)  AS buy,
                               max(r.rate) FILTER (WHERE r.rate_type='SELL' AND n=1) AS sell,
                               max(r.rate) FILTER (WHERE r.rate_type='BUY' AND n=2)  AS prev_buy,
                               max(r.provider_code) FILTER (WHERE n=1) AS provider_code,
                               max(r.valid_from) FILTER (WHERE n=1) AS valid_from,
                               max(r.review_status) FILTER (WHERE n=1 AND r.review_status <> 'ACCEPTED') AS review_status
                          FROM r LEFT JOIN currency c ON c.currency_code = r.base_currency
                         WHERE n <= 2
                         GROUP BY r.base_currency, r.quote_currency, c.name
                         ORDER BY r.base_currency, r.quote_currency""")
    cross = db.query("""SELECT DISTINCT ON (r.base_currency, r.quote_currency) r.*, p.provider_code, a.rate AS base_leg, b.rate AS quote_leg
                          FROM fx_rate r JOIN fx_provider p USING (fx_provider_id)
                          LEFT JOIN fx_rate a ON a.fx_rate_id = r.base_leg_rate_id LEFT JOIN fx_rate b ON b.fx_rate_id = r.quote_leg_rate_id
                         WHERE p.provider_code = 'INTERNAL'
                         ORDER BY r.base_currency, r.quote_currency, r.valid_from DESC""")
    jobs = db.query("""SELECT j.*, (SELECT json_agg(json_build_object('row', e.row_no, 'field', e.field_name, 'value', e.raw_value,
                                   'code', e.sqlstate, 'msg', e.message) ORDER BY e.row_no) FROM data_exchange_error e
                                   WHERE e.data_exchange_job_id=j.data_exchange_job_id) AS errors
                         FROM data_exchange_job j WHERE job_type='FX_RATES_TCMB' ORDER BY data_exchange_job_id DESC LIMIT 8""")
    review = db.query("SELECT * FROM v_fx_review ORDER BY valid_from DESC, base_currency LIMIT 100")
    fx, feeds = fx_auto.staleness(), fx_auto.feeds()
    fx["market_at"] = max(filter(None, (fx["market_at"], *(f["last_success_at"] for f in feeds if f["provider_code"] == "FRANKFURTER"))), default=None)
    summary = {"count": len(pairs), "pending": sum(1 for r in pairs if r["review_status"]),
               "sources": sorted({r["provider_code"] for r in pairs if r["provider_code"]}),
               "bulletin": max((r["valid_from"] for r in pairs if r["provider_code"] == "TCMB"), default=None)}
    market = {r["base_currency"]: r for r in db.query(
        """SELECT DISTINCT ON (r.base_currency) r.base_currency, r.rate, r.review_status FROM fx_rate r JOIN fx_provider p USING (fx_provider_id)
            WHERE p.provider_code = 'FRANKFURTER' AND r.quote_currency = 'TRY' ORDER BY r.base_currency, r.valid_from DESC""")}
    central = db.query("""SELECT DISTINCT ON (p.provider_code, r.base_currency) p.provider_code, r.base_currency, r.quote_currency, r.valid_from,
                                 COALESCE((SELECT x.rate FROM fx_rate x WHERE x.fx_provider_id = r.fx_provider_id AND x.base_currency = r.base_currency
                                              AND x.quote_currency = r.quote_currency AND x.valid_from = r.valid_from AND x.rate_type = 'SELL'), r.rate) AS sell,
                                 r.rate AS buy, r.review_status
                            FROM fx_rate r JOIN fx_provider p USING (fx_provider_id)
                           WHERE p.provider_code = ANY(%s) AND r.rate_type IN ('BUY','REFERENCE') AND r.base_currency IN ('USD','EUR','GBP','TRY')
                           ORDER BY p.provider_code, r.base_currency, r.valid_from DESC""", (list(fx_central.SOURCES),))
    summary["pending"] += sum(1 for r in central if r["review_status"] == "MANUAL_REVIEW")
    summary["pending"] += sum(1 for r in market.values() if r["review_status"] == "MANUAL_REVIEW")
    for r in pairs:
        m = market.get(r["base_currency"]) if r["quote_currency"] == "TRY" else None
        r["market"] = m["rate"] if m else None
        r["market_diff"] = (m["rate"] / ((r["buy"] + r["sell"]) / 2) - 1) * 100 if m and r["buy"] and r["sell"] else None
        r["name_tr"] = CURRENCY_TR.get(r["base_currency"])
    sources = db.query("""SELECT a.purpose, a.priority, a.valid_period, extract(epoch FROM a.max_rate_age)::int / 3600 AS hours, j.name AS country, p.provider_code
                            FROM fx_source_assignment a JOIN jurisdiction j USING (jurisdiction_id) JOIN fx_provider p USING (fx_provider_id)
                           WHERE COALESCE(upper(a.valid_period) > current_date, TRUE)
                           ORDER BY j.name, a.purpose DESC, a.priority, lower(a.valid_period)""")
    countries = db.query("SELECT jurisdiction_id, name FROM jurisdiction WHERE level='COUNTRY' AND is_active ORDER BY name")
    providers = db.query("SELECT fx_provider_id, provider_code FROM fx_provider WHERE provider_code <> 'INTERNAL' ORDER BY provider_code")
    currencies = db.query("""SELECT c.*, (SELECT count(*) FROM wallet w WHERE w.currency_code = c.currency_code) AS wallets
                               FROM currency c ORDER BY c.is_active DESC, c.currency_code""")
    for c in currencies:
        c["name_tr"] = CURRENCY_TR.get(c["currency_code"])
    return render(request, "fin/rates.html", review=review, currencies=currencies, pairs=pairs, cross=cross, central=central, jobs=jobs, fx=fx, feeds=feeds, summary=summary, sources=sources, countries=countries, providers=providers)


@router.post("/kurlar/kaynak")
def set_fx_source(request: Request, jurisdiction_id: int = Form(...), purpose: str = Form(...), priority: int = Form(...),
                  provider_id: str = Form(""), max_hours: int = Form(72), valid_from: dt.date = Form(...), reason: str = Form("")):
    """FR-16: ülke ve kullanım amacı için kur kaynağı ve öncelik sırası; eski atama silinmez, seçilen günde kapanır."""
    u = require_page(request, "/finans/kurlar", write=True)
    db.run("fx_source_set", lambda cur: cur.execute(
        "SELECT fn_fx_source_set(%s::bigint, %s::text, %s::int, %s::bigint, %s::int, %s::date, %s::bigint)",
        (jurisdiction_id, purpose, priority, int(provider_id) if provider_id.isdigit() else None, max_hours, valid_from, u["id"])), u["id"], reason=reason)
    return redirect("/finans/kurlar", "success", "Kur kaynağı ataması kaydedildi; seçilen tarihten sonraki dönüşümleri etkiler.")


@router.post("/kurlar/para-birimi")
def set_currency(request: Request, code: str = Form(...), numeric: str = Form(...), name: str = Form(...), minor_unit: int = Form(...),
                 active: str = Form(""), reason: str = Form("")):
    """FR-01, FR-14: para birimi ekler, günceller, pasife alır ya da yeniden açar; kuralları veritabanı denetler."""
    u = require_page(request, "/finans/kurlar", write=True)
    db.run("currency_set", lambda cur: cur.execute(
        "SELECT fn_currency_set(%s::text, %s::text, %s::text, %s::int, %s::boolean, %s::bigint)",
        (code, numeric, name[:100], minor_unit, active == "1", u["id"])), u["id"], code.upper()[:3], reason=reason)
    return redirect("/finans/kurlar#currencies", "success", "Para birimi kaydedildi; değişiklik denetim izine yazıldı.")


@router.post("/kurlar/tcmb")
def rates_import(request: Request, source: str = Form("online")):
    """Bütün kur kaynakları o anda doğrudan kendi API'lerinden çekilir (TCMB, ECB, piyasa, BCB, BNR, NBK); dosya veya örnek kur yüklenemez."""
    u = require_page(request, "/finans/kurlar", write=True)
    if source != "online":
        return redirect("/finans/kurlar", "danger", "Geçersiz kur kaynağı.")
    try:
        result, failed = fx_auto.refresh_all(u["id"])
    except db.AppError:
        raise
    except Exception as e:  # noqa: BLE001
        ref = db.log_error("MG007", "tcmb_fetch", str(e), account=u["id"], handling="ALERT")
        return redirect("/finans/kurlar", "danger", f"TCMB'ye ulaşılamadı, biraz sonra tekrar deneyin. (Hata ref: #{ref})")
    if failed:
        return redirect("/finans/kurlar", "warning", f"{result}. Şu an ulaşılamayan kaynak: {', '.join(failed)}")
    return redirect("/finans/kurlar", "info" if "zaten" in result else "success", result + ". Piyasa kurları güncel.")


# ---------- Kurallar (FR-06, FR-22, FR-23, DR-05) ----------
@router.get("/kurallar", response_class=HTMLResponse)
def rules(request: Request):
    require_page(request, "/finans/kurallar")
    tax = db.query("SELECT t.*, j.iso_country_code FROM tax_rule t JOIN jurisdiction j USING (jurisdiction_id) ORDER BY rule_code, version")
    comm = db.query("SELECT c.*, j.iso_country_code FROM commission_rule c LEFT JOIN jurisdiction j USING (jurisdiction_id) "
                    "ORDER BY applies_to, segment, volume_range, valid_period")
    holds = db.query("""SELECT r.*, j.iso_country_code FROM payout_hold_rule r LEFT JOIN jurisdiction j USING (jurisdiction_id)
                        ORDER BY j.iso_country_code NULLS FIRST, r.segment NULLS FIRST, lower(r.valid_period)""")
    spread = db.query("""SELECT s.*, j.iso_country_code, j.name AS country_name FROM fx_spread_rule s
                          LEFT JOIN jurisdiction j USING (jurisdiction_id)
                         ORDER BY j.iso_country_code NULLS FIRST, s.segment NULLS FIRST, lower(s.valid_period)""")
    limits = db.query("""SELECT r.*, j.iso_country_code FROM limit_fee_rule r LEFT JOIN jurisdiction j USING (jurisdiction_id)
                          ORDER BY r.operation_type, r.currency_code, j.iso_country_code NULLS FIRST, r.segment, lower(r.valid_period)""")
    currencies = [r["currency_code"] for r in db.query("SELECT currency_code FROM currency WHERE is_active ORDER BY currency_code")]
    entity_rules = db.query("""SELECT r.*, le.legal_name, ja.iso_country_code AS adv_iso, jo.iso_country_code AS owner_iso
                                FROM entity_selection_rule r JOIN legal_entity le USING (legal_entity_id)
                                LEFT JOIN jurisdiction ja ON ja.jurisdiction_id = r.advertiser_country_id
                                LEFT JOIN jurisdiction jo ON jo.jurisdiction_id = r.owner_country_id
                               ORDER BY r.role, lower(r.valid_period), r.entity_rule_id""")
    psp_rules = db.query("SELECT * FROM psp_fee_rule ORDER BY fee_type DESC, currency_code, lower(valid_period)")
    doc_rules = db.query("""SELECT r.*, j.iso_country_code FROM payout_document_rule r LEFT JOIN jurisdiction j USING (jurisdiction_id)
                            ORDER BY j.iso_country_code NULLS FIRST, r.party_status NULLS FIRST, lower(r.valid_period)""")
    entities = db.query("""SELECT le.legal_entity_id, le.legal_name, le.address, j.iso_country_code, le.legal_entity_id = fn_default_entity() AS is_default
                            FROM legal_entity le JOIN jurisdiction j ON j.jurisdiction_id = le.registration_country_id
                           WHERE le.is_active ORDER BY le.legal_entity_id""")
    countries = db.query("SELECT jurisdiction_id, iso_country_code, name FROM jurisdiction WHERE level='COUNTRY' ORDER BY name")
    dtt_rates = db.query("""SELECT * FROM v_dtt_rates ORDER BY source_iso, residence_iso, lower(valid_period)""")
    formats = db.query("SELECT format_code, country_code, description FROM edocument_format WHERE kind = 'INVOICE' ORDER BY format_code")
    duties = db.query("""SELECT o.obligation_id, o.legal_entity_id, o.jurisdiction_id, o.is_tax_agent, o.needs_local_representative, o.einvoice_required,
                                o.einvoice_format, o.filing_method, o.interest_policy, o.tax_regime, o.valid_period,
                                (SELECT le.legal_name FROM legal_entity le WHERE le.legal_entity_id = o.legal_entity_id) AS entity, o.is_withholding_agent, j.name, j.iso_country_code,
                                o.registration_trigger, o.registration_status, o.registered_on, o.registration_due_on,
                                o.registration_threshold, COALESCE(o.threshold_currency, j.reporting_currency) AS threshold_currency, o.registration_warn_ratio,
                                (SELECT string_agg(DISTINCT t.tax_type, ',') FROM tax_rule t
                                  WHERE t.jurisdiction_id=o.jurisdiction_id AND t.valid_period @> current_date) AS tax_types
                           FROM entity_jurisdiction_obligation o JOIN jurisdiction j USING (jurisdiction_id)
                          WHERE o.valid_period @> current_date ORDER BY j.jurisdiction_id""")
    rounding = db.query("SELECT jurisdiction_id, name, rounding_mode, tax_id_valid_days, wht_certificate_days FROM jurisdiction WHERE level = 'COUNTRY' AND is_active ORDER BY name")
    group_revenue = db.query("SELECT * FROM group_revenue ORDER BY fiscal_year DESC LIMIT 5")
    quote_seconds = db.one("SELECT valid_seconds FROM fx_quote_policy")["valid_seconds"]
    return render(request, "fin/rules.html", group_revenue=group_revenue, this_year=dt.date.today().year, quote_seconds=quote_seconds, rounding=rounding, formats=formats, tax=tax, comm=comm, spread=spread, hold_rules=holds, limits=limits, countries=countries,
                  duties=duties, entity_rules=entity_rules, entities=entities, doc_rules=doc_rules, psp_rules=psp_rules,
                  dtt_rates=dtt_rates, currencies=currencies)


@router.post("/kurallar/stopaj/{oid}")
def toggle_withholding(request: Request, oid: int, agent: str = Form(...), reason: str = Form("")):
    """FR-33: Magfi o ülkede stopaj sorumlusu mu? Değişiklik denetim izine yazılır, yalnız sonraki ödemeleri etkiler."""
    u = require_page(request, "/finans/kurallar", write=True)
    db.run("withholding_agent", lambda cur: cur.execute(
        "SELECT fn_withholding_agent_set(%s::bigint, %s::boolean, %s::bigint)", (oid, agent == "1", u["id"])), u["id"], reason=reason)
    return redirect("/finans/kurallar", "success", "Stopaj sorumluluğu güncellendi; yalnız sonraki ödemeleri etkiler.")


@router.post("/kurallar/yukumluluk")
def set_obligation(request: Request, legal_entity_id: int = Form(...), jurisdiction_id: int = Form(...), tax_agent: str = Form(""),
                   withholding_agent: str = Form(""), local_rep: str = Form(""), einvoice: str = Form(""), einvoice_format: str = Form(""),
                   filing_method: str = Form("RETURN"), interest_policy: str = Form("NO_INTEREST"), valid_from: dt.date = Form(...),
                   tax_regime: str = Form(""), reason: str = Form("")):
    """FR-33: tüzel kişiliğin bir ülkedeki yükümlülükleri; seçilen tarihten geçerli yeni sürüm yazılır."""
    u = require_page(request, "/finans/kurallar", write=True)
    db.run("obligation_set", lambda cur: cur.execute(
        "SELECT fn_obligation_set(%s::bigint, %s::bigint, %s, %s, %s, %s, %s::text, %s::text, %s::text, %s::date, %s::bigint, %s::text)",
        (legal_entity_id, jurisdiction_id, tax_agent == "1", withholding_agent == "1", local_rep == "1", einvoice == "1", einvoice_format,
         filing_method, interest_policy, valid_from, u["id"], {"": None, "-": ""}.get(tax_regime.strip(), tax_regime))), u["id"], reason=reason)   # boş: değişmez, "-": kaldırılır
    return redirect("/finans/kurallar", "success", "Yükümlülük kaydedildi; seçilen tarihten sonraki işlemleri etkiler.")


@router.post("/kurallar/adres")
def set_entity_address(request: Request, legal_entity_id: int = Form(...), street: str = Form(""), city: str = Form(""),
                       region: str = Form(""), postal_code: str = Form(""), reason: str = Form("")):
    u = require_page(request, "/finans/kurallar", write=True)
    db.run("entity_address", lambda cur: cur.execute(
        "SELECT fn_legal_entity_address_set(%s::bigint, %s::text, %s::text, %s::text, %s::text, %s::bigint)",
        (legal_entity_id, street, city, region, postal_code, u["id"])), u["id"], reason=reason)
    return redirect("/finans/kurallar", "success", "Tüzel kişiliğin adresi kaydedildi; e-belgelerde kullanılır.")


@router.post("/kurallar/kayit/{oid}")
def record_registration(request: Request, oid: int, registered_on: dt.date = Form(...), reason: str = Form("")):
    """FR-32: vergi kaydı geçerlilik tarihiyle girilir; kayıtla devreye giren kurallar o tarihten uygulanır,
    geçmişe dönük farklar düzeltme vergi satırı olarak yazılır."""
    u = require_page(request, "/finans/kurallar", write=True)
    n = db.run("registration_record", lambda cur: cur.execute("SELECT fn_registration_record(%s, %s, %s) AS n",
               (oid, registered_on, u["id"])).fetchone()["n"], u["id"], reason=reason)
    return redirect("/finans/kurallar", "success", f"Vergi kaydı girildi; {n} ödeme için düzeltme vergi satırı yazıldı.")


@router.post("/kurallar/kayit-kurali")
def set_registration_rule(request: Request, obligation_id: int = Form(...), trigger: str = Form(...), threshold: str = Form(""),
                          currency: str = Form("USD"), warn_percent: Decimal = Form(Decimal(100)), deadline: int = Form(1),
                          deadline_unit: str = Form("months"), basis: str = Form("REGISTRATION_DATE"), reason: str = Form("")):
    """FR-32: yabancı sağlayıcının kayıt tetikleyicisi, süresi, uyarı oranı ve kuralın başlangıcı."""
    u = require_page(request, "/finans/kurallar", write=True)
    db.run("registration_rule_set", lambda cur: cur.execute(
        "SELECT fn_registration_rule_set(%s::bigint, %s::text, %s::numeric, %s::text, %s::numeric, "
        "make_interval(months => %s::int, days => %s::int), %s::text, %s::bigint)",
        (obligation_id, trigger, parse_amount(threshold) if threshold.strip() else None, currency, warn_percent / 100,
         *((0, deadline) if deadline_unit == "days" else (deadline, 0)), basis, u["id"])), u["id"], reason=reason)
    return redirect("/finans/kurallar#registration", "success", "Kayıt kuralı kaydedildi; yalnız sonraki ödemeleri etkiler.")


@router.post("/kurallar/sureler")
def set_country_periods(request: Request, jurisdiction_id: int = Form(...), tax_id_days: int = Form(...), certificate_days: int = Form(...),
                        reason: str = Form("")):
    """FR-29, FR-50: vergi numarası doğrulamasının geçerlilik süresi ve stopaj belgesinin beklendiği süre."""
    u = require_page(request, "/finans/kurallar", write=True)
    db.run("country_period_set", lambda cur: cur.execute("SELECT fn_country_period_set(%s::bigint, %s::int, %s::int, %s::bigint)",
           (jurisdiction_id, tax_id_days, certificate_days, u["id"])), u["id"], reason=reason)
    return redirect("/finans/kurallar#country-periods", "success", "Süreler kaydedildi; yalnız sonraki kayıtları etkiler.")


@router.post("/kurallar/vergi")
def add_tax_rule(request: Request, rule_code: str = Form(...), jurisdiction_id: int = Form(...), tax_type: str = Form(...),
                 tax_class: str = Form(...), customer_status: str = Form("ANY"), rate: Decimal = Form(...),
                 valid_from: dt.date = Form(...), valid_to: str = Form(""), reason_code: str = Form("STANDARD"),
                 rounding_level: str = Form("LINE"), place_of_supply_basis: str = Form(""),
                 borne_by_payer: bool = Form(False), base_method: str = Form("NET"), threshold_amount: str = Form(""),
                 tax_point_basis: str = Form("PAYMENT"), entity_tax_regime: str = Form(""), global_threshold: str = Form(""),
                 global_currency: str = Form("EUR"), recipient_residency: str = Form(""), requires_registration: str = Form(""),
                 reason: str = Form("")):
    u = require_page(request, "/finans/kurallar", write=True)
    threshold, world, profit = None, None, base_method == "PERIOD_PROFIT"
    if global_threshold.strip():   # FR-25: dünya geneli hasılat eşiği (ör. DHV için 750 milyon avro)
        world = parse_amount(global_threshold)
        if world < 0 or tax_class != "PERIODIC":
            return redirect("/finans/kurallar", "warning", "Eşik yalnız dönemsel (PERIODIC) vergide girilir ve eksi olamaz.")
    if threshold_amount.strip():
        threshold = parse_amount(threshold_amount)
        if threshold is None or threshold < 0 or tax_class != "PERIODIC":
            return redirect("/finans/kurallar", "warning", "Eşik yalnız dönemsel (PERIODIC) vergide girilir ve eksi olamaz.")
    if profit and tax_class != "PERIODIC":
        return redirect("/finans/kurallar", "warning", "Dönem kazancı matrahı yalnız dönemsel (PERIODIC) vergide kullanılır.")
    if tax_class == "PERIODIC":
        # Yeni sürüm, girilmeyen eşiği ve hizmetin yerini önceki sürümden alır: aynı vergi iki ayrı hasılattan hesaplanmasın
        prev = db.one("""SELECT threshold_amount, global_threshold_amount, global_threshold_currency, place_of_supply_basis FROM tax_rule WHERE tax_class = 'PERIODIC' AND jurisdiction_id = %s AND tax_type = %s
                          AND entity_tax_regime = %s ORDER BY lower(valid_period) DESC LIMIT 1""",
                      (jurisdiction_id, tax_type.strip().upper(), entity_tax_regime.strip().upper() or "ANY"))
        threshold = threshold if threshold is not None else (prev or {}).get("threshold_amount")
        if world is None and prev and prev["global_threshold_amount"] is not None:
            world, global_currency = prev["global_threshold_amount"], prev["global_threshold_currency"]
        place_of_supply_basis = "ENTITY_COUNTRY" if profit else place_of_supply_basis or (prev or {}).get("place_of_supply_basis") or "IMPRESSION_COUNTRY"
    place_of_supply_basis = place_of_supply_basis or "COMMUNITY_COUNTRY"
    kind, sale = tax_type.strip().upper(), place_of_supply_basis == "ADVERTISER_COUNTRY" and tax_class != "PERIODIC"
    # İşlem vergisi topluluğun (komisyon faturası) ya da reklamverenin ülkesine (reklamveren faturası, FR-22) bağlıdır
    if place_of_supply_basis in ("IMPRESSION_COUNTRY", "ENTITY_COUNTRY") and tax_class != "PERIODIC":
        return redirect("/finans/kurallar", "warning", "Hizmetin yeri yalnız dönemsel (PERIODIC) vergilerde gösterim ya da tüzel kişilik ülkesi olabilir.")
    if not sale and not profit and (tax_class == "EMBEDDED" or base_method != "NET"):
        return redirect("/finans/kurallar", "warning", "Gömülü vergi ve ISS'li matrah yalnız reklamveren faturasında kullanılır: hizmetin yerini reklamverenin ülkesi seçin.")
    if sale and kind == "WHT" and (borne_by_payer or tax_class != "LINE"):
        return redirect("/finans/kurallar", "warning", "Reklamveren faturasında stopajı müşteri keser; Magfi üstlenemez, sınıfı LINE olmalıdır.")
    if recipient_residency not in ("", "ANY") and (kind != "WHT" or sale):
        return redirect("/finans/kurallar", "warning", "Mukimlik koşulu yalnız topluluk sahibinden kesilen stopajda (WHT) kullanılır.")
    if borne_by_payer and kind != "WHT":   # FR-27
        return redirect("/finans/kurallar", "warning", "Yalnız stopaj (WHT) üstlenilebilir.")

    fields = {"jurisdiction_id": jurisdiction_id, "tax_type": kind, "tax_class": tax_class, "customer_status": customer_status, "rate": rate / 100,
              "liable_party": "CUSTOMER" if reason_code == "REVERSE_CHARGE" or (sale and kind == "WHT") else "MAGFI", "reason_code": reason_code,
              "rounding_level": rounding_level, "place_of_supply_basis": place_of_supply_basis, "borne_by_payer": borne_by_payer,
              "base_method": "PERIOD_REVENUE" if tax_class == "PERIODIC" and not profit else base_method, "threshold_amount": threshold,
              "global_threshold_amount": world, "global_threshold_currency": global_currency.strip().upper()[:3] if world is not None else None,
              "tax_point_basis": tax_point_basis, "entity_tax_regime": entity_tax_regime.strip().upper() or "ANY",
              # boş: önceki sürümden alınır (fn_tax_rule_add)
              "recipient_residency": recipient_residency or None, "requires_registration": {"1": True, "0": False}.get(requires_registration)}

    def work(cur):
        return cur.execute("SELECT fn_tax_rule_add(%s::text, %s::jsonb, %s::date, %s::date, %s::bigint) AS v",
                           (rule_code.strip().upper(), json.dumps(fields, default=str), valid_from, valid_to or None, u["id"])).fetchone()["v"]
    v = db.run("tax_rule_add", work, u["id"], rule_code, reason=reason)
    if tax_class == "PERIODIC" and not profit and not threshold:
        return redirect("/finans/kurallar", "warning", f"{rule_code.upper()} kuralının {v}. sürümü eşiksiz eklendi; vergi ilk tutardan hesaplanır.")
    return redirect("/finans/kurallar", "success", f"{rule_code.upper()} kuralının {v}. sürümü eklendi; değişiklik denetim izine yazıldı.")


@router.post("/kurallar/grup-hasilati")
def set_group_revenue(request: Request, year: int = Form(...), amount: str = Form(...), currency: str = Form(...), source: str = Form(...)):
    """FR-25: grubun dünya geneli yıllık hasılatı; dönemsel verginin ikinci eşiği bununla karşılaştırılır."""
    u = require_page(request, "/finans/kurallar", write=True)
    db.run("group_revenue_set", lambda cur: cur.execute("SELECT fn_group_revenue_set(%s::int, %s::numeric, %s::text, %s::text, %s::bigint)",
                                                        (year, parse_amount(amount), currency, source[:300], u["id"])), u["id"], reason=source)
    return redirect("/finans/kurallar#group-revenue", "success", "Grup hasılatı kaydedildi; dönemsel vergi eşiği yeniden değerlendirildi.")


@router.post("/kurallar/vergi/{rid}/bitir")
def end_tax_rule(request: Request, rid: int, end_date: dt.date = Form(...), reason: str = Form("")):
    u = require_page(request, "/finans/kurallar", write=True)
    db.run("tax_rule_end", lambda cur: cur.execute(
        "SELECT fn_tax_rule_end(%s::bigint, %s::date, %s::bigint)", (rid, end_date, u["id"])), u["id"], reason=reason)
    return redirect("/finans/kurallar", "success", "Kuralın geçerlilik sonu güncellendi.")


@router.post("/kurallar/komisyon")
def add_commission(request: Request, segment: str = Form(...), rate: Decimal = Form(...), valid_from: dt.date = Form(...),
                   applies_to: str = Form("COMMUNITY_OWNER"), jurisdiction_id: str = Form(""), volume_from: str = Form(""),
                   volume_to: str = Form(""), reason: str = Form("")):
    """FR-06: segmentin hangi tarafa ait olduğu (AS-10), ülke ve işlem hacmi kuraldadır. Aynı kapsamdaki süresiz kural kapanır."""
    u = require_page(request, "/finans/kurallar", write=True)
    db.run("commission_add", lambda cur: cur.execute(
        "SELECT fn_commission_rule_set(%s::text, %s::text, %s::bigint, %s::numeric, %s::numeric, %s::numeric, %s::date, %s::bigint)",
        (applies_to, segment, int(jurisdiction_id) if jurisdiction_id else None, parse_amount(volume_from) if volume_from.strip() else None,
         parse_amount(volume_to) if volume_to.strip() else None, rate / 100, valid_from, u["id"])), u["id"], reason=reason)
    return redirect("/finans/kurallar", "success", "Komisyon kuralı eklendi; yalnız sonraki ödemeleri etkiler.")


@router.post("/kurallar/komisyon/{rid}/bitir")
def end_commission(request: Request, rid: int, end_date: dt.date = Form(...), reason: str = Form("")):
    u = require_page(request, "/finans/kurallar", write=True)
    db.run("commission_end", lambda cur: cur.execute(
        "SELECT fn_commission_rule_end(%s::bigint, %s::date, %s::bigint)", (rid, end_date, u["id"])), u["id"], reason=reason)
    return redirect("/finans/kurallar", "success", "Kuralın geçerlilik sonu güncellendi.")


@router.post("/kurallar/yuvarlama")
def set_rounding(request: Request, jurisdiction_id: int = Form(...), mode: str = Form(""), reason: str = Form("")):
    """NFR-02: ülkenin yuvarlama modu; boşsa varsayılan yarım yukarı. Düzey vergi kuralındadır."""
    u = require_page(request, "/finans/kurallar", write=True)
    db.run("rounding_mode_set", lambda cur: cur.execute("SELECT fn_rounding_mode_set(%s::bigint, %s::text, %s::bigint)",
                                                        (jurisdiction_id, mode or None, u["id"])), u["id"], reason=reason)
    return redirect("/finans/kurallar", "success", "Yuvarlama kuralı kaydedildi; yalnız sonraki işlemleri etkiler.")


@router.post("/kurallar/makas")
def add_spread(request: Request, jurisdiction_id: str = Form(""), segment: str = Form(""), rate: Decimal = Form(...),
               valid_from: dt.date = Form(...), reason: str = Form("")):
    """FR-19: kur makası. Aynı kapsamdaki süresiz kural başlangıç gününde kapanır; kuralları veritabanı denetler."""
    u = require_page(request, "/finans/kurallar", write=True)
    db.run("fx_spread_set", lambda cur: cur.execute("SELECT fn_fx_spread_rule_set(%s, %s, %s, %s, %s)",
           (int(jurisdiction_id) if jurisdiction_id else None, segment, rate / 100, valid_from, u["id"])), u["id"], reason=reason)
    return redirect("/finans/kurallar", "success", "Makas kuralı eklendi; yalnız sonraki dönüşümleri etkiler.")


@router.post("/kurallar/teklif-suresi")
def set_quote_policy(request: Request, seconds: int = Form(...), reason: str = Form("")):
    """FR-53: kur teklifinin geçerlilik süresi (parametre)."""
    u = require_page(request, "/finans/kurallar", write=True)
    db.run("fx_quote_policy", lambda cur: cur.execute("SELECT fn_fx_quote_policy_set(%s::int, %s::bigint)", (seconds, u["id"])), u["id"], reason=reason)
    return redirect("/finans/kurallar", "success", "Teklif süresi güncellendi; yalnız yeni teklifleri etkiler.")


@router.post("/kurallar/limit")
def add_limit_rule(request: Request, operation_type: str = Form(...), currency_code: str = Form(...), jurisdiction_id: str = Form(""),
                   segment: str = Form(""), min_amount: Decimal = Form(Decimal(0)), max_amount: str = Form(""), daily_limit: str = Form(""),
                   monthly_limit: str = Form(""), fee_rate: Decimal = Form(Decimal(0)), fee_min: Decimal = Form(Decimal(0)),
                   valid_from: dt.date = Form(...), reason: str = Form("")):
    """FR-57: limit ve işlem ücreti. İşlem kaydı uygulanan kuralın sürümünü taşır; yalnız sonraki işlemleri etkiler."""
    u = require_page(request, "/finans/kurallar", write=True)
    try:
        top, daily, monthly = (Decimal(x) if x.strip() else None for x in (max_amount, daily_limit, monthly_limit))
        finite = all(x is None or x.is_finite() for x in (min_amount, top, daily, monthly, fee_rate, fee_min))
    except InvalidOperation:
        finite = False
    if not finite:
        raise db.AppError("MG069", db.user_message("MG069"))
    db.run("limit_rule_set", lambda cur: cur.execute("SELECT fn_limit_rule_set(%s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s)",
           (operation_type, int(jurisdiction_id) if jurisdiction_id else None, segment, currency_code.strip().upper()[:3], min_amount, top,
            daily, monthly, fee_rate / 100, fee_min, valid_from, u["id"])), u["id"], reason=reason)
    return redirect("/finans/kurallar#limits", "success", "Limit kuralı eklendi; yalnız sonraki işlemleri etkiler.")


@router.post("/kurallar/bekleme")
def add_hold_rule(request: Request, jurisdiction_id: str = Form(""), segment: str = Form(""), days: int = Form(...),
                  valid_from: dt.date = Form(...), reason: str = Form("")):
    """FR-54: hakediş bekleme süresi. Bekleyen hakedişlerin serbest kalma tarihi değişmez."""
    u = require_page(request, "/finans/kurallar", write=True)
    db.run("payout_hold_rule_set", lambda cur: cur.execute("SELECT fn_payout_hold_rule_set(%s, %s, %s, %s, %s)",
           (int(jurisdiction_id) if jurisdiction_id else None, segment, days, valid_from, u["id"])), u["id"], reason=reason)
    return redirect("/finans/kurallar", "success", "Bekleme süresi eklendi; yalnız sonraki hakedişleri etkiler.")


@router.post("/kurallar/tuzel-kisilik")
def add_entity_rule(request: Request, role: str = Form(...), legal_entity_id: int = Form(...), advertiser_country_id: str = Form(""),
                    owner_country_id: str = Form(""), party_status: str = Form(""), currency_code: str = Form(""),
                    valid_from: dt.date = Form(...), note: str = Form(""), reason: str = Form("")):
    """FR-52: işlemi yapan tüzel kişilik. Kayıtlı işlemler kendi kural sürümünü taşır, değişmez."""
    u = require_page(request, "/finans/kurallar", write=True)
    db.run("entity_rule_set", lambda cur: cur.execute(
        "SELECT fn_entity_rule_set(%s, %s, %s, %s, %s, NULL, %s, %s, %s, %s)",
        (role, int(advertiser_country_id) if advertiser_country_id else None, int(owner_country_id) if owner_country_id else None,
         party_status, currency_code, legal_entity_id, valid_from, u["id"], note[:200])), u["id"], reason=reason)
    return redirect("/finans/kurallar", "success", "Tüzel kişilik kuralı eklendi; yalnız sonraki işlemleri etkiler.")


@router.post("/kurallar/psp-ucret")
def add_psp_fee_rule(request: Request, fee_type: str = Form(...), currency: str = Form(...), rate_pct: Decimal = Form(Decimal(0)),
                     fixed: Decimal = Form(Decimal(0)), valid_from: dt.date = Form(...), reason: str = Form("")):
    """FR-55: ödeme sağlayıcısının ücret tarifesi. Ücret olayla aynı işlemde ayrı gider kaydı olarak yazılır."""
    u = require_page(request, "/finans/kurallar", write=True)
    db.run("psp_fee_rule_set", lambda cur: cur.execute("SELECT fn_psp_fee_rule_set(%s, %s, %s, %s, %s, %s)",
           (fee_type, currency.upper()[:3], rate_pct / 100, fixed, valid_from, u["id"])), u["id"], reason=reason)
    return redirect("/finans/kurallar", "success", "PSP ücret kuralı eklendi; yalnız sonraki işlemleri etkiler.")


@router.post("/kurallar/belge")
def add_document_rule(request: Request, jurisdiction_id: str = Form(""), party_status: str = Form(""), document_type: str = Form(...),
                      valid_from: dt.date = Form(...), reason: str = Form("")):
    """FR-48: topluluk sahibine ödemede hangi belgenin düzenleneceği. Kayıtlı ödemeler kendi kuralını taşır."""
    u = require_page(request, "/finans/kurallar", write=True)
    db.run("payout_document_rule_set", lambda cur: cur.execute("SELECT fn_payout_document_rule_set(%s, %s, %s, %s, %s)",
           (int(jurisdiction_id) if jurisdiction_id else None, party_status, document_type, valid_from, u["id"])), u["id"], reason=reason)
    return redirect("/finans/kurallar", "success", "Belge kuralı eklendi; yalnız sonraki ödemeleri etkiler.")


@router.post("/kurallar/anlasma")
def add_dtt_rate(request: Request, source_country_id: int = Form(...), residence_country_id: int = Form(...),
                 rate: Decimal = Form(...), valid_from: dt.date = Form(...), reason: str = Form("")):
    """FR-30: çifte vergilendirmeyi önleme anlaşmasının stopaj oranı. Geçerli mukimlik belgesi olan topluluk sahibine
    iç mevzuat oranı yerine bu oran uygulanır (420 fn_dtt_apply), yalnız anlaşma oranı daha düşükse."""
    u = require_page(request, "/finans/kurallar", write=True)
    db.run("dtt_rate_set", lambda cur: cur.execute("SELECT fn_dtt_rate_set(%s, %s, %s, %s, %s)",
           (source_country_id, residence_country_id, rate / 100, valid_from, u["id"])), u["id"], reason=reason)
    return redirect("/finans/kurallar#dtt-rates", "success",
                    "Anlaşma oranı eklendi; yalnız sonraki hakedişleri etkiler.")


@router.post("/kurallar/anlasma/{rid}/bitir")
def end_dtt_rate(request: Request, rid: int, end_date: dt.date = Form(...), reason: str = Form("")):
    """Anlaşma feshi ya da yeni protokol: oranın geçerlilik sonu yazılır, kayıt silinmez."""
    u = require_page(request, "/finans/kurallar", write=True)
    db.run("dtt_rate_end", lambda cur: cur.execute("SELECT fn_dtt_rate_end(%s, %s, %s)", (rid, end_date, u["id"])), u["id"], reason=reason)
    return redirect("/finans/kurallar#dtt-rates", "success", "Anlaşma oranının geçerlilik sonu güncellendi.")


# ---------- Alış KDV'si (FR-58) ----------
DEDUCTION_TR = {"BUSINESS_USE": "İşte kullanım (indirilebilir)", "NON_BUSINESS": "İşle ilgisiz",
                "NON_DEDUCTIBLE_EXPENSE": "Kanunen indirilemeyen gider", "EXEMPT_ACTIVITY": "İstisna faaliyet",
                "INVALID_DOCUMENT": "Belge geçersiz"}


@router.get("/alis-kdv", response_class=HTMLResponse)
def input_vat(request: Request):
    """Alınan hizmette ödenen ya da sorumlu sıfatıyla beyan edilen KDV. Yalnız KDV tutarı deftere yazılır;
    hizmet bedelinin kendisi bu ekranın konusu değildir (gider kaydı ayrıdır)."""
    require_page(request, "/finans/alis-kdv")
    lines = db.query("""SELECT * FROM v_input_vat ORDER BY purchase_doc_date DESC, tax_line_id DESC LIMIT %s""", (SCREEN_ROWS,))
    totals = db.query("""SELECT currency_code, is_deductible, sum(tax_amount) AS tax_amount, count(*) AS line_count
                           FROM v_input_vat WHERE NOT is_reversal
                          GROUP BY 1, 2 ORDER BY 1, 2 DESC""")
    rules = db.query("""SELECT t.rule_code, t.service_type, t.rate, t.liable_party, t.valid_period, j.iso_country_code
                          FROM tax_rule t JOIN jurisdiction j USING (jurisdiction_id)
                         WHERE t.service_type IN ('PURCHASE_IMPORT', 'PURCHASE_DOMESTIC')
                         ORDER BY t.service_type DESC, lower(t.valid_period)""")
    return render(request, "fin/input_vat.html", lines=lines, totals=totals, rules=rules,
                  reasons=DEDUCTION_TR, today=dt.date.today())


@router.post("/alis-kdv")
def input_vat_record(request: Request, base: Decimal = Form(...), currency: str = Form(...), doc_no: str = Form(...),
                     doc_date: dt.date = Form(...), supplier_tax_no: str = Form(...), reason_code: str = Form(...),
                     idem: str = Form(...), reverse_charge: str = Form("")):
    """Gerekçe kodu indirilebilirliği belirler: yalnız "işte kullanım" indirilebilir (425 kısıtı aynı kuralı denetler).
    Tedarikçi vergi numarası şifreli saklanır ve bölge düğümüne yönlendirilir (515)."""
    u = require_page(request, "/finans/alis-kdv", write=True)
    deductible = reason_code == "BUSINESS_USE"
    db.run("input_vat_record", lambda cur: cur.execute(
        "SELECT fn_input_vat_record(%s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s)",
        ("WEB", idem, base, currency.strip().upper()[:3], reverse_charge == "1", deductible, reason_code,
         doc_no.strip(), doc_date, supplier_tax_no, u["id"])), u["id"])
    return redirect("/finans/alis-kdv", "success",
                    "Alış KDV'si kaydedildi; vergi toplamı raporunda satış vergisinden ayrı görünür.")


# ---------- Dönemler (FR-47, DR-26) ----------
@router.get("/donemler", response_class=HTMLResponse)
def periods(request: Request):
    require_page(request, "/finans/donemler")
    rows = db.query("""SELECT p.*, c.display_name AS closer, e.legal_name, fn_period_close_deadline(p.period) AS deadline,
                              CASE p.period_type WHEN 'TAX' THEN (SELECT count(*) FROM tax_line t WHERE t.legal_entity_id=p.legal_entity_id
                                AND p.period @> t.tax_point_date) ELSE (SELECT count(*) FROM journal_entry je WHERE je.legal_entity_id=p.legal_entity_id
                                AND p.period @> je.entry_date) END AS entries,
                              v.gain, v.loss, v.functional_currency
                         FROM accounting_period p JOIN legal_entity e USING (legal_entity_id) LEFT JOIN crm_account c ON c.crm_account_id = p.closed_by
                         LEFT JOIN v_fx_revaluation v ON v.accounting_period_id = p.accounting_period_id
                        ORDER BY lower(p.period) DESC, p.period_type, p.legal_entity_id""")
    entities = db.query("SELECT legal_entity_id, legal_name FROM legal_entity WHERE is_active ORDER BY legal_entity_id")
    return render(request, "fin/periods.html", rows=rows, entities=entities, today=dt.date.today(), one_day=dt.timedelta(days=1))


@router.post("/donemler")
def open_period(request: Request, legal_entity_id: int = Form(...), period_type: str = Form(...), start: dt.date = Form(...), end: dt.date = Form(...)):
    """FR-47: muhasebe ya da vergi dönemi açar (ör. üç aylık vergi dönemi). Aylık dönemler zaten kendiliğinden açılır."""
    u = require_page(request, "/finans/donemler", write=True)
    db.run("period_open", lambda cur: cur.execute("SELECT fn_period_open(%s::bigint, %s::text, %s::date, %s::date, %s::bigint)",
                                                  (legal_entity_id, period_type, start, end, u["id"])), u["id"])
    return redirect("/finans/donemler", "success", "Dönem açıldı.")


@router.post("/donemler/{pid}/kapat")
def close_period(request: Request, pid: int):
    u = require_page(request, "/finans/donemler", write=True)
    def work(cur):
        cur.execute("SELECT fn_close_period(%s,%s)", (pid, u["id"]))
        cur.execute("SELECT fn_period_closed_notice(%s,%s)", (pid, u["id"]))   # FR-64 dönem kapanışı bildirimi
    db.run("period_close", work, u["id"], str(pid), heavy=db.SCREEN)   # dönem sonu değerlemesi bütün defteri okur
    return redirect("/finans/donemler", "success", "Dönem kapatıldı; bu döneme artık kayıt eklenemez. Finans ve yönetim ekibine bildirildi.")


@router.post("/donemler/{pid}/ac")
def reopen_period(request: Request, pid: int, reason: str = Form("")):
    u = require_page(request, "/finans/donemler", write=True)
    db.run("period_reopen", lambda cur: cur.execute("SELECT fn_reopen_period(%s,%s,%s)", (pid, u["id"], reason)), u["id"], str(pid))
    return redirect("/finans/donemler", "warning", "Dönem gerekçeyle yeniden açıldı; işlem denetim izine yazıldı.")


# ---------- Stopaj belgeleri (FR-64) ----------
@router.get("/stopaj", response_class=HTMLResponse)
def wht_certificates(request: Request):
    require_page(request, "/finans/stopaj")
    return render(request, "fin/wht.html", rows=withholding.groups(), today=dt.date.today())


@router.post("/stopaj")
async def wht_record(request: Request, owner: int = Form(...), month: str = Form(...), currency: str = Form(...),
               document_ref: str = Form(""), received_on: str = Form(""), file: UploadFile = File(None)):
    u = require_page(request, "/finans/stopaj", write=True)
    doc = await documents.read(file)
    try:
        day = dt.date.fromisoformat(received_on) if received_on else dt.date.today()
        period = dt.date.fromisoformat(month)
    except ValueError:
        return redirect("/finans/stopaj", "warning", "Tarih geçersiz.")

    def work(cur):
        n = cur.execute("SELECT fn_wht_record_certificate(%s,%s,%s,%s,%s,%s) AS n", (owner, period, currency, document_ref[:100], day, u["id"])).fetchone()["n"]
        if doc:   # DR-27: belgenin dosyası şifreli saklanır, hesap sahibi indirebilir
            cur.execute("SELECT fn_wht_file_set(%s::bigint, %s::date, %s::char(3), %s::text, %s::bigint, %s::bigint)",
                        (owner, period, currency, document_ref[:100], documents.add(cur, owner, "WITHHOLDING", doc, u["id"]), u["id"]))
        return n
    n = db.run("wht_record", work, u["id"], f"{owner}:{month}")
    return redirect("/finans/stopaj", "success", f"Stopaj belgesi işlendi: {n} stopaj satırı belgelendi, sahibine bildirildi.")


@router.get("/stopaj/dosya/{fid}")
def wht_file(request: Request, fid: int):
    u = require_page(request, "/finans/stopaj")
    return documents.open_file(fid, u["id"]) or redirect("/finans/stopaj", "warning", "Belge bulunamadı.")


@router.post("/stopaj/denetle")
def wht_check(request: Request):
    require_page(request, "/finans/stopaj", write=True)
    n = reminders.run_now()["wht_overdue"]
    return redirect("/finans/stopaj", "info" if n else "success",
                    f"{n} gecikmiş belge grubu için bildirim gönderildi." if n else "Gecikmiş ve bildirilmemiş stopaj belgesi yok.")


# ---------- Ters ibraz (FR-11, FR-55) ----------
@router.get("/ters-ibraz", response_class=HTMLResponse)
def chargebacks(request: Request):
    require_page(request, "/finans/ters-ibraz")
    rows = db.query("""SELECT cb.*, t.psp_reference, t.payment_method, c.display_name AS advertiser,
                              (SELECT count(*) FROM chargeback_hold h WHERE h.chargeback_id = cb.chargeback_id) AS holds,
                              (SELECT string_agg(round(s, 2)::text || ' ' || cur, ' · ' ORDER BY cur)
                                 FROM (SELECT h.currency_code AS cur, sum(h.share_amount) AS s FROM chargeback_hold h
                                        WHERE h.chargeback_id = cb.chargeback_id GROUP BY 1) x) AS held
                         FROM chargeback cb JOIN topup t USING (topup_id) JOIN wallet w ON w.wallet_id = t.wallet_id
                         JOIN crm_account c ON c.crm_account_id = w.crm_account_id
                        ORDER BY (cb.status = 'OPEN') DESC, cb.chargeback_id DESC LIMIT 50""")
    holds = db.query("""SELECT h.*, o.display_name AS owner FROM chargeback_hold h JOIN wallet w USING (wallet_id)
                          JOIN crm_account o ON o.crm_account_id = w.crm_account_id
                         WHERE h.chargeback_id = ANY(%s) ORDER BY h.chargeback_hold_id""",
                     ([r["chargeback_id"] for r in rows],))
    topups = db.query("""SELECT t.topup_id, t.amount, t.currency_code, t.psp_reference, t.created_at, c.display_name AS advertiser,
                                t.amount - fn_topup_refunded(t.topup_id) AS open_amount
                           FROM topup t JOIN wallet w USING (wallet_id) JOIN crm_account c ON c.crm_account_id = w.crm_account_id
                          WHERE t.status IN ('CONFIRMED','REFUNDED_PARTIAL') AND t.payment_method = 'CARD'
                          ORDER BY t.topup_id DESC LIMIT 40""")
    payout_holds = db.query("SELECT * FROM v_payout_hold WHERE status = 'HELD' ORDER BY release_at LIMIT 50")
    psp_fees = db.query("SELECT * FROM v_psp_fees ORDER BY month DESC, fee_type, currency_code LIMIT 24")
    debts = db.query("""SELECT w.wallet_id, w.currency_code, w.receivable_balance, w.available_balance, c.display_name FROM wallet w JOIN crm_account c USING (crm_account_id)
                         WHERE w.receivable_balance > 0 ORDER BY w.receivable_balance DESC LIMIT 100""")
    return render(request, "fin/chargebacks.html", debts=debts, rows=rows, holds=holds, topups=topups, payout_holds=payout_holds, psp_fees=psp_fees,
                  dispute_reasons=DISPUTE_TR)


@router.post("/ters-ibraz")
def chargeback_open(request: Request, topup_id: int = Form(...), amount: str = Form(""), reason: str = Form("")):
    u = require_page(request, "/finans/ters-ibraz", write=True)
    value = parse_amount(amount) if amount.strip() else None
    db.run("chargeback_open", lambda cur: cur.execute("SELECT fn_topup_chargeback(%s, %s, %s, %s)",
                                                       (topup_id, value, reason[:300], u["id"])), u["id"], str(topup_id))
    return redirect("/finans/ters-ibraz", "warning",
                    "Ters ibraz işlendi: tutar reklamverenin bakiyesinden düşüldü, karşılanamayan kısım için kazançlar bloke edildi.")


@router.post("/ters-ibraz/{cid}/sonuc")
def chargeback_resolve(request: Request, cid: int, won: str = Form(...), note: str = Form("")):
    u = require_page(request, "/finans/ters-ibraz", write=True)
    db.run("chargeback_resolve", lambda cur: cur.execute("SELECT fn_chargeback_resolve(%s, %s, %s, %s)",
                                                          (cid, won == "1", note[:300], u["id"])), u["id"], str(cid))
    return redirect("/finans/ters-ibraz", "success",
                    "Ters ibraz kazanıldı: bakiye, borç ve blokeler geri açıldı." if won == "1"
                    else "Ters ibraz kaybedildi: bloke kazanç platforma geçti, reklamverenin karşılanamayan borcu silindi.")


DISPUTE_TR = {"INVALID_TRAFFIC": "Geçersiz trafik", "CAMPAIGN_CANCELLED": "Kampanya iptali", "OTHER": "Diğer"}


@router.post("/hakedis/{hid}/itiraz")
def payout_dispute(request: Request, hid: int, amount: str = Form(...), reason_code: str = Form(...), reason: str = Form("")):
    """FR-54: bekleme süresindeki hakedişin tamamı ya da bir kısmı gerekçeyle, ters kayıtla geri alınır."""
    u = require_page(request, "/finans/ters-ibraz", write=True)
    value = parse_amount(amount)
    db.run("payout_dispute", lambda cur: cur.execute("SELECT fn_payout_dispute(%s, %s, %s, %s, %s)",
                                                      (hid, value, reason_code, reason[:300], u["id"])), u["id"], str(hid))
    return redirect("/finans/ters-ibraz", "warning", "İtiraz işlendi: tutar ters kayıtla kampanya emanetine döndü.")


@router.post("/ters-ibraz/borc-sil")
def debt_write_off(request: Request, wallet_id: int = Form(...), amount: str = Form(""), reason: str = Form(""), ticket: str = Form(""),
                   checker: str = Form(""), checker_password: str = Form("")):
    """FR-55: mahsup edilemeyen borç, ikinci kişinin onayıyla yeni bir kayıtla silinir."""
    u = require_page(request, "/finans/ters-ibraz", write=True)
    value = parse_amount(amount) if amount.strip() else None
    approver = _checker(checker, checker_password)
    entry = db.run("debt_write_off", lambda cur: cur.execute(
        "SELECT fn_debt_write_off(%s::bigint, %s::numeric, %s::text, %s::text, %s::bigint, %s::bigint) AS id",
        (wallet_id, value, reason[:300], ticket[:100], u["id"], approver)).fetchone()["id"], u["id"], str(wallet_id))
    return redirect("/finans/ters-ibraz#debts", "success", f"Borç silindi; yevmiye kaydı #{entry}.")


# ---------- Yevmiye (NFR-04 ters kayıt, FR-12, FR-55) ----------
JOURNAL_PAGE = 25
ENTRY_TR = {**TXN_TR, "REVERSAL": "Ters kayıt", "WRITE_OFF": "Silme", "FX_REVALUATION": "Kur değerlemesi", "TAX": "Vergi"}


@router.get("/yevmiye", response_class=HTMLResponse)
def journal(request: Request, no: str = "", sayfa: str = "1"):
    u = require_page(request, "/finans/yevmiye")
    # Geçersiz değerler yok sayılır; 18 hane BIGINT sınırının içinde kalır.
    number = int(no) if no.isdecimal() and len(no) <= 18 else None
    page = max(1, int(sayfa)) if sayfa.isdecimal() and len(sayfa) <= 6 else 1
    # Koşul sorguya yalnız gerektiğinde eklenir: "numara boş VEYA eşit" yazımı dizini kullanamaz.
    where = "WHERE je.journal_entry_id = %(no)s" if number is not None else ""
    # Sayfa sınırı sorguya sabit yazılır (ikisi de tamsayı): parametre olsaydı saklanan genel plan "satırların %10'u istenecek" sayıp
    # bütün yevmiyeyi okurdu (1 milyon defter satırında 0,2 ms yerine 52 ms; NFR-09).
    offset = 0 if number is not None else (page - 1) * JOURNAL_PAGE
    rows = db.query(f"""SELECT je.*, m.display_name AS maker, c.display_name AS checker, rv.journal_entry_id AS reversed_by
                         FROM journal_entry je LEFT JOIN crm_account m ON m.crm_account_id = je.created_by
                         LEFT JOIN crm_account c ON c.crm_account_id = je.approved_by
                         LEFT JOIN journal_entry rv ON rv.reverses_entry_id = je.journal_entry_id
                        {where}
                        ORDER BY je.journal_entry_id DESC LIMIT {JOURNAL_PAGE + 1} OFFSET {offset}""", {"no": number})
    has_next, rows = len(rows) > JOURNAL_PAGE, rows[:JOURNAL_PAGE]
    lines = {}
    for ln in db.query("""SELECT l.journal_entry_id, a.account_code AS code, o.display_name AS owner, l.debit, l.credit,
                                 l.currency_code AS cur, cu.minor_unit AS digits
                            FROM ledger_line l JOIN account a USING (account_id) JOIN currency cu ON cu.currency_code = l.currency_code
                            LEFT JOIN crm_account o ON o.crm_account_id = a.owner_crm_account_id
                           WHERE l.journal_entry_id = ANY(%s) ORDER BY l.journal_entry_id, l.line_no""",
                       ([r["journal_entry_id"] for r in rows],)):
        lines.setdefault(ln["journal_entry_id"], []).append(ln)
    # Kısmi düzeltme formu yalnız yayın ödemesinin özgün kaydında, düzeltilmemiş tutar kaldıkça gösterilir (FR-49)
    payouts = {p["journal_entry_id"]: p for p in db.query(
        """SELECT je.journal_entry_id, f.amount, f.corrected_amount, f.amount - f.corrected_amount AS free, f.currency_code AS cur
             FROM journal_entry je JOIN financial_transaction f ON f.transaction_id = je.source_transaction_id
                                                              AND f.occurred_at = je.source_transaction_at
            WHERE je.journal_entry_id = ANY(%s) AND je.entry_type = 'PAYOUT' AND f.transaction_type = 'PAYOUT' AND f.status = 'POSTED'
              AND NOT EXISTS (SELECT 1 FROM payout_correction pc WHERE pc.journal_entry_id = je.journal_entry_id)""",
        ([r["journal_entry_id"] for r in rows],))}
    for r in rows:
        r["lines"] = lines.get(r["journal_entry_id"], [])
        r["payout"] = payouts.get(r["journal_entry_id"])
    accounts = [] if not can(u["role"], "/finans/yevmiye", write=True) else db.query(
        """SELECT a.account_id, a.account_code, o.display_name AS owner FROM account a
             LEFT JOIN crm_account o ON o.crm_account_id = a.owner_crm_account_id
            WHERE a.status = 'ACTIVE' ORDER BY a.currency_code, a.account_code""")
    return render(request, "fin/journal.html", rows=rows, accounts=accounts, no=number or "", page=page, has_next=has_next,
                  ENTRY_TR=ENTRY_TR)


def _checker(login: str, password: str) -> int:
    """Maker-checker onayı: ikinci kullanıcı kendi şifresiyle onaylar. "login" adı bilerek girişle aynıdır:
    hatalı onay şifresi, girişteki 5 deneme kilidine (fn_login) sayılır."""
    return db.run("login", lambda cur: cur.execute("SELECT crm_account_id FROM fn_login(%s, %s)", (login, password)).fetchone()["crm_account_id"],
                  request_ref=login.strip().lower(), serializable=False)


@router.post("/yevmiye/duzeltme")
def journal_adjust(request: Request, debit_account: int = Form(...), credit_account: int = Form(...), amount: Decimal = Form(...),
                   reason: str = Form(""), ticket: str = Form(""), checker: str = Form(""), checker_password: str = Form(""),
                   idem: str = Form(...)):
    """Maker-checker: oturumdaki kullanıcı hazırlar, ikinci kullanıcı kendi şifresiyle onaylar."""
    u = require_page(request, "/finans/yevmiye", write=True)
    approver = _checker(checker, checker_password)
    entry = db.run("journal_adjustment", lambda cur: cur.execute(
        "CALL sp_create_manual_adjustment(%s::text, %s::bigint, %s::bigint, %s::numeric, %s::text, %s::text, %s::bigint, %s::bigint, NULL)",
        (idem, debit_account, credit_account, amount, reason, ticket, u["id"], approver)).fetchone()["p_entry_id"], u["id"], idem)
    return redirect("/finans/yevmiye", "success", f"Düzeltme kaydı #{entry} oluşturuldu.")


@router.post("/yevmiye/{eid}/ters")
def journal_reverse(request: Request, eid: int, reason: str = Form("")):
    u = require_page(request, "/finans/yevmiye", write=True)
    rid = db.run("journal_reverse", lambda cur: cur.execute(
        "CALL sp_reverse_journal_entry(%s::bigint, %s::bigint, %s::text, NULL)", (eid, u["id"], reason))
        .fetchone()["p_reversal_id"], u["id"], str(eid))
    return redirect("/finans/yevmiye", "success", f"#{eid} numaralı kayıt, #{rid} numaralı ters kayıtla düzeltildi.")


@router.post("/yevmiye/{eid}/kismi")
def journal_correct(request: Request, eid: int, amount: str = Form(""), reason: str = Form("")):
    """Yayın ödemesinin bir kısmını geri alır; vergi satırı ve düzeltme belgesi aynı işlemde düzenlenir (FR-49)."""
    u = require_page(request, "/finans/yevmiye", write=True)
    value = parse_amount(amount)
    src = db.one("SELECT source_transaction_id AS id FROM journal_entry WHERE journal_entry_id = %s AND entry_type = 'PAYOUT'", (eid,))
    if not src or src["id"] is None:
        return redirect("/finans/yevmiye", "danger", "Kısmi düzeltme yalnız yayın ödemesinde yapılır.")
    db.run("payout_correct", lambda cur: cur.execute(
        "SELECT fn_payout_correct(%s::bigint, %s::numeric, %s::text, %s::bigint)", (src["id"], value, reason, u["id"])), u["id"], str(eid))
    return redirect("/finans/yevmiye", "success", "Ödeme kısmen düzeltildi; ters vergi satırı ve düzeltme belgesi düzenlendi.")


# ---------- Mutabakat (DR-09) ve PSP ekstresi (FR-56, FR-66) ----------
RECON_ACCOUNTS = {"FEE_EXPENSE": "Ücret gideri", "FEE_INCOME": "Ücret geliri", "ROUNDING": "Yuvarlama farkı", "WRITE_OFF": "Silinen alacak", "CASH": "Kasa / banka",
                  "": "Kayıt atma (yinelenen ya da sonraki ekstrede gelecek)"}


@router.get("/mutabakat", response_class=HTMLResponse)
def recon(request: Request):
    require_page(request, "/finans/mutabakat")
    data = {**(LEDGER_CHECKS.get() or dict.fromkeys(LEDGER_VIEWS)),   # None: ilk denetim sürüyor
            "outbox": db.query("SELECT * FROM v_recon_outbox"), "psp": db.query("SELECT * FROM v_recon_psp")}
    jobs = db.query("""SELECT j.*, s.psp_statement_id,
                              (SELECT json_agg(json_build_object('row', e.row_no, 'field', e.field_name, 'value', e.raw_value,
                                      'code', e.sqlstate, 'msg', e.message)) FROM data_exchange_error e
                                WHERE e.data_exchange_job_id=j.data_exchange_job_id) AS errors,
                              (SELECT json_object_agg(match_status, n) FROM (SELECT match_status, count(*) n FROM psp_statement_line l
                                WHERE l.psp_statement_id = s.psp_statement_id GROUP BY 1) x) AS summary
                         FROM data_exchange_job j LEFT JOIN psp_statement s USING (data_exchange_job_id)
                        WHERE j.job_type='PSP_STATEMENT' ORDER BY j.data_exchange_job_id DESC LIMIT 5""")
    return render(request, "fin/recon.html", data=data, checks_at=LEDGER_CHECKS.as_of, jobs=jobs, accounts=RECON_ACCOUNTS)


@router.post("/mutabakat/ekstre")
async def upload_statement(request: Request, file: UploadFile = File(...)):
    u = require_page(request, "/finans/mutabakat", write=True)
    if not file.filename:
        return redirect("/finans/mutabakat", "warning", "Dosya seçin.")
    job = transfer.import_psp_statement(await file.read(), file.filename, u["id"])
    j = db.one("SELECT ok_rows, error_rows FROM data_exchange_job WHERE data_exchange_job_id=%s", (job,))
    return redirect("/finans/mutabakat", "success" if j["error_rows"] == 0 else "warning",
                    f"Ekstre işlendi: {j['ok_rows']} satır karşılaştırıldı, {j['error_rows']} hatalı satır raporlandı.")


@router.post("/mutabakat/fark")
def recon_resolve(request: Request, statement_line: str = Form(""), ledger_line: str = Form(""), account: str = Form(""), reason: str = Form(""),
                  ticket: str = Form(""), checker: str = Form(""), checker_password: str = Form("")):
    """FR-56: fark, finans onayıyla düzeltme kaydına dönüşür ya da kayıt atılmadan kapatılır."""
    u = require_page(request, "/finans/mutabakat", write=True)
    ids = [int(x) if x.isdecimal() else None for x in (statement_line, ledger_line)]
    approver = _checker(checker, checker_password)
    entry = db.run("recon_resolve", lambda cur: cur.execute(
        "SELECT fn_recon_resolve(%s::bigint, %s::bigint, %s::text, %s::text, %s::text, %s::bigint, %s::bigint) AS id",
        (*ids, account or None, reason[:300], ticket[:100], u["id"], approver)).fetchone()["id"], u["id"], statement_line or ledger_line)
    return redirect("/finans/mutabakat", "success", f"Fark düzeltme kaydı #{entry} ile kapatıldı." if entry else "Fark kayıt atılmadan kapatıldı.")


@router.get("/mutabakat/ornek-ekstre.xlsx")
def sample_statement(request: Request):
    require_page(request, "/finans/mutabakat")
    return Response(transfer.sample_statement(), media_type=XLSX,
                    headers={"Content-Disposition": "attachment; filename=ornek_psp_ekstresi.xlsx"})


# ---------- Raporlar (FR-39, FR-40, FR-67) ----------
REPORTS = {
    # FR-58: alış KDV'si Magfi'nin ödediği vergidir, satış vergisiyle aynı kovada toplanamaz (505 vat_direction).
    "vergi": ("Vergi toplamları", """SELECT * FROM mv_tax_totals_monthly
                    ORDER BY period_month DESC, vat_direction, iso_country_code, tax_type""",
              [("period_month", "Dönem"), ("direction_label", "Yön"), ("iso_country_code", "Ülke"), ("tax_type", "Vergi"),
               ("tax_class", "Sınıf"), ("currency_code", "Para birimi"), ("tax_amount", "Vergi tutarı"),
               ("tax_amount_local", "Yerel tutar"), ("local_currency_code", "Yerel para"), ("liable_party", "Sorumlu"),
               ("line_count", "Satır")]),
    "dhv": ("Dönemsel vergiler", "SELECT *, CASE WHEN is_due THEN 'Evet' ELSE 'Hayır' END AS due FROM v_periodic_tax ORDER BY period_month DESC, legal_entity_id, tax_type",
            [("period_month", "Dönem"), ("legal_entity", "Tüzel kişilik"), ("iso_country_code", "Ülke"), ("tax_type", "Vergi"), ("rule_code", "Kural kodu"), ("version", "Sürüm"),
             ("revenue", "Dönem matrahı"), ("year_to_date", "Yıl toplamı"), ("threshold_amount", "Eşik"), ("global_threshold_amount", "Dünya geneli eşik"), ("group_revenue", "Grup hasılatı"), ("due", "Eşik aşıldı mı"),
             ("tax_amount", "Vergi tutarı"), ("currency_code", "Para birimi")]),
    "komisyon": ("Segment bazında komisyon", "SELECT * FROM mv_commission_by_segment ORDER BY period_month DESC, segment",
                 [("period_month", "Dönem"), ("segment", "Segment"), ("currency_code", "Para birimi"),
                  ("commission_income", "Komisyon geliri (KDV hariç)")]),
    "kur": ("Kur kaynağına göre dönüşüm", "SELECT * FROM mv_fx_conversion_volume ORDER BY period_month DESC, provider_code",
            [("period_month", "Dönem"), ("provider_code", "Kaynak"), ("base_currency", "Kaynak para"),
             ("quote_currency", "Hedef para"), ("conversions", "Dönüşüm"), ("volume", "Hacim")]),
    "kambiyo": ("Kambiyo farkı", "SELECT * FROM v_fx_difference ORDER BY period_month DESC, source_currency, target_currency",
                [("period_month", "Dönem"), ("source_currency", "Kaynak para"), ("target_currency", "Hedef para"),
                 ("conversions", "Dönüşüm"), ("source_amount", "Kaynak tutar"), ("target_amount", "Hedef tutar"),
                 ("fx_difference", "Kambiyo farkı"), ("functional_currency", "Para birimi"), ("rate_at", "Kur tarihi")]),
    "kursonucu": ("Kambiyo sonucu", "SELECT * FROM v_fx_result ORDER BY period_month DESC, functional_currency",
                  [("period_month", "Dönem"), ("functional_currency", "Para birimi"), ("realized", "Gerçekleşen kur farkı"),
                   ("gains", "Kârlı dönüşüm"), ("losses", "Zararlı dönüşüm"), ("unrealized", "Gerçekleşmemiş kur farkı"),
                   ("total", "Toplam"), ("spread", "Makas geliri")]),
    "emanet": ("Emanet yaşlandırma", "SELECT * FROM v_escrow_aging ORDER BY currency_code, age_bucket",
               [("currency_code", "Para birimi"), ("age_bucket", "Gün"), ("campaigns", "Kampanya"), ("escrow_balance", "Emanet bakiyesi")]),
    "islemler": ("Tüm işlemler", """SELECT f.occurred_at, f.transaction_type, f.amount, f.currency_code, f.amount_local,
                    f.local_currency_code, f.reporting_amount, f.reporting_currency_code, a.display_name AS advertiser, o.display_name AS owner FROM financial_transaction f
                    LEFT JOIN crm_account a ON a.crm_account_id=f.advertiser_id LEFT JOIN crm_account o ON o.crm_account_id=f.community_owner_id
                    ORDER BY f.occurred_at DESC""",
                 [("occurred_at", "Tarih"), ("transaction_type", "Tür"), ("amount", "Tutar"), ("currency_code", "Para"),
                  ("amount_local", "Yerel tutar"), ("local_currency_code", "Yerel para"), ("reporting_amount", "Beyan tutarı"),
                  ("reporting_currency_code", "Beyan para birimi"), ("advertiser", "Reklamveren"),
                  ("owner", "Topluluk sahibi")]),
    # FR-42: yıllık; kapsam kapalı yılda boş döner (430 fn_dac7_sellers)
    "dac7": ("DAC7 satıcı verisi", "SELECT * FROM fn_dac7_sellers(%(yil)s)",
             [("seller_name", "Satıcı"), ("party_type", "Kişi türü"), ("tax_number", "Vergi no"), ("address_country", "Adres ülkesi"),
              ("tax_residence", "Vergi mukimliği"), ("currency_code", "Para birimi"),
              ("q1_consideration", "1. çeyrek kazanç"), ("q1_activities", "1. çeyrek işlem"),
              ("q2_consideration", "2. çeyrek kazanç"), ("q2_activities", "2. çeyrek işlem"),
              ("q3_consideration", "3. çeyrek kazanç"), ("q3_activities", "3. çeyrek işlem"),
              ("q4_consideration", "4. çeyrek kazanç"), ("q4_activities", "4. çeyrek işlem"),
              ("total_consideration", "Yıllık kazanç"), ("total_activities", "Yıllık işlem"), ("fees", "Kesilen komisyon"),
              ("taxes_withheld", "Kesilen vergi"), ("consideration_eur", "Kazanç (EUR)"), ("reportable_label", "Raporlanır mı"),
              ("address", "Tam adres"), ("birth_date", "Doğum tarihi"), ("registration_no", "Sicil no"), ("iban", "IBAN"),
              ("complete_label", "Satıcı bilgisi")]),
    "abb2b": ("AB B2B ters yükümlülük", """SELECT *, CASE WHEN is_reversal THEN 'Evet' ELSE 'Hayır' END AS reversal_label
                    FROM v_eu_b2b_reverse_charge ORDER BY tax_point_date DESC, transaction_id DESC""",
              [("tax_point_date", "Vergi doğum tarihi"), ("iso_country_code", "Ülke"), ("customer", "Müşteri"),
               ("customer_vat_number", "KDV no"), ("tax_type", "Vergi"), ("taxable_base", "Matrah"), ("rate", "Oran"),
               ("tax_amount", "Vergi tutarı"), ("currency_code", "Para birimi"), ("liable_party", "Sorumlu"),
               ("invoice_number", "Fatura no"), ("legal_entity", "Tüzel kişilik"), ("reversal_label", "Ters kayıt")]),
    # FR-62 (435)
    "sirketlerarasi": ("Şirketler arası işlemler", "SELECT * FROM v_intercompany ORDER BY transaction_date DESC, transaction_id DESC",
                       [("transaction_date", "Tarih"), ("provider_entity", "Veren tüzel kişilik"),
                        ("counterparty_entity", "Karşı tüzel kişilik"), ("service_type", "Hizmet türü"), ("method", "Yöntem"),
                        ("rule_code", "Kural kodu"), ("rule_version", "Sürüm"), ("rate", "Oran"), ("base_amount", "Matrah"),
                        ("amount", "Tutar"), ("currency_code", "Para birimi"), ("status", "Durum"), ("journal_entries", "Yevmiye")]),
    "tpkurallar": ("Transfer fiyatlandırma kuralları", "SELECT * FROM v_transfer_pricing_rules ORDER BY rule_code, version",
                   [("rule_code", "Kural kodu"), ("version", "Sürüm"), ("provider_entity", "Veren tüzel kişilik"),
                    ("recipient_entity", "Alan tüzel kişilik"), ("service_type", "Hizmet türü"), ("method", "Yöntem"),
                    ("rate", "Oran"), ("valid_from", "Başlangıç"), ("valid_until", "Bitiş"),
                    ("documentation_ref", "Belge"), ("transactions", "İşlem")]),
}
YEAR_REPORTS = {"dac7"}   # yıl seçilerek açılan raporlar
# Satış vergisi Magfi'nin tahsil edip borçlandığı, alış KDV'si ödediği vergidir: toplamları ayrı satırlarda durur.
VAT_DIRECTION_TR = {"SALES": "Satış / stopaj", "INPUT_DEDUCTIBLE": "Alış KDV'si (indirilecek)",
                    "INPUT_NON_DEDUCTIBLE": "Alış KDV'si (gider)"}


def _report_year(yil):
    """Yıllık raporun yılı: verilmezse geçen yıl (DAC7 bir önceki yılı raporlar); 2023 ile bu yıl arasında."""
    this = dt.date.today().year
    try:
        y = int(yil)
    except (TypeError, ValueError):
        return this - 1
    return min(max(y, 2023), this)


SCREEN_ROWS = 500   # NFR-08: ekranda en çok bu kadar satır; tamamı arka planda hazırlanır (hacimle büyüyen rapor sayfayı tutmaz)


def _report_rows(r, yil, limit=None):
    """Raporun satırları: ekranda sınırlı sayıda; dosyada hepsi, veritabanından parça parça okunarak."""
    sql, params = REPORTS[r][1], ({"yil": yil} if r in YEAR_REPORTS else {})
    if limit:   # rapor sorguları ORDER BY ile biter, en yeni satırlar kalır. Sınır sabit yazılır: saklanan plan parametrenin değerini bilmez
        rows = db.query(f"{sql} LIMIT {limit + 1}", params or None, heavy=db.SCREEN)
    else:
        rows = db.stream(sql, params or None)
    for row in rows:
        if r == "dac7":
            row["reportable_label"] = "Evet" if row["reportable"] else "Hayır (alt sınırın altında)"
            row["complete_label"] = "Tam" if row["details_complete"] else "Eksik"
        if r == "vergi":
            row["direction_label"] = VAT_DIRECTION_TR.get(row["vat_direction"], row["vat_direction"])
        yield row


def _report_file(r, year):
    """Raporun Excel dosyası ve satır sayısı."""
    count = 0

    def rows():
        nonlocal count
        for row in _report_rows(r, year):
            count += 1
            yield {k: (v.replace(tzinfo=None) if isinstance(v, dt.datetime) else v) for k, v in row.items()}
    data = transfer.to_xlsx(_report_title(r, year), REPORTS[r][2], rows())
    return data, count


def _report_title(r, yil):
    return f"{REPORTS[r][0]} {yil}" if r in YEAR_REPORTS else REPORTS[r][0]


# DR-18: bu raporlar materialized view'dan okunur; diğerleri anlık durum olduğu için canlıdır
REPORT_MV = {"vergi": "mv_tax_totals_monthly", "komisyon": "mv_commission_by_segment", "kur": "mv_fx_conversion_volume"}


@router.post("/raporlar/yenile")
def reports_refresh(request: Request, r: str = Form("vergi")):
    u = require_page(request, "/finans/raporlar", write=True)
    # Saatlik iş gibi SERIALIZABLE değildir: bütün defteri okur, okuma kilidi o sıradaki ödemeleri çakıştırırdı (NFR-03)
    db.run("report_refresh", lambda cur: cur.execute("SELECT fn_refresh_report_views(%s)", (u["id"],)), u["id"], serializable=False, heavy=db.SCREEN)
    return redirect(f"/finans/raporlar?r={r if r in REPORTS else 'vergi'}", "success", "Rapor verileri güncellendi.")


@router.get("/raporlar", response_class=HTMLResponse)
def reports(request: Request, r: str = "vergi", yil: str = None):
    u = require_page(request, "/finans/raporlar")
    r = r if r in REPORTS else "vergi"
    title, _sql, cols = REPORTS[r]
    year = _report_year(yil)
    exports = db.query("""SELECT report_export_id, title, status, row_count, created_at, ready_at, error FROM report_export
                           WHERE crm_account_id = %s ORDER BY report_export_id DESC LIMIT 8""", (u["id"],))
    refreshed = db.one("SELECT refreshed_at FROM report_refresh WHERE view_name=%s", (REPORT_MV[r],)) if r in REPORT_MV else None
    dac7 = None
    if r == "dac7":   # FR-42: kapsam kararı ve gönderim durumu
        dac7 = db.one("""SELECT fn_dac7_in_scope(%(y)s) AS in_scope, s.note, s.decided_at, a.display_name AS decided_by,
                                (SELECT seller_count FROM dac7_filing WHERE reporting_year = %(y)s) AS queued
                           FROM (SELECT 1) x LEFT JOIN dac7_scope s ON s.reporting_year = %(y)s
                           LEFT JOIN crm_account a ON a.crm_account_id = s.decided_by""", {"y": year})
    rows = list(_report_rows(r, year, SCREEN_ROWS))
    return render(request, "fin/reports.html", reports=REPORTS, current=r, title=title, cols=cols,
                  rows=rows[:SCREEN_ROWS], truncated=len(rows) > SCREEN_ROWS, screen_rows=SCREEN_ROWS,
                  exports=exports, refreshed=refreshed, year=year,
                  entities=db.query("SELECT legal_entity_id, legal_name FROM legal_entity WHERE is_active ORDER BY legal_entity_id") if r in ("sirketlerarasi", "tpkurallar") else [],
                  currencies=db.query("SELECT currency_code FROM currency WHERE is_active ORDER BY 1") if r == "sirketlerarasi" else [],
                  ic_services=IC_SERVICES, ic_methods=IC_METHODS, today=dt.date.today(),
                  yearly=r in YEAR_REPORTS, years=list(range(dt.date.today().year, 2022, -1)), dac7=dac7)


IC_SERVICES = {"GROUP_SERVICE": "Grup içi hizmet", "FX_CONVERSION": "Kur dönüşümü", "CASH_TRANSFER": "Nakit transferi"}
IC_METHODS = {"COST_PLUS": "Maliyet artı", "CUP": "Karşılaştırılabilir fiyat", "RESALE_PRICE": "Yeniden satış fiyatı", "TNMM": "İşleme dayalı net kâr marjı", "PROFIT_SPLIT": "Kâr bölüşümü"}


@router.post("/raporlar/sirketlerarasi")
def intercompany_post(request: Request, provider: int = Form(...), recipient: int = Form(...), service: str = Form(...), base: str = Form(...),
                      currency: str = Form(...), date: dt.date = Form(...), description: str = Form(""), idem: str = Form(...)):
    """FR-62: işlem iki tüzel kişiliğin defterine birlikte, geçerli transfer fiyat kuralıyla yazılır."""
    u = require_page(request, "/finans/raporlar", write=True)
    txn = db.run("intercompany_post", lambda cur: cur.execute(
        "SELECT fn_intercompany_post(%s::text, %s::bigint, %s::bigint, %s::text, %s::numeric, %s::char(3), %s::date, %s::text, %s::bigint) AS t",
        (idem[:100], provider, recipient, service, parse_amount(base), currency.strip().upper()[:3], date, description[:300], u["id"])).fetchone()["t"], u["id"], idem[:100])
    return redirect("/finans/raporlar?r=sirketlerarasi", "success", f"Şirketler arası işlem #{txn} iki tüzel kişiliğin defterine yazıldı.")


@router.post("/raporlar/tpkurallar")
def tp_rule_add(request: Request, rule_code: str = Form(...), provider: int = Form(...), recipient: int = Form(...), service: str = Form(...), method: str = Form(...),
                rate: Decimal = Form(...), valid_from: dt.date = Form(...), documentation: str = Form(...), reason: str = Form("")):
    """FR-62: transfer fiyat kuralının yeni sürümü; eski işlemler kendi sürümüyle kalır."""
    u = require_page(request, "/finans/raporlar", write=True)
    db.run("tp_rule_add", lambda cur: cur.execute(
        "SELECT fn_tp_rule_add(%s::text, %s::bigint, %s::bigint, %s::text, %s::text, %s::numeric, %s::date, %s::text, %s::bigint)",
        (rule_code.strip().upper()[:40], provider, recipient, service, method, rate / 100, valid_from, documentation[:300], u["id"])), u["id"], reason=reason or documentation)
    return redirect("/finans/raporlar?r=tpkurallar", "success", "Transfer fiyatlandırma kuralı eklendi; sonraki işlemleri etkiler.")


@router.post("/raporlar/dac7/kapsam")
def dac7_scope(request: Request, yil: int = Form(...), kapsam: str = Form(...), gerekce: str = Form("")):
    """FR-42: kapsam analizinin sonucu yıl için kaydedilir (gerekçe zorunlu, denetim izine düşer)."""
    u = require_page(request, "/finans/raporlar", write=True)
    year = _report_year(yil)
    db.run("dac7_scope", lambda cur: cur.execute("SELECT fn_dac7_set_scope(%s,%s,%s,%s)",
                                                 (year, kapsam == "1", gerekce[:500], u["id"])), u["id"])
    return redirect(f"/finans/raporlar?r=dac7&yil={year}", "success",
                    f"{year} DAC7 kapsamı {'açıldı' if kapsam == '1' else 'kapatıldı'}.")


@router.post("/raporlar/dac7/gonder")
def dac7_enqueue(request: Request, yil: int = Form(...)):
    """FR-42: raporlanacak satıcıların verisi dış sisteme gönderim kuyruğuna (target_system='DAC7') yazılır."""
    u = require_page(request, "/finans/raporlar", write=True)
    year = _report_year(yil)

    def work(cur):
        cur.execute("SELECT fn_dac7_enqueue(%s,%s) AS n", (year, u["id"]))
        return cur.fetchone()["n"]
    n = db.run("dac7_enqueue", work, u["id"])
    return redirect(f"/finans/raporlar?r=dac7&yil={year}", "success", f"{year} DAC7 verisi gönderim kuyruğuna alındı: {n} satıcı.")


def _build_export(export_id: int, account: int, r: str, year: int = None):
    """Arka planda raporu üretir, saklar ve isteyene "rapor hazır" bildirimi gönderir (FR-64)."""
    title = _report_title(r, year)
    try:
        if r in REPORT_MV:   # hazırlanan rapor en güncel veriyle üretilir
            with db.tx(account, heavy=db.JOB) as cur:
                cur.execute("SELECT fn_refresh_report_views(%s)", (account,))
        data, count = _report_file(r, year)
        with db.tx(account) as cur:
            cur.execute("SELECT fn_report_export_finish(%s::bigint, %s::bytea, %s::int, NULL)", (export_id, data, count))
            cur.execute("SELECT fn_notify(%s, 'EXPORT_READY', %s::jsonb, 'REPORT_EXPORT', %s)",
                        (account, json.dumps({"title": title, "rows": count}), export_id))
        transfer.log_export("REPORT_XLSX", f"{r}.xlsx", count, account)
    except Exception as e:  # noqa: BLE001 — hata kayda geçer, kullanıcı listede görür
        log.exception("rapor hazırlanamadı")
        with db.tx(account) as cur:
            cur.execute("SELECT fn_report_export_finish(%s::bigint, NULL, NULL, %s::text)", (export_id, str(e)[:300] or "?"))


@router.post("/raporlar/{r}/hazirla")
def report_prepare(request: Request, r: str, yil: str = Form(None)):
    u = require_page(request, "/finans/raporlar", write=True)
    if r not in REPORTS:
        return redirect("/finans/raporlar", "warning", "Rapor bulunamadı.")
    year = _report_year(yil)
    export_id = db.one("SELECT fn_report_export_start(%s::bigint, %s::text, %s::text) AS report_export_id",
                       (u["id"], r, _report_title(r, year)), actor=u["id"])["report_export_id"]
    threading.Thread(target=_build_export, args=(export_id, u["id"], r, year), daemon=True, name=f"export-{export_id}").start()
    back = f"/finans/raporlar?r={r}" + (f"&yil={year}" if r in YEAR_REPORTS else "")
    return redirect(back, "info", "Rapor hazırlanıyor; hazır olunca bildirim alacaksınız.")


@router.get("/raporlar/indir/{eid}")
def report_download(request: Request, eid: int):
    u = require_page(request, "/finans/raporlar")
    e = db.one("SELECT report_code, content FROM report_export WHERE report_export_id=%s AND crm_account_id=%s AND status='READY'",
               (eid, u["id"]))
    if not e:
        return redirect("/finans/raporlar", "warning", "Rapor bulunamadı.")
    return Response(bytes(e["content"]), media_type=XLSX,
                    headers={"Content-Disposition": f"attachment; filename=magfi_{e['report_code']}_{eid}.xlsx"})


@router.get("/raporlar/{r}.xlsx")
def report_xlsx(request: Request, r: str, yil: str = None):
    u = require_page(request, "/finans/raporlar")
    if r not in REPORTS:
        return redirect("/finans/raporlar", "warning", "Rapor bulunamadı.")
    year = _report_year(yil)
    data, count = _report_file(r, year)
    name = f"magfi_{r}_{year}.xlsx" if r in YEAR_REPORTS else f"magfi_{r}.xlsx"
    transfer.log_export("REPORT_XLSX", name, count, u["id"])
    return Response(data, media_type=XLSX,
                    headers={"Content-Disposition": f"attachment; filename={name}"})


# ---------- e-Belge, hatalar, denetim ----------
@router.get("/e-belge", response_class=HTMLResponse)
def outbox(request: Request, ara: str = ""):
    require_page(request, "/finans/e-belge")
    ara = ara.strip()[:40]
    rows = db.query("""SELECT q.queue_id, q.target_system, q.document_format, q.reference_type, q.reference_id, q.status, q.attempts, q.max_attempts,
                              q.external_ref, q.superseded_by, q.prepared_at, COALESCE(q.document_hash, q.payload_hash) AS hash, i.currency_code, c.display_name,
                              COALESCE(cn.credit_note_number, i.invoice_number, d.format_code || ' ' || to_char(d.period_month, 'YYYY-MM')
                                       || CASE WHEN d.revision > 1 THEN ' /' || d.revision ELSE '' END) AS number,
                              COALESCE(cn.net_amount + cn.tax_amount, i.gross_amount) AS gross
                         FROM external_compliance_queue q
                         LEFT JOIN credit_note cn ON q.reference_type = 'CREDIT_NOTE' AND cn.credit_note_id = q.reference_id
                         LEFT JOIN invoice i ON i.invoice_id = CASE q.reference_type WHEN 'INVOICE' THEN q.reference_id
                                                                                     WHEN 'CREDIT_NOTE' THEN cn.original_invoice_id END
                         LEFT JOIN tax_declaration d ON q.reference_type = 'TAX_DECLARATION' AND d.tax_declaration_id = q.reference_id
                         LEFT JOIN crm_account c ON c.crm_account_id = i.counterparty_id
                        WHERE q.target_system <> 'STR' ORDER BY q.queue_id DESC LIMIT 100""")
    formats = db.query("SELECT f.*, j.name AS country FROM edocument_format f JOIN jurisdiction j ON j.iso_country_code = f.country_code "
                       "AND j.level = 'COUNTRY' WHERE f.kind IN ('INVOICE','WITHHOLDING','LEDGER') ORDER BY j.name, f.kind, f.format_code")
    entities = db.query("SELECT legal_entity_id, legal_name FROM legal_entity WHERE is_active ORDER BY legal_entity_id")
    last_month = dt.date.today().replace(day=1) - dt.timedelta(days=1)
    owner_invoices = db.query("""SELECT i.*, c.display_name FROM invoice i JOIN crm_account c ON c.crm_account_id = i.counterparty_id
                                  WHERE i.direction = 'ISSUED_BY_COUNTERPARTY' ORDER BY i.invoice_id DESC LIMIT 50""")
    # FR-43: Magfi'nin kendi düzenlediği belgeler; can_cancel fn_invoice_cancel'ın kuralıdır, asıl denetim oradadır
    own_docs = db.query("""SELECT i.invoice_id, i.invoice_number, i.document_type, i.issue_date, i.gross_amount, i.currency_code, i.status,
                                 c.display_name, n.invoice_number AS reissued_by,
                                 i.status = 'ISSUED' AND i.replaces_invoice_id IS NULL
                                 AND NOT EXISTS (SELECT 1 FROM credit_note cn WHERE cn.original_invoice_id = i.invoice_id)
                                 AND NOT EXISTS (SELECT 1 FROM external_compliance_queue q WHERE q.reference_type = 'INVOICE'
                                                    AND q.reference_id = i.invoice_id AND q.status IN ('SENT','ACCEPTED')) AS can_cancel
                            FROM invoice i JOIN crm_account c ON c.crm_account_id = i.counterparty_id
                            LEFT JOIN invoice n ON n.reissues_invoice_id = i.invoice_id
                           WHERE i.direction <> 'ISSUED_BY_COUNTERPARTY' AND strpos(i.invoice_number, upper(%s)) > 0
                           ORDER BY i.invoice_id DESC LIMIT 50""", (ara,))
    invoice_due = db.query("""SELECT owner, currency_code, count(*) AS n, sum(amount) AS amount, min(due_date) AS since FROM v_owner_invoice_due
                               GROUP BY 1, 2 ORDER BY min(due_date) LIMIT 50""")
    return render(request, "fin/outbox.html", owner_invoices=owner_invoices, own_docs=own_docs, ara=ara, invoice_due=invoice_due, rows=rows, formats=formats, entities=entities, month=last_month.strftime("%Y-%m"),
                  adapters=edoc.ADAPTERS)


@router.get("/e-belge/sahip-faturasi/{fid}")
def owner_invoice_file(request: Request, fid: int):
    u = require_page(request, "/finans/e-belge")
    return documents.open_file(fid, u["id"]) or redirect("/finans/e-belge", "warning", "Belge bulunamadı.")


@router.post("/e-belge/sahip-faturasi/{iid}/iptal")
def owner_invoice_cancel(request: Request, iid: int, reason: str = Form("")):
    """FR-48: hatalı girilen sahip faturası gerekçeyle iptal edilir; ödemeler yeniden fatura bekler."""
    u = require_page(request, "/finans/e-belge", write=True)
    db.run("owner_invoice_cancel", lambda cur: cur.execute("SELECT fn_owner_invoice_cancel(%s::bigint, %s::text, %s::bigint)", (iid, reason[:300], u["id"])), u["id"], str(iid))
    return redirect("/finans/e-belge#owner-invoices", "info", "Fatura kaydı iptal edildi; ödemeler yeniden fatura bekliyor.")


@router.post("/e-belge/fatura/{iid}/iptal")
def invoice_cancel(request: Request, iid: int, reason: str = Form("")):
    """FR-43: Magfi'nin belgesi gerekçeyle iptal edilir; numarası kalır, yerine sıradaki numarayla yenisi düzenlenir."""
    u = require_page(request, "/finans/e-belge", write=True)
    if len(reason.strip()) < 5:
        return redirect("/finans/e-belge#own-documents", "warning", "İptal gerekçesini yazın.")
    db.run("invoice_cancel", lambda cur: cur.execute("SELECT fn_invoice_cancel(%s::bigint, %s::text, %s::bigint)", (iid, reason[:300], u["id"])), u["id"], str(iid))
    return redirect("/finans/e-belge#own-documents", "success", "Belge iptal edildi; yerine yeni numarayla belge düzenlendi.")


def _month(text: str) -> dt.date:
    try:
        return dt.datetime.strptime(text, "%Y-%m").date()
    except ValueError:
        raise db.AppError("22007", "Dönem okunamadı; YYYY-AA biçiminde yazın.") from None


def _file(data: bytes, name: str, actor: int, count: int = 1):
    transfer.log_export("EDOCUMENT", name.replace(".zip", ".xml"), count, actor)
    return Response(data, media_type="application/zip" if name.endswith(".zip") else "application/xml",
                    headers={"Content-Disposition": f"attachment; filename={name}"})


@router.get("/e-belge/indir")
def edocument_download(request: Request, bicim: str, kisilik: int, ay: str):
    """Beyana hazır veri (FR-41): yükümlülük olmasa da indirilir. Beyan tek dosyadır; belge biçimleri ZIP içinde ayrı dosyalardır."""
    u = require_page(request, "/finans/e-belge")
    adapter, month = edoc.ADAPTERS.get(bicim), _month(ay)
    if not adapter or adapter.kind in ("STR", "DAC7"):
        return redirect("/finans/e-belge", "warning", "Bu biçimin eklentisi yok; belgeler kuyrukta bekler.")
    if adapter.kind != "INVOICE":
        out, problems = edoc.build(bicim, edoc.declaration(bicim, kisilik, month))
        if problems:
            return redirect("/finans/e-belge", "warning", problems[0])
        return _file(out, f"{bicim}_{ay}.xml", u["id"])
    docs = db.query("""WITH inv AS (
                           SELECT DISTINCT i.invoice_id FROM invoice i JOIN invoice_line il USING (invoice_id)
                             JOIN financial_transaction f ON f.transaction_id = il.transaction_id AND f.occurred_at = il.transaction_occurred_at
                             JOIN jurisdiction j ON j.iso_country_code = %(country)s AND j.jurisdiction_id IN (i.jurisdiction_id, f.place_of_supply_id)
                            WHERE i.legal_entity_id = %(entity)s AND i.document_type = 'INVOICE' AND i.direction = 'ISSUED_BY_MAGFI'
                              AND i.status = 'ISSUED')
                       SELECT 'INVOICE' AS kind, i.invoice_id AS id, i.invoice_number AS number FROM inv JOIN invoice i USING (invoice_id)
                        WHERE i.issue_date >= %(from)s AND i.issue_date < %(from)s::date + INTERVAL '1 month'
                       UNION ALL
                       SELECT 'CREDIT_NOTE', cn.credit_note_id, cn.credit_note_number FROM inv JOIN credit_note cn ON cn.original_invoice_id = inv.invoice_id
                        WHERE cn.issue_date >= %(from)s AND cn.issue_date < %(from)s::date + INTERVAL '1 month'
                        ORDER BY 1 DESC, 2""", {"country": adapter.country, "entity": kisilik, "from": month})
    if not docs:
        return redirect("/finans/e-belge", "warning", "Bu dönemde belge yok.")
    buf = io.BytesIO()
    with zipfile.ZipFile(buf, "w", zipfile.ZIP_DEFLATED) as z:
        for d in docs:
            out, problems = edoc.build(bicim, edoc.document(d["kind"], d["id"], bicim))
            if out:
                z.writestr(f"{d['number']}.xml", out)
            if problems:   # eksik veri de dosyada görünür: hangi belge, neden üretilemedi
                z.writestr(f"{d['number']}.eksik.txt", "\n".join(problems))
    return _file(buf.getvalue(), f"{bicim}_{ay}.zip", u["id"], len(docs))


@router.post("/e-belge/beyan")
def declaration_enqueue(request: Request, bicim: str = Form(...), kisilik: int = Form(...), ay: str = Form(...)):
    u = require_page(request, "/finans/e-belge", write=True)
    month = _month(ay)
    qid = db.run("declaration_enqueue", lambda cur: cur.execute(
        "SELECT fn_declaration_enqueue(%s::text, %s::bigint, %s::date, %s::bigint) AS q", (bicim, kisilik, month, u["id"])).fetchone()["q"], u["id"], bicim)
    return redirect("/finans/e-belge", "success", f"Beyan kuyruğa yazıldı (#{qid}).")


@router.get("/e-belge/{qid}/dosya")
def queue_file(request: Request, qid: int):
    """Kuyruktaki kaydın dosyası, kayıttaki yükten yeniden üretilir."""
    u = require_page(request, "/finans/e-belge")
    q = db.one("SELECT document_format FROM external_compliance_queue WHERE queue_id = %s AND target_system <> 'STR'", (qid,))
    if not q or q["document_format"] not in edoc.ADAPTERS:
        return redirect("/finans/e-belge", "warning", "Bu biçimin eklentisi yok; belgeler kuyrukta bekler.")
    out, problems = edoc.build(q["document_format"], edoc.job(qid))
    if not out:
        return redirect("/finans/e-belge", "warning", problems[0])
    return _file(out, f"{q['document_format']}_{qid}.xml", u["id"])


@router.post("/e-belge/{qid}/sonuc")
def queue_result(request: Request, qid: int, result: str = Form(...), value: str = Form(...)):
    """Otoriteye elle verilen belgenin sonucu: kabul numarası ya da ret gerekçesi (canlı kullanım)."""
    u = require_page(request, "/finans/e-belge", write=True)
    ok = result == "ok"
    db.run("edocument_result", lambda cur: cur.execute(
        "SELECT fn_edocument_manual_result(%s::bigint, %s::boolean, %s::text, %s::text, %s::bigint)",
        (qid, ok, value if ok else None, None if ok else value, u["id"])), u["id"], str(qid))
    return redirect("/finans/e-belge", "success" if ok else "warning",
                    "Belge kabul edildi olarak işlendi." if ok else "Ret işlendi; düzelttikten sonra yeniden kuyruğa yazabilirsiniz.")


@router.post("/e-belge/{qid}/yeniden")
def queue_retry(request: Request, qid: int):
    u = require_page(request, "/finans/e-belge", write=True)
    new = db.run("outbox_retry", lambda cur: cur.execute("SELECT fn_edocument_retry(%s::bigint, %s::bigint) AS q", (qid, u["id"])).fetchone()["q"],
                 u["id"], str(qid))
    return redirect("/finans/e-belge", "success", f"Belge güncel veriyle yeniden kuyruğa yazıldı (#{new}).")
