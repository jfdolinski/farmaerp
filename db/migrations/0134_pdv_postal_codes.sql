-- Up Migration

-- D1b: o caixa guarda os CEPs da cidade da loja para preencher o endereço sem internet. Ele baixa
-- aos poucos, pelo que mudou depois da última vez (a base da rede cresce com as consultas ao ViaCEP
-- e com os endereços cadastrados).

CREATE INDEX postal_code_city_updated_idx ON postal_code (city_code, updated_at, id) WHERE deleted_at IS NULL;

-- CEPs da cidade da filial do terminal alterados depois de (p_after_at, p_after_id), em ordem, até
-- p_limit. O caixa guarda o último devolvido e pede de novo dali (o horário vai como texto, com os
-- microssegundos, para a continuação não repetir nem pular).
CREATE FUNCTION app.pdv_postal_codes(p_after_at timestamptz, p_after_id uuid, p_limit integer DEFAULT 500)
RETURNS TABLE (id uuid, postal_code text, street text, district text, city text, city_code text, state text, updated_at text)
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  terminal_row public.terminal := app.require_active_terminal();
  branch_city text;
BEGIN
  -- Loja sem o código da cidade: nada (city_code = NULL não acha nenhum).
  SELECT b.city_code INTO branch_city FROM public.branch b WHERE b.id = terminal_row.branch_id;
  RETURN QUERY
    SELECT p.id, p.postal_code, p.street, p.district, p.city, p.city_code, p.state::text, p.updated_at::text
      FROM public.postal_code p
     WHERE p.city_code = branch_city AND p.deleted_at IS NULL
       AND (p_after_at IS NULL OR (p.updated_at, p.id) > (p_after_at, COALESCE(p_after_id, '00000000-0000-0000-0000-000000000000'::uuid)))
     ORDER BY p.updated_at, p.id
     LIMIT GREATEST(1, LEAST(COALESCE(p_limit, 500), 2000));
END;
$$;

REVOKE ALL ON FUNCTION app.pdv_postal_codes(timestamptz, uuid, integer) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.pdv_postal_codes(timestamptz, uuid, integer) TO farmaerp_app;
