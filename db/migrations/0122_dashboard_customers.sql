-- Up Migration

-- Painel, parte 5: clientes. Uma view materializada por venda que vale (não cancelada), com o
-- cliente, o vendedor e o total, atualizada com as outras a cada 15 minutos.
--   Identificadas: vendas com cliente ÷ vendas. Ativos: clientes com compra no período. Novos: a
--   primeira compra na rede foi no período. Recorrentes: ativos que já tinham comprado antes do
--   período. Sumidos: compraram nos 90 dias antes do período e não voltaram nele.
--   Curva ABC: os ativos por curva da filial (a curva calculada para cada filial) e o faturamento.
-- Quem vê: sales.view e customers.view na filial. Filtros: filial e vendedor.

CREATE MATERIALIZED VIEW mv_dash_customer_sale AS
  SELECT s.id AS sale_id, s.economic_group_id, s.branch_id, s.customer_id,
         COALESCE(s.seller_id, s.sold_by) AS seller_id,
         (s.sold_at AT TIME ZONE 'America/Sao_Paulo')::date AS day,
         s.total
    FROM sale s
   WHERE s.deleted_at IS NULL AND s.canceled_at IS NULL
WITH DATA;
CREATE UNIQUE INDEX mv_dash_customer_sale_key ON mv_dash_customer_sale (sale_id);
CREATE INDEX mv_dash_customer_sale_day_idx ON mv_dash_customer_sale (economic_group_id, day);
CREATE INDEX mv_dash_customer_sale_customer_idx ON mv_dash_customer_sale (customer_id, day) WHERE customer_id IS NOT NULL;
REVOKE ALL ON mv_dash_customer_sale FROM PUBLIC;

CREATE OR REPLACE FUNCTION app.refresh_dashboard() RETURNS timestamptz
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_start timestamptz := pg_catalog.clock_timestamp();
  v_today date := (pg_catalog.now() AT TIME ZONE 'America/Sao_Paulo')::date;
  v_at timestamptz;
BEGIN
  PERFORM app.require_dashboard_worker();
  REFRESH MATERIALIZED VIEW CONCURRENTLY public.mv_dash_sale_line;
  REFRESH MATERIALIZED VIEW CONCURRENTLY public.mv_dash_payment;
  REFRESH MATERIALIZED VIEW CONCURRENTLY public.mv_dash_purchase_line;
  REFRESH MATERIALIZED VIEW CONCURRENTLY public.mv_dash_return_line;
  REFRESH MATERIALIZED VIEW CONCURRENTLY public.mv_dash_stock;
  REFRESH MATERIALIZED VIEW CONCURRENTLY public.mv_dash_batch;
  REFRESH MATERIALIZED VIEW CONCURRENTLY public.mv_dash_customer_sale;
  INSERT INTO public.dashboard_stock_day (
    economic_group_id, branch_id, day, category_id, manufacturer_key, cost_value, price_value, products_with_stock,
    rupture, stopped, stopped_value)
  SELECT s.economic_group_id, s.branch_id, v_today, s.category_id, s.manufacturer_key,
         COALESCE(sum(s.cost_value), 0), COALESCE(sum(s.price_value), 0),
         count(*) FILTER (WHERE s.quantity > 0),
         count(*) FILTER (WHERE s.quantity <= 0 AND s.sold_30d > 0),
         count(*) FILTER (WHERE s.quantity > 0 AND (s.last_sale_day IS NULL OR s.last_sale_day <= v_today - 90)),
         COALESCE(sum(s.cost_value) FILTER (WHERE s.quantity > 0 AND (s.last_sale_day IS NULL OR s.last_sale_day <= v_today - 90)), 0)
    FROM public.mv_dash_stock s
   GROUP BY s.economic_group_id, s.branch_id, s.category_id, s.manufacturer_key
  ON CONFLICT (day, branch_id, (COALESCE(category_id, '00000000-0000-0000-0000-000000000000'::uuid)), (COALESCE(manufacturer_key, '')))
    WHERE deleted_at IS NULL
  DO UPDATE SET cost_value = EXCLUDED.cost_value, price_value = EXCLUDED.price_value,
                products_with_stock = EXCLUDED.products_with_stock, rupture = EXCLUDED.rupture,
                stopped = EXCLUDED.stopped, stopped_value = EXCLUDED.stopped_value;
  INSERT INTO public.dashboard_refresh (refreshed_at, duration_ms)
  VALUES (v_start, GREATEST(0, (EXTRACT(EPOCH FROM pg_catalog.clock_timestamp() - v_start) * 1000)::integer))
  RETURNING refreshed_at INTO v_at;
  RETURN v_at;
END;
$$;


CREATE FUNCTION app.dashboard_customers(p_from date, p_to date, p_filters jsonb) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_group uuid := app.current_user_group();
  v_days integer;
  v_prev_from date;
  v_prev_to date;
  f jsonb := COALESCE(p_filters, '{}'::jsonb);
  f_branch uuid;
  f_seller uuid;
  v_branches uuid[];
  v_result jsonb;
