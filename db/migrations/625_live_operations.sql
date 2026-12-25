-- =====================================================================
-- 625 · Canlı kullanım: havale ile yükleme, banka ödeme emirleri, resmî yaptırım listeleri, e-belgede elle sonuç
--   · Test sağlayıcıları yalnız LIVE_MODE=0 iken çalışır. Canlıda para, bankada gerçekleştikten sonra deftere yazılır:
--     yüklemeyi finans (ya da banka ekstresi) onaylar, çekim ve iade banka ödeme emri olur (FR-01, FR-09, FR-10).
--   · Yaptırım listesi BM, OFAC ve AB'nin yayımladığı dosyalardan yüklenir (FR-36); eşleştirme veritabanındadır.
--   · Otoriteye elle verilen e-belgenin kabul numarasını ya da ret gerekçesini finans girer (FR-41).
-- =====================================================================
SET search_path = magfi, public;

INSERT INTO error_code (sqlstate, name, category, http_status, is_retryable, message_tr, message_en) VALUES
 ('MG078','COMPANY_ACCOUNT_INVALID','VALIDATION',400,FALSE,
  'Şirket hesabı geçersiz: banka adı, geçerli bir IBAN ya da hesap numarası ve para birimi gerekir.',
  'The company account is invalid.'),
 ('MG079','BANK_TRANSFER_MISMATCH','BUSINESS',409,FALSE,
  'Havale yüklemeyle eşleşmiyor: tutar ve para birimi aynı olmalı, banka referansı daha önce kullanılmamış olmalı.',
  'The bank transfer does not match the top-up.'),
 ('MG080','BANK_ORDER_STATE','BUSINESS',409,FALSE,
  'Ödeme emri bu işleme uygun durumda değil.', 'The payment order is not in a suitable state.');

INSERT INTO external_service (service_code, description) VALUES
 ('FX_BCB',     'Brezilya Merkez Bankası PTAX kurları (FR-15)'),
 ('FX_BNR',     'Romanya Merkez Bankası kurları (FR-15)'),
 ('FX_NBK',     'Kazakistan Merkez Bankası kurları (FR-15)'),
 ('LIST_UN',    'BM yaptırım listesi (FR-36)'),
 ('LIST_OFAC',  'OFAC yaptırım listesi (FR-36)'),
 ('LIST_EU',    'AB yaptırım listesi (FR-36)');
UPDATE fx_provider SET endpoint_url = v.url FROM (VALUES
 ('BCB_PTAX', 'https://olinda.bcb.gov.br/olinda/servico/PTAX/versao/v1/odata'),
 ('BNR',      'https://curs.bnr.ro/nbrfxrates.xml'),
 ('NBK',      'https://nationalbank.kz/rss/get_rates.cfm')) AS v(code, url) WHERE provider_code = v.code;

INSERT INTO notification_template (template_code, description) VALUES
 ('TOPUP_REJECTED', 'Havale ile yükleme finans tarafından reddedildi'),
 ('REFUND_QUEUED',  'İade talebi alındı; banka transferi bekleniyor');

ALTER TABLE data_exchange_job DROP CONSTRAINT data_exchange_job_job_type_check;
ALTER TABLE data_exchange_job ADD CONSTRAINT data_exchange_job_job_type_check CHECK (job_type IN (
    'PSP_STATEMENT','FX_RATES_TCMB','REPORT_XLSX','EINVOICE_UBL_TR','EINVOICE_NFSE','EINVOICE_RO','DSR_EXPORT','EDOCUMENT','BANK_PAYMENTS'));

