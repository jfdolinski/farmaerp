-- Up Migration

-- Painel: comparações, entrega 4.
--
--   * Mesmo dia do mês (comparação `month_day`): o dia 5 com o dia 5 do mês anterior. Dia que não
--     existe no mês anterior (31 em mês de 30) fica sem comparação.
--   * Calendário da farmácia (app.dashboard_calendar): os dias do mês e os dias úteis que costumam
--     vender mais ou menos, descobertos pelas vendas dos últimos 180 dias. Cada dia vira um índice
--     (faturamento sobre a mediana do mesmo dia da semana nos 28 dias em volta, para tirar o efeito do
--     dia da semana); o dia do mês é forte com mediana de 115% ou mais e fraco com 85% ou menos, em
--     pelo menos 3 meses.
--   * Alerta de desvio (sales_alert): depois de cada atualização do painel, a filial que vendeu até a
--     hora cheia 20% ou mais abaixo da mediana do mesmo dia da semana (8 semanas) ganha um alerta, um
--     por filial por dia, e quem tem sales.view nela recebe o aviso no celular.

-- ===== Mesmo dia do mês =====

CREATE OR REPLACE FUNCTION app.dashboard_compare_days(p_from date, p_to date, p_mode text, p_branches uuid[]) RETURNS date[]
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_days integer := p_to - p_from + 1;
  v_month date := pg_catalog.date_trunc('month', p_from)::date;
  v_shift integer;
  v_result date[];
BEGIN
  IF p_mode = 'business_day' THEN
    -- Dias em que alguma das filiais vendeu, numerados dentro do mês: o do período com o de mesmo
    -- número no mês anterior.
    WITH open_day AS (
      SELECT DISTINCT x.day FROM public.mv_dash_customer_sale x
       WHERE x.economic_group_id = app.current_user_group() AND x.branch_id = ANY (p_branches)
         AND x.day >= (v_month - interval '1 month')::date AND x.day <= p_to
    ),
    cur AS (SELECT o.day, pg_catalog.row_number() OVER (ORDER BY o.day) AS k FROM open_day o WHERE o.day >= v_month),
    prev AS (SELECT o.day, pg_catalog.row_number() OVER (ORDER BY o.day) AS k FROM open_day o WHERE o.day < v_month)
    SELECT pg_catalog.array_agg(prev.day ORDER BY g.d) INTO v_result
      FROM pg_catalog.generate_series(p_from, p_to, interval '1 day') AS g(d)
      LEFT JOIN cur ON cur.day = g.d::date
      LEFT JOIN prev ON prev.k = cur.k;
    RETURN v_result;
  END IF;
  IF p_mode = 'month_day' THEN
    -- O mesmo número de dia no mês anterior; se o mês anterior não tem esse dia, sem comparação.
    SELECT pg_catalog.array_agg(
             CASE WHEN EXTRACT(DAY FROM g.d - interval '1 month') = EXTRACT(DAY FROM g.d) THEN (g.d - interval '1 month')::date END
             ORDER BY g.d) INTO v_result
      FROM pg_catalog.generate_series(p_from, p_to, interval '1 day') AS g(d);
    RETURN v_result;
  END IF;
  v_shift := CASE p_mode
    WHEN 'weekday' THEN 7 * ((v_days + 6) / 7)
    WHEN 'year' THEN 364 * ((v_days + 363) / 364)
    ELSE v_days
  END;
  SELECT pg_catalog.array_agg((g.d - v_shift * interval '1 day')::date ORDER BY g.d) INTO v_result
    FROM pg_catalog.generate_series(p_from, p_to, interval '1 day') AS g(d);
  RETURN v_result;
END;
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
  IF f_compare NOT IN ('previous', 'weekday', 'business_day', 'month_day', 'year') THEN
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

-- ===== Calendário da farmácia =====

-- Forte, fraco ou comum, pelo índice mediano; sem amostras bastantes, null.
CREATE FUNCTION app.dashboard_calendar_status(p_index numeric, p_samples bigint) RETURNS text
LANGUAGE sql IMMUTABLE
SET search_path = ''
AS $$
  SELECT CASE WHEN p_index IS NULL OR p_samples < 3 THEN NULL
              WHEN p_index >= 1.15 THEN 'strong'
              WHEN p_index <= 0.85 THEN 'weak'
              ELSE 'normal' END
$$;

