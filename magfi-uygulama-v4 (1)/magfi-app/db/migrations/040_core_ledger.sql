-- =====================================================================
-- 040 · Hesap planı, çekirdek varlıklar, işlem, defter, vergi satırı
--       (DR-07, DR-11, DR-12, DR-13, DR-17, DR-20, DR-21, DR-23, DR-24)
-- financial_transaction, ledger_line ve tax_line aylık RANGE bölümlüdür (DR-17);
-- bölüm anahtarı birincil anahtara dahildir, bunlara verilen FK'ler bileşiktir.
-- =====================================================================
SET search_path = magfi, public;

-- DR-23
CREATE TABLE account (
    account_id              BIGINT      GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    account_code            TEXT        NOT NULL UNIQUE,
    account_type            TEXT        NOT NULL CHECK (account_type IN (
                                'WALLET_AVAILABLE','WALLET_HELD','WALLET_RECEIVABLE','ESCROW',
                                'COMMISSION_INCOME','FX_SPREAD_INCOME','FEE_INCOME','FEE_EXPENSE',
                                'TAX_PAYABLE','TAX_RECEIVABLE','FX_GAIN_LOSS','FX_CLEARING','ROUNDING',
                                'CASH','PSP_CLEARING','WRITE_OFF','PROMOTION_EXPENSE')),
    normal_side             TEXT        NOT NULL CHECK (normal_side IN ('DEBIT','CREDIT')),
    owner_legal_entity_id   BIGINT      NOT NULL REFERENCES legal_entity(legal_entity_id),
    owner_crm_account_id    BIGINT      REFERENCES crm_account(crm_account_id),
    currency_code           CHAR(3)     NOT NULL REFERENCES currency(currency_code),
    status                  TEXT        NOT NULL DEFAULT 'ACTIVE' CHECK (status IN ('ACTIVE','CLOSED')),
    CONSTRAINT account_wallet_has_owner CHECK (
        account_type NOT IN ('WALLET_AVAILABLE','WALLET_HELD','WALLET_RECEIVABLE') OR owner_crm_account_id IS NOT NULL)
);

-- DR-21, FR-13: bölümlenmemiş, benzersizlik burada
CREATE TABLE idempotency_key (
    idempotency_key_id      BIGINT      GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    source_system           TEXT        NOT NULL,
    idem_key                TEXT        NOT NULL,
    request_hash            CHAR(64),
    status                  TEXT        NOT NULL DEFAULT 'IN_PROGRESS' CHECK (status IN ('IN_PROGRESS','COMPLETED','FAILED')),
    response                JSONB,
    created_at              TIMESTAMPTZ NOT NULL DEFAULT now(),
    CONSTRAINT idempotency_key_uq UNIQUE (source_system, idem_key)
);

-- DR-24, FR-02: bakiye alanları ledger'dan türetilebilir, bilinçli tekrar (bkz. §3.3)
CREATE TABLE wallet (
    wallet_id               BIGINT      GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    crm_account_id          BIGINT      NOT NULL REFERENCES crm_account(crm_account_id),
    currency_code           CHAR(3)     NOT NULL REFERENCES currency(currency_code),
    available_balance       NUMERIC(19,4) NOT NULL DEFAULT 0 CHECK (available_balance >= 0),   -- FR-02
    held_balance            NUMERIC(19,4) NOT NULL DEFAULT 0 CHECK (held_balance >= 0),
    receivable_balance      NUMERIC(19,4) NOT NULL DEFAULT 0 CHECK (receivable_balance >= 0),
    available_account_id    BIGINT      NOT NULL UNIQUE REFERENCES account(account_id),
    held_account_id         BIGINT      NOT NULL UNIQUE REFERENCES account(account_id),
    receivable_account_id   BIGINT      NOT NULL UNIQUE REFERENCES account(account_id),
    residency_region        TEXT        NOT NULL CHECK (residency_region IN ('TR','BR','EU','KZ','SA')),
    status                  TEXT        NOT NULL DEFAULT 'ACTIVE' CHECK (status IN ('ACTIVE','FROZEN','CLOSED')),
    CONSTRAINT wallet_account_currency_uq UNIQUE (crm_account_id, currency_code)
);

