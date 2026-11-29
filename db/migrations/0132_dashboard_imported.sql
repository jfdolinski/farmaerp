-- Up Migration

-- Painel com as notas importadas: as vendas (NFC-e e NF-e de venda), as compras e as devoluções de
-- cliente importadas contam no período como as feitas no sistema, pela data de emissão. Cada linha
-- das views do painel ganha a origem ('system' ou 'import') e o painel ganha o filtro de origem.
--   * Sem contar duas vezes: nota importada cuja chave já é de uma nota do sistema (NFC-e/NF-e do
--     PDV, NF-e da central, nota de compra lançada) fica de fora.
--   * Venda importada não tem vendedor: entra como "Sem vendedor" e só na meta da loja.
--   * Forma de pagamento da nota (tPag) traduzida para as do sistema; o que não tem equivalente
--     entra como "other" (Outros). "Sem pagamento" (90) não entra.
--   * Devolução importada: nota de devolução de cliente e a entrada própria com CFOP de devolução.
--   * Os itens que a importação não casou com produto ficam de fora das linhas, como já ficavam do
--     estoque.

-- Nota importada que é a mesma de uma nota do sistema (não conta duas vezes).
CREATE FUNCTION app.dashboard_known_key(p_access_key text) RETURNS boolean
LANGUAGE sql STABLE
SET search_path = ''
AS $$
  SELECT EXISTS (SELECT 1 FROM public.fiscal_document d WHERE d.access_key = p_access_key AND d.deleted_at IS NULL)
      OR EXISTS (SELECT 1 FROM public.central_nfe n WHERE n.access_key = p_access_key AND n.deleted_at IS NULL)
      OR EXISTS (SELECT 1 FROM public.purchase_invoice i WHERE i.access_key = p_access_key AND i.deleted_at IS NULL)
$$;

-- Forma de pagamento da nota (tPag) nas formas do sistema.
CREATE FUNCTION app.dashboard_payment_method(p_tpag text) RETURNS text
LANGUAGE sql IMMUTABLE
SET search_path = ''
AS $$
  SELECT CASE p_tpag
    WHEN '01' THEN 'cash' WHEN '03' THEN 'credit_card' WHEN '04' THEN 'debit_card' WHEN '05' THEN 'store_credit'
    WHEN '17' THEN 'pix' WHEN '20' THEN 'pix' WHEN '19' THEN 'cashback'
    ELSE 'other'
  END
$$;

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
         ), 2) AS cost,
         'system'::text AS origin
    FROM sale s
    JOIN sale_item i ON i.sale_id = s.id AND i.deleted_at IS NULL
    JOIN product p ON p.id = i.product_id
    LEFT JOIN catalog_product cp ON cp.id = p.catalog_product_id
    LEFT JOIN catalog_manufacturer cm ON cm.id = cp.manufacturer_id
   WHERE s.deleted_at IS NULL OR s.canceled_at IS NOT NULL
  UNION ALL
  SELECT i.id, s.id, s.economic_group_id, s.branch_id,
         (s.emitted_at AT TIME ZONE 'America/Sao_Paulo')::date,
         (s.canceled_at AT TIME ZONE 'America/Sao_Paulo')::date,
         NULL::uuid,
         i.product_id, p.category_id,
         COALESCE('c:' || cp.manufacturer_id::text, 'o:' || lower(btrim(p.own_manufacturer))),
         COALESCE(cm.name, btrim(p.own_manufacturer)),
         i.quantity, round(i.quantity * i.unit_price, 2), i.discount, i.total,
         (SELECT count(DISTINCT i2.product_id) FROM imported_sale_item i2 WHERE i2.imported_sale_id = s.id AND i2.deleted_at IS NULL),
         round(i.quantity * (
           SELECT pc.average_cost FROM product_cost pc
            WHERE pc.product_id = i.product_id AND pc.branch_id = s.branch_id AND pc.deleted_at IS NULL AND pc.created_at <= s.emitted_at
            ORDER BY pc.created_at DESC, pc.id DESC LIMIT 1
         ), 2),
         'import'
    FROM imported_sale s
    JOIN imported_sale_item i ON i.imported_sale_id = s.id AND i.deleted_at IS NULL
    JOIN product p ON p.id = i.product_id
    LEFT JOIN catalog_product cp ON cp.id = p.catalog_product_id
    LEFT JOIN catalog_manufacturer cm ON cm.id = cp.manufacturer_id
   WHERE s.deleted_at IS NULL AND NOT app.dashboard_known_key(s.access_key)
