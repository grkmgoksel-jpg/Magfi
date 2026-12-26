"""Bildirim ve e-belge çalışanı (outbox deseni, FR-41, FR-64).

- notification tablosundaki QUEUED kayıtları Telegram (bot) veya e-posta (SMTP) ile gönderir.
  Telegram/SMTP ayarlı değilse kayıt "Geliştirici gelen kutusu"na düşer (DEV_INBOX).
- Gönderilemeyen bildirim 5 denemeye kadar yeniden denenir, sonra MANUAL_REVIEW olur.
- external_compliance_queue'daki PENDING kayıtların belgesini ülkesinin eklentisiyle (services/edoc) üretir
  ve denetler. LIVE_MODE=1 iken belge "hazır" olur; finans otoriteye verip aldığı numarayı girer. Test modunda kabul edilmiş sayılır.
"""
import json
import logging
import smtplib
import ssl
import threading
import time
from collections import deque
from email.message import EmailMessage


from . import db, telegram_api
from .config import settings
from .services import alarms, bank, breaker, fx_auto, reminders, sanctions, vies

log = logging.getLogger("magfi.notify")
DEV_INBOX = deque(maxlen=200)   # geliştirme modunda gönderilen mesajlar (OTP dahil)

TEMPLATES = {
    "TOPUP_CONFIRMED": "Bakiyeniz yüklendi: {amount} {currency} (hizmet bedeli {fee} {currency}).",
    "REFUND_COMPLETED": "İadeniz yapıldı: {amount} {currency} ödediğiniz yönteme geri gönderildi.",
    "REFUND_QUEUED": "İade talebiniz alındı: {amount} {currency} banka transferiyle geri gönderilecek; gönderilince haber vereceğiz.",
    "TOPUP_REJECTED": "{amount} {currency} tutarındaki havaleniz onaylanmadı: {reason}",
    "CHARGEBACK_NOTICE": "Kart ödemenize ters ibraz geldi: {amount} {currency}. Cüzdanınızdan {taken} {currency} düşüldü; karşılanamayan {debt} {currency} borç olarak kaydedildi.",
    "CHARGEBACK_HOLD": "Bir reklamverenin ödemesine ters ibraz geldi; bu paradan aldığınız {amount} {currency} kazanç inceleme bitene kadar bloke edildi.",
    "CHARGEBACK_RELEASED": "Ters ibraz incelemesi bitti: bloke edilen {amount} {currency} kazancınız serbest bırakıldı.",
    "CHARGEBACK_COLLECTED": "Ters ibraz kaybedildi: bloke edilen {amount} {currency} kazancınız geri alındı.",
    "CHARGEBACK_WON": "Ters ibraz itirazı lehinize sonuçlandı: {amount} {currency} için düşülen bakiye ve borç geri alındı.",
    "FRAUD_ALERT": "Şüpheli işlem uyarısı #{case}: {ip} adresinden kısa sürede farklı ülkelerin kartlarıyla ({countries}) bakiye yüklenmeye çalışıldı.",
    "AML_CYCLE_ALERT": "Şüpheli işlem uyarısı #{case}: hesap #{account} için yükleme–çekim döngüsü. Kısa sürede gelen {inflow} {currency} tutarın {withdrawn} {currency} kadarı çekildi.",
    "AML_MULTI_ACCOUNT_ALERT": "Şüpheli işlem uyarısı #{case}: hesap #{account} kısa sürede {count} farklı banka hesabına çekim istedi.",
    "WHT_CERT_OVERDUE": "Eksik stopaj belgesi: {period} dönemindeki {amount} {currency} stopajın belgesi {expected_by} tarihine kadar düzenlenmedi. Finans ekibi takip ediyor.",
    "RESIDENCY_EXPIRING": "Mukimlik belgenizin ({country}) süresi {valid_until} tarihinde doluyor. Yenisini kaydetmezseniz sonraki ödemelerde iç mevzuat stopaj oranı uygulanır.",
    "RESIDENCY_APPROVED": "Mukimlik belgeniz ({country}) onaylandı; sonraki ödemelerde anlaşma oranı uygulanır.",
    "RESIDENCY_REJECTED": "Mukimlik belgeniz ({country}) onaylanmadı: {note}. Düzeltip yeniden gönderebilirsiniz.",
    "WHT_CERT_READY": "Stopaj belgeniz hazır: {period} dönemi {amount} {currency} stopaj, belge no {document}.",
    "WHT_CERT_MISSING": "Kestiğiniz stopajın belgesi bize ulaşmadı: {period} dönemi {amount} {currency}, son tarih {expected_by}. Belgeyi finans ekibine iletin.",
    "WHT_CERT_RECEIVED": "Kestiğiniz stopajın belgesi alındı: {period} dönemi {amount} {currency}, belge no {document}.",
    "VAT_CORRECTED": "KDV numaranız doğrulandı: kesilen {amount} {currency} KDV geri verildi, faturanız ters yükümlülükle yeniden düzenlendi.",
    "BUDGET_SHORT": "\"{title}\" kampanyasının bütçesi açık tekliflerin vergisini karşılamıyor: {amount} {currency} eksik. Teklifleri ödeyebilmek için bütçe ekleyin.",
    "DSR_COMPLETED": "Kişisel veri başvurunuz tamamlandı. Verilerinizin dökümünü Profil sayfasından indirebilirsiniz.",
    "DSR_RECTIFIED": "Düzeltme talebiniz uygulandı: {note}.",
    "DSR_APPROVED": "Silme başvurunuz onaylandı: {note}. Kişisel verileriniz kısa süre içinde anonimleştirilecek.",
    "DSR_REJECTED": "Kişisel veri başvurunuz reddedildi: {note}.",
    "SANCTIONS_MATCH": "Yaptırım listesi eşleşmesi: uyum vakası #{case} açıldı ({list}). Hesabın çekimleri inceleme bitene kadar bekletiliyor.",
    "WITHDRAWAL_HELD": "{amount} {currency} tutarındaki çekiminiz (#{withdrawal}) uyum incelemesine alındı. İnceleme bitince size haber vereceğiz.",
    "WITHDRAWAL_KYC": "{amount} {currency} tutarındaki çekiminiz (#{withdrawal}) kimlik ve ikametgah belgelerinizin onayını bekliyor. Belgeleri Kimlik doğrulama sayfasından yükleyin.",
    "WITHDRAWAL_RELEASED": "Uyum incelemesi tamamlandı: {amount} {currency} tutarındaki çekiminize (#{withdrawal}) panelinizden devam edebilirsiniz.",
    "PAYOUT_RELEASED": "{community} topluluğundaki yayın için bekleyen {amount} {currency} hakedişiniz kullanılabilir bakiyenize geçti; artık çekebilirsiniz.",
    "PAYOUT_DISPUTED": "{community} topluluğundaki yayın için bekleyen hakedişinizden {amount} {currency} reklamverenin itirazıyla geri alındı.",
    "REGISTRATION_DEADLINE": "Vergi kaydı gerekiyor: {country} için kayıt eşiği aşıldı ({reason}). Son kayıt tarihi {due}; kaydı Finans › Kurallar'dan girin.",
    "REGISTRATION_OVERDUE": "Vergi kaydı gecikti: {country} için son kayıt tarihi {due} geçti ve kayıt girilmedi. Finans ekibiyle kaydı tamamlayın.",
    "TOPUP_HELD": "{amount} {currency} tutarındaki bakiye yüklemeniz güvenlik incelemesine alındı. İnceleme olumlu sonuçlanınca bakiyenize geçer.",
    "ALARM_RAISED": "Eşik alarmı: {metric} ölçütü eşiği aştı ({value} > {threshold}). Yönetim › Hata günlüğünden izleyin.",
    "BREACH_OPENED": "Kişisel veri ihlali kaydı #{incident} açıldı. Otoriteye bildirim için son zaman {deadline} ({hours} saat).",
    "KYC_APPROVED": "Kimlik ve ikametgah belgeleriniz onaylandı; eşik üzerindeki çekimleri yapabilirsiniz.",
    "KYC_REJECTED": "Kimlik belgeleriniz onaylanmadı: {note}. Kimlik doğrulama sayfasından yeniden yükleyebilirsiniz.",
    "CHARGEBACK_LOST": "Ters ibraz kapandı: {amount} {currency} kart sağlayıcınıza geri ödendi.",
    "CAMPAIGN_FUNDED": "\"{title}\" kampanyasına {amount} {currency} bütçe ayrıldı.",
    "PAYOUT_RECEIVED": "{community} topluluğundaki yayın için cüzdanınıza {amount} {currency} eklendi.",
    "PAYOUT_CORRECTED": "{community} topluluğundaki yayın ödemenizden {amount} {currency} geri alındı: {note}. Faturanız için düzeltme belgesi düzenlendi.",
    "DEBT_WRITTEN_OFF": "{amount} {currency} tutarındaki borcunuz silindi.",
    "DEBT_OFFSET": "Yeni hakedişinizden {amount} {currency} Magfi'ye olan borcunuza sayıldı.",
    "WITHDRAWAL_STATUS": "Çekim talebiniz tamamlandı: {amount} {currency} banka hesabınıza gönderildi.",
    "WITHDRAWAL_FAILED": "Banka çekiminizi geri çevirdi: {amount} {currency} kullanılabilir bakiyenize döndü. Hesap numaranızı kontrol edip yeniden deneyin.",
    "TELEGRAM_LINKED": "Telegram hesabınız Magfi'ye bağlandı. Bildirimler artık buraya gelecek.",
    "WELCOME": "Magfi'ye hoş geldiniz.",
    "EXPORT_READY": "Raporunuz hazır: {title} ({rows} satır). Finans → Raporlar sayfasından indirebilirsiniz.",
    "PERIOD_CLOSE_REMINDER": "Dönem kapanışı yaklaşıyor: {period} dönemi en geç {deadline} tarihinde kapatılmalı. Cüzdan-defter farkı {recon}, eşleşmemiş PSP satırı {psp}, bekleyen stopaj belgesi {wht}.",
    "PERIOD_CLOSED": "{period} dönemi kapatıldı ({by}); {entries} yevmiye kaydı kesinleşti, bu döneme artık kayıt eklenemez.",
    "OFFER_RECEIVED": "{community} için yeni reklam teklifi: \"{campaign}\", {amount} {currency}. Magfi'de kabul edip yayınlayabilirsiniz.",
    "OFFER_ACCEPTED": "{community}, \"{campaign}\" teklifinizi kabul etti; reklam yayınlanınca haber vereceğiz.",
    "OFFER_REJECTED": "{community}, \"{campaign}\" teklifinizi reddetti. Tutar emanette kullanılabilir kaldı.",
    "OFFER_CANCELLED": "\"{campaign}\" kampanyasının {community} teklifi reklamveren tarafından geri çekildi.",
    "COMMUNITY_APPROVED": "{community} doğrulandı; artık vitrine çıkarıp teklif alabilirsiniz.",
    "COMMUNITY_REJECTED": "{community} başvurusu reddedildi: {reason}",
    "OFFER_PUBLISHED": "{community}, \"{campaign}\" reklamını yayınladı: {url} — kontrol edip ödemeyi onaylayın.",
}