-- DR-24, FR-03
CREATE TABLE community (
    community_id            BIGINT      GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    owner_id                BIGINT      NOT NULL REFERENCES crm_account(crm_account_id),
    telegram_chat_id        BIGINT      NOT NULL UNIQUE,
    title                   TEXT        NOT NULL,
    country_id              BIGINT      NOT NULL REFERENCES jurisdiction(jurisdiction_id),
    currency_code           CHAR(3)     NOT NULL REFERENCES currency(currency_code),
    is_active               BOOLEAN     NOT NULL DEFAULT TRUE
);

-- DR-24, FR-04, FR-05
CREATE TABLE campaign (
    campaign_id             BIGINT      GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    advertiser_id           BIGINT      NOT NULL REFERENCES crm_account(crm_account_id),
    title                   TEXT        NOT NULL,
    budget_amount           NUMERIC(19,4) NOT NULL CHECK (budget_amount > 0),
    currency_code           CHAR(3)     NOT NULL REFERENCES currency(currency_code),
    status                  TEXT        NOT NULL DEFAULT 'DRAFT'
                                        CHECK (status IN ('DRAFT','ACTIVE','PAUSED','COMPLETED','CANCELLED')),
    starts_at               TIMESTAMPTZ,
    ends_at                 TIMESTAMPTZ,
    CONSTRAINT campaign_dates CHECK (ends_at IS NULL OR starts_at IS NULL OR ends_at > starts_at)
);

-- DR-24, FR-05
CREATE TABLE escrow_account (
    escrow_account_id       BIGINT      GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    campaign_id             BIGINT      NOT NULL UNIQUE REFERENCES campaign(campaign_id),
    account_id              BIGINT      NOT NULL UNIQUE REFERENCES account(account_id),
    currency_code           CHAR(3)     NOT NULL REFERENCES currency(currency_code),
    balance                 NUMERIC(19,4) NOT NULL DEFAULT 0 CHECK (balance >= 0),
    status                  TEXT        NOT NULL DEFAULT 'OPEN' CHECK (status IN ('OPEN','CLOSED'))
);

-- DR-24, FR-01, FR-08
CREATE TABLE topup (
    topup_id                BIGINT      GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    wallet_id               BIGINT      NOT NULL REFERENCES wallet(wallet_id),
    amount                  NUMERIC(19,4) NOT NULL CHECK (amount > 0),
    currency_code           CHAR(3)     NOT NULL REFERENCES currency(currency_code),
    fee_amount              NUMERIC(19,4) NOT NULL DEFAULT 0 CHECK (fee_amount >= 0),
    limit_fee_rule_id       BIGINT      REFERENCES limit_fee_rule(limit_fee_rule_id),
    payment_method          TEXT        NOT NULL,
    psp_reference           TEXT,
    status                  TEXT        NOT NULL DEFAULT 'PENDING' CHECK (status IN (
                                'PENDING','CONFIRMED','FAILED','REFUNDED_PARTIAL','REFUNDED_FULL',
                                'CHARGEBACK','CHARGEBACK_DISPUTE','CHARGEBACK_WON')),
    idempotency_key_id      BIGINT      NOT NULL UNIQUE REFERENCES idempotency_key(idempotency_key_id),
    created_at              TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at              TIMESTAMPTZ NOT NULL DEFAULT now()
);

-- DR-24, FR-07, FR-09, FR-37
CREATE TABLE withdrawal (
    withdrawal_id           BIGINT      GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    wallet_id               BIGINT      NOT NULL REFERENCES wallet(wallet_id),
    amount                  NUMERIC(19,4) NOT NULL CHECK (amount > 0),
    currency_code           CHAR(3)     NOT NULL REFERENCES currency(currency_code),
    target_currency         CHAR(3)     NOT NULL REFERENCES currency(currency_code),
    bank_account_enc        BYTEA       NOT NULL,
    bank_account_hash       CHAR(64)    NOT NULL,
    is_new_bank_account     BOOLEAN     NOT NULL,
    two_factor_verified_at  TIMESTAMPTZ,
    status                  TEXT        NOT NULL DEFAULT 'REQUESTED' CHECK (status IN (
                                'REQUESTED','PENDING_APPROVAL','PROCESSING','COMPLETED','FAILED','CANCELLED')),
    idempotency_key_id      BIGINT      NOT NULL UNIQUE REFERENCES idempotency_key(idempotency_key_id),
    created_at              TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at              TIMESTAMPTZ NOT NULL DEFAULT now(),
    -- FR-37: yeni banka hesabına 2FA doğrulanmadan işleme alınamaz
    CONSTRAINT withdrawal_2fa CHECK (
        NOT is_new_bank_account OR status IN ('REQUESTED','PENDING_APPROVAL','CANCELLED','FAILED')
        OR two_factor_verified_at IS NOT NULL)
);

