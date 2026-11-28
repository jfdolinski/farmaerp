-- Up Migration

-- Painel: vendas de um item só (um produto, em qualquer quantidade), para acompanhar se o vendedor
-- sugere mais produtos. A view das vendas ganha quantos produtos cada venda teve; o painel ganha o
-- card, o filtro (vale para vendas, cancelamentos, pagamentos e as tabelas de vendas), os números de
-- cada vendedor para o ranking e a lista das vendas de um item quando há vendedor escolhido ou o
-- filtro ligado. Compras e devoluções não mudam com o filtro (a devolução não guarda a venda inteira).

DROP MATERIALIZED VIEW mv_dash_sale_line;
CREATE MATERIALIZED VIEW mv_dash_sale_line AS
  SELECT i.id AS sale_item_id, s.id AS sale_id, s.economic_group_id, s.branch_id,
         (s.sold_at AT TIME ZONE 'America/Sao_Paulo')::date AS day,
         (s.canceled_at AT TIME ZONE 'America/Sao_Paulo')::date AS canceled_day,
         COALESCE(i.seller_id, s.seller_id, s.sold_by) AS seller_id,
         i.product_id, p.category_id,
         COALESCE('c:' || cp.manufacturer_id::text, 'o:' || lower(btrim(p.own_manufacturer))) AS manufacturer_key,
         COALESCE(cm.name, btrim(p.own_manufacturer)) AS manufacturer_name,
         i.quantity, round(i.quantity * i.unit_price, 2) AS gross, i.discount, i.total,
         -- Quantos produtos diferentes a venda teve (1: venda de um item só).
         (SELECT count(DISTINCT i2.product_id) FROM sale_item i2 WHERE i2.sale_id = s.id AND i2.deleted_at IS NULL) AS sale_products,
         -- Custo médio da filial na hora da venda (vazio quando o produto ainda não tinha custo).
         round(i.quantity * (
           SELECT pc.average_cost FROM product_cost pc
            WHERE pc.product_id = i.product_id AND pc.branch_id = s.branch_id AND pc.deleted_at IS NULL AND pc.created_at <= s.sold_at
            ORDER BY pc.created_at DESC, pc.id DESC LIMIT 1
         ), 2) AS cost
    FROM sale s
    JOIN sale_item i ON i.sale_id = s.id AND i.deleted_at IS NULL
    JOIN product p ON p.id = i.product_id
    LEFT JOIN catalog_product cp ON cp.id = p.catalog_product_id
    LEFT JOIN catalog_manufacturer cm ON cm.id = cp.manufacturer_id
   WHERE s.deleted_at IS NULL OR s.canceled_at IS NOT NULL
WITH DATA;
CREATE UNIQUE INDEX mv_dash_sale_line_key ON mv_dash_sale_line (sale_item_id);
CREATE INDEX mv_dash_sale_line_day_idx ON mv_dash_sale_line (economic_group_id, day);
CREATE INDEX mv_dash_sale_line_canceled_idx ON mv_dash_sale_line (economic_group_id, canceled_day) WHERE canceled_day IS NOT NULL;
CREATE INDEX mv_dash_sale_line_sale_idx ON mv_dash_sale_line (sale_id);

