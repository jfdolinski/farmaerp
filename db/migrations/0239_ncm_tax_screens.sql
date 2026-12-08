-- Up Migration

-- Tributação pelo NCM, parte da retaguarda (pedido de 08/12): a tela Fiscal > NCM e NBS mostra as
-- tabelas baixadas do Catálogo (regras por estado, alíquotas por município e os produtos de cada
-- código), e a aba Tributação do produto deixa informar a origem, o NCM e a NBS próprios.

-- Quem vê ou configura o fiscal (em alguma filial) consulta as tabelas fiscais.
CREATE FUNCTION app.require_fiscal_tables_view() RETURNS void
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF NOT (app.has_permission_anywhere('fiscal.view') OR app.has_permission_anywhere('fiscal.manage')) THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.' USING ERRCODE = 'FA002', DETAIL = 'Tabelas fiscais.';
  END IF;
END;
$$;

-- NCM e NBS de cada produto do grupo: o do Catálogo vale por cima do próprio.
CREATE FUNCTION app.group_product_codes(p_group_id uuid)
RETURNS TABLE (product_id uuid, product_code bigint, product_name text, linked boolean, ncm text, nbs text)
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT p.id, p.code, p.display_name, p.catalog_product_id IS NOT NULL,
         COALESCE(cp.ncm, p.own_ncm), COALESCE(NULLIF(cp.external_details ->> 'nbs', ''), p.own_nbs)
    FROM public.product p
    LEFT JOIN public.catalog_product cp ON cp.id = p.catalog_product_id
   WHERE p.economic_group_id = p_group_id AND p.deleted_at IS NULL
$$;

-- Busca na tabela de NCM: pelo começo do código ou por parte da descrição; "usados" mostra só os
-- NCMs de algum produto do grupo.
CREATE FUNCTION app.fiscal_ncm_search(p_query text, p_used boolean DEFAULT false, p_limit integer DEFAULT 100)
RETURNS TABLE (code text, description text, active boolean, states bigint, incomplete bigint, products bigint)
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_query text := pg_catalog.lower(pg_catalog.btrim(COALESCE(p_query, '')));
  v_digits text := pg_catalog.regexp_replace(COALESCE(p_query, ''), '[^0-9]', '', 'g');
  v_group uuid := app.current_user_group();
BEGIN
  PERFORM app.require_fiscal_tables_view();
  RETURN QUERY
    WITH used AS (
      SELECT g.ncm, pg_catalog.count(*) AS total
        FROM app.group_product_codes(v_group) g
       WHERE g.ncm IS NOT NULL
       GROUP BY g.ncm
    )
    SELECT n.code, n.description, n.active,
           (SELECT pg_catalog.count(*) FROM public.fiscal_ncm_rule r
             WHERE r.ncm_id = n.id AND r.deleted_at IS NULL AND r.status = 'ok'),
           (SELECT pg_catalog.count(*) FROM public.fiscal_ncm_rule r
             WHERE r.ncm_id = n.id AND r.deleted_at IS NULL AND r.status = 'incomplete'),
           COALESCE(u.total, 0)
      FROM public.fiscal_ncm n
      LEFT JOIN used u ON u.ncm = n.code
     WHERE n.deleted_at IS NULL
       AND (v_query = ''
            OR (v_digits <> '' AND v_digits = pg_catalog.regexp_replace(v_query, '[^0-9]', '', 'g') AND n.code LIKE v_digits || '%')
            OR pg_catalog.strpos(pg_catalog.lower(n.description), v_query) > 0)
       AND (NOT COALESCE(p_used, false) OR u.total IS NOT NULL)
     ORDER BY n.code
     LIMIT LEAST(GREATEST(COALESCE(p_limit, 100), 1), 500);
END;
$$;

-- Um NCM: descrição, a regra de cada estado e os produtos do grupo que usam o código.
CREATE FUNCTION app.fiscal_ncm_detail(p_code text) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  n public.fiscal_ncm;
  v_group uuid := app.current_user_group();
