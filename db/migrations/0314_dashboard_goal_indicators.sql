-- Up Migration

-- Painel, aba Metas: os sete indicadores do cadastro de metas (0313) com o realizado, a meta, a projeção
-- e a situação, por filial e vendedor. A conta do realizado é a mesma da base das metas
-- (app.goal_suggestions): as vendas do Painel, a venda inteira para o vendedor dela e as importadas só
-- na filial. app.dashboard_goals continua como estava (os cartões do faturamento e o Suri Equipe).
--
-- Situação: 'met' (no ritmo ou já bateu), 'near' (a até 5% da meta) e 'below'. Faturamento e número de
-- vendas são somas do mês, então vale a projeção; os outros são médias e valem como estão. Em vendas com
-- um item e desconto, menor é melhor.
-- Quem vê: sales.view ou goals.manage na filial; a margem, só quem vê o custo (purchases.view).
-- p_filters: branch, seller (com vendedor, só as linhas dele).
CREATE FUNCTION app.dashboard_goal_indicators(p_month date, p_filters jsonb) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_group uuid := app.current_user_group();
  v_today date := (pg_catalog.now() AT TIME ZONE 'America/Sao_Paulo')::date;
  v_month date := pg_catalog.date_trunc('month', p_month)::date;
  v_end date;
  v_days integer;
  v_elapsed integer;
  f jsonb := COALESCE(p_filters, '{}'::jsonb);
  f_branch uuid;
  f_seller uuid;
  v_branches uuid[];