LANG_SQL = "COALESCE(c.preferred_language, j.default_language, 'tr')"  # alıcının dili: seçtiği, yoksa ülkesininki
LANG_JOIN = "LEFT JOIN crm_account c ON c.crm_account_id = n.crm_account_id LEFT JOIN jurisdiction j ON j.jurisdiction_id = c.country_id"


def localize(text, lang):
    """Türkçe metni alıcının diline çevirir (app/i18n katalogları); çevirisi olmayan dil ya da metin Türkçe kalır."""
    from . import i18n
    return i18n.text(lang, text) if lang in i18n.LANGS and lang != i18n.DEFAULT else text


def render(template, params, lang="tr"):
    """Bildirim metni: tutarlar alıcının dilinin sayı biçimiyle yazılır, metin o dile çevrilir."""
    from . import i18n
    from .web import money
    lang = lang if lang in i18n.LANGS else i18n.DEFAULT
    token = i18n.CURRENT.set(lang)
    try:
        p = {k: (money(v) if k in ("amount", "fee") and v is not None else v) for k, v in (params or {}).items()}
        try:
            text = TEMPLATES.get(template, template).format(**p)
        except (KeyError, IndexError):
            text = TEMPLATES.get(template, template)
    finally:
        i18n.CURRENT.reset(token)
    return localize(text, lang)