BEGIN
  PERFORM app.require_fiscal_tables_view();
  SELECT * INTO n FROM public.fiscal_ncm x WHERE x.code = p_code AND x.deleted_at IS NULL;
  IF n.id IS NULL THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.' USING ERRCODE = 'FA006', DETAIL = 'NCM.';
  END IF;
  RETURN pg_catalog.jsonb_build_object(
    'code', n.code, 'description', n.description, 'notes', n.notes, 'active', n.active, 'updated_at', n.updated_at,
    'rules', COALESCE((
      SELECT pg_catalog.jsonb_agg(
               (pg_catalog.to_jsonb(r) - ARRAY['id', 'ncm_id', 'source_hash', 'source_values', 'created_at', 'deleted_at',
                                                'version', 'updated_by', 'trace_id'])
               || pg_catalog.jsonb_build_object(
                    'ipi_cst', r.source_values ->> 'cst_ipi', 'ipi_rate', r.source_values ->> 'ipi_rate',
                    'notes', r.source_values ->> 'notes')
               ORDER BY r.state)
        FROM public.fiscal_ncm_rule r WHERE r.ncm_id = n.id AND r.deleted_at IS NULL), '[]'::jsonb),
    -- Estados das filiais do grupo, para a tela destacar as regras que valem nas lojas.
    'branch_states', COALESCE((
      SELECT pg_catalog.jsonb_agg(DISTINCT b.state::text)
        FROM public.branch b JOIN public.company c ON c.id = b.company_id
       WHERE c.economic_group_id = v_group AND b.deleted_at IS NULL AND b.state IS NOT NULL), '[]'::jsonb),
    'products_total', (SELECT pg_catalog.count(*) FROM app.group_product_codes(v_group) g WHERE g.ncm = n.code),
    'products', COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('id', g.product_id, 'code', g.product_code,
               'name', g.product_name, 'linked', g.linked) ORDER BY g.product_name, g.product_id)
        FROM (SELECT * FROM app.group_product_codes(v_group) g WHERE g.ncm = n.code
               ORDER BY g.product_name, g.product_id LIMIT 200) g), '[]'::jsonb)
  );
END;
$$;

-- Busca na tabela de NBS, como a do NCM.
CREATE FUNCTION app.fiscal_nbs_search(p_query text, p_used boolean DEFAULT false, p_limit integer DEFAULT 100)
RETURNS TABLE (code text, description text, active boolean, lc116_item text, iss_rate text, municipalities integer, products bigint)
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_query text := pg_catalog.lower(pg_catalog.btrim(COALESCE(p_query, '')));
  v_digits text := pg_catalog.regexp_replace(COALESCE(p_query, ''), '[^0-9]', '', 'g');
  v_group uuid := app.current_user_group();
BEGIN
  PERFORM app.require_fiscal_tables_view();
  RETURN QUERY
    WITH used AS (
      SELECT g.nbs, pg_catalog.count(*) AS total
        FROM app.group_product_codes(v_group) g
       WHERE g.nbs IS NOT NULL
       GROUP BY g.nbs
    )
    SELECT n.code, n.description, n.active, n.source_values ->> 'item_lc116', n.source_values ->> 'iss_rate',
           pg_catalog.jsonb_array_length(n.municipalities), COALESCE(u.total, 0)
      FROM public.fiscal_nbs n
      LEFT JOIN used u ON u.nbs = n.code
     WHERE n.deleted_at IS NULL
       AND (v_query = ''
            OR (v_digits <> '' AND v_digits = pg_catalog.regexp_replace(v_query, '[^0-9]', '', 'g') AND n.code LIKE v_digits || '%')
            OR pg_catalog.strpos(pg_catalog.lower(n.description), v_query) > 0)
       AND (NOT COALESCE(p_used, false) OR u.total IS NOT NULL)
     ORDER BY n.code
     LIMIT LEAST(GREATEST(COALESCE(p_limit, 100), 1), 500);
END;
$$;

