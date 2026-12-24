-- Up Migration

-- Configurações de estoque, aba Faceamento e financiamento: os produtos ativos da filial com os quatro
-- valores e o estoque. Filtros (todos opcionais): {q, category (departamento, categoria ou subcategoria),
-- filled (só os que têm faceamento ou financiamento)}. Até 500 linhas (o que cabe numa gravação), por nome; "total" conta todas.
CREATE FUNCTION app.stock_shelf_products(p_branch_id uuid, p_filters jsonb) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  group_id uuid := app.branch_group(p_branch_id);
  v_raw text := NULLIF(pg_catalog.btrim(p_filters ->> 'q'), '');
  v_category uuid := (p_filters ->> 'category')::uuid;
  v_filled boolean := COALESCE((p_filters ->> 'filled')::boolean, false);
  v_categories uuid[];
  result jsonb;
BEGIN
  IF group_id IS DISTINCT FROM app.current_user_group() OR NOT app.has_permission('products.view', p_branch_id) THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.'
      USING ERRCODE = 'FA002', DETAIL = 'Faceamento e financiamento sem products.view.';
  END IF;
  -- O produto fica sempre na subcategoria: o departamento e a categoria valem pelos descendentes.
  IF v_category IS NOT NULL THEN
    v_categories := ARRAY(
      SELECT c.id FROM public.product_category c
        LEFT JOIN public.product_category up ON up.id = c.parent_id
       WHERE c.economic_group_id = group_id AND v_category IN (c.id, c.parent_id, up.parent_id));
  END IF;
  WITH found AS MATERIALIZED (
    SELECT p.id, p.code, p.display_name AS name, p.category_id, COALESCE(l.minimum, 0) AS minimum, COALESCE(l.maximum, 0) AS maximum,
           COALESCE(l.financing, 0) AS financing, COALESCE(l.facing, 0) AS facing, COALESCE(l.locked, false) AS locked
      FROM public.product p
      LEFT JOIN public.product_stock_level l ON l.product_id = p.id AND l.branch_id = p_branch_id AND l.deleted_at IS NULL
     WHERE p.economic_group_id = group_id AND p.deleted_at IS NULL AND app.kind_has_stock(p.kind)
       AND (v_categories IS NULL OR p.category_id = ANY (v_categories))
       AND (NOT v_filled OR l.financing > 0 OR l.facing > 0)
       AND (v_raw IS NULL OR p.search_text LIKE '%' || app.normalize_search(v_raw) || '%' OR p.code::text = v_raw
            OR EXISTS (SELECT 1 FROM public.product_barcode pb
                        WHERE pb.product_id = p.id AND pb.deleted_at IS NULL AND pb.code = app.normalize_barcode(v_raw)))
       AND NOT EXISTS (SELECT 1 FROM public.product_branch_status st
                        WHERE st.product_id = p.id AND st.branch_id = p_branch_id AND st.deleted_at IS NULL AND st.status <> 'active')
  ), page AS (
    SELECT * FROM found f ORDER BY f.name, f.id LIMIT 500
  )
  SELECT pg_catalog.jsonb_build_object(
    'total', (SELECT pg_catalog.count(*) FROM found),
    'canManage', app.has_permission('products.abc_manage', p_branch_id),
    'products', COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
               'id', g.id, 'code', g.code, 'name', g.name, 'department', dep.name, 'category', cat.name, 'subcategory', sub.name,
               'curve', pa.curve, 'minimum', g.minimum, 'maximum', g.maximum, 'locked', g.locked,
               'financing', g.financing, 'facing', g.facing,
               'stock', (SELECT COALESCE(pg_catalog.sum(sb.quantity), 0) FROM public.stock_balance sb
                          WHERE sb.branch_id = p_branch_id AND sb.product_id = g.id AND sb.deleted_at IS NULL)) ORDER BY g.name, g.id)
        FROM page g
        LEFT JOIN public.product_category sub ON sub.id = g.category_id
        LEFT JOIN public.product_category cat ON cat.id = sub.parent_id
        LEFT JOIN public.product_category dep ON dep.id = cat.parent_id
        LEFT JOIN public.product_abc pa ON pa.branch_id = p_branch_id AND pa.product_id = g.id AND pa.deleted_at IS NULL
    ), '[]'::jsonb)
  ) INTO result;
  RETURN result;
END;
$$;

REVOKE ALL ON ALL FUNCTIONS IN SCHEMA app FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.stock_shelf_products(uuid, jsonb) TO farmaerp_app;
