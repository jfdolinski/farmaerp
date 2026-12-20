-- Up Migration

-- Painel: comparações, entrega 2.
--
--   * Melhor com melhor: app.dashboard devolve `extremes`, com o melhor dia, o pior e o dia típico
--     (mediana) do período e da comparação, entre os dias com venda.
--   * Ritmo do dia: app.dashboard_pace devolve a curva acumulada de hoje, hora a hora, sobre a faixa
--     dos últimos dias iguais (o mesmo dia da semana nas últimas 8 semanas, só os dias com venda), e
--     quanto hoje está à frente ou atrás do normal para a hora.
--   * Projeção de fechamento: o dia (o que já vendeu mais o que costuma faltar, ajustado pelo ritmo de
--     hoje) e o mês (o que já vendeu, o resto de hoje e, para cada dia que falta, o dia típico daquele
--     dia da semana), com a faixa provável e a meta do mês.
-- "Agora" é a hora da última atualização dos dados do painel, como no corte "até a mesma hora".

-- Melhor, pior e típico de uma lista de dias [{day, revenue, partial}]; só os dias com venda.
CREATE FUNCTION app.dashboard_extremes(p_days jsonb) RETURNS jsonb
LANGUAGE sql IMMUTABLE
SET search_path = ''
AS $$
  WITH d AS (
    SELECT (x ->> 'day')::date AS day, (x ->> 'revenue')::numeric AS revenue, COALESCE((x ->> 'partial')::boolean, false) AS partial
      FROM pg_catalog.jsonb_array_elements(COALESCE(p_days, '[]'::jsonb)) AS x
     WHERE (x ->> 'revenue')::numeric > 0
  )
  SELECT pg_catalog.jsonb_build_object(
    'days', (SELECT pg_catalog.count(*) FROM d),
    'best', (SELECT pg_catalog.jsonb_build_object('day', d.day, 'revenue', d.revenue) FROM d ORDER BY d.revenue DESC, d.day LIMIT 1),
    'worst', (SELECT pg_catalog.jsonb_build_object('day', d.day, 'revenue', d.revenue) FROM d WHERE NOT d.partial ORDER BY d.revenue, d.day LIMIT 1),
    'typical', (SELECT pg_catalog.round((pg_catalog.percentile_cont(0.5) WITHIN GROUP (ORDER BY d.revenue))::numeric, 2) FROM d WHERE NOT d.partial))
$$;

CREATE OR REPLACE FUNCTION app.dashboard(p_from date, p_to date, p_filters jsonb) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_group uuid := app.current_user_group();
  v_days integer;
  v_prev_from date;
  v_prev_to date;
  f jsonb := COALESCE(p_filters, '{}'::jsonb);
  -- Origem: 'system' (feito no sistema) ou 'import' (nota importada); vazio: todas.
  f_origin text := NULLIF(f ->> 'origin', '');
  f_branch uuid;
  f_seller uuid;
  f_category uuid;
  f_manufacturer text := NULLIF(f ->> 'manufacturer', '');
  f_product uuid;
  f_supplier uuid;
  f_method text := NULLIF(f ->> 'method', '');
  f_single boolean;
  v_sales uuid[];
  v_purchases uuid[];
  v_can_cost boolean;
  v_result jsonb;
  -- Comparação: com o quê (f_compare), o modo que valeu (v_mode), o dia de comparação de cada dia do
  -- período (v_prev, na ordem) e o corte "até a mesma hora" (v_cut no dia v_cut_day).
  f_compare text := COALESCE(NULLIF(f ->> 'compare', ''), 'previous');
  f_cut boolean;
  v_mode text;
  v_prev date[];
  v_today date := (pg_catalog.now() AT TIME ZONE 'America/Sao_Paulo')::date;
  v_refreshed timestamp;
  v_cut time;
  v_cut_day date;
