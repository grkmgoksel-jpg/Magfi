"""Banka transferi (FR-09, S20 c): İşleniyor durumundaki çekimi bankaya iletir, yanıta göre sonuçlandırır.

LIVE_MODE=1: çekim banka ödeme emri olur (bank_order). Finans, Banka sayfasından ödeme dosyasını indirip internet
bankacılığına yükler; bankanın sonucunu girince çekim tamamlanır ya da tutar bakiyeye döner.
LIVE_MODE=0: `transfer` bir test bankasıdır; BANK_REJECT_ACCOUNTS içindeki hesapları geri çevirir, diğerlerini öder.
Çekim, yanıt beklenirken İşleniyor durumunda kalır; yanıt alınamazsa arka plan işi yeniden sorar.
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
    if settings.live_mode:
        db.run("bank_order", lambda cur: cur.execute("SELECT fn_bank_order_withdrawal(%s)", (wid,)), actor, str(wid))
        return "PROCESSING"
    paid, reason = transfer(w)
    if paid:
        db.run("withdrawal_complete", lambda cur: cur.execute("SELECT fn_withdrawal_complete(%s, %s)", (wid, actor)), actor, str(wid))
        return "COMPLETED"
    db.run("withdrawal_fail", lambda cur: cur.execute("SELECT fn_withdrawal_fail(%s, %s)", (wid, reason)), actor, str(wid))
    return "FAILED"


def settle_pending():
    """Yanıtı işlenmeden kalan çekimler (süreç yeniden başladıysa ya da banka yanıt vermediyse).
    Ödeme emri olan çekim burada sonuçlanmaz; onu yalnız finans sonuçlandırır."""
    for r in db.query("SELECT withdrawal_id FROM withdrawal w WHERE status = 'PROCESSING' AND updated_at < now() - INTERVAL '1 minute' "
                      "AND NOT EXISTS (SELECT 1 FROM bank_order o WHERE o.withdrawal_id = w.withdrawal_id) ORDER BY updated_at LIMIT 20"):
        settle(r["withdrawal_id"])
