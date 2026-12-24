-- FR-41, FR-33, FR-49, S8, S13: e-belge kuyruğu, beyana hazır veri, yükümlülük tanımı (migration 570).
-- 00_fixture.sql sonrası çalışır; her şey geri alınır.
SET search_path = magfi, public;
SET magfi.audit_key = 'dev-only-audit-key';
SET magfi.data_key = 'dev-only-data-key';
\set ON_ERROR_STOP 1

BEGIN;
CREATE FUNCTION pg_temp.pay(p_adv BIGINT, p_own BIGINT, p_cur CHAR(3), p_amount NUMERIC) RETURNS BIGINT
LANGUAGE plpgsql SET search_path = magfi, public AS $$
DECLARE k TEXT := encode(gen_random_bytes(6), 'hex'); w BIGINT; c BIGINT; cm BIGINT; t BIGINT;
BEGIN
  w := fn_open_wallet(p_adv, p_cur);
  t := fn_topup_create('TEST', 't' || k, w, p_amount * 2, 'CARD', p_adv);
  PERFORM fn_topup_confirm(t, 'PSP-' || k, p_adv);
  c := fn_campaign_create(p_adv, 'e-Belge testi', p_cur, p_amount, now(), now() + INTERVAL '5 days');
  PERFORM fn_campaign_fund('TEST', 'f' || k, c, p_amount, p_adv);
  INSERT INTO community (owner_id, external_id, title, country_id, currency_code)
  SELECT p_own, '-6' || k, 'Topluluk ' || k, country_id, p_cur FROM crm_account WHERE crm_account_id = p_own RETURNING community_id INTO cm;
  t := fn_campaign_payout('TEST', 'p' || k, c, cm, p_amount, p_adv);
  SET CONSTRAINTS invoice_edocument, credit_note_edocument IMMEDIATE; SET CONSTRAINTS invoice_edocument, credit_note_edocument DEFERRED;   -- işlem sonu: kuyruk burada yazılır
  RETURN t;
END $$;
CREATE FUNCTION pg_temp.inv(p_txn BIGINT) RETURNS BIGINT LANGUAGE sql SET search_path = magfi, public AS $$
  SELECT i.invoice_id FROM invoice i JOIN invoice_line il USING (invoice_id) WHERE il.transaction_id = p_txn AND i.document_type = 'INVOICE' $$;

