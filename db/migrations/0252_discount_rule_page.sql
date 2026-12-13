-- Descontos: grade da retaguarda com os dados do produto, filtros por todos os campos, paginação
-- e encerramento de vários descontos de uma vez. Nada é apagado: "excluir" na tela é encerrar
-- (exclusão lógica), e o desconto continua no histórico.

-- Texto do filtro para comparar sem acento nem caixa, com os curingas do LIKE escapados.
CREATE FUNCTION app.discount_filter_pattern(p_text text) RETURNS text
LANGUAGE sql IMMUTABLE PARALLEL SAFE
SET search_path = ''
AS $$
  SELECT CASE WHEN pg_catalog.btrim(COALESCE(p_text, '')) = '' THEN NULL
              ELSE '%' || pg_catalog.regexp_replace(pg_catalog.btrim(app.normalize_search(p_text)), '([\\%_])', '\\\1', 'g') || '%' END
$$;

-- Uma página da grade de descontos. Filtros (todos opcionais):
--   query        nome do desconto, nome do produto, código ou código de barras
--   manufacturer fabricante (do produto ou do alvo do desconto)
--   grouping     departamento, categoria ou subcategoria (do produto ou do alvo)
--   ncm          início do NCM do produto
--   kind, stacking, level
--   branch       'network' (rede inteira) ou o id da filial
--   status       'current' (em vigor e agendados, o padrão), 'active', 'scheduled', 'expired', 'ended' ou 'all'
--   startFrom/startTo, endFrom/endTo   intervalo do início e do fim da validade
--   page, pageSize
CREATE FUNCTION app.discount_rule_page(p_filter jsonb) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
SET jit = off
AS $$
DECLARE
  f jsonb := COALESCE(p_filter, '{}'::jsonb);
  v_raw text := pg_catalog.btrim(COALESCE(f ->> 'query', ''));
  v_terms text[] := app.search_patterns(f ->> 'query');
  v_manufacturer text := app.discount_filter_pattern(f ->> 'manufacturer');
  v_grouping text := app.discount_filter_pattern(f ->> 'grouping');
  v_ncm text := pg_catalog.regexp_replace(COALESCE(f ->> 'ncm', ''), '\D', '', 'g');
  v_kind text := NULLIF(f ->> 'kind', '');
  v_stacking text := NULLIF(f ->> 'stacking', '');
  v_level text := NULLIF(f ->> 'level', '');
  v_branch text := NULLIF(f ->> 'branch', '');
  v_branch_id uuid;
  v_status text := COALESCE(NULLIF(f ->> 'status', ''), 'current');
  v_start_from timestamptz;
  v_start_to timestamptz;
  v_end_from timestamptz;
  v_end_to timestamptz;
  v_size integer;
  v_page integer;
  v_result jsonb;