BEGIN
  BEGIN
    f_branch := NULLIF(f ->> 'branch', '')::uuid;
    f_seller := NULLIF(f ->> 'seller', '')::uuid;
  EXCEPTION WHEN invalid_text_representation THEN
    RAISE EXCEPTION 'Alguns dados informados são inválidos.' USING ERRCODE = 'FA005', DETAIL = 'Filtro do painel.';
  END;
  IF p_from IS NULL OR p_to IS NULL OR p_to < p_from OR p_to - p_from > 366 THEN
    RAISE EXCEPTION 'O período do painel é inválido.' USING ERRCODE = 'FA620', DETAIL = pg_catalog.format('%s a %s.', p_from, p_to);
  END IF;
  v_days := p_to - p_from + 1;
  v_prev_to := p_from - 1;
  v_prev_from := p_from - v_days;

  SELECT COALESCE(pg_catalog.array_agg(b) FILTER (WHERE app.has_permission('sales.view', b) AND app.has_permission('customers.view', b)), '{}')
    INTO v_branches
    FROM pg_catalog.unnest(app.allowed_branch_ids()) AS b
   WHERE f_branch IS NULL OR b = f_branch;
  IF pg_catalog.cardinality(v_branches) = 0 THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.' USING ERRCODE = 'FA002', DETAIL = 'Painel: sem clientes.';
  END IF;

  WITH
  -- Vendas das filiais e do vendedor, desde 90 dias antes do período anterior (para os sumidos).
  sl AS (
    SELECT x.* FROM public.mv_dash_customer_sale x
     WHERE x.economic_group_id = v_group AND x.branch_id = ANY (v_branches)
       AND x.day BETWEEN LEAST(v_prev_from, p_from - 90) AND p_to
       AND (f_seller IS NULL OR x.seller_id = f_seller)
  ),
  -- Primeira compra de cada cliente na rede (em qualquer filial, com qualquer vendedor).
  first_buy AS (
    SELECT x.customer_id, pg_catalog.min(x.day) AS first_day FROM public.mv_dash_customer_sale x
     WHERE x.economic_group_id = v_group AND x.customer_id IS NOT NULL
       AND x.customer_id IN (SELECT DISTINCT sl.customer_id FROM sl WHERE sl.customer_id IS NOT NULL)
     GROUP BY x.customer_id
  ),
  per AS (
    SELECT 'cur' AS p, p_from AS d_from, p_to AS d_to
    UNION ALL SELECT 'prev', v_prev_from, v_prev_to
  ),
  stats AS (
    SELECT per.p,
           pg_catalog.count(sl.sale_id) AS sales,
           pg_catalog.count(sl.sale_id) FILTER (WHERE sl.customer_id IS NOT NULL) AS identified,
           COALESCE(pg_catalog.sum(sl.total) FILTER (WHERE sl.customer_id IS NOT NULL), 0) AS identified_revenue,
           COALESCE(pg_catalog.sum(sl.total) FILTER (WHERE sl.customer_id IS NULL), 0) AS anonymous_revenue,
           pg_catalog.count(DISTINCT sl.customer_id) AS active,
           pg_catalog.count(DISTINCT sl.customer_id) FILTER (WHERE fb.first_day >= per.d_from) AS new_customers,
           pg_catalog.count(DISTINCT sl.customer_id) FILTER (WHERE fb.first_day < per.d_from) AS returning
      FROM per
      LEFT JOIN sl ON sl.day BETWEEN per.d_from AND per.d_to
      LEFT JOIN first_buy fb ON fb.customer_id = sl.customer_id
     GROUP BY per.p
  ),
  -- Sumidos: compraram nos 90 dias antes do início do período e não compraram nele.
  lost AS (
    SELECT per.p, b.customer_id, pg_catalog.sum(b.total) AS before_revenue, pg_catalog.count(*) AS before_sales,
           pg_catalog.max(b.day) AS last_day
      FROM per
      JOIN sl b ON b.customer_id IS NOT NULL AND b.day BETWEEN per.d_from - 90 AND per.d_from - 1
     WHERE NOT EXISTS (SELECT 1 FROM sl a WHERE a.customer_id = b.customer_id AND a.day BETWEEN per.d_from AND per.d_to)
     GROUP BY per.p, b.customer_id
  ),
  cur_customers AS (
    SELECT sl.customer_id, sl.branch_id, pg_catalog.count(*) AS sales, pg_catalog.sum(sl.total) AS revenue, pg_catalog.max(sl.day) AS last_day
      FROM sl WHERE sl.customer_id IS NOT NULL AND sl.day BETWEEN p_from AND p_to
     GROUP BY sl.customer_id, sl.branch_id
  ),
  -- Curva ABC de cada cliente ativo na filial da compra (sem curva: fora da conta).
  curves AS (
    SELECT a.curve, pg_catalog.count(DISTINCT c.customer_id) AS customers, pg_catalog.sum(c.revenue) AS revenue
      FROM cur_customers c
      JOIN public.customer_abc a ON a.customer_id = c.customer_id AND a.branch_id = c.branch_id AND a.deleted_at IS NULL
     GROUP BY a.curve
  )
  SELECT pg_catalog.jsonb_build_object(
    'period', pg_catalog.jsonb_build_object('from', p_from, 'to', p_to),
    'previous', pg_catalog.jsonb_build_object('from', v_prev_from, 'to', v_prev_to),
    'refreshed_at', (SELECT pg_catalog.max(r.refreshed_at) FROM public.dashboard_refresh r WHERE r.deleted_at IS NULL),
    'cards', (
      SELECT pg_catalog.jsonb_build_object(
        'identified_pct', pg_catalog.jsonb_build_object(
          'current', CASE WHEN c.sales > 0 THEN pg_catalog.round(100.0 * c.identified / c.sales, 2) END,
          'previous', CASE WHEN p.sales > 0 THEN pg_catalog.round(100.0 * p.identified / p.sales, 2) END),
        'active', pg_catalog.jsonb_build_object('current', c.active, 'previous', p.active),
        'new', pg_catalog.jsonb_build_object('current', c.new_customers, 'previous', p.new_customers),
        'returning', pg_catalog.jsonb_build_object('current', c.returning, 'previous', p.returning),
        'lost', pg_catalog.jsonb_build_object(
          'current', (SELECT pg_catalog.count(*) FROM lost WHERE lost.p = 'cur'),
          'previous', (SELECT pg_catalog.count(*) FROM lost WHERE lost.p = 'prev')),
        'identified_ticket', pg_catalog.jsonb_build_object(
          'current', CASE WHEN c.identified > 0 THEN pg_catalog.round(c.identified_revenue / c.identified, 2) END,
          'previous', CASE WHEN p.identified > 0 THEN pg_catalog.round(p.identified_revenue / p.identified, 2) END),
        'anonymous_ticket', pg_catalog.jsonb_build_object(
          'current', CASE WHEN c.sales > c.identified THEN pg_catalog.round(c.anonymous_revenue / (c.sales - c.identified), 2) END,
          'previous', CASE WHEN p.sales > p.identified THEN pg_catalog.round(p.anonymous_revenue / (p.sales - p.identified), 2) END),
        'purchases_per_customer', pg_catalog.jsonb_build_object(
          'current', CASE WHEN c.active > 0 THEN pg_catalog.round(c.identified::numeric / c.active, 2) END,
          'previous', CASE WHEN p.active > 0 THEN pg_catalog.round(p.identified::numeric / p.active, 2) END))
        FROM stats c, stats p WHERE c.p = 'cur' AND p.p = 'prev'),
    'curves', COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('curve', x.curve, 'customers', x.customers, 'revenue', x.revenue) ORDER BY x.curve)
        FROM curves x), '[]'::jsonb),
    'tables', pg_catalog.jsonb_build_object(
      -- Maiores clientes do período, com o anterior para comparar.
      'top', COALESCE((
        SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                 'customer_id', t.customer_id, 'name', cu.name, 'code', cu.code, 'document', app.mask_document(cu.document),
                 'sales', t.sales, 'revenue', t.revenue, 'avg_ticket', pg_catalog.round(t.revenue / t.sales, 2), 'last_day', t.last_day,
                 'previous', (SELECT COALESCE(pg_catalog.sum(sl.total), 0) FROM sl WHERE sl.customer_id = t.customer_id AND sl.day BETWEEN v_prev_from AND v_prev_to))
                 ORDER BY t.revenue DESC, cu.name)
          FROM (SELECT c.customer_id, pg_catalog.sum(c.sales) AS sales, pg_catalog.sum(c.revenue) AS revenue, pg_catalog.max(c.last_day) AS last_day
                  FROM cur_customers c GROUP BY c.customer_id
                 ORDER BY pg_catalog.sum(c.revenue) DESC LIMIT 20) t
          JOIN public.customer cu ON cu.id = t.customer_id), '[]'::jsonb),
      -- Sumidos que mais compravam antes, com o que mais levavam.
      'lost', COALESCE((
        SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                 'customer_id', l.customer_id, 'name', cu.name, 'code', cu.code, 'document', app.mask_document(cu.document),
                 'phone', cu.phone, 'before_revenue', l.before_revenue, 'before_sales', l.before_sales, 'last_day', l.last_day,
                 'days', p_to - l.last_day)
                 ORDER BY l.before_revenue DESC, cu.name)
          FROM (SELECT * FROM lost WHERE lost.p = 'cur' ORDER BY lost.before_revenue DESC LIMIT 20) l
          JOIN public.customer cu ON cu.id = l.customer_id), '[]'::jsonb)
    )
  ) INTO v_result;
  RETURN v_result;
END;
$$;
REVOKE ALL ON FUNCTION app.dashboard_customers(date, date, jsonb) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.dashboard_customers(date, date, jsonb) TO farmaerp_app;
