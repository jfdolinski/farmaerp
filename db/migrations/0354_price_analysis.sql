-- Up Migration
-- Tela Análise de preço: os produtos de revenda com estoque na filial, com o preço de venda, a margem,
-- a estrutura e a curva. Os preços da concorrência são consultados depois, na hora, no Catálogo.
--   Vê quem tem products.competitor_prices na filial. O custo e a margem seguem a regra do custo no
--   cadastro do produto (purchases.view ou purchases.manage na filial): sem ela, vêm vazios.
CREATE FUNCTION app.price_analysis(p_branch_id uuid DEFAULT NULL) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_group uuid := app.current_user_group();
  v_allowed uuid[] := app.permitted_branch_ids('products.competitor_prices');
  v_branch uuid;
  v_costs boolean;
  v_branches jsonb;
  v_rows jsonb;
BEGIN
  SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('id', b.id, 'name', b.name) ORDER BY b.name, b.id),
         COALESCE(p_branch_id, (pg_catalog.array_agg(b.id ORDER BY b.name, b.id))[1])
    INTO v_branches, v_branch
    FROM public.branch b WHERE b.id = ANY (v_allowed) AND b.deleted_at IS NULL;
  IF v_group IS NULL OR v_branches IS NULL OR NOT v_branch = ANY (v_allowed) THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.'
      USING ERRCODE = 'FA002', DETAIL = 'Análise de preço sem products.competitor_prices na filial.';
  END IF;
  v_costs := v_branch = ANY (app.permitted_branch_ids('purchases.view')) OR v_branch = ANY (app.permitted_branch_ids('purchases.manage'));

  WITH stock AS MATERIALIZED (
    SELECT sb.product_id, pg_catalog.sum(sb.quantity) AS quantity
      FROM public.stock_balance sb
     WHERE sb.branch_id = v_branch AND sb.deleted_at IS NULL
     GROUP BY sb.product_id
    HAVING pg_catalog.sum(sb.quantity) > 0
  )
  SELECT COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
           'id', p.id, 'code', p.code, 'name', p.display_name, 'barcode', pb.code, 'stock', s.quantity,
           'price', v.price, 'cost', pg_catalog.round(v.cost, 4),
           'margin', CASE WHEN v.price > 0 THEN pg_catalog.round((v.price - v.cost) * 100 / v.price, 2) END,
           -- O departamento é sempre o nível de cima, qualquer que seja o nível ligado ao produto.
           'department', COALESCE(c3.name, c2.name, c1.name),
           'category', CASE WHEN c3.id IS NOT NULL THEN c2.name WHEN c2.id IS NOT NULL THEN c1.name END,
           'curve', abc.curve) ORDER BY p.display_name, p.id), '[]'::jsonb)
    INTO v_rows
    FROM stock s
    JOIN public.product p ON p.id = s.product_id AND p.deleted_at IS NULL AND p.economic_group_id = v_group AND p.kind = 'resale'
    LEFT JOIN public.product_barcode pb ON pb.product_id = p.id AND pb.is_primary AND pb.deleted_at IS NULL
    LEFT JOIN public.product_category c1 ON c1.id = p.category_id AND c1.deleted_at IS NULL
    LEFT JOIN public.product_category c2 ON c2.id = c1.parent_id
    LEFT JOIN public.product_category c3 ON c3.id = c2.parent_id
    LEFT JOIN public.product_abc abc ON abc.branch_id = v_branch AND abc.product_id = p.id AND abc.deleted_at IS NULL
    CROSS JOIN LATERAL (
      SELECT app.effective_price_at(p.id, v_branch, pg_catalog.now()) AS price,
             CASE WHEN v_costs THEN app.average_cost(p.id, v_branch) END AS cost
    ) v;

  RETURN pg_catalog.jsonb_build_object('branch_id', v_branch, 'branches', v_branches, 'can_see_cost', v_costs, 'rows', v_rows);
END;
$$;

REVOKE ALL ON ALL FUNCTIONS IN SCHEMA app FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.price_analysis(uuid) TO farmaerp_app;
