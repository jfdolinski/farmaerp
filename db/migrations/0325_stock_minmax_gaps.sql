-- Up Migration

-- Por que um produto fica sem mínimo e máximo: conta os ativos da filial, fora os travados à mão, pelo
-- primeiro motivo, na mesma ordem da conta (curva, subcategoria, dias). "ready" são os que têm tudo.
CREATE FUNCTION app.stock_minmax_gaps(p_branch_id uuid) RETURNS jsonb
LANGUAGE sql STABLE
SET search_path = ''
AS $$
  WITH covered AS (
    SELECT DISTINCT c.category_id FROM public.stock_coverage_rule c
     WHERE c.economic_group_id = app.branch_group(p_branch_id) AND c.deleted_at IS NULL
       AND (c.branch_id IS NULL OR c.branch_id = p_branch_id)
  ), judged AS (
    SELECT CASE WHEN pa.curve IS NULL THEN 'no_curve' WHEN sub.id IS NULL THEN 'no_category'
                WHEN covered.category_id IS NULL THEN 'no_days' ELSE 'ready' END AS reason
      FROM public.product p
      LEFT JOIN public.product_abc pa ON pa.product_id = p.id AND pa.branch_id = p_branch_id AND pa.deleted_at IS NULL
      LEFT JOIN public.product_category sub ON sub.id = p.category_id AND sub.level = 3 AND sub.deleted_at IS NULL
      LEFT JOIN covered ON covered.category_id = sub.id
     WHERE p.economic_group_id = app.branch_group(p_branch_id) AND p.deleted_at IS NULL AND app.kind_has_stock(p.kind)
       AND NOT EXISTS (SELECT 1 FROM public.product_branch_status st
                        WHERE st.product_id = p.id AND st.branch_id = p_branch_id AND st.deleted_at IS NULL AND st.status <> 'active')
       AND NOT EXISTS (SELECT 1 FROM public.product_stock_level l
                        WHERE l.product_id = p.id AND l.branch_id = p_branch_id AND l.deleted_at IS NULL AND l.locked)
  )
  SELECT pg_catalog.jsonb_build_object(
    'noCurve', pg_catalog.count(*) FILTER (WHERE j.reason = 'no_curve'),
    'noCategory', pg_catalog.count(*) FILTER (WHERE j.reason = 'no_category'),
    'noDays', pg_catalog.count(*) FILTER (WHERE j.reason = 'no_days'),
    'ready', pg_catalog.count(*) FILTER (WHERE j.reason = 'ready'),
    'curveRan', (app.product_abc_setting_of(p_branch_id)).a_ran_at IS NOT NULL)
    FROM judged j
$$;

-- A função da 0220 com os motivos de quem fica sem mínimo e máximo.
CREATE OR REPLACE FUNCTION app.stock_minmax_settings(p_branch_id uuid) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  setting public.stock_minmax_setting;
BEGIN
  IF p_branch_id IS NULL OR app.branch_group(p_branch_id) IS DISTINCT FROM app.current_user_group()
     OR NOT app.has_permission('products.view', p_branch_id) THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.'
      USING ERRCODE = 'FA002', DETAIL = 'Mínimo e máximo sem products.view.';
  END IF;
  setting := app.stock_minmax_setting_of(p_branch_id);
  RETURN pg_catalog.jsonb_build_object(
    'sensitivity', setting.sensitivity, 'floor', setting.floor_quantity, 'minSales', setting.min_sales,
    'autoEnabled', setting.auto_enabled, 'lastRunAt', setting.last_run_at,
    'canManage', app.has_permission('products.abc_manage', p_branch_id),
    'saved', (SELECT pg_catalog.count(*) FROM public.product_stock_level l
               WHERE l.branch_id = p_branch_id AND l.deleted_at IS NULL AND l.minimum IS NOT NULL),
    'locked', (SELECT pg_catalog.count(*) FROM public.product_stock_level l
                WHERE l.branch_id = p_branch_id AND l.deleted_at IS NULL AND l.locked),
    'gaps', app.stock_minmax_gaps(p_branch_id));
END;
$$;

REVOKE ALL ON ALL FUNCTIONS IN SCHEMA app FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.stock_minmax_settings(uuid) TO farmaerp_app;
