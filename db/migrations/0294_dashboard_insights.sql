-- Up Migration

-- Painel: comparações, entrega 3.
--
--   * Por que mudou: app.dashboard devolve `drivers`, a diferença de faturamento entre o período e a
--     comparação repartida em número de vendas, itens por venda, preço médio do item e desconto.
--   * Mesmas lojas (filtro `same_stores`): saem dos dois lados as filiais que ainda não vendiam no
--     primeiro dia da comparação, para loja nova não inflar o crescimento.
--   * Normal esperado (app.dashboard_insights): cada dia do período contra a mediana do mesmo dia da
--     semana nas 8 semanas anteriores (hoje, só até a hora da última atualização), com o sinal:
--     bom (95% do normal ou mais), atenção (de 85% a 95%) ou ruim (abaixo de 85%).
--   * Recordes (app.dashboard_insights): o melhor dia, a melhor hora e a melhor semana das filiais
--     vistas, e quanto hoje e esta semana já fizeram do recorde.

-- A diferença de faturamento em quatro parcelas que somam a diferença inteira. Faturamento = vendas
-- x itens por venda x preço médio do item x (1 - desconto); troca-se um fator de cada vez, nessa ordem.
CREATE FUNCTION app.dashboard_drivers(
  c_sales numeric, c_items numeric, c_gross numeric, c_revenue numeric,
  p_sales numeric, p_items numeric, p_gross numeric, p_revenue numeric
) RETURNS jsonb
LANGUAGE plpgsql IMMUTABLE
SET search_path = ''
AS $$
DECLARE
  e_sales numeric;
  e_items numeric;
  e_price numeric;
BEGIN
  -- Sem venda de um dos lados não há o que repartir.
  IF COALESCE(c_sales, 0) = 0 OR COALESCE(p_sales, 0) = 0 OR COALESCE(c_items, 0) = 0 OR COALESCE(p_items, 0) = 0
     OR COALESCE(c_gross, 0) = 0 OR COALESCE(p_gross, 0) = 0 THEN
    RETURN NULL;
  END IF;
  e_sales := pg_catalog.round((c_sales - p_sales) * (p_items / p_sales) * (p_gross / p_items) * (p_revenue / p_gross), 2);
  e_items := pg_catalog.round(c_sales * (c_items / c_sales - p_items / p_sales) * (p_gross / p_items) * (p_revenue / p_gross), 2);
  e_price := pg_catalog.round(c_sales * (c_items / c_sales) * (c_gross / c_items - p_gross / p_items) * (p_revenue / p_gross), 2);
  RETURN pg_catalog.jsonb_build_object(
    'change', c_revenue - p_revenue,
    'sales', e_sales, 'items', e_items, 'price', e_price,
    -- O desconto fica com o resto, para a soma fechar no centavo.
    'discount', c_revenue - p_revenue - e_sales - e_items - e_price);
END;
$$;

-- Sinal do realizado contra o normal: bom (95% ou mais), atenção (85% a 95%) ou ruim.
CREATE FUNCTION app.dashboard_signal(p_current numeric, p_expected numeric) RETURNS text
LANGUAGE sql IMMUTABLE
SET search_path = ''
AS $$
  SELECT CASE WHEN p_expected IS NULL OR p_expected <= 0 OR p_current IS NULL THEN NULL
              WHEN p_current >= p_expected * 0.95 THEN 'good'
              WHEN p_current >= p_expected * 0.85 THEN 'warn'
              ELSE 'bad' END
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
  -- Mesmas lojas: só as filiais que já vendiam no primeiro dia da comparação; as que ficaram de fora.
  f_same boolean;
  v_old uuid[];
  v_excluded text[] := '{}';
  v_can_sales boolean;
  v_can_purchases boolean;