BEGIN
  BEGIN
    f_branch := NULLIF(f ->> 'branch', '')::uuid;
    f_seller := NULLIF(f ->> 'seller', '')::uuid;
    f_category := NULLIF(f ->> 'category', '')::uuid;
    f_product := NULLIF(f ->> 'product', '')::uuid;
    f_supplier := NULLIF(f ->> 'supplier', '')::uuid;
    f_single := COALESCE(NULLIF(f ->> 'single', '')::boolean, false);
    f_cut := COALESCE(NULLIF(f ->> 'cut', '')::boolean, false);
  EXCEPTION WHEN invalid_text_representation THEN
    RAISE EXCEPTION 'Alguns dados informados são inválidos.' USING ERRCODE = 'FA005', DETAIL = 'Filtro do painel.';
  END;
  IF f_origin IS NOT NULL AND f_origin NOT IN ('system', 'import') THEN
    RAISE EXCEPTION 'Alguns dados informados são inválidos.' USING ERRCODE = 'FA005', DETAIL = 'Origem do painel.';
  END IF;
  IF p_from IS NULL OR p_to IS NULL OR p_to < p_from OR p_to - p_from > 366 THEN
    RAISE EXCEPTION 'O período do painel é inválido.' USING ERRCODE = 'FA620', DETAIL = pg_catalog.format('%s a %s.', p_from, p_to);
  END IF;
  IF f_compare NOT IN ('previous', 'weekday', 'business_day', 'year') THEN
    RAISE EXCEPTION 'Alguns dados informados são inválidos.' USING ERRCODE = 'FA005', DETAIL = 'Comparação do painel.';
  END IF;
  v_days := p_to - p_from + 1;

  SELECT COALESCE(pg_catalog.array_agg(b) FILTER (WHERE app.has_permission('sales.view', b)), '{}'),
         COALESCE(pg_catalog.array_agg(b) FILTER (WHERE app.has_permission('purchases.view', b)), '{}')
    INTO v_sales, v_purchases
    FROM pg_catalog.unnest(app.allowed_branch_ids()) AS b
   WHERE f_branch IS NULL OR b = f_branch;
  IF pg_catalog.cardinality(v_sales) = 0 AND pg_catalog.cardinality(v_purchases) = 0 THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.' USING ERRCODE = 'FA002', DETAIL = 'Painel: sem vendas nem compras.';
  END IF;
  v_can_cost := pg_catalog.cardinality(v_sales) > 0 AND v_sales <@ v_purchases;

  -- Mesmo dia útil só dentro de um mês; período que cruza meses compara pelo dia da semana.
  v_mode := CASE WHEN f_compare = 'business_day' AND pg_catalog.date_trunc('month', p_from) <> pg_catalog.date_trunc('month', p_to)
                 THEN 'weekday' ELSE f_compare END;
  v_prev := app.dashboard_compare_days(p_from, p_to, v_mode, v_sales);
  SELECT pg_catalog.min(d), pg_catalog.max(d) INTO v_prev_from, v_prev_to FROM pg_catalog.unnest(v_prev) AS d;
  -- Até a mesma hora: período que termina hoje. O dia de comparação de hoje vale só até a hora da
  -- última atualização dos dados (os de hoje também só vão até ela).
  IF f_cut AND p_to = v_today AND v_prev[v_days] IS NOT NULL THEN
    SELECT pg_catalog.max(r.refreshed_at) AT TIME ZONE 'America/Sao_Paulo' INTO v_refreshed
      FROM public.dashboard_refresh r WHERE r.deleted_at IS NULL;
    v_cut := CASE WHEN v_refreshed::date = v_today THEN v_refreshed::time ELSE '00:00'::time END;
    v_cut_day := v_prev[v_days];
  END IF;

  WITH
  sl AS (
    SELECT l.*, l.day >= p_from AS cur FROM public.mv_dash_sale_line l
     WHERE l.economic_group_id = v_group AND l.branch_id = ANY (v_sales) AND (l.day BETWEEN p_from AND p_to OR l.day = ANY (v_prev))
       AND (v_cut_day IS NULL OR l.day <> v_cut_day OR l.day_time <= v_cut)
       AND l.canceled_day IS NULL AND (NOT f_single OR l.sale_products = 1) AND (f_origin IS NULL OR l.origin = f_origin)
       AND (f_seller IS NULL OR l.seller_id = f_seller) AND (f_category IS NULL OR l.category_id = f_category)
       AND (f_manufacturer IS NULL OR l.manufacturer_key = f_manufacturer) AND (f_product IS NULL OR l.product_id = f_product)
       AND (f_method IS NULL OR EXISTS (SELECT 1 FROM public.mv_dash_payment pm WHERE pm.sale_id = l.sale_id AND pm.method = f_method))
  ),
  cl AS (
    SELECT l.*, l.canceled_day >= p_from AS cur FROM public.mv_dash_sale_line l
     WHERE l.economic_group_id = v_group AND l.branch_id = ANY (v_sales) AND (l.canceled_day BETWEEN p_from AND p_to OR l.canceled_day = ANY (v_prev))
       AND (v_cut_day IS NULL OR l.canceled_day <> v_cut_day OR l.canceled_time <= v_cut)
       AND (NOT f_single OR l.sale_products = 1) AND (f_origin IS NULL OR l.origin = f_origin)
       AND (f_seller IS NULL OR l.seller_id = f_seller) AND (f_category IS NULL OR l.category_id = f_category)
       AND (f_manufacturer IS NULL OR l.manufacturer_key = f_manufacturer) AND (f_product IS NULL OR l.product_id = f_product)
  ),
  pay AS (
    SELECT pm.*, pm.day >= p_from AS cur FROM public.mv_dash_payment pm
     WHERE pm.sale_id IN (SELECT DISTINCT sl.sale_id FROM sl)
  ),
  pl AS (
    SELECT l.*, l.day >= p_from AS cur FROM public.mv_dash_purchase_line l
     WHERE l.economic_group_id = v_group AND l.branch_id = ANY (v_purchases) AND (l.day BETWEEN p_from AND p_to OR l.day = ANY (v_prev))
       AND (v_cut_day IS NULL OR l.day <> v_cut_day OR l.day_time <= v_cut)
       AND (f_supplier IS NULL OR l.supplier_id = f_supplier) AND (f_origin IS NULL OR l.origin = f_origin) AND (f_category IS NULL OR l.category_id = f_category)
       AND (f_manufacturer IS NULL OR l.manufacturer_key = f_manufacturer) AND (f_product IS NULL OR l.product_id = f_product)
  ),
  rl AS (
    SELECT l.*, l.day >= p_from AS cur FROM public.mv_dash_return_line l
     WHERE l.economic_group_id = v_group AND l.branch_id = ANY (v_sales) AND (l.day BETWEEN p_from AND p_to OR l.day = ANY (v_prev))
       AND (v_cut_day IS NULL OR l.day <> v_cut_day OR l.day_time <= v_cut) AND (f_origin IS NULL OR l.origin = f_origin)
       AND (f_seller IS NULL OR l.seller_id = f_seller) AND (f_category IS NULL OR l.category_id = f_category)
       AND (f_manufacturer IS NULL OR l.manufacturer_key = f_manufacturer) AND (f_product IS NULL OR l.product_id = f_product)
  ),
  totals AS (
    SELECT p.cur,
           COALESCE((SELECT pg_catalog.sum(total) FROM sl WHERE sl.cur = p.cur), 0) AS revenue,
           COALESCE((SELECT pg_catalog.count(DISTINCT sale_id) FROM sl WHERE sl.cur = p.cur), 0) AS sales,
           COALESCE((SELECT pg_catalog.count(DISTINCT sale_id) FROM sl WHERE sl.cur = p.cur AND sl.sale_products = 1), 0) AS single,
           COALESCE((SELECT pg_catalog.sum(quantity) FROM sl WHERE sl.cur = p.cur), 0) AS items,
           COALESCE((SELECT pg_catalog.sum(gross) FROM sl WHERE sl.cur = p.cur), 0) AS gross,
           COALESCE((SELECT pg_catalog.sum(discount) FROM sl WHERE sl.cur = p.cur), 0) AS discount,
           COALESCE((SELECT pg_catalog.sum(total) FROM sl WHERE sl.cur = p.cur AND sl.cost IS NOT NULL), 0) AS costed_revenue,
           COALESCE((SELECT pg_catalog.sum(cost) FROM sl WHERE sl.cur = p.cur), 0) AS cost,
           COALESCE((SELECT pg_catalog.sum(value) FROM pl WHERE pl.cur = p.cur), 0) AS purchases,
           COALESCE((SELECT pg_catalog.count(DISTINCT invoice_id) FROM pl WHERE pl.cur = p.cur), 0) AS invoices,
           COALESCE((SELECT pg_catalog.sum(amount) FROM rl WHERE rl.cur = p.cur), 0) AS returns,
           COALESCE((SELECT pg_catalog.count(DISTINCT sale_id) FROM cl WHERE cl.cur = p.cur), 0) AS canceled,
           COALESCE((SELECT pg_catalog.sum(total) FROM cl WHERE cl.cur = p.cur), 0) AS canceled_value
      FROM (VALUES (true), (false)) AS p(cur)
  ),
  c AS (SELECT * FROM totals WHERE cur), pv AS (SELECT * FROM totals WHERE NOT cur)
  SELECT pg_catalog.jsonb_build_object(
    'period', pg_catalog.jsonb_build_object('from', p_from, 'to', p_to),
    'previous', pg_catalog.jsonb_build_object('from', v_prev_from, 'to', v_prev_to),
    -- O modo pedido, o que valeu e, com o corte, até que hora o dia de comparação de hoje entrou.
    'compare', pg_catalog.jsonb_build_object('requested', f_compare, 'mode', v_mode,
                                             'cut', pg_catalog.to_char(v_cut, 'HH24:MI'), 'cut_day', v_cut_day),
    -- Feriados e dias em que a filial fechou, no período e na comparação (explicam diferenças).
    'notes', COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('day', x.day, 'label', x.label, 'previous', x.previous) ORDER BY x.day)
        FROM (SELECT d.day, d.previous,
                     COALESCE(app.holiday_name(d.day), (
                       SELECT pg_catalog.max(COALESCE(sd.note, 'FECHADO')) FROM public.schedule_day sd
                        WHERE sd.branch_id = ANY (v_sales || v_purchases) AND sd.day = d.day AND sd.closed AND sd.deleted_at IS NULL)) AS label
                FROM (SELECT p_from + g.n AS day, false AS previous FROM pg_catalog.generate_series(0, v_days - 1) AS g(n)
                      UNION ALL
                      SELECT u.d, true FROM pg_catalog.unnest(v_prev) AS u(d) WHERE u.d IS NOT NULL) d) x
       WHERE x.label IS NOT NULL), '[]'::jsonb),
    'refreshed_at', (SELECT pg_catalog.max(r.refreshed_at) FROM public.dashboard_refresh r WHERE r.deleted_at IS NULL),
    'single', f_single, 'origin', f_origin, 'can_sales', pg_catalog.cardinality(v_sales) > 0, 'can_purchases', pg_catalog.cardinality(v_purchases) > 0, 'can_cost', v_can_cost,
    'cards', pg_catalog.jsonb_build_object(
      'revenue', pg_catalog.jsonb_build_object('current', c.revenue, 'previous', pv.revenue),
      'sales', pg_catalog.jsonb_build_object('current', c.sales, 'previous', pv.sales),
      -- Vendas de um item só (um produto, em qualquer quantidade) e o quanto são das vendas.
      'single_item', pg_catalog.jsonb_build_object('current', c.single, 'previous', pv.single,
                                                   'current_pct', pg_catalog.round(c.single * 100.0 / NULLIF(c.sales, 0), 2),
                                                   'previous_pct', pg_catalog.round(pv.single * 100.0 / NULLIF(pv.sales, 0), 2)),
      'avg_ticket', pg_catalog.jsonb_build_object('current', pg_catalog.round(c.revenue / NULLIF(c.sales, 0), 2),
                                                  'previous', pg_catalog.round(pv.revenue / NULLIF(pv.sales, 0), 2)),
      'items_per_sale', pg_catalog.jsonb_build_object('current', pg_catalog.round(c.items / NULLIF(c.sales, 0), 2),
                                                      'previous', pg_catalog.round(pv.items / NULLIF(pv.sales, 0), 2)),
      'discount_pct', pg_catalog.jsonb_build_object('current', pg_catalog.round(c.discount * 100 / NULLIF(c.gross, 0), 2),
                                                    'previous', pg_catalog.round(pv.discount * 100 / NULLIF(pv.gross, 0), 2)),
      'margin', CASE WHEN v_can_cost THEN pg_catalog.jsonb_build_object(
                  'current', c.costed_revenue - c.cost, 'previous', pv.costed_revenue - pv.cost,
                  'current_pct', pg_catalog.round((c.costed_revenue - c.cost) * 100 / NULLIF(c.costed_revenue, 0), 2),
                  'previous_pct', pg_catalog.round((pv.costed_revenue - pv.cost) * 100 / NULLIF(pv.costed_revenue, 0), 2),
                  'coverage_pct', pg_catalog.round(c.costed_revenue * 100 / NULLIF(c.revenue, 0), 2)) END,
      'purchases', pg_catalog.jsonb_build_object('current', c.purchases, 'previous', pv.purchases),
      'invoices', pg_catalog.jsonb_build_object('current', c.invoices, 'previous', pv.invoices),
      'returns', pg_catalog.jsonb_build_object('current', c.returns, 'previous', pv.returns),
      'canceled', pg_catalog.jsonb_build_object('current', c.canceled, 'previous', pv.canceled,
                                                'current_value', c.canceled_value, 'previous_value', pv.canceled_value)
    ),
    -- Dia a dia: o dia do período e o dia correspondente do anterior, lado a lado.
    'daily', (
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
               'day', p_from + g.n, 'previous_day', v_prev[g.n + 1],
               'revenue', COALESCE((SELECT pg_catalog.sum(total) FROM sl WHERE sl.day = p_from + g.n), 0),
               'previous_revenue', COALESCE((SELECT pg_catalog.sum(total) FROM sl WHERE sl.day = v_prev[g.n + 1]), 0),
               'purchases', COALESCE((SELECT pg_catalog.sum(value) FROM pl WHERE pl.day = p_from + g.n), 0),
               'previous_purchases', COALESCE((SELECT pg_catalog.sum(value) FROM pl WHERE pl.day = v_prev[g.n + 1]), 0))
               ORDER BY g.n)
        FROM pg_catalog.generate_series(0, v_days - 1) AS g(n)
    ),
    'single_sales', CASE WHEN f_seller IS NOT NULL OR f_single THEN COALESCE((
      SELECT pg_catalog.jsonb_agg(x.doc ORDER BY x.sold_at DESC, x.id)
        FROM (SELECT l.sale_id AS id, COALESCE(s.sold_at, im.emitted_at) AS sold_at, pg_catalog.jsonb_build_object(
                       'sale_id', CASE WHEN s.id IS NOT NULL THEN s.id END,
                       'code', COALESCE(s.code, 'Nota ' || im.series || '/' || im.number),
                       'sold_at', COALESCE(s.sold_at, im.emitted_at), 'branch', b.name, 'seller', u.name,
                       'product', pr.display_name, 'quantity', l.quantity, 'total', l.total) AS doc
                FROM (SELECT DISTINCT ON (sale_id) * FROM sl WHERE cur AND sale_products = 1 ORDER BY sale_id, sale_item_id) l
                LEFT JOIN public.sale s ON s.id = l.sale_id
                LEFT JOIN public.imported_sale im ON im.id = l.sale_id
                JOIN public.branch b ON b.id = l.branch_id
                JOIN public.product pr ON pr.id = l.product_id
                LEFT JOIN public.user_account u ON u.id = l.seller_id
               ORDER BY COALESCE(s.sold_at, im.emitted_at) DESC, l.sale_id LIMIT 100) x
    ), '[]'::jsonb) END,
    'tables', pg_catalog.jsonb_build_object(
      'products', app.dashboard_rows((
        SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('key', x.product_id, 'label', pr.display_name,
                 'current', x.cur, 'previous', x.prev, 'quantity', x.qty))
          FROM (SELECT product_id, pg_catalog.sum(total) FILTER (WHERE cur) AS cur, COALESCE(pg_catalog.sum(total) FILTER (WHERE NOT cur), 0) AS prev,
                       COALESCE(pg_catalog.sum(quantity) FILTER (WHERE cur), 0) AS qty
                  FROM sl GROUP BY product_id) x
          JOIN public.product pr ON pr.id = x.product_id
         WHERE x.cur IS NOT NULL), 20),
      'categories', app.dashboard_rows((
        SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('key', x.category_id, 'label', COALESCE(pc.name, 'Sem categoria'),
                 'current', COALESCE(x.cur, 0), 'previous', x.prev))
          FROM (SELECT category_id, pg_catalog.sum(total) FILTER (WHERE cur) AS cur, COALESCE(pg_catalog.sum(total) FILTER (WHERE NOT cur), 0) AS prev
                  FROM sl GROUP BY category_id) x
          LEFT JOIN public.product_category pc ON pc.id = x.category_id), 30),
      'manufacturers', app.dashboard_rows((
        SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('key', x.manufacturer_key, 'label', COALESCE(x.name, 'Sem fabricante'),
                 'current', COALESCE(x.cur, 0), 'previous', x.prev))
          FROM (SELECT manufacturer_key, pg_catalog.max(manufacturer_name) AS name, pg_catalog.sum(total) FILTER (WHERE cur) AS cur,
                       COALESCE(pg_catalog.sum(total) FILTER (WHERE NOT cur), 0) AS prev
                  FROM sl GROUP BY manufacturer_key) x), 30),
      'sellers', app.dashboard_rows((
        SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('key', x.seller_id, 'label', COALESCE(u.name, 'Sem vendedor'),
                 'current', COALESCE(x.cur, 0), 'previous', x.prev, 'sales', x.sales, 'previous_sales', x.prev_sales,
                 'avg_ticket', pg_catalog.round(x.cur / NULLIF(x.sales, 0), 2), 'previous_avg_ticket', pg_catalog.round(x.prev / NULLIF(x.prev_sales, 0), 2),
                 'items_per_sale', pg_catalog.round(x.qty / NULLIF(x.sales, 0), 2), 'previous_items_per_sale', pg_catalog.round(x.prev_qty / NULLIF(x.prev_sales, 0), 2),
                 'single', x.single, 'previous_single', x.prev_single,
                 'single_pct', pg_catalog.round(x.single * 100.0 / NULLIF(x.sales, 0), 2),
                 'previous_single_pct', pg_catalog.round(x.prev_single * 100.0 / NULLIF(x.prev_sales, 0), 2)))
          FROM (SELECT seller_id,
                       pg_catalog.sum(total) FILTER (WHERE cur) AS cur, COALESCE(pg_catalog.sum(total) FILTER (WHERE NOT cur), 0) AS prev,
                       pg_catalog.count(DISTINCT sale_id) FILTER (WHERE cur) AS sales, pg_catalog.count(DISTINCT sale_id) FILTER (WHERE NOT cur) AS prev_sales,
                       COALESCE(pg_catalog.sum(quantity) FILTER (WHERE cur), 0) AS qty, COALESCE(pg_catalog.sum(quantity) FILTER (WHERE NOT cur), 0) AS prev_qty,
                       pg_catalog.count(DISTINCT sale_id) FILTER (WHERE cur AND sale_products = 1) AS single,
                       pg_catalog.count(DISTINCT sale_id) FILTER (WHERE NOT cur AND sale_products = 1) AS prev_single
                  FROM sl GROUP BY seller_id) x
          LEFT JOIN public.user_account u ON u.id = x.seller_id), 200),
      'branches', app.dashboard_rows((
        SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('key', b.id, 'label', b.name,
                 'current', COALESCE(s.cur, 0), 'previous', COALESCE(s.prev, 0),
                 'purchases', COALESCE(p.cur, 0), 'previous_purchases', COALESCE(p.prev, 0)))
          FROM public.branch b
          LEFT JOIN (SELECT branch_id, pg_catalog.sum(total) FILTER (WHERE cur) AS cur, pg_catalog.sum(total) FILTER (WHERE NOT cur) AS prev
                       FROM sl GROUP BY branch_id) s ON s.branch_id = b.id
          LEFT JOIN (SELECT branch_id, pg_catalog.sum(value) FILTER (WHERE cur) AS cur, pg_catalog.sum(value) FILTER (WHERE NOT cur) AS prev
                       FROM pl GROUP BY branch_id) p ON p.branch_id = b.id
         WHERE b.id = ANY (v_sales || v_purchases)), 50),
      'payments', app.dashboard_rows((
        SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('key', x.method, 'label', x.method, 'current', COALESCE(x.cur, 0), 'previous', x.prev))
          FROM (SELECT method, pg_catalog.sum(amount) FILTER (WHERE cur) AS cur, COALESCE(pg_catalog.sum(amount) FILTER (WHERE NOT cur), 0) AS prev
                  FROM pay GROUP BY method) x), 20),
      'suppliers', app.dashboard_rows((
        SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('key', x.supplier_id, 'label', s.legal_name,
                 'current', COALESCE(x.cur, 0), 'previous', x.prev))
          FROM (SELECT supplier_id, pg_catalog.sum(value) FILTER (WHERE cur) AS cur, COALESCE(pg_catalog.sum(value) FILTER (WHERE NOT cur), 0) AS prev
                  FROM pl GROUP BY supplier_id) x
          JOIN public.supplier s ON s.id = x.supplier_id), 30)
    ))
    INTO v_result
    FROM c, pv;
  -- Melhor, pior e dia típico (mediana) do período e da comparação, entre os dias com venda. O dia de
  -- hoje e o dia cortado pela hora estão pela metade: valem para o melhor, não para o pior nem o típico.
  RETURN v_result || pg_catalog.jsonb_build_object('extremes', (
    SELECT pg_catalog.jsonb_object_agg(s.side, app.dashboard_extremes(s.days))
      FROM (SELECT 'current' AS side,
                   pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('day', d ->> 'day', 'revenue', d -> 'revenue',
                                                                      'partial', (d ->> 'day')::date = v_today)) AS days
              FROM pg_catalog.jsonb_array_elements(v_result -> 'daily') AS d
            UNION ALL
            SELECT 'previous',
                   pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('day', d ->> 'previous_day', 'revenue', d -> 'previous_revenue',
                                                                      'partial', (d ->> 'previous_day')::date = v_cut_day))
              FROM pg_catalog.jsonb_array_elements(v_result -> 'daily') AS d
             WHERE d ->> 'previous_day' IS NOT NULL) s));