-- ---------------------------------------------------------------------
-- 1. Şirketin banka hesapları: reklamveren havaleyi buraya yapar, ödeme dosyasında borçlu hesap budur
-- ---------------------------------------------------------------------
CREATE TABLE company_bank_account (
    company_bank_account_id BIGINT      GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    legal_entity_id  BIGINT      NOT NULL REFERENCES legal_entity,
    currency_code    CHAR(3)     NOT NULL REFERENCES currency,
    bank_name        TEXT        NOT NULL CHECK (length(btrim(bank_name)) BETWEEN 2 AND 100),
    account_no       TEXT        NOT NULL,
    bic              TEXT        CHECK (bic ~ '^[A-Z]{6}[A-Z0-9]{2}([A-Z0-9]{3})?$'),
    is_active        BOOLEAN     NOT NULL DEFAULT TRUE,
    created_by       BIGINT      NOT NULL REFERENCES crm_account(crm_account_id),
    created_at       TIMESTAMPTZ NOT NULL DEFAULT now()
);
CREATE UNIQUE INDEX company_bank_account_active_uq ON company_bank_account (legal_entity_id, currency_code) WHERE is_active;
CREATE TRIGGER company_bank_account_audit AFTER INSERT OR UPDATE ON company_bank_account
    FOR EACH ROW EXECUTE FUNCTION fn_audit_row('company_bank_account_id');

CREATE FUNCTION fn_iban_ok(p_iban TEXT) RETURNS BOOLEAN   -- ISO 13616 mod 97 denetimi
LANGUAGE plpgsql IMMUTABLE SET search_path = magfi, public AS $$
DECLARE v TEXT; c TEXT; r INT := 0; n INT;
BEGIN
    IF p_iban !~ '^[A-Z]{2}[0-9]{2}[A-Z0-9]{10,30}$' THEN RETURN FALSE; END IF;
    v := substr(p_iban, 5) || left(p_iban, 4);
    FOREACH c IN ARRAY string_to_array(v, NULL) LOOP
        n := CASE WHEN c ~ '[0-9]' THEN c::INT ELSE ascii(c) - 55 END;
        r := (r * CASE WHEN n > 9 THEN 100 ELSE 10 END + n) % 97;
    END LOOP;
    RETURN r = 1;
END $$;

CREATE FUNCTION fn_company_account_set(p_currency CHAR(3), p_bank TEXT, p_account TEXT, p_bic TEXT, p_actor BIGINT) RETURNS BIGINT
LANGUAGE plpgsql SECURITY DEFINER SET search_path = magfi, public AS $$
DECLARE v_id BIGINT; v_no TEXT := upper(regexp_replace(COALESCE(p_account, ''), '[\s-]', '', 'g')); v_ent BIGINT := fn_default_entity();
        v_bic TEXT := NULLIF(upper(btrim(p_bic)), '');
BEGIN
    IF NOT EXISTS (SELECT 1 FROM crm_account WHERE crm_account_id = p_actor AND role = 'FINANCE') THEN
        RAISE EXCEPTION 'Şirket hesabını yalnız finans tanımlar' USING ERRCODE = '42501';
    END IF;
    IF length(btrim(COALESCE(p_bank, ''))) < 2 OR NOT EXISTS (SELECT 1 FROM currency WHERE currency_code = p_currency AND is_active)
       OR NOT (fn_iban_ok(v_no) OR v_no ~ '^[0-9]{6,24}$') OR v_bic !~ '^[A-Z]{6}[A-Z0-9]{2}([A-Z0-9]{3})?$' THEN
        RAISE EXCEPTION 'Şirket hesabı geçersiz' USING ERRCODE = 'MG078';
    END IF;
    UPDATE company_bank_account SET is_active = FALSE WHERE legal_entity_id = v_ent AND currency_code = p_currency AND is_active;
    INSERT INTO company_bank_account (legal_entity_id, currency_code, bank_name, account_no, bic, created_by)
    VALUES (v_ent, p_currency, btrim(p_bank), v_no, v_bic, p_actor) RETURNING company_bank_account_id INTO v_id;
    RETURN v_id;
END $$;

-- ---------------------------------------------------------------------
-- 2. Havale ile yükleme
-- ---------------------------------------------------------------------
-- Açıklamaya yazılacak kod: MGF + 8 hane yükleme no + 2 hane denetim (yanlış yazılan kod başka yüklemeye gitmesin)
CREATE FUNCTION fn_topup_code(p_topup BIGINT) RETURNS TEXT LANGUAGE sql IMMUTABLE AS $$
    SELECT 'MGF' || lpad(p_topup::TEXT, 8, '0') || lpad((98 - (p_topup * 100) % 97)::TEXT, 2, '0')
$$;