-- DR-20, FR-08, FR-09
CREATE TABLE state_transition_rule (
    state_transition_rule_id BIGINT     GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    entity_type             TEXT        NOT NULL CHECK (entity_type IN ('TOPUP','WITHDRAWAL')),
    from_state              TEXT        NOT NULL,
    to_state                TEXT        NOT NULL,
    CONSTRAINT state_transition_uq UNIQUE (entity_type, from_state, to_state),
    CONSTRAINT state_transition_distinct CHECK (from_state <> to_state)
);

CREATE TABLE state_history (
    state_history_id        BIGINT      GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    entity_type             TEXT        NOT NULL CHECK (entity_type IN ('TOPUP','WITHDRAWAL')),
    entity_id               BIGINT      NOT NULL,
    from_state              TEXT,
    to_state                TEXT        NOT NULL,
    changed_at              TIMESTAMPTZ NOT NULL DEFAULT now(),
    actor_id                BIGINT      REFERENCES crm_account(crm_account_id),
    reason                  TEXT
);
CREATE INDEX state_history_entity_ix ON state_history (entity_type, entity_id, changed_at);

-- DR-24, DR-11, FR-21, FR-52, FR-62 · bölümlü
CREATE TABLE financial_transaction (
    transaction_id          BIGINT      GENERATED ALWAYS AS IDENTITY,
    occurred_at             TIMESTAMPTZ NOT NULL DEFAULT now(),
    transaction_type        TEXT        NOT NULL CHECK (transaction_type IN (
                                'TOPUP','SPEND','PAYOUT','WITHDRAWAL','REFUND','CHARGEBACK',
                                'ADJUSTMENT','FEE','INTERCOMPANY','WRITE_OFF')),
    idempotency_key_id      BIGINT      REFERENCES idempotency_key(idempotency_key_id),
    advertiser_id           BIGINT      REFERENCES crm_account(crm_account_id),
    community_owner_id      BIGINT      REFERENCES crm_account(crm_account_id),
    community_id            BIGINT      REFERENCES community(community_id),
    campaign_id             BIGINT      REFERENCES campaign(campaign_id),
    topup_id                BIGINT      REFERENCES topup(topup_id),
    withdrawal_id           BIGINT      REFERENCES withdrawal(withdrawal_id),
    -- FR-21 vergi bağlantı noktaları
    advertiser_country_id   BIGINT      REFERENCES jurisdiction(jurisdiction_id),
    advertiser_status       TEXT        CHECK (advertiser_status IN ('B2B','B2C')),
    owner_country_id        BIGINT      REFERENCES jurisdiction(jurisdiction_id),
    owner_status            TEXT        CHECK (owner_status IN ('B2B','B2C')),
    place_of_supply_id      BIGINT      REFERENCES jurisdiction(jurisdiction_id),
    tax_point_date          DATE,
    -- FR-52 tüzel kişilik seçimi, FR-62 şirketler arası
    billing_entity_id       BIGINT      REFERENCES legal_entity(legal_entity_id),
    payout_entity_id        BIGINT      REFERENCES legal_entity(legal_entity_id),
    entity_rule_ref         TEXT,
    counterparty_entity_id  BIGINT      REFERENCES legal_entity(legal_entity_id),
    -- tutarlar (DR-11)
    amount                  NUMERIC(19,4) NOT NULL CHECK (amount > 0),
    currency_code           CHAR(3)     NOT NULL REFERENCES currency(currency_code),
    amount_local            NUMERIC(19,4),
    local_currency_code     CHAR(3)     REFERENCES currency(currency_code),
    fx_rate_id              BIGINT      REFERENCES fx_rate(fx_rate_id),
    -- FR-06, FR-57 uygulanan kural sürümleri
    commission_rule_id      BIGINT      REFERENCES commission_rule(commission_rule_id),
    commission_rate         NUMERIC(9,6),
    limit_fee_rule_id       BIGINT      REFERENCES limit_fee_rule(limit_fee_rule_id),
    status                  TEXT        NOT NULL DEFAULT 'POSTED' CHECK (status IN ('POSTED','REVERSED')),
    PRIMARY KEY (transaction_id, occurred_at),
    CONSTRAINT ft_local_pair CHECK ((amount_local IS NULL) = (local_currency_code IS NULL)),
    CONSTRAINT ft_intercompany CHECK (transaction_type <> 'INTERCOMPANY' OR counterparty_entity_id IS NOT NULL)
) PARTITION BY RANGE (occurred_at);