BEGIN
  IF v_status NOT IN ('current', 'active', 'scheduled', 'expired', 'ended', 'all') THEN
    RAISE EXCEPTION 'Alguns dados informados são inválidos.' USING ERRCODE = 'FA005', DETAIL = 'Situação do filtro de descontos inválida.';
  END IF;
  BEGIN
    IF v_branch IS NOT NULL AND v_branch <> 'network' THEN v_branch_id := v_branch::uuid; END IF;
    v_start_from := NULLIF(f ->> 'startFrom', '')::timestamptz;
    v_start_to := NULLIF(f ->> 'startTo', '')::timestamptz;
    v_end_from := NULLIF(f ->> 'endFrom', '')::timestamptz;
    v_end_to := NULLIF(f ->> 'endTo', '')::timestamptz;
    v_size := LEAST(GREATEST(COALESCE(NULLIF(f ->> 'pageSize', '')::integer, 50), 1), 200);
    v_page := LEAST(GREATEST(COALESCE(NULLIF(f ->> 'page', '')::integer, 1), 1), 100000);
  EXCEPTION WHEN invalid_text_representation OR datetime_field_overflow OR invalid_datetime_format OR numeric_value_out_of_range THEN
    RAISE EXCEPTION 'Alguns dados informados são inválidos.' USING ERRCODE = 'FA005', DETAIL = 'Filtro de descontos inválido.';
  END;

  WITH base AS (
    SELECT r.id, r.name, r.kind, r.level, r.branch_id, b.name AS branch_name, r.percent, r.buy_quantity, r.pay_quantity,
           r.min_quantity, r.payment_method, cg.name AS customer_group_name, a.name AS agreement_name, r.min_total,
           r.coupon, r.stacking, r.valid_from, r.valid_to, r.deleted_at AS ended_at, r.reason, r.promo_price,
           CASE
             WHEN r.deleted_at IS NOT NULL THEN 'ended'
             WHEN r.valid_to IS NOT NULL AND r.valid_to <= pg_catalog.now() THEN 'expired'
             WHEN r.valid_from > pg_catalog.now() THEN 'scheduled'
             ELSE 'active'
           END AS status,
           COALESCE(p.display_name, g.name, rm.name, rtree.name) AS target_name,
           p.id AS product_id, p.code AS product_code, p.display_name AS product_name,
           p.search_text || ' ' || COALESCE(cp.search_text, '') AS product_search,
           bc.code AS barcode,
           COALESCE(pm.name, p.own_manufacturer, rm.name) AS manufacturer,
           COALESCE(cp.ncm, p.own_ncm) AS ncm,
           COALESCE(ptree.department, rtree.department) AS department,
           COALESCE(ptree.category, rtree.category) AS category,
           COALESCE(ptree.subcategory, rtree.subcategory) AS subcategory
      FROM public.discount_rule r
      LEFT JOIN public.branch b ON b.id = r.branch_id
      LEFT JOIN public.customer_group cg ON cg.id = r.customer_group_id
      LEFT JOIN public.agreement a ON a.id = r.agreement_id
      LEFT JOIN public.product p ON p.id = r.product_id
      LEFT JOIN public.catalog_product cp ON cp.id = p.catalog_product_id
      LEFT JOIN public.catalog_manufacturer pm ON pm.id = cp.manufacturer_id
      LEFT JOIN public.product_barcode bc ON bc.product_id = p.id AND bc.is_primary AND bc.deleted_at IS NULL
      LEFT JOIN public.product_group g ON g.id = r.product_group_id
      LEFT JOIN public.catalog_manufacturer rm ON rm.id = r.manufacturer_id
      -- A categoria (do produto ou do alvo) pode ser de qualquer nível: sobe até o departamento.
      LEFT JOIN LATERAL (
        SELECT CASE c.level WHEN 1 THEN c.name WHEN 2 THEN up.name ELSE top.name END AS department,
               CASE c.level WHEN 2 THEN c.name WHEN 3 THEN up.name END AS category,
               CASE c.level WHEN 3 THEN c.name END AS subcategory
          FROM public.product_category c
          LEFT JOIN public.product_category up ON up.id = c.parent_id
          LEFT JOIN public.product_category top ON top.id = up.parent_id
         WHERE c.id = p.category_id
      ) AS ptree ON true
      LEFT JOIN LATERAL (
        SELECT c.name,
               CASE c.level WHEN 1 THEN c.name WHEN 2 THEN up.name ELSE top.name END AS department,
               CASE c.level WHEN 2 THEN c.name WHEN 3 THEN up.name END AS category,
               CASE c.level WHEN 3 THEN c.name END AS subcategory
          FROM public.product_category c
          LEFT JOIN public.product_category up ON up.id = c.parent_id
          LEFT JOIN public.product_category top ON top.id = up.parent_id
         WHERE c.id = r.category_id
      ) AS rtree ON true
     WHERE r.economic_group_id = app.current_user_group()
       AND (app.has_permission('rules.view', r.branch_id) OR app.has_permission('rules.manage', r.branch_id))
  ), filtered AS (
    SELECT x.* FROM base x
     WHERE (v_status = 'all' OR x.status = v_status OR (v_status = 'current' AND x.status IN ('active', 'scheduled')))
       AND (v_kind IS NULL OR x.kind = v_kind)
       AND (v_stacking IS NULL OR x.stacking = v_stacking)
       AND (v_level IS NULL OR x.level = v_level)
       AND (v_branch IS NULL OR (v_branch = 'network' AND x.branch_id IS NULL) OR x.branch_id = v_branch_id)
       AND (v_start_from IS NULL OR x.valid_from >= v_start_from)
       AND (v_start_to IS NULL OR x.valid_from <= v_start_to)
       AND (v_end_from IS NULL OR x.valid_to >= v_end_from)
       AND (v_end_to IS NULL OR x.valid_to <= v_end_to)
       AND (v_manufacturer IS NULL OR app.normalize_search(x.manufacturer) LIKE v_manufacturer)
       AND (v_grouping IS NULL
            OR app.normalize_search(pg_catalog.concat_ws(' ', x.department, x.category, x.subcategory)) LIKE v_grouping)
       AND (v_ncm = '' OR x.ncm LIKE v_ncm || '%')
       AND (v_raw = ''
            OR app.normalize_search(x.name) LIKE ALL (v_terms)
            OR x.product_search LIKE ALL (v_terms)
            OR x.product_code::text = v_raw
            OR EXISTS (SELECT 1 FROM public.product_barcode e
                        WHERE e.product_id = x.product_id AND e.code = v_raw AND e.deleted_at IS NULL))
  )
  SELECT pg_catalog.jsonb_build_object(
           'total', (SELECT pg_catalog.count(*) FROM filtered),
           'page', v_page,
           'page_size', v_size,
           'rows', COALESCE((
             SELECT pg_catalog.jsonb_agg(pg_catalog.to_jsonb(t) - 'product_search' ORDER BY t.ended_at IS NOT NULL, t.valid_from DESC, t.id DESC)
               FROM (SELECT * FROM filtered x
                      ORDER BY x.ended_at IS NOT NULL, x.valid_from DESC, x.id DESC
                      LIMIT v_size OFFSET (v_page - 1) * v_size) t), '[]'::jsonb))
    INTO v_result;
  RETURN v_result;