BEGIN
  BEGIN
    f_branch := NULLIF(f ->> 'branch', '')::uuid;
    f_seller := NULLIF(f ->> 'seller', '')::uuid;
  EXCEPTION WHEN invalid_text_representation THEN
    RAISE EXCEPTION 'Alguns dados informados são inválidos.' USING ERRCODE = 'FA005', DETAIL = 'Filtro do painel.';
  END;
  IF p_month IS NULL THEN
    RAISE EXCEPTION 'O período do painel é inválido.' USING ERRCODE = 'FA620', DETAIL = 'Mês das metas.';
  END IF;
  v_end := (v_month + interval '1 month' - interval '1 day')::date;
  v_days := v_end - v_month + 1;
  -- Dias já corridos do mês (o de hoje conta inteiro), como em app.dashboard_goals.
  v_elapsed := GREATEST(0, LEAST(v_days, v_today - v_month + 1));

  SELECT COALESCE(pg_catalog.array_agg(b) FILTER (WHERE app.has_permission('sales.view', b) OR app.has_permission('goals.manage', b)), '{}')
    INTO v_branches
    FROM pg_catalog.unnest(app.allowed_branch_ids()) AS b
   WHERE f_branch IS NULL OR b = f_branch;
  IF pg_catalog.cardinality(v_branches) = 0 THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.' USING ERRCODE = 'FA002', DETAIL = 'Painel: sem metas.';
  END IF;

  RETURN (
    WITH
    sold AS (
      SELECT c.branch_id, c.seller_id, GROUPING(c.seller_id) = 1 AS whole,
             pg_catalog.sum(l.total) AS revenue, pg_catalog.count(DISTINCT c.sale_id) AS sales,
             pg_catalog.count(DISTINCT c.sale_id) FILTER (WHERE l.sale_products = 1) AS single,
             pg_catalog.sum(l.quantity) AS items, pg_catalog.sum(l.gross) AS gross, pg_catalog.sum(l.discount) AS discount,
             pg_catalog.sum(l.total) FILTER (WHERE l.cost IS NOT NULL) AS costed, pg_catalog.sum(l.cost) AS cost
        FROM public.mv_dash_customer_sale c
        JOIN public.mv_dash_sale_line l ON l.sale_id = c.sale_id
       WHERE c.economic_group_id = v_group AND c.branch_id = ANY (v_branches) AND c.day BETWEEN v_month AND v_end
         AND (f_seller IS NULL OR c.seller_id = f_seller)
       GROUP BY GROUPING SETS ((c.branch_id), (c.branch_id, c.seller_id))
    ),
    goals AS (
      SELECT g.branch_id, g.seller_id, g.indicator, g.amount
        FROM app.goal_current(v_group, v_month, v_branches) g WHERE g.live
    ),
    people AS (
      SELECT b.id AS branch_id, NULL::uuid AS seller_id FROM public.branch b WHERE b.id = ANY (v_branches) AND f_seller IS NULL
      UNION
      SELECT g.branch_id, g.seller_id FROM goals g WHERE g.seller_id IS NOT NULL AND (f_seller IS NULL OR g.seller_id = f_seller)
      UNION
      -- Quem vendeu sem meta também aparece.
      SELECT s.branch_id, s.seller_id FROM sold s WHERE NOT s.whole AND s.seller_id IS NOT NULL
    ),
    cells AS (
      SELECT p.branch_id, p.seller_id, v.indicator, v.counted, v.lower_better, v.achieved, g.amount AS goal,
             CASE WHEN v.counted AND v_elapsed > 0 THEN v.achieved / v_elapsed * v_days END AS projection
        FROM people p
        LEFT JOIN sold s ON s.branch_id = p.branch_id AND s.whole = (p.seller_id IS NULL) AND s.seller_id IS NOT DISTINCT FROM p.seller_id
       CROSS JOIN LATERAL (VALUES
         ('revenue', true, false, COALESCE(s.revenue, 0)),
         ('sales', true, false, COALESCE(s.sales, 0)::numeric),
         ('avg_ticket', false, false, s.revenue / NULLIF(s.sales, 0)),
         ('items_per_sale', false, false, s.items / NULLIF(s.sales, 0)),
         ('single_item_pct', false, true, 100.0 * s.single / NULLIF(s.sales, 0)),
         ('margin_pct', false, false, 100.0 * (s.costed - s.cost) / NULLIF(s.costed, 0)),
         ('discount_pct', false, true, 100.0 * s.discount / NULLIF(s.gross, 0))
       ) AS v (indicator, counted, lower_better, achieved)
        LEFT JOIN goals g ON g.branch_id = p.branch_id AND g.seller_id IS NOT DISTINCT FROM p.seller_id AND g.indicator = v.indicator
       WHERE v.indicator <> 'margin_pct' OR app.has_permission('purchases.view', p.branch_id)
    ),
    -- O valor que se compara com a meta, já arredondado como aparece na tela.
    judged AS (
      SELECT c.*, pg_catalog.round(CASE WHEN c.counted THEN c.projection ELSE c.achieved END, CASE WHEN c.indicator = 'sales' THEN 0 ELSE 2 END) AS compared
        FROM cells c
    ),
    people_rows AS (
      SELECT j.branch_id, j.seller_id,
             pg_catalog.max(j.achieved) FILTER (WHERE j.indicator = 'revenue') AS revenue,
             pg_catalog.jsonb_object_agg(j.indicator, pg_catalog.jsonb_build_object(
               'goal', j.goal, 'achieved', pg_catalog.round(j.achieved, 2),
               'pct', CASE WHEN j.counted THEN pg_catalog.round(100 * j.achieved / j.goal, 2) END,
               'projection', pg_catalog.round(j.projection, CASE WHEN j.indicator = 'sales' THEN 0 ELSE 2 END),
               'status', CASE
                 WHEN j.goal IS NULL OR j.compared IS NULL THEN NULL
                 WHEN j.lower_better THEN CASE WHEN j.compared <= j.goal THEN 'met' WHEN j.compared <= j.goal * 1.05 THEN 'near' ELSE 'below' END
                 WHEN j.compared >= j.goal THEN 'met' WHEN j.compared >= j.goal * 0.95 THEN 'near' ELSE 'below' END)) AS indicators
        FROM judged j
       GROUP BY j.branch_id, j.seller_id
    )
    SELECT pg_catalog.jsonb_build_object(
      'month', v_month, 'days', v_days, 'elapsed', v_elapsed,
      'rows', COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                 'branch_id', r.branch_id, 'branch_name', b.name, 'seller_id', r.seller_id, 'seller_name', u.name, 'indicators', r.indicators)
                 ORDER BY b.name, b.id, (r.seller_id IS NOT NULL), r.revenue DESC, u.name, u.id), '[]'::jsonb))
      FROM people_rows r
      JOIN public.branch b ON b.id = r.branch_id
      LEFT JOIN public.user_account u ON u.id = r.seller_id
  );
END;
$$;
REVOKE ALL ON FUNCTION app.dashboard_goal_indicators(date, jsonb) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.dashboard_goal_indicators(date, jsonb) TO farmaerp_app;