WITH DATA;
CREATE UNIQUE INDEX mv_dash_sale_line_key ON mv_dash_sale_line (sale_item_id);
CREATE INDEX mv_dash_sale_line_day_idx ON mv_dash_sale_line (economic_group_id, day);
CREATE INDEX mv_dash_sale_line_canceled_idx ON mv_dash_sale_line (economic_group_id, canceled_day) WHERE canceled_day IS NOT NULL;
CREATE INDEX mv_dash_sale_line_sale_idx ON mv_dash_sale_line (sale_id);

-- Pagamentos que valem (troco descontado; na nota importada o troco sai do primeiro pagamento em dinheiro).
DROP MATERIALIZED VIEW mv_dash_payment;
CREATE MATERIALIZED VIEW mv_dash_payment AS
  SELECT sp.id AS payment_id, s.id AS sale_id, s.economic_group_id, s.branch_id,
         (s.sold_at AT TIME ZONE 'America/Sao_Paulo')::date AS day, sp.method, sp.amount - sp.change_amount AS amount,
         'system'::text AS origin
    FROM sale s JOIN sale_payment sp ON sp.sale_id = s.id AND sp.deleted_at IS NULL
   WHERE s.deleted_at IS NULL
  UNION ALL
  SELECT x.id, x.sale_id, x.economic_group_id, x.branch_id, x.day, app.dashboard_payment_method(x.method),
         x.amount - CASE WHEN x.method = '01' AND x.cash_order = 1 THEN LEAST(x.change_amount, x.amount) ELSE 0 END,
         'import'
    FROM (
      SELECT sp.id, s.id AS sale_id, s.economic_group_id, s.branch_id, (s.emitted_at AT TIME ZONE 'America/Sao_Paulo')::date AS day,
             sp.method, sp.amount, s.change_amount,
             row_number() OVER (PARTITION BY s.id, sp.method = '01' ORDER BY sp.id) AS cash_order
        FROM imported_sale s JOIN imported_sale_payment sp ON sp.imported_sale_id = s.id AND sp.deleted_at IS NULL
       WHERE s.deleted_at IS NULL AND s.canceled_at IS NULL AND sp.method <> '90' AND NOT app.dashboard_known_key(s.access_key)
    ) x
WITH DATA;
CREATE UNIQUE INDEX mv_dash_payment_key ON mv_dash_payment (payment_id);
CREATE INDEX mv_dash_payment_sale_idx ON mv_dash_payment (sale_id);
CREATE INDEX mv_dash_payment_day_idx ON mv_dash_payment (economic_group_id, day);

-- Itens comprados: notas lançadas (no dia do lançamento) e notas de compra importadas (na emissão).
DROP MATERIALIZED VIEW mv_dash_purchase_line;
CREATE MATERIALIZED VIEW mv_dash_purchase_line AS
  SELECT it.id AS invoice_item_id, i.id AS invoice_id, i.economic_group_id, i.branch_id,
         (posted.at AT TIME ZONE 'America/Sao_Paulo')::date AS day, i.supplier_id,
         it.product_id, p.category_id,
         COALESCE('c:' || cp.manufacturer_id::text, 'o:' || lower(btrim(p.own_manufacturer))) AS manufacturer_key,
         COALESCE(cm.name, btrim(p.own_manufacturer)) AS manufacturer_name,
         it.quantity,
         it.products_value - it.discount_value + it.freight_value + it.insurance_value + it.other_value
           + it.ipi_value + it.st_value + it.fcp_st_value AS value,
         'system'::text AS origin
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
  UNION ALL
  SELECT it.id, n.id, n.economic_group_id, n.branch_id,
         (n.emitted_at AT TIME ZONE 'America/Sao_Paulo')::date, n.supplier_id,
         it.product_id, p.category_id,
         COALESCE('c:' || cp.manufacturer_id::text, 'o:' || lower(btrim(p.own_manufacturer))),
         COALESCE(cm.name, btrim(p.own_manufacturer)),
         it.quantity, it.total,
         'import'
    FROM imported_stock_note n
    JOIN imported_stock_note_item it ON it.note_id = n.id AND it.deleted_at IS NULL
    LEFT JOIN product p ON p.id = it.product_id
    LEFT JOIN catalog_product cp ON cp.id = p.catalog_product_id
    LEFT JOIN catalog_manufacturer cm ON cm.id = cp.manufacturer_id
   WHERE n.kind = 'purchase' AND n.deleted_at IS NULL AND n.canceled_at IS NULL
     AND NOT app.dashboard_known_key(n.access_key)