-- DR-07
CREATE TABLE journal_entry (
    journal_entry_id        BIGINT      GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    legal_entity_id         BIGINT      NOT NULL REFERENCES legal_entity(legal_entity_id),
    entry_date              DATE        NOT NULL,           -- yargı alanının yerel tarihi (FR-24)
    posted_at               TIMESTAMPTZ NOT NULL DEFAULT now(),
    entry_type              TEXT        NOT NULL CHECK (entry_type IN (
                                'TOPUP','SPEND','PAYOUT','WITHDRAWAL','REFUND','CHARGEBACK','ADJUSTMENT',
                                'FX_REVALUATION','REVERSAL','WRITE_OFF','FEE','TAX')),
    description             TEXT,
    reverses_entry_id       BIGINT      UNIQUE REFERENCES journal_entry(journal_entry_id),
    source_transaction_id   BIGINT,
    source_transaction_at   TIMESTAMPTZ,
    created_by              BIGINT      REFERENCES crm_account(crm_account_id),
    approved_by             BIGINT      REFERENCES crm_account(crm_account_id),
    ticket_ref              TEXT,
    CONSTRAINT je_source_fk FOREIGN KEY (source_transaction_id, source_transaction_at)
        REFERENCES financial_transaction (transaction_id, occurred_at),
    -- FR-12, FR-55: maker-checker (gerekçe + bilet + farklı onaylayan)
    CONSTRAINT je_maker_checker CHECK (
        entry_type NOT IN ('ADJUSTMENT','WRITE_OFF') OR (
            description IS NOT NULL AND ticket_ref IS NOT NULL
            AND created_by IS NOT NULL AND approved_by IS NOT NULL AND approved_by <> created_by)),
    CONSTRAINT je_reversal_ref CHECK ((entry_type = 'REVERSAL') = (reverses_entry_id IS NOT NULL))
);

-- DR-07, DR-11, DR-23 · bölümlü
CREATE TABLE ledger_line (
    ledger_line_id          BIGINT      GENERATED ALWAYS AS IDENTITY,
    posted_at               TIMESTAMPTZ NOT NULL DEFAULT now(),
    journal_entry_id        BIGINT      NOT NULL REFERENCES journal_entry(journal_entry_id),
    line_no                 SMALLINT    NOT NULL CHECK (line_no > 0),
    account_id              BIGINT      NOT NULL REFERENCES account(account_id),
    currency_code           CHAR(3)     NOT NULL REFERENCES currency(currency_code),
    debit                   NUMERIC(19,4) NOT NULL DEFAULT 0 CHECK (debit >= 0),
    credit                  NUMERIC(19,4) NOT NULL DEFAULT 0 CHECK (credit >= 0),
    amount_local            NUMERIC(19,4),
    local_currency_code     CHAR(3)     REFERENCES currency(currency_code),
    fx_rate_id              BIGINT      REFERENCES fx_rate(fx_rate_id),
    tax_rule_id             BIGINT      REFERENCES tax_rule(tax_rule_id),
    PRIMARY KEY (ledger_line_id, posted_at),
    CONSTRAINT ledger_line_one_side CHECK ((debit > 0 AND credit = 0) OR (credit > 0 AND debit = 0))
) PARTITION BY RANGE (posted_at);
CREATE INDEX ledger_line_entry_ix   ON ledger_line (journal_entry_id);
CREATE INDEX ledger_line_account_ix ON ledger_line (account_id, posted_at);

