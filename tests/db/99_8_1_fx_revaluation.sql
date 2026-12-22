-- FR-20, S11: dönem sonu kur değerlemesi (migration 440). 00_fixture.sql sonrası çalışır; her şey geri alınır.
-- Elle hesap: taşıma kuru 34,00; Ekim kapanışı 35,00 → 200 USD × 1,00 = 200,00 TRY. Kasım kapanışı 36,00 → 200 × 2,00 = 400,00 TRY.
-- Ayrı bir tüzel kişilikle çalışır; fikstürdeki USD bakiyeleri sonuca karışmaz.
SET search_path = magfi, public;
SET magfi.audit_key = 'dev-only-audit-key';
SET magfi.data_key = 'dev-only-data-key';
\set ON_ERROR_STOP 1

BEGIN;
DO $$ DECLARE e BIGINT; f BIGINT; v_adv BIGINT; w RECORD; v_id BIGINT; v_camp BIGINT; v_esc BIGINT; v_je BIGINT; v_cash BIGINT;
              v_oct BIGINT; v_nov BIGINT; v_dec BIGINT; v_rv RECORD; v_n INT; t0 TIMESTAMPTZ := '2026-10-05 12:00+03'; BEGIN
  INSERT INTO legal_entity (legal_name, tax_number, registration_country_id, functional_currency)
  SELECT 'Değerleme Test A.Ş.', '4400000001', jurisdiction_id, 'TRY' FROM jurisdiction WHERE iso_country_code = 'TR' RETURNING legal_entity_id INTO e;
  SELECT fx_provider_id INTO f FROM fx_provider WHERE provider_code = 'TCMB';
  INSERT INTO fx_rate (base_currency, quote_currency, rate, rate_type, fx_provider_id, valid_from) VALUES
    ('USD','TRY',34,'BUY',f,'2026-10-05 10:00+03'), ('USD','TRY',35,'BUY',f,'2026-10-30 15:30+03');
  INSERT INTO accounting_period (legal_entity_id, period_type, period) VALUES
    (e,'ACCOUNTING','[2026-10-01,2026-11-01)'), (e,'ACCOUNTING','[2026-11-01,2026-12-01)'), (e,'ACCOUNTING','[2099-12-01,2100-01-01)');
  SELECT min(accounting_period_id), min(accounting_period_id) + 1, max(accounting_period_id) INTO v_oct, v_nov, v_dec FROM accounting_period WHERE legal_entity_id = e;

  -- 1000 USD yükleme (34,00) → emanet → 800 USD ödendi: 200 USD nakit ve 200 USD emanet yükümlülüğü kalır. 500 TRY nakit değerlenmez.
  INSERT INTO crm_account (role, party_type, b2b_status, country_id, residency_region, display_name)
  VALUES ('ADVERTISER','INDIVIDUAL','B2C',1,'TR','Değerleme reklamvereni') RETURNING crm_account_id INTO v_adv;
  v_id := fn_open_wallet(v_adv, 'USD'); SELECT * INTO w FROM wallet WHERE wallet_id = v_id;
  INSERT INTO campaign (advertiser_id, title, budget_amount, currency_code, status, starts_at)
  VALUES (v_adv, 'Değerleme', 1000, 'USD', 'ACTIVE', t0) RETURNING campaign_id INTO v_camp;
  INSERT INTO account (account_code, account_type, normal_side, owner_legal_entity_id, currency_code)
  VALUES ('T440.ESC','ESCROW','CREDIT',e,'USD') RETURNING account_id INTO v_esc;
  INSERT INTO escrow_account (campaign_id, account_id, currency_code, balance) VALUES (v_camp, v_esc, 'USD', 200);
  v_cash := fn_sys_account('CASH', 'USD');
  INSERT INTO journal_entry (legal_entity_id, entry_date, entry_type) VALUES (e, '2026-10-05', 'TOPUP') RETURNING journal_entry_id INTO v_je;
  PERFORM fn_line(v_je, v_cash, 'USD', 1000, 0, t0), fn_line(v_je, w.available_account_id, 'USD', 0, 1000, t0);
  PERFORM fn_line(v_je, fn_sys_account('CASH','TRY'), 'TRY', 500, 0, t0), fn_line(v_je, fn_sys_account('FEE_INCOME','TRY'), 'TRY', 0, 500, t0);
  INSERT INTO journal_entry (legal_entity_id, entry_date, entry_type) VALUES (e, '2026-10-06', 'SPEND') RETURNING journal_entry_id INTO v_je;
  PERFORM fn_line(v_je, w.available_account_id, 'USD', 1000, 0, t0 + INTERVAL '1 day'), fn_line(v_je, v_esc, 'USD', 0, 1000, t0 + INTERVAL '1 day');
  INSERT INTO journal_entry (legal_entity_id, entry_date, entry_type) VALUES (e, '2026-10-07', 'PAYOUT') RETURNING journal_entry_id INTO v_je;
  PERFORM fn_line(v_je, v_esc, 'USD', 800, 0, t0 + INTERVAL '2 days'), fn_line(v_je, v_cash, 'USD', 0, 800, t0 + INTERVAL '2 days');

  -- (a) S11: dönem kapanışı önce değerler
  SET LOCAL ROLE magfi_app;   -- uygulamanın kısıtlı yetkisiyle
  PERFORM fn_close_period(v_oct, 2);
  RESET ROLE;
  SELECT * INTO v_rv FROM fx_revaluation WHERE accounting_period_id = v_oct;
  ASSERT FOUND AND (SELECT status FROM accounting_period WHERE accounting_period_id = v_oct) = 'CLOSED', 'kapanış değerlemeyi çalıştırır';
  ASSERT (SELECT count(*) FROM fx_ledger WHERE journal_entry_id = v_rv.journal_entry_id) = 2, 'varlık ve yükümlülük ayrı iki satır (TRY nakit yok)';
  ASSERT (SELECT amount = 200.00 AND source_amount = 200 AND carrying_rate = 34 AND settlement_rate = 35 AND kind = 'UNREALIZED'
             AND period_month = '2026-10-01' FROM fx_ledger WHERE journal_entry_id = v_rv.journal_entry_id AND position_type = 'CASH'), 'nakit: +200,00 TRY kâr';
  ASSERT (SELECT amount = -200.00 AND source_amount = -200 FROM fx_ledger
           WHERE journal_entry_id = v_rv.journal_entry_id AND position_type = 'ESCROW'), 'emanet yükümlülüğü: −200,00 TRY zarar';
  ASSERT (SELECT entry_date = '2026-10-31' AND entry_type = 'FX_REVALUATION' FROM journal_entry WHERE journal_entry_id = v_rv.journal_entry_id), 'dönemin son günü';
  ASSERT (SELECT count(*) FILTER (WHERE credit = 200) = 1 AND count(*) FILTER (WHERE debit = 200) = 1 FROM ledger_line
           WHERE journal_entry_id = v_rv.journal_entry_id AND account_id = fn_sys_account('FX_GAIN_LOSS','TRY')), 'defterde kâr ve zarar mahsup edilmez';
  RAISE NOTICE 'PASS 440-a S11: 200 USD nakitte 200,00 TRY kâr, 200 USD emanette 200,00 TRY zarar ayrı satırlarda; kapanıştan önce yazılır';

  -- (b) izleyen dönemin ilk günü ters kayıt; Kasım yine özgün kurdan değerlenir (fark birikmez)
  ASSERT (SELECT entry_date = '2026-11-01' AND reverses_entry_id = v_rv.journal_entry_id FROM journal_entry WHERE journal_entry_id = v_rv.reversal_entry_id), 'ters kayıt 1 Kasım';
  ASSERT (SELECT bool_and(s = 0) FROM (SELECT sum(debit - credit) AS s FROM ledger_line
           WHERE journal_entry_id IN (v_rv.journal_entry_id, v_rv.reversal_entry_id) GROUP BY account_id) x), 'kayıt ve tersi her hesapta sıfırlanır';
  ASSERT (SELECT count(*) = 2 AND sum(amount) FILTER (WHERE position_type = 'CASH') = -200 AND min(period_month) = '2026-11-01'
            FROM fx_ledger WHERE journal_entry_id = v_rv.reversal_entry_id), 'fx_ledger tersi Kasım''da';
  INSERT INTO fx_rate (base_currency, quote_currency, rate, rate_type, fx_provider_id, valid_from) VALUES ('USD','TRY',36,'BUY',f,'2026-11-30 15:30+03');
  v_je := fn_fx_revalue(v_nov, 2);
  ASSERT (SELECT amount FROM fx_ledger WHERE journal_entry_id = v_je AND position_type = 'CASH') = 400.00
     AND (SELECT amount FROM fx_ledger WHERE journal_entry_id = v_je AND position_type = 'ESCROW') = -400.00, 'Kasım: 200 × (36 − 34) = 400';
  RAISE NOTICE 'PASS 440-b izleyen dönemin ilk günü ters kayıt; sonraki dönem özgün taşıma kurundan değerlenir (400,00), fark birikmez';

  -- (c) aynı dönem iki kez değerlenmez; yeniden açıp kapatmak ikinci kayıt üretmez
  BEGIN PERFORM fn_fx_revalue(v_nov, 2); RAISE EXCEPTION 'ikinci değerleme yapıldı'; EXCEPTION WHEN SQLSTATE 'MG056' THEN NULL; END;
  PERFORM fn_reopen_period(v_oct, 2, 'test'); PERFORM fn_close_period(v_oct, 2);
  SELECT count(*) INTO v_n FROM journal_entry WHERE legal_entity_id = e AND entry_type = 'FX_REVALUATION' AND entry_date = '2026-10-31';
  ASSERT v_n = 1, 'yeniden kapanışta ikinci değerleme yok';
  BEGIN UPDATE fx_revaluation SET created_by = 1 WHERE accounting_period_id = v_oct; RAISE EXCEPTION 'değerleme kaydı değişti';
  EXCEPTION WHEN SQLSTATE 'MG005' THEN NULL; END;
  RAISE NOTICE 'PASS 440-c aynı dönem ikinci kez değerlenmez (MG056), yeniden kapanış kaydı çoğaltmaz, kayıt değiştirilemez';

  -- (d) kapanış kuru yoksa dönem kapanmaz; bitmemiş dönem değerlenmez; yetki finanstadır
  INSERT INTO accounting_period (legal_entity_id, period_type, period) VALUES (e,'ACCOUNTING','[2026-09-01,2026-10-01)') RETURNING accounting_period_id INTO v_id;
  INSERT INTO journal_entry (legal_entity_id, entry_date, entry_type) VALUES (e, '2026-09-10', 'TOPUP') RETURNING journal_entry_id INTO v_je;
  PERFORM fn_line(v_je, fn_sys_account('CASH','SEK'), 'SEK', 10, 0, '2026-09-10 12:00+03'), fn_line(v_je, fn_sys_account('FEE_INCOME','SEK'), 'SEK', 0, 10, '2026-09-10 12:00+03');
  BEGIN PERFORM fn_close_period(v_id, 2); RAISE EXCEPTION 'kursuz kapandı'; EXCEPTION WHEN SQLSTATE 'MG057' THEN NULL; END;
  ASSERT (SELECT status FROM accounting_period WHERE accounting_period_id = v_id) = 'OPEN', 'dönem açık kalır';
  BEGIN PERFORM fn_fx_revalue(v_dec, 2); RAISE EXCEPTION 'bitmemiş dönem değerlendi'; EXCEPTION WHEN SQLSTATE '22023' THEN NULL; END;
  BEGIN PERFORM fn_fx_revalue(v_id, v_adv); RAISE EXCEPTION 'yetkisiz değerleme'; EXCEPTION WHEN insufficient_privilege THEN NULL; END;
  RAISE NOTICE 'PASS 440-d kapanış kuru yoksa dönem kapanmaz (MG057); bitmemiş dönem ve yetkisiz kullanıcı reddedilir';

  -- (e) S11: bütün yevmiye kayıtları dengeli (ertelenmiş denetim burada çalıştırılır) ve bakiye mutabakatı bozulmaz
  SET CONSTRAINTS ALL IMMEDIATE;
  ASSERT NOT EXISTS (SELECT 1 FROM v_recon_journal_balance), 'dengesiz kayıt yok';
  ASSERT NOT EXISTS (SELECT 1 FROM v_recon_escrow WHERE campaign_id = v_camp), 'emanet bakiyesi değişmez';
  ASSERT (SELECT gain = 200 AND loss = -200 AND net = 0 FROM v_fx_revaluation WHERE accounting_period_id = v_oct), 'dönem özeti';
  RAISE NOTICE 'PASS 440-e S11: bütün yevmiye kayıtları dengeli; cüzdan ve emanet bakiyeleri değişmez';
END $$;
ROLLBACK;