WITH DATA;
CREATE UNIQUE INDEX mv_dash_purchase_line_key ON mv_dash_purchase_line (invoice_item_id);
CREATE INDEX mv_dash_purchase_line_day_idx ON mv_dash_purchase_line (economic_group_id, day);

-- Itens devolvidos: devoluções do sistema (com o vendedor e o produto da venda) e as importadas
-- (devolução de cliente; entrada própria só nos itens com CFOP de devolução), sem vendedor.
DROP MATERIALIZED VIEW mv_dash_return_line;
CREATE MATERIALIZED VIEW mv_dash_return_line AS
  SELECT ri.id AS return_item_id, r.id AS return_id, r.economic_group_id, r.branch_id,
         (r.returned_at AT TIME ZONE 'America/Sao_Paulo')::date AS day,
         COALESCE(si.seller_id, s.seller_id, s.sold_by) AS seller_id,
         si.product_id, p.category_id,
         COALESCE('c:' || cp.manufacturer_id::text, 'o:' || lower(btrim(p.own_manufacturer))) AS manufacturer_key,
         ri.quantity, ri.amount,
         'system'::text AS origin
    FROM sale_return r
    JOIN sale_return_item ri ON ri.sale_return_id = r.id AND ri.deleted_at IS NULL
    JOIN sale_item si ON si.id = ri.sale_item_id
    JOIN sale s ON s.id = si.sale_id
    JOIN product p ON p.id = si.product_id
    LEFT JOIN catalog_product cp ON cp.id = p.catalog_product_id
   WHERE r.deleted_at IS NULL
  UNION ALL
  SELECT it.id, n.id, n.economic_group_id, n.branch_id,
         (n.emitted_at AT TIME ZONE 'America/Sao_Paulo')::date,
         NULL::uuid,
         it.product_id, p.category_id,
         COALESCE('c:' || cp.manufacturer_id::text, 'o:' || lower(btrim(p.own_manufacturer))),
         it.quantity, it.total,
         'import'
    FROM imported_stock_note n
    JOIN imported_stock_note_item it ON it.note_id = n.id AND it.deleted_at IS NULL
    JOIN product p ON p.id = it.product_id
    LEFT JOIN catalog_product cp ON cp.id = p.catalog_product_id
   WHERE n.deleted_at IS NULL AND n.canceled_at IS NULL
     AND (n.kind = 'customer_return' OR (n.kind = 'own_entry' AND app.import_cfop_kind(it.cfop) = 'return'))
     AND NOT app.dashboard_known_key(n.access_key)
WITH DATA;
CREATE UNIQUE INDEX mv_dash_return_line_key ON mv_dash_return_line (return_item_id);
CREATE INDEX mv_dash_return_line_day_idx ON mv_dash_return_line (economic_group_id, day);

-- Vendas (cabeçalho) para clientes, metas e horários: as importadas, sem vendedor, pela emissão.
DROP MATERIALIZED VIEW mv_dash_customer_sale;
CREATE MATERIALIZED VIEW mv_dash_customer_sale AS
  SELECT s.id AS sale_id, s.economic_group_id, s.branch_id, s.customer_id,
         COALESCE(s.seller_id, s.sold_by) AS seller_id,
         (s.sold_at AT TIME ZONE 'America/Sao_Paulo')::date AS day,
         EXTRACT(ISODOW FROM s.sold_at AT TIME ZONE 'America/Sao_Paulo')::smallint AS weekday,
         EXTRACT(HOUR FROM s.sold_at AT TIME ZONE 'America/Sao_Paulo')::smallint AS hour,
         s.total,
         'system'::text AS origin
    FROM sale s
   WHERE s.deleted_at IS NULL AND s.canceled_at IS NULL
  UNION ALL
  SELECT s.id, s.economic_group_id, s.branch_id, s.customer_id, NULL::uuid,
         (s.emitted_at AT TIME ZONE 'America/Sao_Paulo')::date,
         EXTRACT(ISODOW FROM s.emitted_at AT TIME ZONE 'America/Sao_Paulo')::smallint,
         EXTRACT(HOUR FROM s.emitted_at AT TIME ZONE 'America/Sao_Paulo')::smallint,
         s.total,
         'import'
    FROM imported_sale s
   WHERE s.deleted_at IS NULL AND s.canceled_at IS NULL AND NOT app.dashboard_known_key(s.access_key)
