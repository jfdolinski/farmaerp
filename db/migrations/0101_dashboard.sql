-- Up Migration

-- Painel da retaguarda (vendas e compras), parte 1: os dados. Views materializadas por linha (item
-- vendido, pagamento, item comprado, item devolvido), já com o dia no horário de Brasília, a
-- categoria, o fabricante, o vendedor e o custo médio da hora da venda. A rotina da central
-- (app.worker = 'dashboard') atualiza a cada 15 minutos. A tela só lê pela função app.dashboard,
-- que confere as filiais e as permissões (as views materializadas não têm RLS: o app não as lê
-- direto) e devolve tudo comparado com o período imediatamente anterior de mesma duração.

-- Itens vendidos (inclusive os da venda cancelada, para contar o cancelamento no dia dele).
CREATE MATERIALIZED VIEW mv_dash_sale_line AS
  SELECT i.id AS sale_item_id, s.id AS sale_id, s.economic_group_id, s.branch_id,
         (s.sold_at AT TIME ZONE 'America/Sao_Paulo')::date AS day,
         (s.canceled_at AT TIME ZONE 'America/Sao_Paulo')::date AS canceled_day,
         COALESCE(i.seller_id, s.seller_id, s.sold_by) AS seller_id,
         i.product_id, p.category_id,
         COALESCE('c:' || cp.manufacturer_id::text, 'o:' || lower(btrim(p.own_manufacturer))) AS manufacturer_key,
         COALESCE(cm.name, btrim(p.own_manufacturer)) AS manufacturer_name,
         i.quantity, round(i.quantity * i.unit_price, 2) AS gross, i.discount, i.total,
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

-- Pagamentos das vendas que valem (o troco já descontado).
CREATE MATERIALIZED VIEW mv_dash_payment AS
  SELECT sp.id AS payment_id, s.id AS sale_id, s.economic_group_id, s.branch_id,
         (s.sold_at AT TIME ZONE 'America/Sao_Paulo')::date AS day, sp.method, sp.amount - sp.change_amount AS amount
    FROM sale s JOIN sale_payment sp ON sp.sale_id = s.id AND sp.deleted_at IS NULL
   WHERE s.deleted_at IS NULL
WITH DATA;
CREATE UNIQUE INDEX mv_dash_payment_key ON mv_dash_payment (payment_id);
CREATE INDEX mv_dash_payment_sale_idx ON mv_dash_payment (sale_id);
CREATE INDEX mv_dash_payment_day_idx ON mv_dash_payment (economic_group_id, day);

-- Itens comprados: notas lançadas no estoque, no dia do lançamento.
CREATE MATERIALIZED VIEW mv_dash_purchase_line AS
  SELECT it.id AS invoice_item_id, i.id AS invoice_id, i.economic_group_id, i.branch_id,
         (posted.at AT TIME ZONE 'America/Sao_Paulo')::date AS day, i.supplier_id,
         it.product_id, p.category_id,
         COALESCE('c:' || cp.manufacturer_id::text, 'o:' || lower(btrim(p.own_manufacturer))) AS manufacturer_key,
         COALESCE(cm.name, btrim(p.own_manufacturer)) AS manufacturer_name,
         it.quantity,
         it.products_value - it.discount_value + it.freight_value + it.insurance_value + it.other_value
           + it.ipi_value + it.st_value + it.fcp_st_value AS value
    FROM purchase_invoice i
    JOIN purchase_invoice_item it ON it.invoice_id = i.id AND it.deleted_at IS NULL
    JOIN LATERAL (
      SELECT max(e.created_at) AS at FROM purchase_invoice_event e
       WHERE e.invoice_id = i.id AND e.kind = 'posted' AND e.deleted_at IS NULL
    ) posted ON posted.at IS NOT NULL
    LEFT JOIN product p ON p.id = it.product_id
    LEFT JOIN catalog_product cp ON cp.id = p.catalog_product_id
    LEFT JOIN catalog_manufacturer cm ON cm.id = cp.manufacturer_id
   WHERE i.status = 'posted' AND i.deleted_at IS NULL