-- Os dias do mês e os dias úteis (dias com venda, numerados no mês) que fogem do comum. Vale com os
-- filtros de filial, vendedor e origem.
CREATE FUNCTION app.dashboard_calendar(p_filters jsonb) RETURNS jsonb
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
  v_from date;
  v_first date;
  v_days jsonb;
  v_business jsonb;
  v_next jsonb;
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
  -- Meses inteiros, para o número do dia útil valer desde o primeiro dia de cada mês.
  v_from := pg_catalog.date_trunc('month', v_today - 180)::date;
  -- O mês da primeira venda das filiais começa pela metade: não conta para o número do dia útil.
  SELECT pg_catalog.min(x.day) INTO v_first
    FROM public.mv_dash_customer_sale x
   WHERE x.economic_group_id = v_group AND x.branch_id = ANY (v_branches);

  WITH
  day_total AS (
    SELECT s.day, pg_catalog.sum(s.total) AS revenue
      FROM app.dashboard_pace_sales(v_group, v_branches, f_seller, f_origin, v_from, v_today - 1) s
     GROUP BY s.day
  ),
  -- Cada dia sobre a mediana dos dias iguais da semana nos 28 dias em volta (sem ele mesmo).
  indexed AS (
    SELECT d.day, EXTRACT(DAY FROM d.day)::integer AS dom,
           pg_catalog.row_number() OVER (PARTITION BY pg_catalog.date_trunc('month', d.day) ORDER BY d.day)::integer AS k,
           d.revenue / NULLIF(n.base, 0) AS idx
      FROM day_total d
      CROSS JOIN LATERAL (
        SELECT pg_catalog.percentile_cont(0.5) WITHIN GROUP (ORDER BY o.revenue)::numeric AS base, pg_catalog.count(*) AS samples
          FROM day_total o
         WHERE o.day <> d.day AND o.day BETWEEN d.day - 28 AND d.day + 28 AND (o.day - d.day) % 7 = 0
      ) n
     WHERE n.samples >= 3
  ),
  by_dom AS (
    SELECT i.dom, pg_catalog.round(pg_catalog.percentile_cont(0.5) WITHIN GROUP (ORDER BY i.idx)::numeric, 2) AS idx, pg_catalog.count(*) AS samples
      FROM indexed i WHERE i.idx IS NOT NULL GROUP BY i.dom
  ),
  by_k AS (
    SELECT i.k, pg_catalog.round(pg_catalog.percentile_cont(0.5) WITHIN GROUP (ORDER BY i.idx)::numeric, 2) AS idx, pg_catalog.count(*) AS samples
      FROM indexed i
     WHERE i.idx IS NOT NULL AND i.k <= 10 AND pg_catalog.date_trunc('month', i.day) > pg_catalog.date_trunc('month', v_first)
     GROUP BY i.k
  )
  SELECT COALESCE((SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
             'day', g.dom, 'index', b.idx, 'samples', COALESCE(b.samples, 0),
             'status', app.dashboard_calendar_status(b.idx, COALESCE(b.samples, 0))) ORDER BY g.dom)
            FROM pg_catalog.generate_series(1, 31) AS g(dom) LEFT JOIN by_dom b ON b.dom = g.dom), '[]'::jsonb),
         COALESCE((SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
             'number', b.k, 'index', b.idx, 'samples', b.samples,
             'status', app.dashboard_calendar_status(b.idx, b.samples)) ORDER BY b.k)
            FROM by_k b), '[]'::jsonb),
         -- O próximo dia forte, de hoje em diante.
         (SELECT pg_catalog.jsonb_build_object('date', g.d::date, 'day', b.dom, 'index', b.idx)
            FROM pg_catalog.generate_series(v_today, v_today + 31, interval '1 day') AS g(d)
            JOIN by_dom b ON b.dom = EXTRACT(DAY FROM g.d)::integer
           WHERE app.dashboard_calendar_status(b.idx, b.samples) = 'strong'
           ORDER BY g.d LIMIT 1)
    INTO v_days, v_business, v_next;

  RETURN pg_catalog.jsonb_build_object('from', v_from, 'to', v_today - 1, 'days', v_days, 'business_days', v_business, 'next_strong', v_next);
END;
$$;

-- ===== Alerta de desvio =====

CREATE TABLE sales_alert (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  branch_id uuid NOT NULL REFERENCES branch (id),
  day date NOT NULL,
  -- Até que hora cheia as vendas foram comparadas.
  hour smallint NOT NULL CONSTRAINT sales_alert_hour_check CHECK (hour BETWEEN 1 AND 23),
  so_far numeric(14,2) NOT NULL CONSTRAINT sales_alert_so_far_check CHECK (so_far >= 0),
  expected numeric(14,2) NOT NULL CONSTRAINT sales_alert_expected_check CHECK (expected > so_far),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid
);
CREATE UNIQUE INDEX sales_alert_branch_day_key ON sales_alert (branch_id, day) WHERE deleted_at IS NULL;
CREATE INDEX sales_alert_group_day_idx ON sales_alert (economic_group_id, day);
CALL app.apply_table_standard('public.sales_alert');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON sales_alert
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns('economic_group_id', 'branch_id', 'day', 'hour', 'so_far', 'expected');
CREATE POLICY sales_alert_select ON sales_alert FOR SELECT TO farmaerp_app
  USING (economic_group_id = (SELECT app.current_user_group()) AND branch_id = ANY ((SELECT app.permitted_branch_ids('sales.view'))::uuid[]));