REVOKE ALL ON mv_dash_sale_line FROM PUBLIC;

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
BEGIN
  BEGIN
    f_branch := NULLIF(f ->> 'branch', '')::uuid;
    f_seller := NULLIF(f ->> 'seller', '')::uuid;
    f_category := NULLIF(f ->> 'category', '')::uuid;
    f_product := NULLIF(f ->> 'product', '')::uuid;
    f_supplier := NULLIF(f ->> 'supplier', '')::uuid;
    f_single := COALESCE(NULLIF(f ->> 'single', '')::boolean, false);
  EXCEPTION WHEN invalid_text_representation THEN
    RAISE EXCEPTION 'Alguns dados informados são inválidos.' USING ERRCODE = 'FA005', DETAIL = 'Filtro do painel.';
  END;
  IF p_from IS NULL OR p_to IS NULL OR p_to < p_from OR p_to - p_from > 366 THEN
    RAISE EXCEPTION 'O período do painel é inválido.' USING ERRCODE = 'FA620', DETAIL = pg_catalog.format('%s a %s.', p_from, p_to);
  END IF;
  v_days := p_to - p_from + 1;
  v_prev_to := p_from - 1;
  v_prev_from := p_from - v_days;

  SELECT COALESCE(pg_catalog.array_agg(b) FILTER (WHERE app.has_permission('sales.view', b)), '{}'),
         COALESCE(pg_catalog.array_agg(b) FILTER (WHERE app.has_permission('purchases.view', b)), '{}')
    INTO v_sales, v_purchases
    FROM pg_catalog.unnest(app.allowed_branch_ids()) AS b
   WHERE f_branch IS NULL OR b = f_branch;
  IF pg_catalog.cardinality(v_sales) = 0 AND pg_catalog.cardinality(v_purchases) = 0 THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.' USING ERRCODE = 'FA002', DETAIL = 'Painel: sem vendas nem compras.';
  END IF;
  v_can_cost := pg_catalog.cardinality(v_sales) > 0 AND v_sales <@ v_purchases;

  WITH
  sl AS (
    SELECT l.*, l.day >= p_from AS cur FROM public.mv_dash_sale_line l
     WHERE l.economic_group_id = v_group AND l.branch_id = ANY (v_sales) AND l.day BETWEEN v_prev_from AND p_to
       AND l.canceled_day IS NULL AND (NOT f_single OR l.sale_products = 1)
       AND (f_seller IS NULL OR l.seller_id = f_seller) AND (f_category IS NULL OR l.category_id = f_category)
       AND (f_manufacturer IS NULL OR l.manufacturer_key = f_manufacturer) AND (f_product IS NULL OR l.product_id = f_product)
       AND (f_method IS NULL OR EXISTS (SELECT 1 FROM public.mv_dash_payment pm WHERE pm.sale_id = l.sale_id AND pm.method = f_method))
  ),
  cl AS (
    SELECT l.*, l.canceled_day >= p_from AS cur FROM public.mv_dash_sale_line l
     WHERE l.economic_group_id = v_group AND l.branch_id = ANY (v_sales) AND l.canceled_day BETWEEN v_prev_from AND p_to
       AND (NOT f_single OR l.sale_products = 1)
       AND (f_seller IS NULL OR l.seller_id = f_seller) AND (f_category IS NULL OR l.category_id = f_category)
       AND (f_manufacturer IS NULL OR l.manufacturer_key = f_manufacturer) AND (f_product IS NULL OR l.product_id = f_product)
  ),
  pay AS (
    SELECT pm.*, pm.day >= p_from AS cur FROM public.mv_dash_payment pm
     WHERE pm.sale_id IN (SELECT DISTINCT sl.sale_id FROM sl)
  ),
  pl AS (
    SELECT l.*, l.day >= p_from AS cur FROM public.mv_dash_purchase_line l
     WHERE l.economic_group_id = v_group AND l.branch_id = ANY (v_purchases) AND l.day BETWEEN v_prev_from AND p_to
       AND (f_supplier IS NULL OR l.supplier_id = f_supplier) AND (f_category IS NULL OR l.category_id = f_category)
       AND (f_manufacturer IS NULL OR l.manufacturer_key = f_manufacturer) AND (f_product IS NULL OR l.product_id = f_product)
  ),
  rl AS (
    SELECT l.*, l.day >= p_from AS cur FROM public.mv_dash_return_line l
     WHERE l.economic_group_id = v_group AND l.branch_id = ANY (v_sales) AND l.day BETWEEN v_prev_from AND p_to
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
    'refreshed_at', (SELECT pg_catalog.max(r.refreshed_at) FROM public.dashboard_refresh r WHERE r.deleted_at IS NULL),
    'single', f_single, 'can_sales', pg_catalog.cardinality(v_sales) > 0, 'can_purchases', pg_catalog.cardinality(v_purchases) > 0, 'can_cost', v_can_cost,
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
               'day', p_from + g.n, 'previous_day', v_prev_from + g.n,
               'revenue', COALESCE((SELECT pg_catalog.sum(total) FROM sl WHERE sl.day = p_from + g.n), 0),
               'previous_revenue', COALESCE((SELECT pg_catalog.sum(total) FROM sl WHERE sl.day = v_prev_from + g.n), 0),
               'purchases', COALESCE((SELECT pg_catalog.sum(value) FROM pl WHERE pl.day = p_from + g.n), 0),
               'previous_purchases', COALESCE((SELECT pg_catalog.sum(value) FROM pl WHERE pl.day = v_prev_from + g.n), 0))
               ORDER BY g.n)
        FROM pg_catalog.generate_series(0, v_days - 1) AS g(n)
    ),
    'single_sales', CASE WHEN f_seller IS NOT NULL OR f_single THEN COALESCE((
      SELECT pg_catalog.jsonb_agg(x.doc ORDER BY x.sold_at DESC, x.id)
        FROM (SELECT s.id, s.sold_at, pg_catalog.jsonb_build_object(
                       'sale_id', s.id, 'code', s.code, 'sold_at', s.sold_at, 'branch', b.name, 'seller', u.name,
                       'product', pr.display_name, 'quantity', l.quantity, 'total', l.total) AS doc
                FROM (SELECT DISTINCT ON (sale_id) * FROM sl WHERE cur AND sale_products = 1 ORDER BY sale_id, sale_item_id) l
                JOIN public.sale s ON s.id = l.sale_id
                JOIN public.branch b ON b.id = l.branch_id
                JOIN public.product pr ON pr.id = l.product_id
                LEFT JOIN public.user_account u ON u.id = l.seller_id
               ORDER BY s.sold_at DESC, s.id LIMIT 100) x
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
  RETURN v_result;
END;
$$;