END;
$$;

-- Encerra vários descontos de uma vez: tudo ou nada. Devolve quantos foram encerrados.
CREATE FUNCTION app.end_discount_rules(p_ids uuid[]) RETURNS integer
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_ids uuid[];
  v_missing uuid;
  target record;
  v_count integer := 0;
BEGIN
  SELECT pg_catalog.array_agg(DISTINCT i) INTO v_ids FROM pg_catalog.unnest(p_ids) AS i WHERE i IS NOT NULL;
  IF v_ids IS NULL OR pg_catalog.cardinality(v_ids) > 200 THEN
    RAISE EXCEPTION 'Alguns dados informados são inválidos.'
      USING ERRCODE = 'FA005', DETAIL = 'Encerramento em lote: de 1 a 200 descontos.';
  END IF;
  -- Trava em ordem fixa, para dois lotes ao mesmo tempo não se esperarem em círculo.
  FOR target IN
    SELECT r.id, r.branch_id FROM public.discount_rule r
     WHERE r.id = ANY (v_ids) AND r.economic_group_id = app.current_user_group() AND r.deleted_at IS NULL
     ORDER BY r.id
     FOR UPDATE
  LOOP
    PERFORM app.require_rules_manage(target.branch_id);
    UPDATE public.discount_rule r SET deleted_at = pg_catalog.clock_timestamp() WHERE r.id = target.id;
    v_ids := pg_catalog.array_remove(v_ids, target.id);
    v_count := v_count + 1;
  END LOOP;
  IF pg_catalog.cardinality(v_ids) > 0 THEN
    v_missing := v_ids[1];
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.'
      USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('discount_rule %s.', v_missing);
  END IF;
  RETURN v_count;
END;
$$;

REVOKE ALL ON ALL FUNCTIONS IN SCHEMA app FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.discount_filter_pattern(text), app.discount_rule_page(jsonb), app.end_discount_rules(uuid[]) TO farmaerp_app;