CREATE VIEW v_sales_alert WITH (security_invoker = true) AS SELECT * FROM sales_alert WHERE deleted_at IS NULL;
GRANT SELECT ON sales_alert, v_sales_alert TO farmaerp_app;

ALTER TABLE push_notification DROP CONSTRAINT push_notification_kind_check;
ALTER TABLE push_notification ADD CONSTRAINT push_notification_kind_check
  CHECK (kind IN ('support_message', 'release_request', 'support_call', 'task', 'schedule', 'sales_alert'));

CREATE OR REPLACE FUNCTION app.push_still_wanted(p_notification public.push_notification) RETURNS boolean
LANGUAGE sql STABLE
SET search_path = ''
AS $$
  SELECT EXISTS (SELECT 1 FROM public.user_account u WHERE u.id = p_notification.user_id AND u.deleted_at IS NULL AND u.is_active)
     AND CASE p_notification.kind
       WHEN 'support_message' THEN
         app.user_permission_codes(p_notification.user_id) ? 'support.chat'
         AND EXISTS (
           SELECT 1 FROM public.support_message m JOIN public.support_conversation c ON c.id = m.conversation_id
            WHERE c.user_id = p_notification.user_id AND c.deleted_at IS NULL AND m.deleted_at IS NULL
              AND m.from_support AND m.seq > c.user_read_seq)
       WHEN 'support_call' THEN
         -- Só enquanto ainda toca.
         app.user_permission_codes(p_notification.user_id) ? 'support.chat'
         AND EXISTS (
           SELECT 1 FROM public.support_call k
            WHERE k.id = p_notification.reference_id AND k.user_id = p_notification.user_id AND k.deleted_at IS NULL
              AND k.status = 'ringing' AND k.started_at > pg_catalog.now() - interval '45 seconds')
       WHEN 'task' THEN
         EXISTS (
           SELECT 1 FROM public.task t
            WHERE t.id = p_notification.reference_id AND t.deleted_at IS NULL AND t.status = 'pending'
              AND EXISTS (SELECT 1 FROM app.user_roles_at(p_notification.user_id, t.branch_id) r WHERE r.id = ANY (t.role_ids)))
       WHEN 'schedule' THEN
         EXISTS (SELECT 1 FROM public.schedule_publication p WHERE p.id = p_notification.reference_id AND p.deleted_at IS NULL)
       WHEN 'sales_alert' THEN
         -- Só no dia do alerta e para quem ainda vê as vendas da filial.
         EXISTS (
           SELECT 1 FROM public.sales_alert a
            WHERE a.id = p_notification.reference_id AND a.deleted_at IS NULL
              AND a.day = (pg_catalog.now() AT TIME ZONE 'America/Sao_Paulo')::date
              AND app.user_has_permission(p_notification.user_id, 'sales.view', a.branch_id))
       ELSE EXISTS (
           SELECT 1 FROM public.release_request r
            WHERE r.id = p_notification.reference_id AND r.deleted_at IS NULL AND r.status = 'pending'
              AND r.expires_at > pg_catalog.now()
              AND app.user_has_permission(p_notification.user_id, r.permission_code, r.branch_id))
     END
$$;

-- A verificação em si, na hora [p_now] (hora local). Interna: a rotina chama pela função abaixo.
-- Compara só horas cheias, dos dois lados. Fica de fora: a primeira hora do dia, feriado nacional,
-- filial fechada na escala, filial com menos de 4 dias iguais com venda e hora em que o normal até
-- ali ainda é menos de um quarto do dia (cedo demais para dizer alguma coisa).
CREATE FUNCTION app.sales_alerts_scan(p_now timestamp) RETURNS integer
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_today date := p_now::date;
  v_hour integer := EXTRACT(HOUR FROM p_now)::integer;
  v_count integer := 0;
  v_id uuid;
  r record;