-- DR-13, FR-18, FR-19, FR-20
CREATE TABLE fx_ledger (
    fx_ledger_id            BIGINT      GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    legal_entity_id         BIGINT      NOT NULL REFERENCES legal_entity(legal_entity_id),
    journal_entry_id        BIGINT      NOT NULL REFERENCES journal_entry(journal_entry_id),
    period_month            DATE        NOT NULL CHECK (period_month = date_trunc('month', period_month)::date),
    kind                    TEXT        NOT NULL CHECK (kind IN ('REALIZED','UNREALIZED','SPREAD')),
    functional_currency     CHAR(3)     NOT NULL REFERENCES currency(currency_code),
    amount                  NUMERIC(19,4) NOT NULL,          -- işaretli: + kâr, − zarar
    fx_rate_id              BIGINT      REFERENCES fx_rate(fx_rate_id)
);

-- DR-12, FR-22, FR-26..28, FR-58 · bölümlü (işlem tarihine göre)
CREATE TABLE tax_line (
    tax_line_id             BIGINT      GENERATED ALWAYS AS IDENTITY,
    transaction_occurred_at TIMESTAMPTZ NOT NULL,
    transaction_id          BIGINT      NOT NULL,
    legal_entity_id         BIGINT      NOT NULL REFERENCES legal_entity(legal_entity_id),
    jurisdiction_id         BIGINT      NOT NULL REFERENCES jurisdiction(jurisdiction_id),
    tax_rule_id             BIGINT      NOT NULL REFERENCES tax_rule(tax_rule_id),
    tax_type                TEXT        NOT NULL,
    tax_class               TEXT        NOT NULL CHECK (tax_class IN ('LINE','EMBEDDED','PERIODIC')),
    tax_point_date          DATE        NOT NULL,
    taxable_base            NUMERIC(19,4) NOT NULL,
    rate                    NUMERIC(9,6) NOT NULL CHECK (rate BETWEEN 0 AND 1),
    tax_amount              NUMERIC(19,4) NOT NULL,          -- ters kayıtta negatif
    currency_code           CHAR(3)     NOT NULL REFERENCES currency(currency_code),
    tax_amount_local        NUMERIC(19,4),
    local_currency_code     CHAR(3)     REFERENCES currency(currency_code),
    fx_rate_id              BIGINT      REFERENCES fx_rate(fx_rate_id),
    liable_party            TEXT        NOT NULL CHECK (liable_party IN ('MAGFI','CUSTOMER','NONE')),
    reason_code             TEXT        NOT NULL,
    is_input_vat            BOOLEAN     NOT NULL DEFAULT FALSE,   -- FR-58
    is_deductible           BOOLEAN,
    purchase_doc_no         TEXT,
    purchase_doc_date       DATE,
    supplier_tax_no         TEXT,
    reverses_tax_line_id    BIGINT,
    PRIMARY KEY (tax_line_id, transaction_occurred_at),
    CONSTRAINT tax_line_txn_fk FOREIGN KEY (transaction_id, transaction_occurred_at)
        REFERENCES financial_transaction (transaction_id, occurred_at),
    CONSTRAINT tax_line_input_vat CHECK (NOT is_input_vat OR
        (is_deductible IS NOT NULL AND purchase_doc_no IS NOT NULL AND purchase_doc_date IS NOT NULL))
) PARTITION BY RANGE (transaction_occurred_at);
CREATE INDEX tax_line_txn_ix    ON tax_line (transaction_id, transaction_occurred_at);
CREATE INDEX tax_line_report_ix ON tax_line (legal_entity_id, jurisdiction_id, tax_type, tax_point_date);

-- Aylık bölümler: 2025-01 … 2027-12 + DEFAULT. Yeni aylar bakım işiyle eklenir.
DO $$
DECLARE t TEXT; m DATE;
BEGIN
  FOREACH t IN ARRAY ARRAY['financial_transaction','ledger_line','tax_line'] LOOP
    m := DATE '2025-01-01';
    WHILE m < DATE '2028-01-01' LOOP
      EXECUTE format('CREATE TABLE %I PARTITION OF %I FOR VALUES FROM (%L) TO (%L)',
                     t || '_' || to_char(m, 'YYYYMM'), t, m, (m + INTERVAL '1 month')::date);
      m := (m + INTERVAL '1 month')::date;
    END LOOP;
    EXECUTE format('CREATE TABLE %I PARTITION OF %I DEFAULT', t || '_default', t);
  END LOOP;
END $$;