WITH DATA;
CREATE UNIQUE INDEX mv_dash_customer_sale_key ON mv_dash_customer_sale (sale_id);
CREATE INDEX mv_dash_customer_sale_day_idx ON mv_dash_customer_sale (economic_group_id, day);
CREATE INDEX mv_dash_customer_sale_customer_idx ON mv_dash_customer_sale (customer_id, day) WHERE customer_id IS NOT NULL;

REVOKE ALL ON mv_dash_sale_line, mv_dash_payment, mv_dash_purchase_line, mv_dash_return_line, mv_dash_customer_sale FROM PUBLIC;
REVOKE ALL ON FUNCTION app.dashboard_known_key(text), app.dashboard_payment_method(text) FROM PUBLIC;

-- Giro do estoque com as vendas importadas.
DROP MATERIALIZED VIEW mv_dash_stock;
CREATE MATERIALIZED VIEW mv_dash_stock AS
  SELECT b.economic_group_id, b.branch_id, b.product_id, p.display_name AS product_name, p.category_id,
         COALESCE('c:' || cp.manufacturer_id::text, 'o:' || lower(btrim(p.own_manufacturer))) AS manufacturer_key,
         COALESCE(cm.name, btrim(p.own_manufacturer)) AS manufacturer_name,
         b.quantity,
         CASE WHEN b.quantity > 0 THEN round(b.quantity * cost.average_cost, 2) END AS cost_value,
         CASE WHEN b.quantity > 0 THEN round(b.quantity * app.effective_price(b.product_id, b.branch_id), 2) END AS price_value,
         sold.last_day AS last_sale_day,
         COALESCE(sold.quantity_30d, 0) AS sold_30d
    FROM (SELECT sb.economic_group_id, sb.branch_id, sb.product_id, sum(sb.quantity) AS quantity
            FROM stock_balance sb WHERE sb.deleted_at IS NULL
           GROUP BY sb.economic_group_id, sb.branch_id, sb.product_id) b
    JOIN product p ON p.id = b.product_id AND p.deleted_at IS NULL
    LEFT JOIN catalog_product cp ON cp.id = p.catalog_product_id
    LEFT JOIN catalog_manufacturer cm ON cm.id = cp.manufacturer_id
    LEFT JOIN LATERAL (
      SELECT pc.average_cost FROM product_cost pc
       WHERE pc.product_id = b.product_id AND pc.branch_id = b.branch_id AND pc.deleted_at IS NULL
       ORDER BY pc.created_at DESC, pc.id DESC LIMIT 1
    ) cost ON true
    LEFT JOIN LATERAL (
      SELECT max((v.at AT TIME ZONE 'America/Sao_Paulo')::date) AS last_day,
             sum(v.quantity) FILTER (WHERE v.at >= now() - interval '30 days') AS quantity_30d
        FROM (SELECT s.sold_at AS at, i.quantity
                FROM sale_item i JOIN sale s ON s.id = i.sale_id AND s.deleted_at IS NULL
               WHERE i.product_id = b.product_id AND s.branch_id = b.branch_id AND i.deleted_at IS NULL
              UNION ALL
              SELECT s.emitted_at, i.quantity
                FROM imported_sale_item i JOIN imported_sale s ON s.id = i.imported_sale_id AND s.deleted_at IS NULL AND s.canceled_at IS NULL
               WHERE i.product_id = b.product_id AND s.branch_id = b.branch_id AND i.deleted_at IS NULL
                 AND NOT app.dashboard_known_key(s.access_key)) v
    ) sold ON true