END;
$$;

-- Vendas por dia e hora das filiais, com os filtros (uso interno do ritmo do dia).
CREATE FUNCTION app.dashboard_pace_sales(p_group uuid, p_branches uuid[], p_seller uuid, p_origin text, p_from date, p_to date)
RETURNS TABLE (day date, weekday integer, hour integer, total numeric)
LANGUAGE sql STABLE
SET search_path = ''
AS $$
  SELECT x.day, x.weekday::integer, x.hour::integer, pg_catalog.sum(x.total)
    FROM public.mv_dash_customer_sale x
   WHERE x.economic_group_id = p_group AND x.branch_id = ANY (p_branches) AND x.day BETWEEN p_from AND p_to
     AND (p_seller IS NULL OR x.seller_id = p_seller) AND (p_origin IS NULL OR x.origin = p_origin)
   GROUP BY x.day, x.weekday, x.hour
$$;

-- Ritmo do dia e projeção de fechamento. Filtros: filial, vendedor e origem.
CREATE FUNCTION app.dashboard_pace(p_filters jsonb) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_group uuid := app.current_user_group();
  f jsonb := COALESCE(p_filters, '{}'::jsonb);
  f_origin text := NULLIF(f ->> 'origin', '');
  f_branch uuid;
  f_seller uuid;
  v_branches uuid[];
  v_today date := (pg_catalog.now() AT TIME ZONE 'America/Sao_Paulo')::date;
  v_weekday integer := EXTRACT(ISODOW FROM (pg_catalog.now() AT TIME ZONE 'America/Sao_Paulo'))::integer;
  v_month date := pg_catalog.date_trunc('month', pg_catalog.now() AT TIME ZONE 'America/Sao_Paulo')::date;
  v_month_end date;
  v_refreshed timestamp;
  v_now time := '00:00';
  v_hour integer;
  v_fraction numeric;
  v_days date[];
  v_so_far numeric;
  v_expected numeric;
  v_factor numeric := 1;
  v_rest numeric[];
  v_typical numeric;
  v_month_so_far numeric;
  v_left numeric[];
  v_goal numeric;
  v_hours jsonb;
  v_low numeric;
  v_mid numeric;
  v_high numeric;
