-- Up Migration

-- Painel: a meta de cada vendedor na tabela de vendedores da aba de vendas. O período do painel pode
-- pegar mais de um mês, então a meta é proporcional: a de cada mês × os dias do período nele ÷ os
-- dias do mês. Somada nas filiais mostradas. Quem vê: sales.view na filial (como a tabela).

CREATE FUNCTION app.dashboard_seller_goals(p_from date, p_to date, p_filters jsonb) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_group uuid := app.current_user_group();
  f jsonb := COALESCE(p_filters, '{}'::jsonb);
  f_branch uuid;
  v_branches uuid[];
BEGIN
  BEGIN
    f_branch := NULLIF(f ->> 'branch', '')::uuid;
  EXCEPTION WHEN invalid_text_representation THEN
    RAISE EXCEPTION 'Alguns dados informados são inválidos.' USING ERRCODE = 'FA005', DETAIL = 'Filtro do painel.';
  END;
  IF p_from IS NULL OR p_to IS NULL OR p_to < p_from OR p_to - p_from > 366 THEN
    RAISE EXCEPTION 'O período do painel é inválido.' USING ERRCODE = 'FA620', DETAIL = pg_catalog.format('%s a %s.', p_from, p_to);
  END IF;
  SELECT COALESCE(pg_catalog.array_agg(b) FILTER (WHERE app.has_permission('sales.view', b)), '{}')
    INTO v_branches
    FROM pg_catalog.unnest(app.allowed_branch_ids()) AS b
   WHERE f_branch IS NULL OR b = f_branch;
  RETURN COALESCE((
    SELECT pg_catalog.jsonb_object_agg(x.seller_id, pg_catalog.round(x.goal, 2))
      FROM (SELECT g.seller_id,
                   pg_catalog.sum(g.amount
                     * (LEAST(p_to, (g.month + interval '1 month - 1 day')::date) - GREATEST(p_from, g.month) + 1)
                     / ((g.month + interval '1 month - 1 day')::date - g.month + 1)) AS goal
              FROM public.sales_goal g
             WHERE g.economic_group_id = v_group AND g.deleted_at IS NULL AND g.seller_id IS NOT NULL
               AND g.branch_id = ANY (v_branches)
               AND g.month BETWEEN pg_catalog.date_trunc('month', p_from)::date AND p_to
             GROUP BY g.seller_id) x), '{}'::jsonb);
END;
$$;
REVOKE ALL ON FUNCTION app.dashboard_seller_goals(date, date, jsonb) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.dashboard_seller_goals(date, date, jsonb) TO farmaerp_app;