def send(channel, address, text, subject="Magfi bildirimi", account=None, buttons=None):
    """Tek mesaj gönderir; sağlayıcı adını döndürür. Geliştirme modunda kopyası gelen kutusuna da düşer.

    `account`: alıcının crm_account_id'si. Gelen kutusunda her kullanıcı yalnız kendi mesajlarını görür.
    """
    if settings.dev_mode:
        DEV_INBOX.appendleft({"time": time.strftime("%H:%M:%S"), "channel": channel, "to": address, "text": text,
                              "account": account, "buttons": buttons})
    if channel == "TELEGRAM" and settings.telegram_bot_token:
        body = {"chat_id": address, "text": text}
        if buttons:  # Telegram satır içi düğmeleri: [[{"text": …, "callback_data": …}, …]]
            body["reply_markup"] = {"inline_keyboard": buttons}
        telegram_api.post("sendMessage", body, timeout=10)
        return "TELEGRAM_BOT"
    if channel == "EMAIL" and settings.smtp_host:
        msg = EmailMessage()
        msg["From"], msg["To"], msg["Subject"] = settings.smtp_from, address, subject
        msg.set_content(text)
        ssl_ctx = ssl.create_default_context() if settings.smtp_tls else None
        with (smtplib.SMTP_SSL(settings.smtp_host, settings.smtp_port, timeout=10, context=ssl_ctx) if settings.smtp_tls == "ssl"
              else smtplib.SMTP(settings.smtp_host, settings.smtp_port, timeout=10)) as s:
            if settings.smtp_tls == "starttls":
                s.starttls(context=ssl_ctx)
            if settings.smtp_user:
                s.login(settings.smtp_user, settings.smtp_password)
            s.send_message(msg)
        return "SMTP"
    if not settings.dev_mode:   # gönderilmeyen mesaj "gönderildi" sayılmasın, metni (doğrulama kodu) günlüğe yazılmasın
        raise RuntimeError(f"{channel} kanalı ayarlı değil; mesaj gönderilemedi")
    log.info("[DEV_INBOX] %s → %s: %s", channel, address, text)
    return "DEV_INBOX"


