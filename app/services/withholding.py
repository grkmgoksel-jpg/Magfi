"""Stopaj belgeleri: sahip ve ay bazında özet (topluluk ve finans ekranları ortak kullanır)."""
from .. import db

GROUPS = """
SELECT w.community_owner_id, c.display_name AS owner, c.role = 'ADVERTISER' AS by_customer, w.period_month, w.currency_code,
       count(*) FILTER (WHERE w.status <> 'CANCELLED') AS lines,
       sum(w.taxable_base) FILTER (WHERE w.status <> 'CANCELLED') AS base,
       sum(w.tax_amount) FILTER (WHERE w.status <> 'CANCELLED') AS amount,
       sum(w.tax_amount) FILTER (WHERE w.status IN ('EXPECTED','OVERDUE')) AS open_amount,
       min(w.expected_by) AS expected_by, max(w.received_on) AS received_on,
       string_agg(DISTINCT w.document_ref, ', ') AS documents,
       max(w.document_file_id) AS document_file_id,
       CASE WHEN bool_and(w.status IN ('RECEIVED','CANCELLED')) THEN 'RECEIVED'
            WHEN bool_or(w.status = 'OVERDUE') THEN 'OVERDUE' ELSE 'EXPECTED' END AS status
  FROM withholding_certificate w JOIN crm_account c ON c.crm_account_id = w.community_owner_id
 WHERE {where}
 GROUP BY w.community_owner_id, c.display_name, c.role, w.period_month, w.currency_code
HAVING count(*) FILTER (WHERE w.status <> 'CANCELLED') > 0
 ORDER BY w.period_month DESC, (bool_and(w.status IN ('RECEIVED','CANCELLED'))), c.display_name
 LIMIT 200"""


def groups(owner: int | None = None) -> list[dict]:
    if owner is None:
        return db.query(GROUPS.format(where="TRUE"))
    return db.query(GROUPS.format(where="w.community_owner_id = %s"), (owner,))