WITH DATA;
CREATE UNIQUE INDEX mv_dash_purchase_line_key ON mv_dash_purchase_line (invoice_item_id);
CREATE INDEX mv_dash_purchase_line_day_idx ON mv_dash_purchase_line (economic_group_id, day);

-- Itens devolvidos, no dia da devolução, com o vendedor e o produto da venda.
CREATE MATERIALIZED VIEW mv_dash_return_line AS
  SELECT ri.id AS return_item_id, r.id AS return_id, r.economic_group_id, r.branch_id,
         (r.returned_at AT TIME ZONE 'America/Sao_Paulo')::date AS day,
         COALESCE(si.seller_id, s.seller_id, s.sold_by) AS seller_id,
         si.product_id, p.category_id,
         COALESCE('c:' || cp.manufacturer_id::text, 'o:' || lower(btrim(p.own_manufacturer))) AS manufacturer_key,
         ri.quantity, ri.amount
    FROM sale_return r
    JOIN sale_return_item ri ON ri.sale_return_id = r.id AND ri.deleted_at IS NULL
    JOIN sale_item si ON si.id = ri.sale_item_id
    JOIN sale s ON s.id = si.sale_id
    JOIN product p ON p.id = si.product_id
    LEFT JOIN catalog_product cp ON cp.id = p.catalog_product_id
   WHERE r.deleted_at IS NULL
WITH DATA;
CREATE UNIQUE INDEX mv_dash_return_line_key ON mv_dash_return_line (return_item_id);
CREATE INDEX mv_dash_return_line_day_idx ON mv_dash_return_line (economic_group_id, day);

-- O app não lê as views materializadas direto (não têm RLS).
REVOKE ALL ON mv_dash_sale_line, mv_dash_payment, mv_dash_purchase_line, mv_dash_return_line FROM PUBLIC;

-- Quando os dados do painel foram atualizados.
CREATE TABLE dashboard_refresh (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  refreshed_at timestamptz NOT NULL DEFAULT now(),
  duration_ms integer NOT NULL CONSTRAINT dashboard_refresh_duration_check CHECK (duration_ms >= 0),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid
);
CREATE INDEX dashboard_refresh_at_idx ON dashboard_refresh (refreshed_at DESC);
CALL app.apply_table_standard('public.dashboard_refresh');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON dashboard_refresh
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns('refreshed_at', 'duration_ms');
-- Só a hora da atualização: não tem dado de ninguém.
CREATE POLICY dashboard_refresh_select ON dashboard_refresh FOR SELECT TO farmaerp_app USING (true);
CREATE VIEW v_dashboard_refresh WITH (security_invoker = true) AS SELECT * FROM dashboard_refresh WHERE deleted_at IS NULL;
GRANT SELECT ON dashboard_refresh, v_dashboard_refresh TO farmaerp_app;

CREATE FUNCTION app.require_dashboard_worker() RETURNS void
LANGUAGE plpgsql STABLE
SET search_path = ''
AS $$
BEGIN
  IF app.current_user_id() IS NOT NULL OR COALESCE(pg_catalog.current_setting('app.worker', true), '') <> 'dashboard' THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.'
      USING ERRCODE = 'FA002', DETAIL = 'Função da rotina do painel chamada fora dela.';
  END IF;
END;
$$;

-- Atualiza as views do painel (sem travar a leitura) e registra a hora.
CREATE FUNCTION app.refresh_dashboard() RETURNS timestamptz
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_start timestamptz := pg_catalog.clock_timestamp();
  v_at timestamptz;