CREATE FUNCTION fn_topup_bank_confirm(p_topup BIGINT, p_amount NUMERIC, p_currency CHAR(3), p_bank_ref TEXT, p_actor BIGINT) RETURNS BIGINT
LANGUAGE plpgsql SET search_path = magfi, public AS $$
DECLARE t RECORD; v_ref TEXT := NULLIF(left(btrim(p_bank_ref), 100), '');
BEGIN
    IF NOT EXISTS (SELECT 1 FROM crm_account WHERE crm_account_id = p_actor AND role = 'FINANCE') THEN
        RAISE EXCEPTION 'Havaleyi yalnız finans onaylar' USING ERRCODE = '42501';
    END IF;
    PERFORM pg_advisory_xact_lock(hashtext('bank_ref'), hashtext(COALESCE(v_ref, '')));   -- aynı dekont iki yüklemeye yazılmasın
    SELECT * INTO t FROM topup WHERE topup_id = p_topup AND payment_method = 'BANK_TRANSFER' FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'Havale ile yükleme bulunamadı' USING ERRCODE = 'P0002'; END IF;
    IF v_ref IS NULL OR t.amount IS DISTINCT FROM p_amount OR t.currency_code IS DISTINCT FROM p_currency
       OR EXISTS (SELECT 1 FROM topup WHERE psp_reference = v_ref AND topup_id <> p_topup) THEN
        RAISE EXCEPTION 'Havale eşleşmiyor: % % / % %', p_amount, p_currency, t.amount, t.currency_code USING ERRCODE = 'MG079';
    END IF;
    RETURN fn_topup_confirm(p_topup, v_ref, p_actor);
END $$;

CREATE FUNCTION fn_topup_bank_reject(p_topup BIGINT, p_reason TEXT, p_actor BIGINT) RETURNS VOID
LANGUAGE plpgsql SET search_path = magfi, public AS $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM crm_account WHERE crm_account_id = p_actor AND role = 'FINANCE') THEN
        RAISE EXCEPTION 'Havaleyi yalnız finans reddeder' USING ERRCODE = '42501';
    END IF;
    IF NULLIF(btrim(p_reason), '') IS NULL THEN RAISE EXCEPTION 'Gerekçe zorunludur' USING ERRCODE = '22023'; END IF;
    IF NOT EXISTS (SELECT 1 FROM topup WHERE topup_id = p_topup AND payment_method = 'BANK_TRANSFER' AND status = 'PENDING') THEN
        RAISE EXCEPTION 'Bekleyen havale bulunamadı' USING ERRCODE = 'P0002';
    END IF;
    PERFORM fn_transition_state('TOPUP', p_topup, 'FAILED', p_actor, left(btrim(p_reason), 200));
    PERFORM fn_notify(w.crm_account_id, 'TOPUP_REJECTED', jsonb_build_object('amount', t.amount, 'currency', t.currency_code, 'reason', left(btrim(p_reason), 200)),
                      'TOPUP', p_topup) FROM topup t JOIN wallet w USING (wallet_id) WHERE t.topup_id = p_topup;
END $$;