BEGIN
  BEGIN
    f_branch := NULLIF(f ->> 'branch', '')::uuid;
    f_seller := NULLIF(f ->> 'seller', '')::uuid;
    f_category := NULLIF(f ->> 'category', '')::uuid;
    f_product := NULLIF(f ->> 'product', '')::uuid;
    f_supplier := NULLIF(f ->> 'supplier', '')::uuid;
    f_single := COALESCE(NULLIF(f ->> 'single', '')::boolean, false);
    f_cut := COALESCE(NULLIF(f ->> 'cut', '')::boolean, false);
    f_same := COALESCE(NULLIF(f ->> 'same_stores', '')::boolean, false);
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
  v_can_sales := pg_catalog.cardinality(v_sales) > 0;
  v_can_purchases := pg_catalog.cardinality(v_purchases) > 0;

  -- Mesmo dia útil só dentro de um mês; período que cruza meses compara pelo dia da semana.
  v_mode := CASE WHEN f_compare = 'business_day' AND pg_catalog.date_trunc('month', p_from) <> pg_catalog.date_trunc('month', p_to)
                 THEN 'weekday' ELSE f_compare END;
  v_prev := app.dashboard_compare_days(p_from, p_to, v_mode, v_sales);
  SELECT pg_catalog.min(d), pg_catalog.max(d) INTO v_prev_from, v_prev_to FROM pg_catalog.unnest(v_prev) AS d;
  -- Mesmas lojas: filial nova (primeira venda depois do começo da comparação) sai dos dois lados,
  -- para não inflar o crescimento da rede.
  IF f_same AND v_prev_from IS NOT NULL THEN
    v_old := ARRAY(SELECT x.branch_id FROM public.mv_dash_customer_sale x
                    WHERE x.economic_group_id = v_group AND x.branch_id = ANY (v_sales || v_purchases)
                    GROUP BY x.branch_id HAVING pg_catalog.min(x.day) <= v_prev_from);
    v_excluded := ARRAY(SELECT b.name FROM public.branch b
                         WHERE b.id IN (SELECT x.branch_id FROM public.mv_dash_customer_sale x
                                         WHERE x.economic_group_id = v_group AND x.branch_id = ANY (v_sales || v_purchases)
                                         GROUP BY x.branch_id HAVING pg_catalog.min(x.day) > v_prev_from)
                         ORDER BY b.name);
    v_sales := ARRAY(SELECT u FROM pg_catalog.unnest(v_sales) AS u WHERE u = ANY (v_old));
    v_purchases := ARRAY(SELECT u FROM pg_catalog.unnest(v_purchases) AS u WHERE u = ANY (v_old));
  END IF;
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
    'single', f_single, 'origin', f_origin, 'can_sales', v_can_sales, 'can_purchases', v_can_purchases, 'can_cost', v_can_cost,
    'same_stores', pg_catalog.jsonb_build_object('on', f_same, 'excluded', pg_catalog.to_jsonb(v_excluded)),
    -- Por que o faturamento mudou: quanto veio do número de vendas, dos itens por venda, do preço e do desconto.
    'drivers', app.dashboard_drivers(c.sales, c.items, c.gross, c.revenue, pv.sales, pv.items, pv.gross, pv.revenue),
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

-- Normal esperado e recordes. O normal vale com os mesmos filtros do painel; os recordes, com filial,
-- vendedor e origem.
CREATE FUNCTION app.dashboard_insights(p_from date, p_to date, p_filters jsonb) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_group uuid := app.current_user_group();
  f jsonb := COALESCE(p_filters, '{}'::jsonb);
  f_origin text := NULLIF(f ->> 'origin', '');
  f_branch uuid;
  f_seller uuid;
  f_category uuid;
  f_manufacturer text := NULLIF(f ->> 'manufacturer', '');
  f_product uuid;
  f_method text := NULLIF(f ->> 'method', '');
  f_single boolean;
  v_branches uuid[];
  v_today date := (pg_catalog.now() AT TIME ZONE 'America/Sao_Paulo')::date;
  v_week date := pg_catalog.date_trunc('week', pg_catalog.now() AT TIME ZONE 'America/Sao_Paulo')::date;
  v_refreshed timestamp;
  v_cut time := '00:00';
  v_normal jsonb;
  v_records jsonb;
