"""Banka transferi (FR-09, S20 c): İşleniyor durumundaki çekimi bankaya iletir, yanıta göre sonuçlandırır.

Gerçek banka bağlantısı yoktur: `transfer` bir test bankasıdır; BANK_REJECT_ACCOUNTS içindeki hesapları geri çevirir,
diğerlerini öder. Çekim, yanıt beklenirken İşleniyor durumunda kalır; yanıt alınamazsa arka plan işi yeniden sorar.
"""
import hashlib

from .. import db
from ..config import settings


def transfer(withdrawal: dict):
    """(ödendi mi, ret gerekçesi). Hesap numarası çözülmez, özetiyle karşılaştırılır."""
    rejected = {hashlib.sha256(a.encode()).hexdigest() for a in settings.bank_reject_accounts}
    if withdrawal["bank_account_hash"].strip() in rejected:
        return False, "Banka reddetti: alıcı hesabı kapalı"
    return True, None


def settle(wid, actor=None) -> str:
    """Bankanın yanıtını işler; çekimin son durumunu döndürür."""
    w = db.one("SELECT withdrawal_id, bank_account_hash, status FROM withdrawal WHERE withdrawal_id = %s", (wid,))
    if w["status"] != "PROCESSING":
        return w["status"]
    paid, reason = transfer(w)
    if paid:
        db.run("withdrawal_complete", lambda cur: cur.execute("SELECT fn_withdrawal_complete(%s, %s)", (wid, actor)), actor, str(wid))
        return "COMPLETED"
    db.run("withdrawal_fail", lambda cur: cur.execute("SELECT fn_withdrawal_fail(%s, %s)", (wid, reason)), actor, str(wid))
    return "FAILED"


def settle_pending():
    """Yanıtı işlenmeden kalan çekimler (süreç yeniden başladıysa ya da banka yanıt vermediyse)."""
    for r in db.query("SELECT withdrawal_id FROM withdrawal WHERE status = 'PROCESSING' AND updated_at < now() - INTERVAL '1 minute' "
                      "ORDER BY updated_at LIMIT 20"):
        settle(r["withdrawal_id"])