BEGIN
  PERFORM app.require_dashboard_worker();
  REFRESH MATERIALIZED VIEW CONCURRENTLY public.mv_dash_sale_line;
  REFRESH MATERIALIZED VIEW CONCURRENTLY public.mv_dash_payment;
  REFRESH MATERIALIZED VIEW CONCURRENTLY public.mv_dash_purchase_line;
  REFRESH MATERIALIZED VIEW CONCURRENTLY public.mv_dash_return_line;
  INSERT INTO public.dashboard_refresh (refreshed_at, duration_ms)
  VALUES (v_start, GREATEST(0, (EXTRACT(EPOCH FROM pg_catalog.clock_timestamp() - v_start) * 1000)::integer))
  RETURNING refreshed_at INTO v_at;
  RETURN v_at;
END;
$$;

-- Linhas de uma tabela do painel: a chave, o nome e o valor nos dois períodos (as maiores do atual primeiro).
CREATE FUNCTION app.dashboard_rows(p_rows jsonb, p_limit integer) RETURNS jsonb
LANGUAGE sql IMMUTABLE
SET search_path = ''
AS $$
  SELECT COALESCE(pg_catalog.jsonb_agg(r.value ORDER BY (r.value ->> 'current')::numeric DESC, (r.value ->> 'previous')::numeric DESC, r.value ->> 'label'), '[]'::jsonb)
    FROM (SELECT value FROM pg_catalog.jsonb_array_elements(COALESCE(p_rows, '[]'::jsonb))
           ORDER BY (value ->> 'current')::numeric DESC, (value ->> 'previous')::numeric DESC, value ->> 'label' LIMIT p_limit) r
$$;

-- O painel do período, com os filtros (filial, vendedor, categoria, fabricante, produto, fornecedor e
-- forma de pagamento) e o período imediatamente anterior de mesma duração. Vendas com sales.view;
-- compras com purchases.view; a margem só quando quem pede vê as compras de todas as filiais das vendas.
CREATE FUNCTION app.dashboard(p_from date, p_to date, p_filters jsonb) RETURNS jsonb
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
       AND l.canceled_day IS NULL
       AND (f_seller IS NULL OR l.seller_id = f_seller) AND (f_category IS NULL OR l.category_id = f_category)
       AND (f_manufacturer IS NULL OR l.manufacturer_key = f_manufacturer) AND (f_product IS NULL OR l.product_id = f_product)
       AND (f_method IS NULL OR EXISTS (SELECT 1 FROM public.mv_dash_payment pm WHERE pm.sale_id = l.sale_id AND pm.method = f_method))
  ),
  cl AS (
    SELECT l.*, l.canceled_day >= p_from AS cur FROM public.mv_dash_sale_line l
     WHERE l.economic_group_id = v_group AND l.branch_id = ANY (v_sales) AND l.canceled_day BETWEEN v_prev_from AND p_to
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
    'can_sales', pg_catalog.cardinality(v_sales) > 0, 'can_purchases', pg_catalog.cardinality(v_purchases) > 0, 'can_cost', v_can_cost,
    'cards', pg_catalog.jsonb_build_object(
      'revenue', pg_catalog.jsonb_build_object('current', c.revenue, 'previous', pv.revenue),
      'sales', pg_catalog.jsonb_build_object('current', c.sales, 'previous', pv.sales),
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
                 'current', COALESCE(x.cur, 0), 'previous', x.prev, 'sales', x.sales))
          FROM (SELECT seller_id, pg_catalog.sum(total) FILTER (WHERE cur) AS cur, COALESCE(pg_catalog.sum(total) FILTER (WHERE NOT cur), 0) AS prev,
                       pg_catalog.count(DISTINCT sale_id) FILTER (WHERE cur) AS sales
                  FROM sl GROUP BY seller_id) x
          LEFT JOIN public.user_account u ON u.id = x.seller_id), 30),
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

REVOKE ALL ON FUNCTION app.dashboard(date, date, jsonb), app.refresh_dashboard() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.dashboard(date, date, jsonb), app.refresh_dashboard() TO farmaerp_app;