BEGIN
  IF v_hour = 0 OR app.holiday_name(v_today) IS NOT NULL THEN
    RETURN 0;
  END IF;
  FOR r IN
    WITH base AS (
      SELECT x.economic_group_id, x.branch_id, x.day, pg_catalog.sum(x.total) AS total,
             COALESCE(pg_catalog.sum(x.total) FILTER (WHERE x.hour < v_hour), 0) AS so_far
        FROM public.mv_dash_customer_sale x
       WHERE x.day BETWEEN v_today - 56 AND v_today - 7 AND (v_today - x.day) % 7 = 0
       GROUP BY x.economic_group_id, x.branch_id, x.day
    ),
    normal AS (
      SELECT b.economic_group_id, b.branch_id, pg_catalog.count(*) AS samples,
             pg_catalog.percentile_cont(0.5) WITHIN GROUP (ORDER BY b.so_far)::numeric AS expected,
             pg_catalog.percentile_cont(0.5) WITHIN GROUP (ORDER BY b.total)::numeric AS typical
        FROM base b GROUP BY b.economic_group_id, b.branch_id
    ),
    today AS (
      SELECT x.branch_id, pg_catalog.sum(x.total) AS so_far
        FROM public.mv_dash_customer_sale x
       WHERE x.day = v_today AND x.hour < v_hour
       GROUP BY x.branch_id
    )
    SELECT n.economic_group_id, n.branch_id, pg_catalog.round(n.expected, 2) AS expected, COALESCE(t.so_far, 0) AS so_far
      FROM normal n
      JOIN public.branch br ON br.id = n.branch_id AND br.deleted_at IS NULL
      LEFT JOIN today t ON t.branch_id = n.branch_id
     WHERE n.samples >= 4 AND n.expected >= 1 AND n.expected >= 0.25 * n.typical
       AND COALESCE(t.so_far, 0) <= 0.8 * n.expected
       AND NOT EXISTS (SELECT 1 FROM public.sales_alert a WHERE a.branch_id = n.branch_id AND a.day = v_today AND a.deleted_at IS NULL)
       AND NOT EXISTS (SELECT 1 FROM public.schedule_day sd
                        WHERE sd.branch_id = n.branch_id AND sd.day = v_today AND sd.deleted_at IS NULL AND sd.closed)
  LOOP
    INSERT INTO public.sales_alert (economic_group_id, branch_id, day, hour, so_far, expected)
    VALUES (r.economic_group_id, r.branch_id, v_today, v_hour, r.so_far, r.expected)
    RETURNING id INTO v_id;
    PERFORM app.queue_push(r.economic_group_id, u.id, 'sales_alert', v_id)
       FROM public.user_account u
      WHERE u.economic_group_id = r.economic_group_id AND u.deleted_at IS NULL AND u.is_active
        AND app.user_has_permission(u.id, 'sales.view', r.branch_id);
    v_count := v_count + 1;
  END LOOP;
  RETURN v_count;
END;
$$;

-- Rotina do painel, logo depois de atualizar os dados: quantos alertas novos.
CREATE FUNCTION app.check_sales_alerts() RETURNS integer
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  PERFORM app.require_dashboard_worker();
  -- Uma verificação por vez (mais de uma instância da API): a segunda sai sem fazer nada.
  IF NOT pg_catalog.pg_try_advisory_xact_lock(pg_catalog.hashtextextended('app.check_sales_alerts', 0)) THEN
    RETURN 0;
  END IF;
  RETURN app.sales_alerts_scan((pg_catalog.now() AT TIME ZONE 'America/Sao_Paulo')::timestamp);
END;
$$;

-- Os alertas dos últimos 7 dias nas filiais em que o usuário vê as vendas, do mais novo ao mais antigo.
CREATE FUNCTION app.my_sales_alerts() RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT pg_catalog.jsonb_build_object(
    'today', (pg_catalog.now() AT TIME ZONE 'America/Sao_Paulo')::date,
    'alerts', COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
      'id', a.id, 'branch_id', a.branch_id, 'branch', b.name, 'day', a.day, 'hour', a.hour,
      'so_far', a.so_far, 'expected', a.expected,
      'pct', pg_catalog.round((a.so_far / a.expected - 1) * 100, 1)) ORDER BY a.day DESC, b.name), '[]'::jsonb))
    FROM public.sales_alert a
    JOIN public.branch b ON b.id = a.branch_id
   WHERE a.economic_group_id = app.current_user_group() AND a.deleted_at IS NULL
     AND a.day >= (pg_catalog.now() AT TIME ZONE 'America/Sao_Paulo')::date - 6
     AND a.branch_id = ANY (app.allowed_branch_ids()) AND app.has_permission('sales.view', a.branch_id)
$$;

REVOKE ALL ON ALL FUNCTIONS IN SCHEMA app FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.dashboard_calendar(jsonb), app.check_sales_alerts(), app.my_sales_alerts() TO farmaerp_app;