-- ---------------------------------------------------------------------
-- 3. Banka ödeme emirleri. Çekim bankada gerçekleşene kadar İşleniyor kalır; iade için gönderenin hesabı saklanmaz,
--    finans özgün havalenin referansıyla geri gönderir.
-- ---------------------------------------------------------------------
CREATE TABLE bank_order (
    bank_order_id    BIGINT        GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    order_kind       TEXT          NOT NULL CHECK (order_kind IN ('WITHDRAWAL','REFUND')),
    withdrawal_id    BIGINT        UNIQUE REFERENCES withdrawal,
    transaction_id   BIGINT        UNIQUE,                 -- iade işlemi (financial_transaction)
    topup_id         BIGINT        REFERENCES topup,
    amount           NUMERIC(19,4) NOT NULL CHECK (amount > 0),
    currency_code    CHAR(3)       NOT NULL REFERENCES currency,
    status           TEXT          NOT NULL DEFAULT 'READY' CHECK (status IN ('READY','EXPORTED','PAID','FAILED')),
    batch_no         INT,
    bank_reference   TEXT,
    reason           TEXT,
    created_at       TIMESTAMPTZ   NOT NULL DEFAULT now(),
    exported_at      TIMESTAMPTZ,
    settled_at       TIMESTAMPTZ,
    settled_by       BIGINT        REFERENCES crm_account(crm_account_id),
    CONSTRAINT bank_order_source CHECK (CASE order_kind WHEN 'WITHDRAWAL' THEN withdrawal_id IS NOT NULL AND transaction_id IS NULL
                                                         ELSE withdrawal_id IS NULL AND transaction_id IS NOT NULL AND topup_id IS NOT NULL END),
    CONSTRAINT bank_order_paid CHECK (status <> 'PAID' OR (bank_reference IS NOT NULL AND settled_at IS NOT NULL)),
    CONSTRAINT bank_order_exported CHECK (status <> 'EXPORTED' OR batch_no IS NOT NULL)
);
CREATE INDEX bank_order_open_ix ON bank_order (currency_code, bank_order_id) WHERE status IN ('READY','EXPORTED');
CREATE INDEX bank_order_batch_ix ON bank_order (batch_no) WHERE batch_no IS NOT NULL;
CREATE SEQUENCE bank_order_batch_seq;
CREATE TRIGGER bank_order_audit AFTER INSERT OR UPDATE ON bank_order FOR EACH ROW EXECUTE FUNCTION fn_audit_row('bank_order_id');

CREATE FUNCTION fn_bank_order_withdrawal(p_withdrawal BIGINT) RETURNS BIGINT
LANGUAGE sql SECURITY DEFINER SET search_path = magfi, public AS $$
    INSERT INTO bank_order (order_kind, withdrawal_id, amount, currency_code)
    SELECT 'WITHDRAWAL', withdrawal_id,
           CASE WHEN target_currency <> currency_code THEN target_amount ELSE amount - fee_amount END, target_currency
      FROM withdrawal WHERE withdrawal_id = p_withdrawal AND status = 'PROCESSING'
    ON CONFLICT (withdrawal_id) DO NOTHING RETURNING bank_order_id
$$;

CREATE FUNCTION fn_bank_order_refund(p_transaction BIGINT) RETURNS BIGINT
LANGUAGE plpgsql SECURITY DEFINER SET search_path = magfi, public AS $$
DECLARE v_id BIGINT; f RECORD;
BEGIN
    SELECT * INTO f FROM financial_transaction WHERE transaction_id = p_transaction AND transaction_type = 'REFUND';
    IF NOT FOUND THEN RAISE EXCEPTION 'İade işlemi bulunamadı' USING ERRCODE = 'P0002'; END IF;
    INSERT INTO bank_order (order_kind, transaction_id, topup_id, amount, currency_code)
    VALUES ('REFUND', p_transaction, f.topup_id, f.amount - f.fee_amount, f.currency_code)
    ON CONFLICT (transaction_id) DO NOTHING RETURNING bank_order_id INTO v_id;
    -- para henüz gitmedi: aynı işlemde üretilen "iadeniz yapıldı" bildirimi "alındı"ya çevrilir
    UPDATE notification SET template_code = 'REFUND_QUEUED'
     WHERE v_id IS NOT NULL AND related_type = 'TOPUP' AND related_id = f.topup_id AND template_code = 'REFUND_COMPLETED'
       AND status = 'QUEUED' AND created_at = now();
    RETURN v_id;
END $$;