DO $$ DECLARE k TEXT := encode(gen_random_bytes(5), 'hex'); v_fin BIGINT; v_adv BIGINT; v_br BIGINT; v_tr BIGINT; j_br BIGINT; j_tr BIGINT; j_ro BIGINT;
              v_ent BIGINT; v_txn BIGINT; v_inv BIGINT; q RECORD; d JSONB; v_ob BIGINT; v_today DATE; v_q BIGINT; v_n INT; v_cn BIGINT; v_month DATE; BEGIN
  SELECT jurisdiction_id INTO j_br FROM jurisdiction WHERE iso_country_code = 'BR' AND level = 'COUNTRY';
  SELECT jurisdiction_id INTO j_tr FROM jurisdiction WHERE iso_country_code = 'TR' AND level = 'COUNTRY';
  SELECT jurisdiction_id INTO j_ro FROM jurisdiction WHERE iso_country_code = 'RO' AND level = 'COUNTRY';
  v_ent := fn_default_entity(); v_today := fn_entity_today(v_ent);
  INSERT INTO crm_account (role, party_type, b2b_status, country_id, residency_region, display_name)
  VALUES ('FINANCE', 'INDIVIDUAL', 'B2C', j_tr, 'TR', 'e-Belge finans') RETURNING crm_account_id INTO v_fin;
  v_adv := fn_register_user('ADVERTISER', 'ea_' || k, 'demo1234', 'e-Belge reklamvereni', 'BR', 'B2B', NULL);
  v_br := fn_register_user('COMMUNITY_OWNER', 'eb_' || k, 'demo1234', 'BR sahibi', 'BR', 'B2B', NULL);
  v_tr := fn_register_user('COMMUNITY_OWNER', 'et_' || k, 'demo1234', 'TR sahibi', 'TR', 'B2C', NULL);
  UPDATE limit_fee_rule SET max_amount = NULL, daily_limit = NULL, monthly_limit = NULL WHERE operation_type = 'TOPUP';
  UPDATE entity_jurisdiction_obligation SET einvoice_required = FALSE, einvoice_format = NULL WHERE legal_entity_id = v_ent;

  -- (a) yükümlülük yok: kuyruğa yazılmaz, beyana hazır veri yine üretilir
  v_txn := pg_temp.pay(v_adv, v_br, 'BRL', 1000); v_inv := pg_temp.inv(v_txn);
  ASSERT NOT EXISTS (SELECT 1 FROM external_compliance_queue WHERE reference_type = 'INVOICE' AND reference_id = v_inv), 'yükümlülük yoksa kuyruk boş';
  d := fn_edocument_data('INVOICE', v_inv, j_br);
  ASSERT (d ->> 'gross')::NUMERIC = (SELECT gross_amount FROM invoice WHERE invoice_id = v_inv) AND d #>> '{local,currency}' = 'BRL'
     AND (SELECT sum((t ->> 'amount')::NUMERIC) FROM jsonb_array_elements(d -> 'taxes') t) = (d ->> 'tax')::NUMERIC AND jsonb_array_length(d -> 'taxes') = 3, 'ISS, PIS, COFINS dökümü';

  -- yükümlülük tanımı (FR-33): yetki, biçim ve tarih denetimi; yeni sürüm eskisini kapatır
  BEGIN PERFORM fn_obligation_set(v_ent, j_br, FALSE, FALSE, FALSE, TRUE, 'NFS-E', 'RETURN', 'NO_INTEREST', v_today, v_adv); RAISE EXCEPTION 'reklamveren tanımladı';
  EXCEPTION WHEN insufficient_privilege THEN NULL; END;
  BEGIN PERFORM fn_obligation_set(v_ent, j_br, FALSE, FALSE, FALSE, TRUE, '', 'RETURN', 'NO_INTEREST', v_today, v_fin); RAISE EXCEPTION 'biçimsiz yükümlülük';
  EXCEPTION WHEN SQLSTATE 'MG071' THEN NULL; END;
  BEGIN PERFORM fn_obligation_set(v_ent, j_br, FALSE, FALSE, FALSE, TRUE, 'NFS-E', 'RETURN', 'NO_INTEREST', v_today - 1, v_fin); RAISE EXCEPTION 'geçmiş tarihli yükümlülük';
  EXCEPTION WHEN SQLSTATE 'MG071' THEN NULL; END;
  v_ob := fn_obligation_set(v_ent, j_br, FALSE, FALSE, TRUE, TRUE, 'nfs-e', 'RETURN', 'STANDARD', v_today, v_fin);
  ASSERT (SELECT count(*) = 1 AND bool_and(obligation_id = v_ob AND einvoice_format = 'NFS-E' AND needs_local_representative) FROM entity_jurisdiction_obligation
           WHERE legal_entity_id = v_ent AND jurisdiction_id = j_br AND valid_period @> v_today), 'tek geçerli sürüm';
  ASSERT EXISTS (SELECT 1 FROM entity_jurisdiction_obligation WHERE legal_entity_id = v_ent AND jurisdiction_id = j_br AND upper(valid_period) = v_today), 'önceki sürüm kapandı';
  RAISE NOTICE 'PASS 570-a yükümlülük yoksa yalnız beyana hazır veri; yükümlülük geçerlilik tarihli sürümle tanımlanır (FR-33, FR-41)';

  -- (b) S13: Brezilya'da harcama; kayıtla aynı işlemde yük özetiyle PENDING
  v_txn := pg_temp.pay(v_adv, v_br, 'BRL', 1000); v_inv := pg_temp.inv(v_txn);
  SELECT * INTO q FROM external_compliance_queue WHERE reference_type = 'INVOICE' AND reference_id = v_inv;
  ASSERT q.target_system = 'NFSE' AND q.document_format = 'NFS-E' AND q.status = 'PENDING' AND q.residency_region = 'BR', 'NFS-e kuyruğu';
  ASSERT q.payload_hash = encode(digest(fn_outbox_payload(q.queue_id), 'sha256'), 'hex'), 'özet gerçek yükün özeti';
  ASSERT fn_outbox_payload(q.queue_id)::JSONB = fn_edocument_data('INVOICE', v_inv, j_br), 'yük belgenin verisi';
  v_txn := pg_temp.pay(v_adv, v_tr, 'TRY', 500);
  ASSERT NOT EXISTS (SELECT 1 FROM external_compliance_queue WHERE reference_type = 'INVOICE' AND reference_id = pg_temp.inv(v_txn)), 'TR yükümlülüğü yok';
  RAISE NOTICE 'PASS 570-b S13: yükümlülük olan ülkede harcama, yükün özetiyle PENDING kayıt oluşturur';

  -- (c) FR-49: düzeltme belgesi de kuyruğa; önceki belgenin durumu ve numarası işçiye verilir
  SELECT il.transaction_id INTO v_txn FROM invoice_line il WHERE il.invoice_id = v_inv;
  PERFORM fn_payout_correct(v_txn, 200, 'geçersiz trafik', v_fin);
  SET CONSTRAINTS invoice_edocument, credit_note_edocument IMMEDIATE; SET CONSTRAINTS invoice_edocument, credit_note_edocument DEFERRED;
  SELECT credit_note_id INTO v_cn FROM credit_note WHERE original_invoice_id = v_inv;
  SELECT x.queue_id INTO v_q FROM external_compliance_queue x WHERE x.reference_type = 'CREDIT_NOTE' AND x.reference_id = v_cn AND x.document_format = 'NFS-E';
  d := fn_edocument_job(v_q);
  ASSERT d ->> 'previous_status' = 'PENDING' AND d #>> '{original,number}' = (SELECT invoice_number FROM invoice WHERE invoice_id = v_inv), 'özgün faturaya bağlı';
  ASSERT (d ->> 'net')::NUMERIC = (SELECT net_amount FROM credit_note WHERE credit_note_id = v_cn)
     AND (SELECT sum((t ->> 'amount')::NUMERIC) FROM jsonb_array_elements(d -> 'taxes') t) = (d ->> 'tax')::NUMERIC, 'düzeltilen vergiler';
  ASSERT (d #>> '{after,net}')::NUMERIC + (d ->> 'net')::NUMERIC = (SELECT net_amount FROM invoice WHERE invoice_id = v_inv)
     AND (SELECT sum((t ->> 'amount')::NUMERIC) FROM jsonb_array_elements(d #> '{after,taxes}') t) = (d #>> '{after,tax}')::NUMERIC, 'faturadan kalan';
  PERFORM fn_outbox_result(q.queue_id, TRUE, 'NFSE-1');
  ASSERT fn_edocument_job(v_q) ->> 'previous_ref' = 'NFSE-1', 'kabul numarası';
  -- elle incelemeye düşen belge güncel veriyle yeniden kuyruğa yazılır, eskisi iz olarak kalır
  BEGIN PERFORM fn_edocument_retry(v_q, v_fin); RAISE EXCEPTION 'bekleyen kayıt yeniden gönderildi';
  EXCEPTION WHEN SQLSTATE 'MG073' THEN NULL; END;
  PERFORM fn_outbox_result(v_q, FALSE, NULL, 'eksik alan', TRUE);
  v_n := fn_edocument_retry(v_q, v_fin);
  ASSERT v_n <> v_q AND (SELECT status FROM external_compliance_queue WHERE queue_id = v_q) = 'REJECTED' AND fn_edocument_job(v_n) ->> 'previous_ref' = 'NFSE-1', 'yeniden gönderim';
  ASSERT EXISTS (SELECT 1 FROM external_compliance_queue WHERE queue_id = v_q AND superseded_by = v_n)
     AND NOT EXISTS (SELECT 1 FROM v_recon_outbox WHERE queue_id IN (v_q, v_n)), 'yerine yenisi yazılan kayıt sapma sayılmaz';
  RAISE NOTICE 'PASS 570-c düzeltme belgesi özgün faturanın kabul numarasıyla kuyruğa yazılır; elle inceleme sonrası yeniden gönderilir (FR-49)';

  -- (d) S8: eklentisi olmayan biçim yalnız veriyle tanımlanır; belge beyana hazır yüküyle bekler
  PERFORM fn_obligation_set(v_ent, j_tr, FALSE, TRUE, FALSE, TRUE, 'YENI-BICIM', 'RETURN', 'NO_INTEREST', v_today, v_fin);
  v_txn := pg_temp.pay(v_adv, v_tr, 'TRY', 500);
  SELECT * INTO q FROM external_compliance_queue WHERE reference_type = 'INVOICE' AND reference_id = pg_temp.inv(v_txn);
  ASSERT q.status = 'PENDING' AND q.document_format = 'YENI-BICIM' AND q.attempts = 0 AND fn_outbox_payload(q.queue_id) IS NOT NULL, 'eklenti bekleyen kayıt';
  RAISE NOTICE 'PASS 570-d S8: biçimin eklentisi yokken belge, beyana hazır yüküyle kuyrukta bekler; şema değişmez';

  -- (e) stopaj beyanı: aylık, alıcı bazında; toplam vergi satırlarına eşit. Ay bitmeden ya da yükümlülük yokken kuyruğa yazılmaz
  d := fn_declaration_data('TR-MUHTASAR', v_ent, v_today);
  ASSERT (d ->> 'amount')::NUMERIC > 0 AND (d ->> 'amount')::NUMERIC = (SELECT sum((x ->> 'amount')::NUMERIC) FROM jsonb_array_elements(d -> 'lines') x), 'satır toplamı';
  ASSERT (d ->> 'amount')::NUMERIC >= (SELECT sum(tax_amount) FROM tax_line WHERE transaction_id = v_txn AND tax_type = 'WHT'), 'bu ödemenin stopajı içinde';
  BEGIN PERFORM fn_declaration_enqueue('TR-MUHTASAR', v_ent, v_today, v_fin); RAISE EXCEPTION 'bitmemiş ay beyan edildi';
  EXCEPTION WHEN SQLSTATE 'MG072' THEN NULL; END;
  v_month := (date_trunc('month', v_today) - INTERVAL '1 month')::DATE;
  BEGIN PERFORM fn_declaration_enqueue('RO-SAFT', v_ent, v_month, v_fin); RAISE EXCEPTION 'yükümlülüksüz SAF-T';
  EXCEPTION WHEN SQLSTATE 'MG072' THEN NULL; END;
  UPDATE entity_jurisdiction_obligation SET is_withholding_agent = TRUE WHERE legal_entity_id = v_ent AND jurisdiction_id = j_tr;
  v_q := fn_declaration_enqueue('TR-MUHTASAR', v_ent, v_month, v_fin);
  SELECT * INTO q FROM external_compliance_queue WHERE queue_id = v_q;
  ASSERT q.target_system = 'GIB_BEYAN' AND q.reference_type = 'TAX_DECLARATION' AND q.status = 'PENDING', 'beyan kuyruğu';
  BEGIN PERFORM fn_declaration_enqueue('TR-MUHTASAR', v_ent, v_month, v_fin); RAISE EXCEPTION 'aynı veri iki kez';
  EXCEPTION WHEN SQLSTATE 'MG072' THEN NULL; END;
  BEGIN UPDATE tax_declaration SET revision = 9; RAISE EXCEPTION 'beyan kaydı değişti';
  EXCEPTION WHEN SQLSTATE 'MG005' THEN NULL; END;
  RAISE NOTICE 'PASS 570-e aylık stopaj beyanı kuyruğa bir kez yazılır; veri değişmeden, ay bitmeden ya da yükümlülük yokken yazılmaz (FR-41)';

  -- (f) SAF-T verisi: hesaplar, dengeli yevmiye, satış belgeleri
  -- Paylaşılan test veritabanında başka testlerin farklı anahtarla ('dev') şifrelediği kayıtlar kalabilir; bu test onları okumaz
  UPDATE crm_account SET tax_number_enc = NULL, address_enc = NULL WHERE crm_account_id NOT IN (v_adv, v_br, v_tr) AND (tax_number_enc IS NOT NULL OR address_enc IS NOT NULL);
  d := fn_declaration_data('RO-SAFT', v_ent, v_today);
  ASSERT d ->> 'currency' = 'RON' AND jsonb_array_length(d -> 'accounts') > 0 AND jsonb_array_length(d -> 'entries') > 0, 'hesap ve yevmiye';
  ASSERT NOT EXISTS (SELECT 1 FROM jsonb_array_elements(d -> 'entries') e, LATERAL (SELECT l ->> 'currency' AS c, sum((l ->> 'debit')::NUMERIC - (l ->> 'credit')::NUMERIC) AS s
                       FROM jsonb_array_elements(e -> 'lines') l GROUP BY 1) x WHERE x.s <> 0), 'yevmiye dengeli';
  ASSERT (SELECT count(*) FROM jsonb_array_elements(d -> 'documents') x WHERE x ->> 'document' = 'CREDIT_NOTE' AND (x ->> 'id')::BIGINT = v_cn) = 1, 'düzeltme belgesi listede';
  RAISE NOTICE 'PASS 570-f SAF-T: hesap bakiyeleri, para birimi başına dengeli yevmiye, fatura ve düzeltme belgeleri';
END $$;
SET CONSTRAINTS ALL IMMEDIATE;
ROLLBACK;
