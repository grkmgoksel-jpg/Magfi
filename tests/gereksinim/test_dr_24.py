"""DR-24 [M] Çekirdek varlık tabloları

wallet, community, campaign, escrow_account, topup, withdrawal ve financial_transaction; crm_account, legal_entity, jurisdiction ve account tablolarına bağlıdır.

Kullanım:  python tests/gereksinim/test_dr_24.py
"""
from ortak import main, test


@test("yedi tablo ve yabancı anahtarları")
def _(db):
    links = {"wallet": ("crm_account", "account"), "community": ("crm_account", "jurisdiction", "currency"), "campaign": ("crm_account",),
             "escrow_account": ("campaign", "account"), "topup": ("wallet",), "withdrawal": ("wallet",),
             "financial_transaction": ("crm_account", "legal_entity", "jurisdiction")}
    for table, targets in links.items():
        for target in targets:
            assert db.references(table, target), (table, target)


@test("işlem; bağlantı noktalarını, komisyon ve kişilik kuralını, karşı tüzel kişiliği taşır")
def _(db):
    db.has("financial_transaction", "advertiser_country_id", "advertiser_status", "owner_country_id", "owner_status", "place_of_supply_id", "tax_point_date",
           "commission_rule_id", "billing_entity_id", "payout_entity_id", "billing_rule_id", "payout_rule_id", "counterparty_entity_id")
    assert db.references("financial_transaction", "commission_rule") and db.references("financial_transaction", "entity_selection_rule")


@test("harcama kaydı yükleme → kampanya → topluluk zincirini bağlar")
def _(db):
    adv, o = db.advertiser(), db.owner()
    c, m = db.campaign(adv, 100), db.community(o)
    r = db.row("SELECT * FROM financial_transaction WHERE transaction_id = %s", db.pay(c, m, 100))
    assert (r["advertiser_id"], r["campaign_id"], r["community_id"], r["community_owner_id"]) == (adv, c, m, o), r


if __name__ == "__main__":
    main("DR-24")