-- Hazır çekim emirlerini bir ödeme dosyasına alır; aynı emir ikinci bir dosyaya giremez
CREATE FUNCTION fn_bank_order_export(p_currency CHAR(3), p_actor BIGINT) RETURNS INT
LANGUAGE plpgsql SECURITY DEFINER SET search_path = magfi, public AS $$
DECLARE v_batch INT;
BEGIN
    IF NOT EXISTS (SELECT 1 FROM crm_account WHERE crm_account_id = p_actor AND role = 'FINANCE') THEN
        RAISE EXCEPTION 'Ödeme dosyasını yalnız finans üretir' USING ERRCODE = '42501';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM company_bank_account WHERE legal_entity_id = fn_default_entity() AND currency_code = p_currency AND is_active) THEN
        RAISE EXCEPTION 'Bu para biriminde şirket hesabı yok: %', p_currency USING ERRCODE = 'MG078';
    END IF;
    -- emir oluştuktan sonra yaptırım vakası açılan hesabın çekimi dosyaya girmez (FR-36)
    PERFORM 1 FROM bank_order WHERE status = 'READY' AND order_kind = 'WITHDRAWAL' AND currency_code = p_currency AND fn_sanctions_blocked(withdrawal_id) IS NULL FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'Hazır ödeme emri yok: %', p_currency USING ERRCODE = 'MG080'; END IF;
    v_batch := nextval('bank_order_batch_seq');
    UPDATE bank_order SET status = 'EXPORTED', batch_no = v_batch, exported_at = now()
     WHERE status = 'READY' AND order_kind = 'WITHDRAWAL' AND currency_code = p_currency AND fn_sanctions_blocked(withdrawal_id) IS NULL;
    RETURN v_batch;
END $$;

-- Dosyanın satırları: hesap numarası yalnız burada, finans için çözülür
CREATE FUNCTION fn_bank_order_batch(p_batch INT, p_actor BIGINT)
RETURNS TABLE (bank_order_id BIGINT, withdrawal_id BIGINT, amount NUMERIC, currency_code CHAR(3), exported_at TIMESTAMPTZ,
               holder TEXT, country CHAR(2), account_no TEXT)
LANGUAGE plpgsql SECURITY DEFINER SET search_path = magfi, public AS $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM crm_account WHERE crm_account_id = p_actor AND role = 'FINANCE') THEN
        RAISE EXCEPTION 'Ödeme dosyasını yalnız finans görür' USING ERRCODE = '42501';
    END IF;
    RETURN QUERY SELECT o.bank_order_id, o.withdrawal_id, o.amount, o.currency_code, o.exported_at, s.full_name, s.country,
                        pgp_sym_decrypt(fn_pii(w.bank_account_enc), fn_data_key())
                   FROM bank_order o JOIN withdrawal w ON w.withdrawal_id = o.withdrawal_id JOIN wallet x USING (wallet_id)
                   CROSS JOIN LATERAL fn_sanctions_subject(x.crm_account_id) s
                  WHERE o.batch_no = p_batch AND length(w.bank_account_enc) > 0 ORDER BY o.bank_order_id;
END $$;

CREATE FUNCTION fn_bank_order_settle(p_order BIGINT, p_paid BOOLEAN, p_reference TEXT, p_reason TEXT, p_actor BIGINT) RETURNS TEXT
LANGUAGE plpgsql SECURITY DEFINER SET search_path = magfi, public AS $$
DECLARE o RECORD; v_ref TEXT := NULLIF(left(btrim(p_reference), 100), ''); v_why TEXT := NULLIF(left(btrim(p_reason), 200), '');
BEGIN
    IF NOT EXISTS (SELECT 1 FROM crm_account WHERE crm_account_id = p_actor AND role = 'FINANCE') THEN
        RAISE EXCEPTION 'Ödeme emrini yalnız finans sonuçlandırır' USING ERRCODE = '42501';
    END IF;
    SELECT * INTO o FROM bank_order WHERE bank_order_id = p_order FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'Ödeme emri bulunamadı' USING ERRCODE = 'P0002'; END IF;
    IF o.status NOT IN ('READY','EXPORTED') THEN RAISE EXCEPTION 'Emir zaten sonuçlandı: %', o.status USING ERRCODE = 'MG080'; END IF;
    IF p_paid AND v_ref IS NULL THEN RAISE EXCEPTION 'Banka referansı zorunludur' USING ERRCODE = '22023'; END IF;
    IF NOT p_paid AND v_why IS NULL THEN RAISE EXCEPTION 'Gerekçe zorunludur' USING ERRCODE = '22023'; END IF;
    IF p_paid THEN
        IF o.order_kind = 'WITHDRAWAL' THEN PERFORM fn_withdrawal_complete(o.withdrawal_id, p_actor);
        ELSE
            PERFORM fn_notify(w.crm_account_id, 'REFUND_COMPLETED', jsonb_build_object('amount', o.amount, 'currency', o.currency_code, 'topup', t.topup_id,
                              'method', t.payment_method), 'TOPUP', t.topup_id) FROM topup t JOIN wallet w USING (wallet_id) WHERE t.topup_id = o.topup_id;
        END IF;
        UPDATE bank_order SET status = 'PAID', bank_reference = v_ref, reason = NULL, settled_at = now(), settled_by = p_actor WHERE bank_order_id = p_order;
        RETURN 'PAID';
    ELSIF o.order_kind = 'WITHDRAWAL' THEN   -- tutar bakiyeye döner
        PERFORM fn_withdrawal_fail(o.withdrawal_id, v_why, p_actor);
        UPDATE bank_order SET status = 'FAILED', reason = v_why, settled_at = now(), settled_by = p_actor WHERE bank_order_id = p_order;
        RETURN 'FAILED';
    END IF;
    UPDATE bank_order SET reason = v_why WHERE bank_order_id = p_order;   -- iade borcu sürer; emir açık kalır, yeniden denenir
    RETURN 'READY';