-- Uma NBS: os valores do Catálogo, as alíquotas por município e os produtos do grupo.
CREATE FUNCTION app.fiscal_nbs_detail(p_code text) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  n public.fiscal_nbs;
  v_group uuid := app.current_user_group();
BEGIN
  PERFORM app.require_fiscal_tables_view();
  SELECT * INTO n FROM public.fiscal_nbs x WHERE x.code = p_code AND x.deleted_at IS NULL;
  IF n.id IS NULL THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.' USING ERRCODE = 'FA006', DETAIL = 'NBS.';
  END IF;
  RETURN pg_catalog.jsonb_build_object(
    'code', n.code, 'description', n.description, 'notes', n.notes, 'active', n.active, 'updated_at', n.updated_at,
    'values', n.source_values - ARRAY['code', 'description', 'notes', 'municipalities', 'updated_at'],
    'municipalities', n.municipalities,
    'products_total', (SELECT pg_catalog.count(*) FROM app.group_product_codes(v_group) g WHERE g.nbs = n.code),
    'products', COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('id', g.product_id, 'code', g.product_code,
               'name', g.product_name, 'linked', g.linked) ORDER BY g.product_name, g.product_id)
        FROM (SELECT * FROM app.group_product_codes(v_group) g WHERE g.nbs = n.code
               ORDER BY g.product_name, g.product_id LIMIT 200) g), '[]'::jsonb)
  );
END;
$$;

-- Origem, NCM e NBS do cadastro. Só muda o que veio no pedido; vazio limpa. O NCM e a NBS próprios
-- só valem quando o Catálogo não informa o dele; a origem digitada vale por cima da do Catálogo.
CREATE FUNCTION app.set_product_tax_info(p_product_id uuid, p_data jsonb) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  group_id uuid := app.require_products_manage();
  v_origin text := NULLIF(pg_catalog.btrim(COALESCE(p_data ->> 'taxOrigin', '')), '');
  v_ncm text := NULLIF(pg_catalog.regexp_replace(COALESCE(p_data ->> 'ownNcm', ''), '[. ]', '', 'g'), '');
  v_nbs text := NULLIF(pg_catalog.regexp_replace(COALESCE(p_data ->> 'ownNbs', ''), '[. ]', '', 'g'), '');
BEGIN
  IF v_origin !~ '^[0-8]$' THEN
    RAISE EXCEPTION 'A origem ou a NBS do produto é inválida.' USING ERRCODE = 'FA294', DETAIL = 'Origem.';
  END IF;
  -- A restrição da tabela fala da importação das notas; aqui o aviso é do cadastro.
  IF v_ncm !~ '^[0-9]{8}$' THEN
    RAISE EXCEPTION 'O NCM do produto é inválido.' USING ERRCODE = 'FA295', DETAIL = 'NCM.';
  END IF;
  UPDATE public.product p
     SET tax_origin = CASE WHEN p_data ? 'taxOrigin' THEN v_origin::smallint ELSE p.tax_origin END,
         own_ncm = CASE WHEN p_data ? 'ownNcm' THEN v_ncm ELSE p.own_ncm END,
         own_nbs = CASE WHEN p_data ? 'ownNbs' THEN v_nbs ELSE p.own_nbs END
   WHERE p.id = p_product_id AND p.economic_group_id = group_id AND p.deleted_at IS NULL;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.'
      USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('product %s.', p_product_id);
  END IF;
END;
$$;

REVOKE ALL ON FUNCTION app.require_fiscal_tables_view(), app.group_product_codes(uuid),
  app.fiscal_ncm_search(text, boolean, integer), app.fiscal_ncm_detail(text),
  app.fiscal_nbs_search(text, boolean, integer), app.fiscal_nbs_detail(text),
  app.set_product_tax_info(uuid, jsonb) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.fiscal_ncm_search(text, boolean, integer), app.fiscal_ncm_detail(text),
  app.fiscal_nbs_search(text, boolean, integer), app.fiscal_nbs_detail(text),
  app.set_product_tax_info(uuid, jsonb) TO farmaerp_app;