BEGIN
  BEGIN
    f_branch := NULLIF(f ->> 'branch', '')::uuid;
    f_seller := NULLIF(f ->> 'seller', '')::uuid;
    f_category := NULLIF(f ->> 'category', '')::uuid;
    f_product := NULLIF(f ->> 'product', '')::uuid;
    f_single := COALESCE(NULLIF(f ->> 'single', '')::boolean, false);
  EXCEPTION WHEN invalid_text_representation THEN
    RAISE EXCEPTION 'Alguns dados informados são inválidos.' USING ERRCODE = 'FA005', DETAIL = 'Filtro do painel.';
  END;
  IF f_origin IS NOT NULL AND f_origin NOT IN ('system', 'import') THEN
    RAISE EXCEPTION 'Alguns dados informados são inválidos.' USING ERRCODE = 'FA005', DETAIL = 'Origem do painel.';
  END IF;
  IF p_from IS NULL OR p_to IS NULL OR p_to < p_from OR p_to - p_from > 366 THEN
    RAISE EXCEPTION 'O período do painel é inválido.' USING ERRCODE = 'FA620', DETAIL = pg_catalog.format('%s a %s.', p_from, p_to);
  END IF;
  SELECT COALESCE(pg_catalog.array_agg(b) FILTER (WHERE app.has_permission('sales.view', b)), '{}')
    INTO v_branches
    FROM pg_catalog.unnest(app.allowed_branch_ids()) AS b
   WHERE f_branch IS NULL OR b = f_branch;
  IF pg_catalog.cardinality(v_branches) = 0 THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.' USING ERRCODE = 'FA002', DETAIL = 'Painel: sem vendas.';
  END IF;
  -- Hoje vai só até a hora da última atualização: os dias de comparação de hoje também.
  SELECT pg_catalog.max(r.refreshed_at) AT TIME ZONE 'America/Sao_Paulo' INTO v_refreshed
    FROM public.dashboard_refresh r WHERE r.deleted_at IS NULL;
  IF v_refreshed::date = v_today THEN
    v_cut := v_refreshed::time;
  END IF;

  WITH
  -- Por dia: o dia inteiro e a parte até a hora do corte.
  day_total AS (
    SELECT l.day,
           pg_catalog.sum(l.total) AS revenue, pg_catalog.count(DISTINCT l.sale_id) AS sales,
           COALESCE(pg_catalog.sum(l.total) FILTER (WHERE l.day_time <= v_cut), 0) AS cut_revenue,
           pg_catalog.count(DISTINCT l.sale_id) FILTER (WHERE l.day_time <= v_cut) AS cut_sales
      FROM public.mv_dash_sale_line l
     WHERE l.economic_group_id = v_group AND l.branch_id = ANY (v_branches) AND l.day BETWEEN p_from - 56 AND p_to
       AND l.canceled_day IS NULL AND (NOT f_single OR l.sale_products = 1) AND (f_origin IS NULL OR l.origin = f_origin)
       AND (f_seller IS NULL OR l.seller_id = f_seller) AND (f_category IS NULL OR l.category_id = f_category)
       AND (f_manufacturer IS NULL OR l.manufacturer_key = f_manufacturer) AND (f_product IS NULL OR l.product_id = f_product)
       AND (f_method IS NULL OR EXISTS (SELECT 1 FROM public.mv_dash_payment pm WHERE pm.sale_id = l.sale_id AND pm.method = f_method))
     GROUP BY l.day
  ),
  -- Cada dia do período com a mediana do mesmo dia da semana nas 8 semanas anteriores (dias com venda).
  per_day AS (
    SELECT g.d::date AS day,
           COALESCE(t.revenue, 0) AS revenue, COALESCE(t.sales, 0) AS sales,
           n.revenue AS expected_revenue, n.sales AS expected_sales, n.samples
      FROM pg_catalog.generate_series(p_from, p_to, interval '1 day') AS g(d)
      LEFT JOIN day_total t ON t.day = g.d::date
      LEFT JOIN LATERAL (
        SELECT pg_catalog.count(*) AS samples,
               pg_catalog.round((pg_catalog.percentile_cont(0.5) WITHIN GROUP (
                 ORDER BY CASE WHEN g.d::date = v_today THEN s.cut_revenue ELSE s.revenue END))::numeric, 2) AS revenue,
               pg_catalog.round((pg_catalog.percentile_cont(0.5) WITHIN GROUP (
                 ORDER BY CASE WHEN g.d::date = v_today THEN s.cut_sales ELSE s.sales END))::numeric, 2) AS sales
          FROM day_total s
         WHERE s.day < g.d::date AND s.day >= g.d::date - 56 AND (g.d::date - s.day) % 7 = 0
      ) n ON n.samples > 0
  ),
  total AS (
    SELECT COALESCE(pg_catalog.sum(revenue), 0) AS revenue, COALESCE(pg_catalog.sum(sales), 0) AS sales,
           pg_catalog.sum(expected_revenue) AS expected_revenue, pg_catalog.sum(expected_sales) AS expected_sales,
           pg_catalog.count(*) AS days
      FROM per_day WHERE expected_revenue IS NOT NULL
  )
  SELECT pg_catalog.jsonb_build_object(
    -- Só os dias que têm normal entram na soma, dos dois lados.
    'days', t.days,
    'revenue', pg_catalog.jsonb_build_object('current', t.revenue, 'expected', t.expected_revenue,
                                             'status', app.dashboard_signal(t.revenue, t.expected_revenue)),
    'sales', pg_catalog.jsonb_build_object('current', t.sales, 'expected', t.expected_sales,
                                           'status', app.dashboard_signal(t.sales, t.expected_sales)),
    'avg_ticket', pg_catalog.jsonb_build_object(
      'current', pg_catalog.round(t.revenue / NULLIF(t.sales, 0), 2),
      'expected', pg_catalog.round(t.expected_revenue / NULLIF(t.expected_sales, 0), 2),
      'status', app.dashboard_signal(t.revenue / NULLIF(t.sales, 0), t.expected_revenue / NULLIF(t.expected_sales, 0))),
    'daily', (SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                       'day', d.day, 'revenue', d.revenue, 'expected', d.expected_revenue,
                       'status', app.dashboard_signal(d.revenue, d.expected_revenue)) ORDER BY d.day)
                FROM per_day d))
    INTO v_normal
    FROM total t;

  WITH
  sale AS (
    SELECT x.day, x.hour, x.total FROM public.mv_dash_customer_sale x
     WHERE x.economic_group_id = v_group AND x.branch_id = ANY (v_branches)
       AND (f_seller IS NULL OR x.seller_id = f_seller) AND (f_origin IS NULL OR x.origin = f_origin)
  ),
  by_day AS (SELECT s.day, pg_catalog.sum(s.total) AS revenue FROM sale s GROUP BY s.day),
  by_hour AS (SELECT s.day, s.hour, pg_catalog.sum(s.total) AS revenue FROM sale s GROUP BY s.day, s.hour),
  by_week AS (SELECT pg_catalog.date_trunc('week', d.day)::date AS week, pg_catalog.sum(d.revenue) AS revenue FROM by_day d GROUP BY 1)
  SELECT pg_catalog.jsonb_build_object(
    'day', (SELECT pg_catalog.jsonb_build_object('day', d.day, 'revenue', d.revenue) FROM by_day d ORDER BY d.revenue DESC, d.day LIMIT 1),
    'hour', (SELECT pg_catalog.jsonb_build_object('day', h.day, 'hour', h.hour, 'revenue', h.revenue) FROM by_hour h ORDER BY h.revenue DESC, h.day, h.hour LIMIT 1),
    -- Semana de segunda a domingo; `week` é a segunda-feira.
    'week', (SELECT pg_catalog.jsonb_build_object('week', w.week, 'revenue', w.revenue) FROM by_week w ORDER BY w.revenue DESC, w.week LIMIT 1),
    'today', COALESCE((SELECT d.revenue FROM by_day d WHERE d.day = v_today), 0),
    'this_week', COALESCE((SELECT w.revenue FROM by_week w WHERE w.week = v_week), 0))
    INTO v_records;

  RETURN pg_catalog.jsonb_build_object(
    'period', pg_catalog.jsonb_build_object('from', p_from, 'to', p_to),
    'today', v_today, 'now', pg_catalog.to_char(v_cut, 'HH24:MI'),
    'normal', v_normal, 'records', v_records);
END;
$$;

REVOKE ALL ON ALL FUNCTIONS IN SCHEMA app FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.dashboard_insights(date, date, jsonb) TO farmaerp_app;