def offer_buttons(template, related_type, related_id, lang):
    """Yeni teklif bildirimi Telegram'da "Kabul et / Reddet" düğmeleriyle gider (telegram_bot.handle_callback)."""
    if template != "OFFER_RECEIVED" or related_type != "AD_OFFER" or not related_id:
        return None
    return [[{"text": localize("✅ Kabul et", lang), "callback_data": f"offer:{related_id}:1"},
             {"text": localize("❌ Reddet", lang), "callback_data": f"offer:{related_id}:0"}]]


def send_direct(notification_id, text):
    """OTP gibi açık metni veritabanına yazılmayan mesajlar: uygulama aynı istekte gönderir."""
    # FR-64: aynı işlemde yazılan e-posta kopyası da gönderilir (Telegram bağlı kullanıcı)
    for row in db.query(f"""SELECT n.notification_id, n.channel, n.crm_account_id, fn_contact_address(n.contact_point_id) AS address, {LANG_SQL} AS lang
                              FROM notification m JOIN notification n ON (n.crm_account_id, n.template_code, n.created_at) = (m.crm_account_id, m.template_code, m.created_at)
                               AND (n.related_type, n.related_id) IS NOT DISTINCT FROM (m.related_type, m.related_id) {LANG_JOIN}
                             WHERE m.notification_id = %s AND n.status = 'QUEUED' ORDER BY n.notification_id""", (notification_id,)):
        _send_code(row, text)