END $$;

-- Geçiş açıklamasındaki "(test)" kalkar: aynı fonksiyon artık gerçek transferi de tamamlar
DO $do$
DECLARE v TEXT := pg_get_functiondef('magfi.fn_withdrawal_complete(bigint,bigint)'::regprocedure);
BEGIN
    IF position('Banka transferi tamamlandı (test)' IN v) = 0 THEN RAISE EXCEPTION 'fn_withdrawal_complete beklenen metni içermiyor'; END IF;
    EXECUTE replace(v, 'Banka transferi tamamlandı (test)', 'Banka transferi tamamlandı');
END $do$;

-- ---------------------------------------------------------------------
-- 4. Yaptırım listeleri: her kaynağın güncel girdileri. Kişisel veri değildir, kamuya açık listelerdir.
-- ---------------------------------------------------------------------
CREATE TABLE sanctions_source (
    source_code  TEXT        PRIMARY KEY CHECK (source_code IN ('UN','OFAC','EU')),
    content_hash TEXT        NOT NULL,
    entry_count  INT         NOT NULL CHECK (entry_count > 0),
    checked_at   TIMESTAMPTZ NOT NULL DEFAULT now(),   -- son başarılı indirme
    changed_at   TIMESTAMPTZ NOT NULL DEFAULT now()
);
CREATE TABLE sanctions_entry (
    sanctions_entry_id BIGINT  GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    source_code  TEXT    NOT NULL REFERENCES sanctions_source ON DELETE CASCADE,
    entry_ref    TEXT    NOT NULL,
    entry_name   TEXT    NOT NULL,
    program      TEXT,
    is_entity    BOOLEAN NOT NULL,
    name_tokens  TEXT[]  NOT NULL CHECK (cardinality(name_tokens) > 0)
);
CREATE INDEX sanctions_entry_tokens_ix ON sanctions_entry USING gin (name_tokens);
CREATE INDEX sanctions_entry_source_ix ON sanctions_entry (source_code);

-- Listedeki adın bütün sözcükleri taranan adda geçmeli. Tek sözcüklü ad yalnız kuruluşlarda ve tam eşitlikte sayılır.
CREATE FUNCTION fn_sanctions_match(p_tokens TEXT[])
RETURNS TABLE (source_code TEXT, entry_ref TEXT, entry_name TEXT, program TEXT, score NUMERIC)
LANGUAGE sql STABLE SET search_path = magfi, public AS $$
    SELECT DISTINCT ON (e.source_code, e.entry_ref) e.source_code, e.entry_ref, e.entry_name, e.program,
           round(cardinality(e.name_tokens)::NUMERIC / greatest(cardinality(p_tokens), 1), 2)
      FROM sanctions_entry e
     WHERE e.name_tokens && p_tokens AND e.name_tokens <@ p_tokens
       AND (cardinality(e.name_tokens) >= 2 OR (e.is_entity AND cardinality(p_tokens) = 1))
     ORDER BY e.source_code, e.entry_ref, cardinality(e.name_tokens) DESC
     LIMIT 20
