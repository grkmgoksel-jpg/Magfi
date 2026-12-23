# Gereksinim izlenebilirlik tablosu

Kaynak: **Gereksinim Analizi Raporu v2.1** (güncel sürüm, `grp_B_4ReqAnalyV2.1 (3).pdf`; Word kaynağı `grp_B_4_ReqAnalyV2_ER_guncel_1.docx`,
iki dosyanın numaraları, öncelikleri ve senaryoları aynıdır): 62 FR, 13 NFR, 30 DR; Ek C *DR → tasarım öğesi*, Ek D *E/R tablosu → gereksinim*.
Bunlara **GereksinimRapor 3.0**'ın eklediği 10 gereksinim (FR-63–67, NFR-14, DR-31–34) eklenmiştir. Toplam 115 satır.
Numaralandırma yalnız güncel v2.1'e göredir. v1.1, v2.0 ve 28.10 tarihli eski v2.1 PDF'i (`grp_B_4_ReqAnalyV2.1.pdf`) farklı numaralar kullanır; bu tabloda geçmez.

Sütunlar:
- **Durum:** *Karşılanıyor* (gereksinimin tamamı uygulamada ve testli), *Kısmen* (şema veya bir kısmı var, eksik kısım notta), *Yok*.
- **Nerede:** migration dosyası ve fonksiyon, ekran veya tablo.
- **Test:** gereksinimi doğrulayan `tests/db/*.sql` dosyası (PASS kodu) veya `tests/*.py`.
- **Yöntem:** v2.1'deki doğrulama yöntemi (Test / Test + İnceleme).

Veritabanı testleri CI'da (`.github/workflows/testler.yml`, *veritabani* işi) temiz bir PostgreSQL 16 üzerinde her
gönderimde çalışır. Duman testi (`tests/smoke_test.py`) ve diğer `tests/*.py` testleri *uctan-uca* ve *birim* işlerindedir.

Durum özeti (bu sürümde): 115 gereksinimin **115'i Karşılanıyor**; Kısmen ya da Yok kalan yoktur. Sınırlar README bölüm 9'dadır.
Satırlar her iş bittikçe güncellenir.

## Fonksiyonel gereksinimler (FR)