def _send_code(row, text):
    notification_id = row["notification_id"]
    try:
        provider = send(row["channel"], row["address"], localize(text, row["lang"]),
                        localize("Magfi doğrulama kodu", row["lang"]), account=row["crm_account_id"])
        db.query("SELECT fn_notification_sent(%s::bigint, %s::text)", (notification_id, provider))
    except Exception as e:  # noqa: BLE001
        db.query("SELECT fn_notification_sent(%s::bigint, NULL)", (notification_id,))
        db.log_error("MGN01", "send_direct", str(e), handling="ALERT")


def process_notifications():
    rows = db.query(f"""SELECT n.notification_id, n.channel, n.template_code, n.template_params, n.attempts, n.crm_account_id,
                              n.related_type, n.related_id,
                              fn_contact_address(n.contact_point_id) AS address, {LANG_SQL} AS lang
                         FROM notification n {LANG_JOIN} WHERE n.status = 'QUEUED' AND n.template_code NOT LIKE 'OTP_%'
                          AND n.next_attempt_at <= now()
                        ORDER BY n.created_at LIMIT 20""")
    closed = {}   # NFR-10: kanal başına devre kesici kararı bu tur için bir kez alınır
    for r in rows:
        ch = r["channel"]
        if ch not in closed:
            closed[ch] = breaker.allow(ch)
        if not closed[ch]:
            continue   # devre açık: bildirim beklemede kalır, deneme hakkı harcanmaz
        try:
            # Metin üretimi de try içinde: hatalı parametreli tek bildirim kuyruğu ve işçinin diğer işlerini kilitlemesin
            text = render(r["template_code"], r["template_params"], r["lang"])
            buttons = offer_buttons(r["template_code"], r["related_type"], r["related_id"], r["lang"]) \
                if r["channel"] == "TELEGRAM" else None
            provider = send(r["channel"], r["address"], text, localize("Magfi bildirimi", r["lang"]), account=r["crm_account_id"],
                            buttons=buttons)
            db.query("SELECT fn_notification_result(%s, TRUE, %s)", (r["notification_id"], provider))
            breaker.record(ch, True)
        except Exception as e:  # noqa: BLE001
            # Üstel geri çekilmeyle yeniden denenir, 5. başarısızlıkta MANUAL_REVIEW (fn_notification_result)
            db.query("SELECT fn_notification_result(%s, FALSE, NULL)", (r["notification_id"],))
            if not isinstance(e, (KeyError, ValueError, TypeError)):   # şablon hatası servis hatası değildir
                breaker.record(ch, False, str(e))
                closed[ch] = breaker.allow(ch)
            db.log_error("MGN01", "notification_worker", str(e), request_ref=str(r["notification_id"]), handling="RETRIED")


