-- FR-27: stopajı Magfi üstlenirse topluluk sahibi payının tamamını alır; matrah brüte iblağ edilir (brüt = net ÷ (1 − oran)).
-- Vergi Magfi'nin gideridir (WHT_EXPENSE). Brüt (taxable_base), vergi (tax_amount) ve net (farkları) aynı vergi satırındadır.
SET search_path = magfi, public;

ALTER TABLE tax_rule ADD COLUMN borne_by_payer BOOLEAN NOT NULL DEFAULT FALSE;
ALTER TABLE tax_rule ADD CONSTRAINT tax_rule_borne_wht CHECK (NOT borne_by_payer OR (tax_type = 'WHT' AND liable_party = 'MAGFI' AND rate < 1));
COMMENT ON COLUMN tax_rule.borne_by_payer IS 'FR-27: stopajı ödeyen (Magfi) üstlenir, matrah brüte iblağ edilir';

DO $do$ DECLARE v_check TEXT; v_def TEXT; p RECORD; BEGIN
    SELECT pg_get_constraintdef(oid) INTO STRICT v_check FROM pg_constraint WHERE conrelid = 'account'::regclass AND conname = 'account_account_type_check';
    ALTER TABLE account DROP CONSTRAINT account_account_type_check;
    EXECUTE 'ALTER TABLE account ADD CONSTRAINT account_account_type_check ' || replace(v_check, '''WRITE_OFF''::text', '''WRITE_OFF''::text, ''WHT_EXPENSE''::text');

    FOR p IN SELECT * FROM (VALUES
        ('fn_sys_account', $a$'WRITE_OFF','FX_REVALUATION'$a$, $b$'WRITE_OFF','WHT_EXPENSE','FX_REVALUATION'$b$),
        -- önizleme ve ödeme: aynı hesap
        ('fn_payout_quote', $a$            v_tax := fn_round_money(share_gross * r.rate, cur, j);
            withholding := withholding + v_tax;$a$, $b$            IF r.borne_by_payer THEN   -- FR-27: sahip payının tamamını alır, matrah brüte iblağ edilir
                v_base := fn_gross_up(share_gross, r.rate, cur);
                v_tax := v_base - share_gross;
            ELSE
                v_tax := fn_round_money(share_gross * r.rate, cur, j);
                withholding := withholding + v_tax;
            END IF;$b$),
        ('fn_payout_quote', $a$'reason_code', r.reason_code);$a$, $b$'reason_code', r.reason_code, 'borne', r.borne_by_payer);$b$),
        ('fn_campaign_payout', $a$v_bill RECORD; v_pay RECORD;$a$, $b$v_bill RECORD; v_pay RECORD; v_borne NUMERIC := 0;$b$),
        ('fn_campaign_payout', $a$liable_party TEXT, reason_code TEXT) LOOP$a$, $b$liable_party TEXT, reason_code TEXT, borne BOOLEAN) LOOP$b$),
        ('fn_campaign_payout', $a$0, x.amount, v_now, NULL, x.tax_rule_id);$a$, $b$0, x.amount, v_now, NULL, x.tax_rule_id);
        IF x.borne AND x.amount > 0 THEN   -- FR-27: üstlenilen stopaj Magfi'nin gideri
            PERFORM fn_line(v_je, fn_sys_account('WHT_EXPENSE', v_c.currency_code), v_c.currency_code, x.amount, 0, v_now, NULL, x.tax_rule_id);
            v_borne := v_borne + x.amount;
        END IF;$b$),
        -- sahip adına belge brüt tutarla düzenlenir
        ('fn_campaign_payout', $a$q.share_gross, q.withholding, v_c.title$a$, $b$q.share_gross + v_borne, q.withholding + v_borne, v_c.title$b$),
        -- ters ibraz: geri dönen vergi giderle kapanır, zarar satırına karışmaz
        ('fn_payout_correction_post', $a$'TAX_PAYABLE','ROUNDING')$a$, $b$'TAX_PAYABLE','ROUNDING','WHT_EXPENSE')$b$)
      ) AS x(fn, a, b) LOOP
        SELECT pg_get_functiondef(f.oid) INTO STRICT v_def FROM pg_proc f WHERE f.proname = p.fn AND f.pronamespace = 'magfi'::regnamespace;
        v_def := replace(v_def, chr(13), '');
        IF length(v_def) - length(replace(v_def, replace(p.a, chr(13), ''), '')) <> length(replace(p.a, chr(13), '')) THEN
            RAISE EXCEPTION '595: % içinde beklenen parça bulunamadı: %', p.fn, p.a;
        END IF;
        EXECUTE replace(v_def, replace(p.a, chr(13), ''), replace(p.b, chr(13), ''));
    END LOOP;
END $do$;
