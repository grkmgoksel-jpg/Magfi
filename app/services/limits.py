"""Limit ve ücret kuralları (FR-57). Seçim ve denetim veritabanındadır (555); burada yalnız ekrana okunur."""
from .. import db


def rules_for(operation: str, account: int) -> list:
    """Hesabın cüzdanlarına uygulanan limit ve ücret kuralları, bugün ve bu ay kullanılan tutarla."""
    return db.query("""SELECT w.currency_code, r.min_amount, r.max_amount, r.daily_limit, r.monthly_limit, r.fee_rate, r.fee_min,
                              u.used_today, u.used_month
                         FROM wallet w JOIN crm_account c USING (crm_account_id)
                        CROSS JOIN LATERAL fn_limit_rule(%s, c.country_id, c.segment, w.currency_code) r
                        CROSS JOIN LATERAL fn_limit_usage(%s, w.wallet_id) u
                        WHERE w.crm_account_id = %s ORDER BY w.currency_code""", (operation, operation, account))