def process_outbox():
    """E-belge ve beyan kuyruğu: her biçimi kendi eklentisi (services/edoc) üretir. Eklentisi olmayan biçim beklemede kalır (S8)."""
    from .services import edoc
    # Biçim başına en eski 10 kayıt: kapalı bir servisin biriken kayıtları diğer ülkelerin sırasını tutmaz
    rows = db.query("""SELECT q.* FROM unnest(%s::text[]) AS f(code) CROSS JOIN LATERAL (
                              SELECT queue_id, target_system, document_format FROM external_compliance_queue
                               WHERE status = 'PENDING' AND document_format = f.code AND next_attempt_at <= now()
                                 AND (prepared_at IS NULL OR NOT %s)
                               ORDER BY queue_id LIMIT 10) q ORDER BY q.queue_id""", (list(edoc.ADAPTERS), settings.live_mode))
    closed = {}   # NFR-10: devre açıkken o servisin kayıtları PENDING kalır, deneme hakkı harcanmaz, harcamalar etkilenmez
    for r in rows:
        service, adapter = r["target_system"], edoc.ADAPTERS[r["document_format"]]
        if service not in closed:
            closed[service] = not breaker.allow(service)
        if closed[service]:
            continue
        try:
            doc = edoc.job(r["queue_id"])
            if adapter.waits_previous and doc.get("previous_status") == "PENDING":
                # önceki belgenin dış numarası gerekir; deneme hakkı harcanmadan bir dakika sonra yeniden bakılır
                db.query("SELECT fn_outbox_defer(%s::bigint, 60)", (r["queue_id"],))
                continue
            payload, problems = edoc.build(r["document_format"], doc)
        except Exception as e:  # noqa: BLE001
            # Yük okunamadı ya da belge üretilemedi: dış servis hatası değildir, devreyi açmaz
            db.query("SELECT fn_outbox_result(%s, FALSE, NULL, %s)", (r["queue_id"], str(e)[:500]))
            db.log_error("MGX01", "edocument_outbox", str(e), request_ref=str(r["queue_id"]), handling="RETRIED")
            continue
        if problems:   # belge kendisi hatalı: yeniden denemek düzeltmez, doğrudan elle incelemeye
            db.query("SELECT fn_outbox_result(%s, FALSE, NULL, %s, TRUE)", (r["queue_id"], "; ".join(problems)[:500]))
            db.log_error("MGI01", "edocument_outbox", "; ".join(problems), request_ref=str(r["queue_id"]))
            continue
        if settings.live_mode:   # otomatik gönderim yok: dosya hazır, sonucu finans girer (fn_edocument_manual_result)
            db.query("SELECT fn_outbox_document(%s::bigint, %s::text, TRUE)", (r["queue_id"], edoc.digest(payload)))
            continue
        try:
            ref = edoc.transmit(adapter, doc, payload)
        except Exception as e:  # noqa: BLE001
            # Üstel geri çekilme (60, 120, 240 … sn), deneme sınırında MANUAL_REVIEW (fn_outbox_result)
            db.query("SELECT fn_outbox_result(%s, FALSE, NULL, %s)", (r["queue_id"], str(e)[:500]))
            breaker.record(service, False, str(e))
            closed[service] = not breaker.allow(service)
            db.log_error("MGX01", "edocument_outbox", str(e), request_ref=str(r["queue_id"]), handling="RETRIED")
            continue
        db.query("SELECT fn_outbox_document(%s::bigint, %s::text, FALSE)", (r["queue_id"], edoc.digest(payload)))
        db.query("SELECT fn_outbox_result(%s, TRUE, %s)", (r["queue_id"], ref))
        breaker.record(service, True)


JOBS = (  # adlar çağrı anında çözülür (testler işleri değiştirebilsin)
    ("bildirim", lambda: process_notifications()),
    ("e-belge", lambda: process_outbox()),
    ("çekim", lambda: bank.settle_pending()),            # FR-09: yanıtı işlenmemiş banka transferleri
    ("kur", lambda: fx_auto.maybe_fetch()),
    ("hatırlatma", lambda: reminders.maybe_run()),
    ("yaptırım", lambda: sanctions.maybe_rescreen()),   # FR-36: liste güncellenince yeniden tarama
    ("KDV no", lambda: vies.maybe_recheck()),            # FR-29: yanıt alınamayan doğrulamalar
    ("alarm", lambda: alarms.maybe_check()),             # NFR-13: eşik alarmları
)


def run_jobs():
    """Her iş ayrı korunur: biri hata verirse sonrakiler yine çalışır. Eskiden bildirim veya e-Fatura adımındaki kalıcı
    bir hata, her turda kur çekimini atlatıyordu; TCMB kurlarının süresi dolunca farklı para birimli ödemeler MG007 ile durur."""
    for name, job in JOBS:
        try:
            job()
        except Exception:  # noqa: BLE001
            log.exception("çalışan hatası (%s)", name)


def worker(stop: threading.Event):
    while not stop.is_set():
        run_jobs()
        stop.wait(3)
