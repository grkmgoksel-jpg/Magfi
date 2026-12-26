-- =====================================================================
-- 730 · Kur araması hızlandırıldı; seçilen kur değişmez (FR-16, NFR-08)
--   · Varsayılan tüzel kişilik, atama satırı başına değil arama başına bir kez okunur (bir harcamada 300 → 12 okuma).
--   · fn_fx_sources ve fn_fx_leg PL/pgSQL oldu: PostgreSQL 18'den önce SQL fonksiyonunun sorgu planı her çağrıda yeniden kurulur.
--   · 715'ten beri her işlem beyan para birimindeki kuru da arar (FR-26); uzayan işlemler eşzamanlı harcamada daha çok çakışıyordu.
-- =====================================================================
SET search_path = magfi, public;

CREATE OR REPLACE FUNCTION fn_fx_sources(p_country BIGINT, p_purpose TEXT, p_on DATE)
RETURNS TABLE (fx_provider_id BIGINT, source_rank INT, max_rate_age INTERVAL)
LANGUAGE plpgsql STABLE SET search_path = magfi, public AS $$
DECLARE v_entity BIGINT := fn_default_entity();
BEGIN
    RETURN QUERY
    SELECT DISTINCT ON (a.fx_provider_id) a.fx_provider_id, a.priority + c.tier, a.max_rate_age
      FROM (SELECT p_country AS country_id, 0 AS tier
            UNION ALL SELECT le.registration_country_id, 1000 FROM legal_entity le WHERE le.legal_entity_id = v_entity
            UNION ALL SELECT j.jurisdiction_id, 1000 FROM jurisdiction j   -- tüzel kişilik henüz yoksa
                       WHERE v_entity IS NULL AND j.level = 'COUNTRY' AND j.iso_country_code = 'TR') c
      JOIN fx_source_assignment a ON a.jurisdiction_id = c.country_id AND a.purpose = p_purpose AND a.valid_period @> p_on
      JOIN fx_provider p ON p.fx_provider_id = a.fx_provider_id
     ORDER BY a.fx_provider_id, a.priority + c.tier;
END $$;

CREATE OR REPLACE FUNCTION fn_fx_leg(p_base CHAR(3), p_quote CHAR(3), p_side TEXT, p_country BIGINT, p_purpose TEXT, p_at TIMESTAMPTZ,
                                     OUT rate_id BIGINT, OUT rate NUMERIC, OUT source_rank INT)
LANGUAGE plpgsql STABLE SET search_path = magfi, public AS $$
BEGIN
    SELECT f.fx_rate_id, f.rate, s.source_rank INTO rate_id, rate, source_rank
      FROM fn_fx_sources(p_country, p_purpose, p_at::DATE) s JOIN fx_rate f ON f.fx_provider_id = s.fx_provider_id
     WHERE f.base_currency = p_base AND f.quote_currency = p_quote AND f.rate_type IN (p_side, 'REFERENCE') AND f.review_status = 'ACCEPTED'
       AND f.valid_from <= p_at AND f.valid_from > p_at - s.max_rate_age
     ORDER BY s.source_rank, f.valid_from DESC, (f.rate_type = p_side) DESC LIMIT 1;
END $$;