| No | Öncelik | Başlık | Durum | Nerede | Test | Yöntem |
|---|---|---|---|---|---|---|
| FR-01 | M | Bütçe yükleme | Karşılanıyor | 110 `fn_topup_create`, `fn_topup_confirm`; Reklamveren → Bakiye yükle | `tests/smoke_test.py` (yükleme); `tests/db/10_tests.sql` S14 | Test |
| FR-02 | M | Çok para birimli cüzdan (kullanılabilir, bloke, alacak bakiyesi) | Karşılanıyor | 040 `wallet`, `account`; 110 `fn_open_wallet` | `tests/db/10_tests.sql` S7; `tests/db/60_chargebacks.sql` 270-b | Test |
| FR-03 | M | Çoklu topluluk yönetimi | Karşılanıyor | 040 `community`; 180 `fn_community_add`, `fn_community_review`; Topluluk → Topluluklarım | `tests/db/15_regions_platforms.sql` 180; `tests/smoke_test.py` | Test |
| FR-04 | M | Çapraz para birimli harcama | Karşılanıyor | 080 `fn_wallet_spend`; 110 `fn_campaign_fund` (kur bacağı FX_CLEARING) | `tests/smoke_test.py` (kampanya fonlama) | Test |
| FR-05 | M | Emanet (escrow) ve hakediş | Karşılanıyor | 040 `escrow_account`; 210 `fn_campaign_payout` | `tests/db/30_country_taxes.sql` S7; `tests/smoke_test.py` | Test |
| FR-06 | M | Segment bazlı dinamik komisyon | Karşılanıyor | 030 `commission_rule`; 210 `fn_payout_quote`; Finans → Vergi ve komisyon | `tests/db/30_country_taxes.sql` S2–S5; `tests/smoke_test.py` | Test |
| FR-07 | M | Tek para biriminde çekim | Karşılanıyor | 330 `fn_withdrawal_set_target`, `fn_withdrawal_complete`; Topluluk → Çekim | `tests/db/96_withdrawal_currency.sql` 330-a, 330-b | Test |
| FR-08 | M | Yükleme durum makinesi | Karşılanıyor | 080 `fn_transition_state`; 099 `state_transition_rule` (TOPUP); 260, 270 | `tests/db/10_tests.sql` S14(a); `tests/db/50_refunds.sql` 260-b | Test |
| FR-09 | M | Çekim durum makinesi | Karşılanıyor | 080 `fn_transition_state`; 099 `state_transition_rule` (WITHDRAWAL) | `tests/db/10_tests.sql` S30; `tests/smoke_test.py` | Test |
| FR-10 | M | Kısmi ve tam iade | Karşılanıyor | 260 `fn_topup_refund`; `470_refund_credit_notes.sql`: onaylanan yüklemeye bakiye yükleme belgesi (PREPAYMENT, bakiye + hizmet bedeli satırı, kendi boşluksuz serisi), her kısmi/tam iadeye belgeye bağlı düzeltme belgesi (reason REFUND) aynı işlemde; toplam belgeyi aşamaz (MG033). Reklamveren → Ödemelerim | `tests/db/50_refunds.sql` 260-a…e; `tests/db/99_9_refund_credit_notes.sql` 470-a…c | Test |
| FR-11 | M | Ters ibraz (chargeback) | Karşılanıyor | 270 `fn_topup_chargeback`, `fn_chargeback_resolve`; Finans → Ters ibraz | `tests/db/60_chargebacks.sql` 270-a…f | Test |
| FR-12 | M | Manuel finansal düzeltme (maker-checker) | Karşılanıyor | 150 `sp_create_manual_adjustment`; Finans → Yevmiye | `tests/db/10_tests.sql` S15, 150-ADJ | Test |
| FR-13 | M | Tekrarlanan işlem koruması (idempotency) | Karşılanıyor | 040 `idempotency_key`; 080 `fn_wallet_spend` | `tests/db/50_refunds.sql` 260-b; `tests/db/10_tests.sql` 150-ADJ | Test |
| FR-14 | M | Para birimi yönetimi | Karşılanıyor | 010 `currency` (ISO 4217, ondalık hane); 150 `fn_round_money` | `tests/db/10_tests.sql` 150-ROUND, S8 | Test |
| FR-15 | M | Kur verisi ve dönüşüm kaydı | Karşılanıyor | 010 `fx_rate`; 080 `fn_import_tcmb_xml`; 220 `fn_fx_rate` | `tests/db/10_tests.sql` S31(a); `tests/test_fx_auto.py` | Test |
| FR-16 | M | Kur kaynağı ataması | Karşılanıyor | 010 `fx_source_assignment`; Finans → Kurlar | `tests/db/40_fx_fallback.sql`; `tests/test_fx_auto.py` | Test |
| FR-17 | S | Yedek kur kaynağı (fallback) | Karşılanıyor | 220 `fn_fx_rate` (`is_fallback`, azami kur yaşı); `app/services/fx_auto.py` | `tests/db/40_fx_fallback.sql` FR-17 | Test |
| FR-18 | M | Gerçekleşen kur farkı | Karşılanıyor | 370 `fn_fx_realize` (yayın ödemesi ve çekimde), `fn_fx_carrying_rate`; Finans → Raporlar → Kambiyo sonucu | `tests/db/99_1_realized_fx.sql` 370-a…e | Test |
| FR-19 | S | Kur makası (spread) | Karşılanıyor | 410 `fx_spread_rule` (ülke/segment, geçerlilik tarihli, çakışma engelli), `fn_fx_spread`, `fn_fx_spread_rule_set` (MG047), `fn_fx_spread_book`; `fn_payout_quote`, `fn_campaign_payout`, `fn_withdrawal_set_target`, `fn_withdrawal_complete`; `FX_SPREAD_INCOME` hesabı, `fx_ledger` SPREAD satırı, `v_fx_result.spread`; Finans → Kurallar | `tests/db/99_5_fx_spread.sql` 410-a…f (S11: makas 139,20 TRY, gerçekleşen fark 640,00 TRY ayrı) | Test |
| FR-20 | S | Dönem sonu kur değerlemesi | Karşılanıyor | 440 `fn_fx_revalue` (`fn_close_period` içinde, kapanıştan önce), `fn_fx_positions`, `fn_fx_closing_rate`, `fx_revaluation` (dönem başına bir kez, MG056; kur yoksa MG057), `fx_ledger` UNREALIZED satırları ve izleyen dönemin ilk günü ters kayıt; 360 `v_fx_difference` (rapor); Finans → Dönemler | `tests/db/99_8_1_fx_revaluation.sql` 440-a…e (S11); `tests/db/98_fx_difference.sql` 360-a…c | Test |
| FR-21 | M | Vergi bağlantı noktalarının kaydı | Karşılanıyor | 040 `financial_transaction` (`owner_country_id`, `place_of_supply_id`, `tax_point_date`, `billing_entity_id`) | `tests/db/30_country_taxes.sql` S2–S5 | Test |
| FR-22 | M | Kural tabanlı vergi belirleme | Karşılanıyor | 030 `tax_rule`; 210 `fn_applicable_taxes` | `tests/db/30_country_taxes.sql` S2–S5; `tests/db/15_regions_platforms.sql` S1 | Test |
| FR-23 | M | Oran versiyonlama ve geçmişin korunması | Karşılanıyor | 030 `tax_rule.valid_period` (EXCLUDE); Finans → Vergi ve komisyon | `tests/db/10_tests.sql` S10; `tests/db/30_country_taxes.sql` S10 | Test |
| FR-24 | M | Vergi tarihi ve saat dilimi | Karşılanıyor | 040 `tax_point_date`, `journal_entry.entry_date` (yargı alanının yerel tarihi) | `tests/db/15_regions_platforms.sql` S1 | Test |
| FR-25 | M | Platform düzeyindeki vergiler (DHV, eşik) | Karşılanıyor | 200 DHV oranları, `threshold_amount`; 090 `v_periodic_tax`; Raporlar → DHV hesabı | `tests/db/30_country_taxes.sql` (DHV eşik ve aylık hesap) | Test |
| FR-26 | M | Çift para biriminde tutar | Karşılanıyor | 040 `amount` / `amount_local` / `fx_rate_id` (işlem, defter, vergi satırı) | `tests/db/30_country_taxes.sql` S2–S5; `tests/db/10_tests.sql` S12 | Test |
| FR-27 | M | Stopaj satırı ve brüte iblağ | Karşılanıyor | 210 `fn_gross_up`, `fn_campaign_payout` (WHT satırı) | `tests/db/30_country_taxes.sql` S2–S5, FR-27 | Test |
| FR-28 | M | KDV oranı, sorumlusu ve gerekçesi | Karşılanıyor | 040 `tax_line` (`liable_party`, `reason_code`); 210 ters yükümlülük | `tests/db/30_country_taxes.sql` S2–S5 | Test |
| FR-29 | M | B2B vergi numarası doğrulaması | Karşılanıyor | 020 `tax_id_validation_history`; 210 `fn_tax_id_record`, `fn_has_valid_tax_id`; `app/services/vies.py`; Profil → KDV numarası | `tests/db/30_country_taxes.sql` FR-29; `tests/test_vies.py` | Test |
| FR-30 | S | Çifte vergilendirmeyi önleme (DTT) oranı | Karşılanıyor | `420_residency_dtt.sql`: `dtt_rate` (kaynak ülke × mukimlik ülkesi, geçerlilik tarihli, çakışmasız, denetim izli; oranlar örnek), `fn_dtt_rate`, `fn_dtt_apply` (`fn_payout_quote` içinde): geçerli belge ve daha düşük anlaşma oranı varsa stopaj satırı DTT_REDUCED | `tests/db/99_6_1_residency_dtt.sql` 420-a…c (S18) | Test |
| FR-31 | M | Kod değişmeden yeni yargı alanı | Karşılanıyor | 170 Meksika verisi; 160 `data_region` | `tests/db/15_regions_platforms.sql` S8(a…c) | Test |
| FR-32 | S | Kayıt eşiği ve yükümlülük takibi | Karşılanıyor | 030 `entity_jurisdiction_obligation`; `475_registration_threshold.sql`: son 12 aylık satış eşiği (ya da ilk bireysel ödeme) aşılınca durum PENDING, son kayıt tarihi ve yönetici/finansa REGISTRATION_DEADLINE bildirimi; `tax_rule.requires_registration` kuralı kayıt tarihinden uygulanır; `fn_registration_record` geçmişe dönük farkları düzeltme vergi satırı (`is_correction`) ve defter kaydıyla yazar (MG061). Finans → Kurallar | `tests/db/99_9_registration_threshold.sql` 475-a…c | Test |
| FR-33 | M | Tüzel kişilik ve yükümlülük tanımı | Karşılanıyor | 030 `legal_entity`, `entity_jurisdiction_obligation`; Finans → stopaj sorumlusu | `tests/db/30_country_taxes.sql` S2–S5 | Test |
| FR-34 | M | CRM ve vergi profili (tarihçeli) | Karşılanıyor | 020 `crm_account`, `kyc_status_history`; 390 `fn_account_set_segment`, `segment_history` tetikleyicisi; Profil | `tests/db/70_kyc.sql` 280-e; `tests/db/99_3_data_subject_requests.sql` 390-f | Test |
| FR-35 | M | KYC eşiği | Karşılanıyor | 280 `fn_kyc_required`, `fn_kyc_upload`, `fn_kyc_review`; Topluluk → Kimlik doğrulama, Yönetim → Kimlik onayı | `tests/db/70_kyc.sql` 280-a…e | Test |
| FR-36 | M | Yaptırım ve AML taraması | Karşılanıyor | 400 `sanctions_screening`, `sanctions_list_version`, `fn_sanctions_record`, `fn_sanctions_rescreen_targets`, çekim tetikleyicisi (MG046); `app/services/sanctions.py` (test modunda taklit); Yönetim → Şüpheli işlemler | `tests/db/99_4_sanctions.sql` 400-a…e; `tests/test_sanctions.py` | Test |
| FR-37 | M | Çekimde iki faktörlü doğrulama | Karşılanıyor | 080 `fn_issue_otp`, `fn_verify_otp`; 040 `withdrawal` kısıtı; Para çek → doğrulama | `tests/db/10_tests.sql` S30(a…c) | Test |
| FR-38 | S | Sahtekârlık uyarısı | Karşılanıyor | 290 `fraud_rule`, `fn_card_attempt` (vaka + bildirim); `480_fraud_topup_hold.sql`: kural tetiklenince hesabın sonuçlanmamış yüklemeleri ON_HOLD (Beklemede, `hold_case_id`), PSP onayı bakiye yüklemez; vaka kapanınca onaylı yükleme bakiyeye geçer, STR'ye bildirilince reddedilir. Yönetim → Şüpheli işlemler | `tests/db/80_fraud.sql` 290-a…d; `tests/db/99_9_fraud_topup_hold.sql` 480-a…d | Test |
| FR-39 | M | Aktör bazlı finansal raporlama | Karşılanıyor | Finans → Raporlar; Reklamveren ve Topluluk özetleri | `tests/test_report_totals.py`; `tests/smoke_test.py` | Test |
| FR-40 | S | Tanımlı analitik sorgular | Karşılanıyor | 090 FR-40 (1)–(5) görünümleri; 340 materialized view'lar | `tests/db/97_report_matviews.sql`; `tests/test_report_totals.py` | Test |
| FR-41 | M | Beyana hazır veri ve outbox | Karşılanıyor | 050 `external_compliance_queue`; `app/notify.py` (GİB e-Fatura işçisi) | `tests/test_efatura_xsd.py`; `tests/smoke_test.py` | Test |
| FR-42 | C | DAC7 ve AB B2B raporlama verisi | Karşılanıyor | 430 `dac7_scope` + `fn_dac7_set_scope` (yıl bazında kapsam, gerekçe, denetim izi), `fn_dac7_sellers` (AB yerleşik satıcı: şifreli ad ve vergi no, adres ülkesi, çeyrek bazında kazanç ve işlem sayısı, 30 işlem / 2.000 EUR alt sınırı), `v_eu_b2b_reverse_charge`, `fn_dac7_enqueue` (outbox `target_system='DAC7'`, şifreli yük, `dac7_filing`); Finans → Raporlar → *DAC7 satıcı verisi*, *AB B2B ters yükümlülük* (xlsx). `490_dac7_seller_details.sql`: şifreli tam adres, doğum tarihi (bireysel), sicil no (tüzel) — `fn_seller_details_set` (MG063), IBAN son tamamlanan çekimden (`fn_seller_iban`); `fn_dac7_sellers` ve gönderim yükünde, eksiksizlik bilgisiyle; erişim dökümünde, anonimleştirmede silinir. Profil → DAC7 satıcı bilgileri | `tests/db/99_7_1_dac7_eu_b2b.sql` 430-a…i (S3: 430-a); `tests/smoke_test.py` (DAC7); `tests/db/99_9_dac7_seller_details.sql` 490-a…c | Test |
| FR-43 | M | Fatura numaralandırma (boşluksuz) | Karşılanıyor | 030 `invoice_series`; 080 `fn_next_document_number` | `tests/db/10_tests.sql` FR-43 | Test |
| FR-44 | M | Saklama politikası | Karşılanıyor | 030 `retention_policy`; 170, 200 süreleri | – (veri; bkz. FR-45) | Test |
| FR-45 | M | Saklama süresi koruması | Karşılanıyor | 080 `fn_append_only` (MG005); 390 `fn_retention_until`, `fn_retention_guard` (hesap ve KYC belgesi silinmez, MG042) | `tests/db/10_tests.sql` S10, S28; `tests/db/99_3_data_subject_requests.sql` 390-e | Test |
| FR-46 | M | Süre sonunda anonimleştirme | Karşılanıyor | 390 `fn_dsr_anonymize` (kişisel alanlar kapatılır, `anonymized_at`; bakiye/açık çekim varsa MG043); Yönetim → Veri koruma. Not: hesap başına anahtar yok, şifreli metin silinir | `tests/db/99_3_data_subject_requests.sql` 390-c, d | Test |
| FR-47 | M | Dönem kapanışı ve kilitleme | Karşılanıyor | 080 `fn_close_period`, `fn_reopen_period`, dönem kilidi tetikleyicisi; 310 hatırlatma; Finans → Dönemler | `tests/db/10_tests.sql` S21; `tests/db/95_period_close.sql` | Test |
| FR-48 | M | Belge yönü ve alıcı adına belge (self-billing) | Karşılanıyor | 050 `invoice.document_type`, `direction`; `465_self_billing.sql`: `payout_document_rule` (yargı alanı + statü → gider pusulası / alıcı adına fatura / belge yok; geçerlilik tarihli, en özel kural), `fn_payout_document_issue` ödemeyle aynı işlemde ödemeyi yapan tüzel kişilik adına `ISSUED_ON_BEHALF` belge, tür başına boşluksuz seri; tür–yön tutarlılık kısıtı; uygulanan kural işlem kaydında; ters kayıtta düzeltme belgesi. Finans › Kurallar, Topluluk › Faturalar | `tests/db/99_9_self_billing.sql` (465-a…c, S22) | Test |
| FR-49 | M | Düzeltme belgesi (credit note) | Karşılanıyor | 380 `fn_credit_note_issue`, ters kayıt tetikleyicisi (CREDIT_NOTE serisi, `fn_next_document_number`); Topluluk → Faturalar | `tests/db/99_2_credit_note.sql` 380-a…d; `tests/smoke_test.py` | Test |
| FR-50 | S | Müşterinin kestiği stopaj belgesi takibi | Karşılanıyor | 300 `withholding_certificate`, `fn_wht_mark_overdue`; Topluluk / Finans → Stopaj belgeleri | `tests/db/90_withholding.sql` 300-a…d | Test |
| FR-51 | S | Mukimlik belgesi süre takibi | Karşılanıyor | `420_residency_dtt.sql`: `fn_residency_save` (geçerlilik aralığı, alındığı tarih; MG050, MG051), `residency_certificate_history` (değiştirilemez), `fn_residency_reminders` (bitişe `warn_days`, varsayılan 30 gün kala RESIDENCY_EXPIRING; saatlik iş); Topluluk → Mukimlik belgesi | `tests/db/99_6_1_residency_dtt.sql` 420-b…g (S18, S23(c,d)) | Test |
| FR-52 | M | İşlemi yapan tüzel kişilik seçim kuralı | Karşılanıyor | `455_entity_selection.sql`: `entity_selection_rule` (komisyon faturası BILLING / topluluk ödemesi PAYOUT ayrı; reklamveren ülkesi, topluluk ülkesi, statü, para birimi, hizmet türü; geçerlilik tarihli, çakışmasız, değiştirilemez), `fn_select_entity` en özel kural, `fn_entity_rule_set` (MG059); `fn_campaign_payout` faturayı seçilen tüzel kişiliğin serisinden keser, `billing_entity_id`/`payout_entity_id` ile `billing_rule_id`/`payout_rule_id` işlem kaydında. Kural yoksa varsayılan tüzel kişilik. Finans › Kurallar | `tests/db/99_9_entity_selection.sql` (455-a…c, S22) | Test |
| FR-53 | S | Kur teklifi ve kur sapma kontrolü | Karşılanıyor | 010 `max_deviation_pct`, `review_status`; 080 `fn_import_tcmb_xml` | `tests/db/10_tests.sql` S31(c) | Test |
| FR-54 | S | Hakediş bekleme süresi, itiraz ve geri alma | Karşılanıyor | 415 `payout_hold_rule` (yargı alanı/segment, gün, geçerlilik tarihli; MG048), `payout_hold`, `payout_dispute` (değiştirilemez, gerekçeli), `fn_campaign_payout` (bloke bakiyeye), `fn_payout_dispute` (ters yönlü kayıt; MG049), `fn_payout_release_due` (saatlik iş, `reminders.run_now`), `v_payout_hold`; Topluluk paneli, Finans → Ters ibraz, Finans → Kurallar; 460 serbest kalma ve itiraz bildirimi (`tests/db/99_9_payout_alarm_notifications.sql` 460-a, b) | `tests/db/99_5_payout_hold.sql` 415-a…f (S25(a): 240 USD'nin 40'ı geri alınır, kalan 200 süre dolunca kullanılabilir) | Test |
| FR-55 | S | Ters ibraz itirazı, PSP ücretleri, alacak silme | Karşılanıyor | 270 `fn_chargeback_resolve` (kazanıldı / kaybedildi), 150 maker-checker; `485_psp_fees.sql`: `psp_fee_rule` (kart işlem ve ters ibraz ücreti, oran + sabit, çakışmasız, MG062), olayla aynı işlemde ayrı FEE kaydı (PSP ücret gideri B / PSP takas A), `psp_fee` değiştirilemez, `v_psp_fees` aylık. Finans → Kurallar, Ters ibraz | `tests/db/60_chargebacks.sql` 270-d, 270-e; `tests/db/99_9_psp_fees.sql` 485-a…c | Test |
| FR-56 | S | Dış mutabakat (PSP ve banka) | Karşılanıyor | 050 `psp_statement`; 090 DR-09 (4); Finans → Mutabakat (ekstre yükleme) | `tests/smoke_test.py` (mutabakat) | Test |
| FR-57 | S | Limit ve ücret yönetimi | Karşılanıyor | 030 `limit_fee_rule`; 110 yükleme ve çekim sınırları | `tests/smoke_test.py` (asgari çekim, hizmet bedeli) | Test |
| FR-58 | S | İndirilecek KDV (girdi KDV'si) | Karşılanıyor | `425_input_vat.sql`: `fn_input_vat_record` (sorumlu sıfatıyla ya da ödenen KDV; ayrı `tax_line` satırı, indirilebilirlik + gerekçe kodu, alış belgesi no ve tarihi, tedarikçi vergi no şifreli; dengeli yevmiye; MG052). Ekran yok | `tests/db/99_6_2_input_vat.sql` 425-a…d (S18) | Test + İnceleme |
| FR-59 | S | Hizmetin yeri verisi | Karşılanıyor | 040 `financial_transaction.place_of_supply_id`; 210 ödeme kaydı | İnceleme (şema); `tests/db/30_country_taxes.sql` | Test |
| FR-60 | S | Şüpheli işlem izleme ve bildirim verisi | Karşılanıyor | 445 `fraud_rule` kuralları `TOPUP_WITHDRAWAL_CYCLE` ve `MULTI_ACCOUNT_WITHDRAWAL` (`fn_aml_check_withdrawal`, çekim talebinde tetikleyici), yapılı STR yükü `fn_aml_str_payload` → `external_compliance_queue` (`fn_aml_case_review`); 290 kart kuralı, 400 yaptırım; Yönetim → Şüpheli işlemler | `tests/db/99_8_2_aml_rules_str.sql` 445-a…e (S17); `tests/db/80_fraud.sql` 290-d; `tests/smoke_test.py` | Test |
| FR-61 | M | Veri sahibi hakları, rıza ve ihlal bildirimi | Karşılanıyor | 020 `consent_record`; 390 `fn_dsr_create/review/export`, `fn_breach_open/notified/close`, `v_dsr_queue`, `v_breach_status`; Profil → Kişisel verilerim, Yönetim → Veri koruma | `tests/db/99_3_data_subject_requests.sql` 390-a, b, g | Test |
| FR-62 | C | Şirketler arası işlemler | Karşılanıyor | 435 `transfer_pricing_rule` (iki tüzel kişilik, hizmet türü, OECD yöntemi, oran, geçerlilik aralığı, sürüm; çakışma `EXCLUDE`, değişmez), `fn_tp_rule_add`, `fn_intercompany_post` (INTERCOMPANY işlemi, karşı tüzel kişilik, kural sürümü; iki tüzel kişilikte dengeli `journal_entry`), `v_intercompany`, `v_transfer_pricing_rules`; Finans → Raporlar → *Şirketler arası işlemler*, *Transfer fiyatlandırma kuralları* | `tests/db/99_7_2_intercompany.sql` 435-a…j (S22: 435-b, d, e) | Test + İnceleme |
| FR-63 | M | Telegram ile giriş (v3.0) | Karşılanıyor | 020 `auth_identity`; `app/auth.py`; Giriş → Telegram ile giriş | `tests/test_telegram_login.py`; `tests/test_telegram_verify.py` | Test |
| FR-64 | M | E-posta / Telegram bildirimleri (v3.0) | Karşılanıyor | 070 `notification`; 405 `notification_template`; `fn_notify`; `app/notify.py`; 300, 310, 320 | `tests/db/90_withholding.sql`; `tests/db/95_period_close.sql`; `tests/db/99_8_0_notification_templates.sql` 405-a…c; `tests/smoke_test.py` | Test |
| FR-65 | M | Tek kullanımlık kod (v3.0) | Karşılanıyor | 070 `one_time_code`; 080 `fn_issue_otp`, `fn_verify_otp` | `tests/db/10_tests.sql` S30(b,c) | Test |
| FR-66 | S | İçe aktarım: TCMB XML, PSP ekstresi (v3.0) | Karşılanıyor | 080 `fn_import_tcmb_xml`; Finans → Mutabakat → ekstre | `tests/db/10_tests.sql` S31(a,b) | Test |
| FR-67 | S | Dışa aktarım: xlsx, e-Fatura XML (v3.0) | Karşılanıyor | Finans → Raporlar (xlsx); `app/services/efatura.py` | `tests/test_report_totals.py`; `tests/test_efatura_xsd.py` | Test |

## Fonksiyonel olmayan gereksinimler (NFR)

| No | Öncelik | Başlık | Durum | Nerede | Test | Yöntem |
|---|---|---|---|---|---|---|
| NFR-01 | M | Uçtan uca izlenebilirlik | Karşılanıyor | 090 DR-09 (1) cüzdan = defter; işlem → yevmiye → defter → vergi satırı bağları | `tests/db/10_tests.sql` S7; `tests/db/30_country_taxes.sql` S7 | Test |
| NFR-02 | M | Sayısal doğruluk ve yuvarlama | Karşılanıyor | 150 `fn_round_money` (`currency.minor_unit`); NUMERIC sütunlar | `tests/db/10_tests.sql` 150-ROUND, S12 | Test |
| NFR-03 | M | ACID ve eşzamanlılık | Karşılanıyor | `app/db.py` `run` (SERIALIZABLE, yeniden deneme); satır kilitleri | `tests/test_perf.py`; `tests/load_test.py` | Test |
| NFR-04 | M | Değiştirilemezlik | Karşılanıyor | 080 `fn_append_only` (MG005); 150 `sp_reverse_journal_entry`; 095 yetkiler | `tests/db/10_tests.sql` S10, S28, 150-REV | Test |
| NFR-05 | M | Denetim izi | Karşılanıyor | 060 `audit_log`; 080 `fn_audit_row` (şifreli eski/yeni değer); Yönetim → Denetim izi | `tests/db/10_tests.sql` S10, S21(c); `tests/smoke_test.py` | Test |
| NFR-06 | M | Veri koruma ve veri ikameti | Karşılanıyor | 160 `data_region`, `residency_region`; pgcrypto; 390 veri sahibi hakları ve anonimleştirme; 500 bölge düğümü: kişisel sütunlar (`pii_column`) bölgenin düğümü bağlıysa postgres_fdw ile o veritabanına yazılır, merkezde işaret kalır, `fn_pii` ile okunur; KZ'de bütün kişisel veri, SA'da e-belge yükleri (`scripts/region_node.py`). Düğüme ulaşılamazsa MG064 | `tests/db/15_regions_platforms.sql` S8(c); `tests/db/99_9_region_nodes.sql` 500-a/b; `tests/test_region_node.py` | Test |
| NFR-07 | M | Güvenlik ve yetkilendirme | Karşılanıyor | 095 roller; `app/access.py`; `fn_login` (bcrypt, kilit); `*_enc` alanlar | `tests/db/10_tests.sql` S28; `tests/test_guard.py`; `tests/smoke_test.py` | Test |
| NFR-08 | S | Performans | Karşılanıyor | 250, 495 indeksler; rapor ekranı en çok 500 satır, tamamı arka planda ("Hazırla ve bildir"); README bölüm 6. 1 milyon defter satırında kritik işlem p95 ≤ 25 ms, rapor ekranı ≤ 0,3 sn; 50 milyona doğrusal büyütülünce rapor ≈ 7 sn (hedef 30 sn). 50 milyonun kendisi disk isteyen makinede `--steps` ile ölçülür | `tests/test_volume.py`; `tests/test_perf.py`; `tests/load_test.py` | Test |
| NFR-09 | S | Ölçeklenebilirlik | Karşılanıyor | 040 aylık bölümleme; 250, 350, 495 indeksler. 100 bin → 1 milyon defter satırı (10 kat): kritik işlemlerin p95'i büyümedi (0,5–0,7 kat), mimari değişmedi; 495 öncesi çekim talebi doğrusal büyüyordu | `tests/test_volume.py`; `tests/db/20_explain_partition.sql` DR-17 | Test |
| NFR-10 | M | Dış servis kesintilerine dayanıklılık | Karşılanıyor | `450_circuit_breaker.sql` (`external_service`, `fn_breaker_allow`/`fn_breaker_record`, değiştirilemez `breaker_event`; `fn_retry_delay` üstel geri çekilme, `fn_outbox_result`/`fn_notification_result` 5 denemede MANUAL_REVIEW); `app/services/breaker.py` VIES, TCMB, ECB, piyasa kuru, yaptırım, e-Fatura ve bildirim kanallarında; açık devrede çağrı yapılmaz, deneme hakkı harcanmaz; harcama dış servisi beklemez (outbox). Yönetim › Hata günlüğü: devre durumu, elle kapatma; açık devre NFR-13 alarm ölçütü | `tests/db/99_9_circuit_breaker.sql` (450-a…d, S13); `tests/test_worker.py`; `tests/test_vies.py`; `tests/test_fx_auto.py` | Test |
| NFR-11 | S | Test edilebilirlik | Karşılanıyor | `tests/db/00_fixture.sql`, `db/seed/demo.sql`; CI | Tüm `tests/db/*.sql` | Test + İnceleme |
| NFR-12 | S | Erişilebilirlik, yedekleme, felaket kurtarma | Karşılanıyor | `scripts/backup_db.py`, `scripts/restore_db.py` (Windows, Linux, Docker); `scripts/wal_archive.py` WAL arşivi; CI'da her gönderimde geri yükleme ve zamana dönük kurtarma denemesi: hedef ana dönülür, DR-09 mutabakatı 0 satır, RPO (son işlem `archive_timeout` içinde arşivde) ve RTO ölçülür. README bölüm 6. %99,9 erişilebilirlik üretimde ölçülür (şirketle kesinleşecek parametre) | `tests/test_backup_restore.py` S28(d); `tests/test_pitr.py` | Test |
| NFR-13 | S | Gözlemlenebilirlik ve alarm | Karşılanıyor | 418 `alarm_threshold` (veri, denetim izli), `alarm` (ölçüt başına tek açık alarm), `fn_metric_value` (outbox birikimi, bildirim gecikmesi, sistem hatası, kur yaşı, mutabakat satırı), `fn_alarm_check`, `v_alarm_status`; `error_log` denetim izinden ayrı, `fn_mask_sensitive` tetikleyicisiyle maskeli; `app/services/alarms.py` (bildirim işçisi, 5 dk); Yönetim → Hata günlüğü; 460 alarm açılınca yöneticiye bildirim (460-c) | `tests/db/99_5_threshold_alarms.sql` 418-a…e (S28(e)); `tests/db/10_tests.sql` S32; `tests/test_worker.py` | Test |
| NFR-14 | M | VTYS hata yönetimi (v3.0) | Karşılanıyor | 070 `error_code`, `error_log`; 080 `api_*`; `app/db.py` | `tests/db/10_tests.sql` S32(a,b) | Test |

## Veritabanı tasarım gereksinimleri (DR)

Ek C'deki tasarım öğeleri esas alındı; durum, öğenin şemada var olduğu ve bir fonksiyon tarafından kullanıldığına göre verildi.

| No | Öncelik | Başlık | Durum | Nerede (Ek C öğesi) | Test | Yöntem |
|---|---|---|---|---|---|---|
| DR-01 | M | Referans tablolar ve standartlar | Karşılanıyor | 010 `currency`, `jurisdiction` | `tests/db/15_regions_platforms.sql` S8 | Test |
| DR-02 | M | Yargı alanı tablosu | Karşılanıyor | 010 `jurisdiction` (`parent_jurisdiction` hiyerarşisi) | `tests/db/15_regions_platforms.sql` S1, S8 | Test |
| DR-03 | M | Tüzel kişilik tabloları | Karşılanıyor | 030 `legal_entity`, `entity_jurisdiction_obligation` | `tests/db/30_country_taxes.sql` | Test |
| DR-04 | M | Kur tabloları | Karşılanıyor | 010 `fx_provider`, `fx_source_assignment`, `fx_rate` | `tests/db/40_fx_fallback.sql`; `tests/db/10_tests.sql` S31 | Test |
| DR-05 | M | Versiyonlu vergi kuralı tablosu | Karşılanıyor | 030 `tax_rule` (`valid_period`, EXCLUDE) | `tests/db/10_tests.sql` S10 | Test |
| DR-06 | M | Parametrik yapı | Karşılanıyor | 030 `commission_rule`, `limit_fee_rule`; ülkeye özgü tablo yok | `tests/db/15_regions_platforms.sql` S8(b) | Test |
| DR-07 | M | Çift taraflı kayıt | Karşılanıyor | 040 `journal_entry`, `ledger_line` | `tests/db/10_tests.sql` S7 | Test |
| DR-08 | M | Commit anında denge kontrolü | Karşılanıyor | 080 ertelenmiş kısıt tetikleyicisi | `tests/db/10_tests.sql` S7(b,c) | Test |
| DR-09 | M | Mutabakat sorguları | Karşılanıyor | 090 DR-09 (1)–(4); Finans → Mutabakat | `tests/db/10_tests.sql` S7; `tests/db/50_refunds.sql` 260-e | Test |
| DR-10 | M | Kesin veri tipleri | Karşılanıyor | NUMERIC(19,4) / (20,10) / (9,6); FLOAT yok | `tests/db/10_tests.sql` S12 | Test + İnceleme |
| DR-11 | M | Çift para birimli tutar sütunları | Karşılanıyor | 040 `amount`, `amount_local`, `fx_rate_id` | `tests/db/30_country_taxes.sql` | Test |
| DR-12 | M | Vergi satırı tablosu | Karşılanıyor | 040 `tax_line` | `tests/db/30_country_taxes.sql` S2–S5 | Test |
| DR-13 | M | Kur farkı tablosu (fx_ledger) | Karşılanıyor | 040 `fx_ledger` (append-only); 370 REALIZED kayıtları (tüzel kişilik, dönem, journal_entry, fonksiyonel tutar); gerçekleşmemiş fark 360 `v_fx_difference`, ikisi birlikte `v_fx_result` | `tests/db/99_1_realized_fx.sql`; `tests/db/98_fx_difference.sql` | Test |
| DR-14 | M | CRM ve profil tabloları | Karşılanıyor | 020 `crm_account`, `tax_id_validation_history`, `kyc_status_history`, `segment_history` (390: tetikleyiciyle yazılır) | `tests/db/70_kyc.sql` 280-e; `tests/db/99_3_data_subject_requests.sql` 390-f | Test |
| DR-15 | M | Silinmez denetim izi tablosu | Karşılanıyor | 060 `audit_log` (yalnız INSERT) | `tests/db/10_tests.sql` S10 | Test |
| DR-16 | M | Dış bildirim kuyruğu | Karşılanıyor | 050 `external_compliance_queue` | `tests/test_efatura_xsd.py`; `tests/db/80_fraud.sql` 290-d | Test |
| DR-17 | S | Bölümlendirme | Karşılanıyor | 040 aylık RANGE bölümler | `tests/db/20_explain_partition.sql` DR-17 | Test |
| DR-18 | S | Raporlama veri modeli | Karşılanıyor | 340 materialized view'lar, `fn_refresh_report_views` (CONCURRENTLY) | `tests/db/97_report_matviews.sql` 340-a, 340-b | Test |
| DR-19 | M | Saklama politikası tablosu | Karşılanıyor | 030 `retention_policy` (390: tohum migration'da, `fn_retention_until` okur) | `tests/db/99_3_data_subject_requests.sql` 390-e | Test |
| DR-20 | M | Durum makinesi tabloları | Karşılanıyor | 040 `state_transition_rule`, `state_history` | `tests/db/10_tests.sql` S14(a) | Test |
| DR-21 | M | Idempotency kısıtı | Karşılanıyor | 040 `idempotency_key` (UNIQUE) | `tests/db/50_refunds.sql` 260-b | Test |
| DR-22 | M | Veri ikamet bölgesi | Karşılanıyor | `residency_region` (crm_account, wallet, invoice, outbox); 160 `data_region` | `tests/db/15_regions_platforms.sql` S8(c) | Test |
| DR-23 | M | Hesap planı | Karşılanıyor | 040 `account` | `tests/db/10_tests.sql` S7 | Test |
| DR-24 | M | Çekirdek varlık tabloları | Karşılanıyor | 040 `wallet`, `community`, `campaign`, `escrow_account`, `topup`, `withdrawal`, `financial_transaction` | `tests/smoke_test.py` | Test + İnceleme |
| DR-25 | M | Fatura ve seri tabloları | Karşılanıyor | 050 `invoice`, `invoice_line`, `invoice_series`, `credit_note` (380: CREDIT_NOTE serisi, kilitli sayaç) | `tests/db/10_tests.sql` FR-43; `tests/db/99_2_credit_note.sql` | Test |
| DR-26 | M | Dönem tablosu | Karşılanıyor | 030 `accounting_period` | `tests/db/10_tests.sql` S21 | Test |
| DR-27 | S | Belge takip tabloları | Karşılanıyor | 050 `withholding_certificate`; 020 `residency_certificate` + 420 `residency_certificate_history` | `tests/db/90_withholding.sql`, `tests/db/99_6_1_residency_dtt.sql` | Test |
| DR-28 | S | Dış mutabakat tabloları | Karşılanıyor | 050 `psp_statement`, `psp_statement_line` | `tests/smoke_test.py` (ekstre) | Test |
| DR-29 | S | AML vaka tablosu | Karşılanıyor | 060 `aml_case` (290 kart kuralı, 400 yaptırım eşleşmesi, 445 döngü ve çok hesap kuralları) | `tests/db/80_fraud.sql`; `tests/db/99_4_sanctions.sql` | Test |
| DR-30 | M | Gizlilik kayıt tabloları | Karşılanıyor | 020 `consent_record`; 060 `data_subject_request`, `data_breach_incident` (390: başvuru ve ihlal akışları) | `tests/db/99_3_data_subject_requests.sql` | Test |
| DR-31 | M | Kimlik ve oturum tabloları (v3.0) | Karşılanıyor | 020 `auth_identity`, `auth_session` | `tests/test_telegram_login.py`; `tests/smoke_test.py` | Test |
| DR-32 | M | İletişim, bildirim ve kod tabloları (v3.0) | Karşılanıyor | 020 `contact_point`; 070 `notification`, `one_time_code`; 405 `notification_template` | `tests/db/10_tests.sql` S30; `tests/db/99_8_0_notification_templates.sql` 405-a…c | Test |
| DR-33 | S | İçe / dışa aktarım tabloları (v3.0) | Karşılanıyor | 070 `data_exchange_job`, `data_exchange_error` | `tests/db/10_tests.sql` S31 | Test |
| DR-34 | M | Hata yönetimi tabloları (v3.0) | Karşılanıyor | 070 `error_code`, `error_log` | `tests/db/10_tests.sql` S32 | Test |

v3.0 DR-31–34'ü birlikte "[M/S]" olarak verir; buradaki öncelikler bağlı oldukları gereksinimden alınmıştır
(FR-63, FR-64/65 ve NFR-14 [M] → DR-31, DR-32, DR-34 [M]; FR-66/67 [S] → DR-33 [S]).

## E/R tablosu → gereksinim (Ek D)

Ek D'deki 45 tablonun eşlemesi şemayla aynıdır; her tablo yukarıdaki DR satırlarından birinde geçer. `residency_certificate`
(DR-27, FR-51 [S]) `fn_residency_save` ile yazılır.
v3.0 ile gelen 9 tablo (DR-31–34) Ek D'de yoktur; yukarıda ayrıca listelenmiştir (45 + 9 = 54, v3.0 bölüm 1.4 ile aynı).