$$;

-- ---------------------------------------------------------------------
-- 5. e-Belge: canlıda dosya üretilip denetlenir ("hazır"), otoriteye finans verir ve sonucu girer
-- ---------------------------------------------------------------------
ALTER TABLE external_compliance_queue ADD COLUMN prepared_at TIMESTAMPTZ;
COMMENT ON COLUMN external_compliance_queue.prepared_at IS 'Dosya üretildi ve denetlendi; otoriteye verilmeyi bekliyor (LIVE_MODE=1)';

CREATE FUNCTION fn_edocument_manual_result(p_queue BIGINT, p_ok BOOLEAN, p_reference TEXT, p_reason TEXT, p_actor BIGINT) RETURNS TEXT
LANGUAGE plpgsql SECURITY DEFINER SET search_path = magfi, public AS $$
DECLARE v_status TEXT; v_ref TEXT := NULLIF(left(btrim(p_reference), 200), '');
BEGIN
    IF NOT EXISTS (SELECT 1 FROM crm_account WHERE crm_account_id = p_actor AND role = 'FINANCE') THEN
        RAISE EXCEPTION 'e-Belge sonucunu yalnız finans girer' USING ERRCODE = '42501';
    END IF;
    SELECT status INTO v_status FROM external_compliance_queue WHERE queue_id = p_queue FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'e-Belge kaydı bulunamadı' USING ERRCODE = 'P0002'; END IF;
    IF v_status <> 'PENDING' THEN RAISE EXCEPTION 'Kayıt beklemede değil: %', v_status USING ERRCODE = 'MG073'; END IF;
    IF p_ok AND (v_ref IS NULL OR v_ref ILIKE 'TEST-%') THEN RAISE EXCEPTION 'Otoritenin verdiği numara zorunludur' USING ERRCODE = '22023'; END IF;
    IF NOT p_ok AND NULLIF(btrim(p_reason), '') IS NULL THEN RAISE EXCEPTION 'Gerekçe zorunludur' USING ERRCODE = '22023'; END IF;
    RETURN fn_outbox_result(p_queue, p_ok, CASE WHEN p_ok THEN v_ref END, left(btrim(p_reason), 500), NOT p_ok);
END $$;

GRANT SELECT ON company_bank_account, bank_order, sanctions_source, sanctions_entry TO magfi_app, magfi_reporting, magfi_auditor;
GRANT INSERT, UPDATE, DELETE ON sanctions_source, sanctions_entry TO magfi_app;
GRANT UPDATE (prepared_at) ON external_compliance_queue TO magfi_app;
REVOKE ALL ON FUNCTION fn_company_account_set(CHAR, TEXT, TEXT, TEXT, BIGINT), fn_topup_bank_confirm(BIGINT, NUMERIC, CHAR, TEXT, BIGINT),
    fn_topup_bank_reject(BIGINT, TEXT, BIGINT), fn_bank_order_withdrawal(BIGINT), fn_bank_order_refund(BIGINT), fn_bank_order_export(CHAR, BIGINT),
    fn_bank_order_batch(INT, BIGINT), fn_bank_order_settle(BIGINT, BOOLEAN, TEXT, TEXT, BIGINT),
    fn_edocument_manual_result(BIGINT, BOOLEAN, TEXT, TEXT, BIGINT) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION fn_company_account_set(CHAR, TEXT, TEXT, TEXT, BIGINT), fn_topup_bank_confirm(BIGINT, NUMERIC, CHAR, TEXT, BIGINT),
    fn_topup_bank_reject(BIGINT, TEXT, BIGINT), fn_bank_order_withdrawal(BIGINT), fn_bank_order_refund(BIGINT), fn_bank_order_export(CHAR, BIGINT),
    fn_bank_order_batch(INT, BIGINT), fn_bank_order_settle(BIGINT, BOOLEAN, TEXT, TEXT, BIGINT),
    fn_edocument_manual_result(BIGINT, BOOLEAN, TEXT, TEXT, BIGINT), fn_iban_ok(TEXT), fn_topup_code(BIGINT), fn_sanctions_match(TEXT[]) TO magfi_app;