WITH DATA;
CREATE UNIQUE INDEX mv_dash_stock_key ON mv_dash_stock (branch_id, product_id);
CREATE INDEX mv_dash_stock_group_idx ON mv_dash_stock (economic_group_id);
REVOKE ALL ON mv_dash_stock FROM PUBLIC;

-- ===== Funções do painel com o filtro de origem =====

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
  IF f_origin IS NOT NULL AND f_origin NOT IN ('system', 'import') THEN
    RAISE EXCEPTION 'Alguns dados informados são inválidos.' USING ERRCODE = 'FA005', DETAIL = 'Origem do painel.';
  END IF;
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
       AND l.canceled_day IS NULL AND (NOT f_single OR l.sale_products = 1) AND (f_origin IS NULL OR l.origin = f_origin)
       AND (f_seller IS NULL OR l.seller_id = f_seller) AND (f_category IS NULL OR l.category_id = f_category)
       AND (f_manufacturer IS NULL OR l.manufacturer_key = f_manufacturer) AND (f_product IS NULL OR l.product_id = f_product)
       AND (f_method IS NULL OR EXISTS (SELECT 1 FROM public.mv_dash_payment pm WHERE pm.sale_id = l.sale_id AND pm.method = f_method))
  ),
  cl AS (
    SELECT l.*, l.canceled_day >= p_from AS cur FROM public.mv_dash_sale_line l
     WHERE l.economic_group_id = v_group AND l.branch_id = ANY (v_sales) AND l.canceled_day BETWEEN v_prev_from AND p_to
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
     WHERE l.economic_group_id = v_group AND l.branch_id = ANY (v_purchases) AND l.day BETWEEN v_prev_from AND p_to
       AND (f_supplier IS NULL OR l.supplier_id = f_supplier) AND (f_origin IS NULL OR l.origin = f_origin) AND (f_category IS NULL OR l.category_id = f_category)
       AND (f_manufacturer IS NULL OR l.manufacturer_key = f_manufacturer) AND (f_product IS NULL OR l.product_id = f_product)
  ),
  rl AS (
    SELECT l.*, l.day >= p_from AS cur FROM public.mv_dash_return_line l
     WHERE l.economic_group_id = v_group AND l.branch_id = ANY (v_sales) AND l.day BETWEEN v_prev_from AND p_to AND (f_origin IS NULL OR l.origin = f_origin)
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
  RETURN v_result;
END;
$$;

CREATE OR REPLACE FUNCTION app.dashboard_customers(p_from date, p_to date, p_filters jsonb) RETURNS jsonb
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
  v_branches uuid[];
  v_result jsonb;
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
       AND (f_seller IS NULL OR x.seller_id = f_seller) AND (f_origin IS NULL OR x.origin = f_origin)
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

CREATE OR REPLACE FUNCTION app.dashboard_hours(p_from date, p_to date, p_filters jsonb) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_group uuid := app.current_user_group();
  f jsonb := COALESCE(p_filters, '{}'::jsonb);
  -- Origem: 'system' (feito no sistema) ou 'import' (nota importada); vazio: todas.
  f_origin text := NULLIF(f ->> 'origin', '');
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
  RETURN pg_catalog.jsonb_build_object(
    'period', pg_catalog.jsonb_build_object('from', p_from, 'to', p_to),
    'cells', COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('weekday', c.weekday, 'hour', c.hour, 'revenue', c.revenue, 'sales', c.sales)
                                  ORDER BY c.weekday, c.hour)
        FROM (SELECT x.weekday, x.hour, pg_catalog.sum(x.total) AS revenue, pg_catalog.count(*) AS sales
                FROM public.mv_dash_customer_sale x
               WHERE x.economic_group_id = v_group AND x.branch_id = ANY (v_branches) AND x.day BETWEEN p_from AND p_to
                 AND (f_seller IS NULL OR x.seller_id = f_seller) AND (f_origin IS NULL OR x.origin = f_origin)
               GROUP BY x.weekday, x.hour) c), '[]'::jsonb),
    'weekdays', (
      SELECT pg_catalog.jsonb_object_agg(w.weekday, w.days)
        FROM (SELECT EXTRACT(ISODOW FROM d)::int AS weekday, pg_catalog.count(*) AS days
                FROM pg_catalog.generate_series(p_from, p_to, interval '1 day') AS d GROUP BY 1) w));
END;
$$;