BEGIN
  BEGIN
    f_branch := NULLIF(f ->> 'branch', '')::uuid;
    f_seller := NULLIF(f ->> 'seller', '')::uuid;
  EXCEPTION WHEN invalid_text_representation THEN
    RAISE EXCEPTION 'Alguns dados informados são inválidos.' USING ERRCODE = 'FA005', DETAIL = 'Filtro do painel.';
  END;
  IF f_origin IS NOT NULL AND f_origin NOT IN ('system', 'import') THEN
    RAISE EXCEPTION 'Alguns dados informados são inválidos.' USING ERRCODE = 'FA005', DETAIL = 'Origem do painel.';
  END IF;
  SELECT COALESCE(pg_catalog.array_agg(b) FILTER (WHERE app.has_permission('sales.view', b)), '{}')
    INTO v_branches
    FROM pg_catalog.unnest(app.allowed_branch_ids()) AS b
   WHERE f_branch IS NULL OR b = f_branch;
  IF pg_catalog.cardinality(v_branches) = 0 THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.' USING ERRCODE = 'FA002', DETAIL = 'Painel: sem vendas.';
  END IF;

  -- Agora: a hora da última atualização (os dados de hoje só vão até ela).
  SELECT pg_catalog.max(r.refreshed_at) AT TIME ZONE 'America/Sao_Paulo' INTO v_refreshed
    FROM public.dashboard_refresh r WHERE r.deleted_at IS NULL;
  IF v_refreshed::date = v_today THEN
    v_now := v_refreshed::time;
  END IF;
  v_hour := EXTRACT(HOUR FROM v_now)::integer;
  v_fraction := EXTRACT(MINUTE FROM v_now)::numeric / 60;
  v_month_end := (v_month + interval '1 month' - interval '1 day')::date;

  -- Dias iguais: o mesmo dia da semana nas últimas 8 semanas, só os que tiveram venda.
  SELECT COALESCE(pg_catalog.array_agg(DISTINCT s.day), '{}') INTO v_days
    FROM app.dashboard_pace_sales(v_group, v_branches, f_seller, f_origin, LEAST(v_today - 56, v_month), v_today) s WHERE s.weekday = v_weekday AND s.day BETWEEN v_today - 56 AND v_today - 1;
  SELECT COALESCE(pg_catalog.sum(s.total), 0) INTO v_so_far FROM app.dashboard_pace_sales(v_group, v_branches, f_seller, f_origin, LEAST(v_today - 56, v_month), v_today) s WHERE s.day = v_today;
  SELECT COALESCE(pg_catalog.sum(s.total), 0) INTO v_month_so_far FROM app.dashboard_pace_sales(v_group, v_branches, f_seller, f_origin, LEAST(v_today - 56, v_month), v_today) s WHERE s.day >= v_month;

  -- Curva acumulada: hoje (até a hora de agora) e a faixa dos dias iguais.
  SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
           'hour', h.hour,
           'today', CASE WHEN h.hour <= v_hour THEN (SELECT COALESCE(pg_catalog.sum(s.total), 0) FROM app.dashboard_pace_sales(v_group, v_branches, f_seller, f_origin, LEAST(v_today - 56, v_month), v_today) s WHERE s.day = v_today AND s.hour <= h.hour) END,
           'low', b.low, 'median', b.median, 'high', b.high) ORDER BY h.hour)
    INTO v_hours
    FROM pg_catalog.generate_series(0, 23) AS h(hour)
    LEFT JOIN LATERAL (
      SELECT pg_catalog.min(c.total) AS low, pg_catalog.max(c.total) AS high,
             pg_catalog.round((pg_catalog.percentile_cont(0.5) WITHIN GROUP (ORDER BY c.total))::numeric, 2) AS median
        FROM (SELECT d.day, (SELECT COALESCE(pg_catalog.sum(s.total), 0) FROM app.dashboard_pace_sales(v_group, v_branches, f_seller, f_origin, LEAST(v_today - 56, v_month), v_today) s WHERE s.day = d.day AND s.hour <= h.hour) AS total
                FROM pg_catalog.unnest(v_days) AS d(day)) c
    ) b ON true;

  IF pg_catalog.cardinality(v_days) > 0 THEN
    -- Por dia igual: quanto tinha vendido até esta hora (a hora em curso entra na proporção dos minutos) e quanto faltava.
    SELECT pg_catalog.round((pg_catalog.percentile_cont(0.5) WITHIN GROUP (ORDER BY c.partial))::numeric, 2),
           pg_catalog.round((pg_catalog.percentile_cont(0.5) WITHIN GROUP (ORDER BY c.total))::numeric, 2),
           ARRAY[(pg_catalog.percentile_cont(0.25) WITHIN GROUP (ORDER BY c.total - c.partial))::numeric,
                 (pg_catalog.percentile_cont(0.5) WITHIN GROUP (ORDER BY c.total - c.partial))::numeric,
                 (pg_catalog.percentile_cont(0.75) WITHIN GROUP (ORDER BY c.total - c.partial))::numeric]
      INTO v_expected, v_typical, v_rest
      FROM (SELECT d.day,
                   COALESCE(pg_catalog.sum(s.total) FILTER (WHERE s.hour < v_hour), 0)
                     + COALESCE(pg_catalog.sum(s.total) FILTER (WHERE s.hour = v_hour), 0) * v_fraction AS partial,
                   COALESCE(pg_catalog.sum(s.total), 0) AS total
              FROM pg_catalog.unnest(v_days) AS d(day)
              LEFT JOIN app.dashboard_pace_sales(v_group, v_branches, f_seller, f_origin, LEAST(v_today - 56, v_month), v_today) s ON s.day = d.day
             GROUP BY d.day) c;
    -- O ritmo de hoje ajusta o que falta, sem exagero (de metade ao dobro).
    IF v_expected > 0 THEN
      v_factor := LEAST(2, GREATEST(0.5, v_so_far / v_expected));
    END IF;
  END IF;

  -- Dias que faltam no mês: o dia típico (e a faixa) de cada dia da semana, pelos dias com venda.
  SELECT ARRAY[COALESCE(pg_catalog.sum(w.low), 0), COALESCE(pg_catalog.sum(w.median), 0), COALESCE(pg_catalog.sum(w.high), 0)]
    INTO v_left
    FROM pg_catalog.generate_series(v_today + 1, v_month_end, interval '1 day') AS g(d)
    LEFT JOIN LATERAL (
      SELECT (pg_catalog.percentile_cont(0.25) WITHIN GROUP (ORDER BY t.total))::numeric AS low,
             (pg_catalog.percentile_cont(0.5) WITHIN GROUP (ORDER BY t.total))::numeric AS median,
             (pg_catalog.percentile_cont(0.75) WITHIN GROUP (ORDER BY t.total))::numeric AS high
        FROM (SELECT s.day, pg_catalog.sum(s.total) AS total FROM app.dashboard_pace_sales(v_group, v_branches, f_seller, f_origin, LEAST(v_today - 56, v_month), v_today) s
               WHERE s.weekday = EXTRACT(ISODOW FROM g.d)::integer AND s.day BETWEEN v_today - 56 AND v_today - 1
               GROUP BY s.day) t
    ) w ON true;

  -- Meta do mês das filiais (com filtro de vendedor, a meta dele nessas filiais).
  SELECT pg_catalog.sum(g.amount) INTO v_goal FROM public.sales_goal g
   WHERE g.economic_group_id = v_group AND g.deleted_at IS NULL AND g.month = v_month AND g.branch_id = ANY (v_branches)
     AND g.seller_id IS NOT DISTINCT FROM f_seller;

  v_low := v_month_so_far + COALESCE(v_rest[1], 0) * v_factor + v_left[1];
  v_mid := v_month_so_far + COALESCE(v_rest[2], 0) * v_factor + v_left[2];
  v_high := v_month_so_far + COALESCE(v_rest[3], 0) * v_factor + v_left[3];
  RETURN pg_catalog.jsonb_build_object(
    'today', v_today, 'now', pg_catalog.to_char(v_now, 'HH24:MI'), 'weekday', v_weekday,
    'refreshed_at', (SELECT pg_catalog.max(r.refreshed_at) FROM public.dashboard_refresh r WHERE r.deleted_at IS NULL),
    -- Quantos dias iguais entraram na conta (sem nenhum, não há normal nem projeção do dia).
    'samples', pg_catalog.cardinality(v_days),
    'so_far', v_so_far,
    'expected', v_expected,
    'ahead', pg_catalog.round(v_so_far - v_expected, 2),
    'typical_day', v_typical,
    'hours', v_hours,
    'day', CASE WHEN pg_catalog.cardinality(v_days) > 0 THEN pg_catalog.jsonb_build_object(
             'projection', pg_catalog.round(v_so_far + v_rest[2] * v_factor, 2),
             'low', pg_catalog.round(v_so_far + v_rest[1] * v_factor, 2),
             'high', pg_catalog.round(v_so_far + v_rest[3] * v_factor, 2)) END,
    'month', pg_catalog.jsonb_build_object(
      'month', v_month, 'so_far', v_month_so_far, 'days_left', v_month_end - v_today,
      'projection', pg_catalog.round(v_mid, 2), 'low', pg_catalog.round(v_low, 2), 'high', pg_catalog.round(v_high, 2),
      'goal', v_goal,
      'goal_pct', CASE WHEN v_goal > 0 THEN pg_catalog.round(100 * v_mid / v_goal, 2) END,
      -- Pela faixa: deve bater (até o cenário fraco bate), no limite, ou abaixo (nem o forte bate).
      'goal_status', CASE WHEN v_goal IS NULL THEN NULL WHEN v_low >= v_goal THEN 'above' WHEN v_high < v_goal THEN 'below' ELSE 'near' END));
END;
$$;

REVOKE ALL ON ALL FUNCTIONS IN SCHEMA app FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.dashboard_pace(jsonb) TO farmaerp_app;
