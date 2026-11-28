-- Up Migration

-- Painel, parte 3: estoque. O estoque é uma foto de agora, então a rotina do painel (a cada 15
-- minutos) também guarda a foto do dia por filial, categoria e fabricante; a comparação com o período
-- anterior usa a foto do último dia de cada período. A comparação aparece à medida que as fotos se
-- acumulam (antes delas, vem vazia).
--
-- Produto parado: com saldo e 90 dias ou mais sem venda na filial. Ruptura: sem saldo e com venda
-- nos últimos 30 dias. Cobertura: quantos dias o estoque (a preço de venda) dura no ritmo de venda
-- do período. Giro: custo das vendas do período ÷ estoque a custo no fim do período.
-- Quem vê: stock.view na filial. O custo só para quem vê as compras de todas as filiais mostradas.

-- Saldo por produto e filial, com o custo médio e o preço de agora, e quando vendeu por último.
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
      SELECT max((s.sold_at AT TIME ZONE 'America/Sao_Paulo')::date) AS last_day,
             sum(i.quantity) FILTER (WHERE s.sold_at >= now() - interval '30 days') AS quantity_30d
        FROM sale_item i JOIN sale s ON s.id = i.sale_id AND s.deleted_at IS NULL
       WHERE i.product_id = b.product_id AND s.branch_id = b.branch_id AND i.deleted_at IS NULL
    ) sold ON true
WITH DATA;
CREATE UNIQUE INDEX mv_dash_stock_key ON mv_dash_stock (branch_id, product_id);
CREATE INDEX mv_dash_stock_group_idx ON mv_dash_stock (economic_group_id);

-- Lotes com saldo, com a validade.
CREATE MATERIALIZED VIEW mv_dash_batch AS
  SELECT sb.economic_group_id, sb.branch_id, sb.product_id, sb.batch_id, pb.batch_number, pb.expires_on,
         p.display_name AS product_name, p.category_id,
         COALESCE('c:' || cp.manufacturer_id::text, 'o:' || lower(btrim(p.own_manufacturer))) AS manufacturer_key,
         sb.quantity,
         round(sb.quantity * (
           SELECT pc.average_cost FROM product_cost pc
            WHERE pc.product_id = sb.product_id AND pc.branch_id = sb.branch_id AND pc.deleted_at IS NULL
            ORDER BY pc.created_at DESC, pc.id DESC LIMIT 1
         ), 2) AS cost_value
    FROM stock_balance sb
    JOIN product_batch pb ON pb.id = sb.batch_id AND pb.deleted_at IS NULL
    JOIN product p ON p.id = sb.product_id AND p.deleted_at IS NULL
    LEFT JOIN catalog_product cp ON cp.id = p.catalog_product_id
    LEFT JOIN catalog_manufacturer cm ON cm.id = cp.manufacturer_id
   WHERE sb.deleted_at IS NULL AND sb.quantity > 0
WITH DATA;
CREATE UNIQUE INDEX mv_dash_batch_key ON mv_dash_batch (branch_id, product_id, batch_id);
CREATE INDEX mv_dash_batch_expires_idx ON mv_dash_batch (economic_group_id, expires_on);

REVOKE ALL ON mv_dash_stock, mv_dash_batch FROM PUBLIC;

-- Foto do estoque do dia, por filial, categoria e fabricante (a do dia é refeita a cada atualização).
CREATE TABLE dashboard_stock_day (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  branch_id uuid NOT NULL REFERENCES branch (id),
  day date NOT NULL,
  category_id uuid,
  manufacturer_key text CONSTRAINT dashboard_stock_day_manufacturer_check CHECK (length(manufacturer_key) <= 250),
  cost_value numeric(17, 2) NOT NULL DEFAULT 0,
  price_value numeric(17, 2) NOT NULL DEFAULT 0,
  products_with_stock integer NOT NULL DEFAULT 0 CONSTRAINT dashboard_stock_day_products_check CHECK (products_with_stock >= 0),
  rupture integer NOT NULL DEFAULT 0 CONSTRAINT dashboard_stock_day_rupture_check CHECK (rupture >= 0),
  stopped integer NOT NULL DEFAULT 0 CONSTRAINT dashboard_stock_day_stopped_check CHECK (stopped >= 0),
  stopped_value numeric(17, 2) NOT NULL DEFAULT 0,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid
);
CREATE UNIQUE INDEX dashboard_stock_day_key ON dashboard_stock_day (
  day, branch_id, COALESCE(category_id, '00000000-0000-0000-0000-000000000000'::uuid), COALESCE(manufacturer_key, '')
) WHERE deleted_at IS NULL;
CREATE INDEX dashboard_stock_day_economic_group_id_idx ON dashboard_stock_day (economic_group_id, day);
CREATE INDEX dashboard_stock_day_branch_id_idx ON dashboard_stock_day (branch_id);
CALL app.apply_table_standard('public.dashboard_stock_day');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON dashboard_stock_day
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns('economic_group_id', 'branch_id', 'day', 'category_id', 'manufacturer_key');
-- O app lê só pela função do painel.
CREATE POLICY dashboard_stock_day_select ON dashboard_stock_day FOR SELECT TO farmaerp_app USING (false);
CREATE VIEW v_dashboard_stock_day WITH (security_invoker = true) AS SELECT * FROM dashboard_stock_day WHERE deleted_at IS NULL;
GRANT SELECT ON dashboard_stock_day, v_dashboard_stock_day TO farmaerp_app;

-- Atualiza as views do painel (sem travar a leitura), refaz a foto do estoque de hoje e registra a hora.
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

-- A aba Estoque do painel. Os filtros de filial, categoria, fabricante e produto valem; vendedor,
-- fornecedor e forma de pagamento não se aplicam ao estoque.
CREATE FUNCTION app.dashboard_stock(p_from date, p_to date, p_filters jsonb) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_group uuid := app.current_user_group();
  v_today date := (pg_catalog.now() AT TIME ZONE 'America/Sao_Paulo')::date;
  v_days integer;
  v_prev_to date;
  v_prev_from date;
  f jsonb := COALESCE(p_filters, '{}'::jsonb);
  f_branch uuid;
  f_category uuid;
  f_product uuid;
  f_manufacturer text := NULLIF(f ->> 'manufacturer', '');
  v_branches uuid[];
  v_can_cost boolean;
  v_cur_day date;
  v_result jsonb;
BEGIN
  BEGIN
    f_branch := NULLIF(f ->> 'branch', '')::uuid;
    f_category := NULLIF(f ->> 'category', '')::uuid;
    f_product := NULLIF(f ->> 'product', '')::uuid;
  EXCEPTION WHEN invalid_text_representation THEN
    RAISE EXCEPTION 'Alguns dados informados são inválidos.' USING ERRCODE = 'FA005', DETAIL = 'Filtro do painel.';
  END;
  IF p_from IS NULL OR p_to IS NULL OR p_to < p_from OR p_to - p_from > 366 THEN
    RAISE EXCEPTION 'O período do painel é inválido.' USING ERRCODE = 'FA620', DETAIL = pg_catalog.format('%s a %s.', p_from, p_to);
  END IF;
  v_days := p_to - p_from + 1;
  v_prev_to := p_from - 1;
  v_prev_from := p_from - v_days;
  -- O fim do período atual: hoje (estoque de agora) ou o dia escolhido no passado (a foto dele).
  v_cur_day := LEAST(p_to, v_today);

  SELECT COALESCE(pg_catalog.array_agg(b) FILTER (WHERE app.has_permission('stock.view', b)), '{}'),
         COALESCE(pg_catalog.bool_and(app.has_permission('purchases.view', b)) FILTER (WHERE app.has_permission('stock.view', b)), false)
    INTO v_branches, v_can_cost
    FROM pg_catalog.unnest(app.allowed_branch_ids()) AS b
   WHERE f_branch IS NULL OR b = f_branch;
  IF pg_catalog.cardinality(v_branches) = 0 THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.' USING ERRCODE = 'FA002', DETAIL = 'Painel: sem estoque.';
  END IF;

  WITH
  st AS (
    SELECT s.* FROM public.mv_dash_stock s
     WHERE s.economic_group_id = v_group AND s.branch_id = ANY (v_branches)
       AND (f_category IS NULL OR s.category_id = f_category)
       AND (f_manufacturer IS NULL OR s.manufacturer_key = f_manufacturer)
       AND (f_product IS NULL OR s.product_id = f_product)
  ),
  -- Fotos dos dias: a do fim de cada período (o filtro de produto não tem foto: fica sem comparação).
  snap AS (
    SELECT d.day, sum(d.cost_value) AS cost_value, sum(d.price_value) AS price_value,
           sum(d.products_with_stock) AS products_with_stock, sum(d.rupture) AS rupture,
           sum(d.stopped) AS stopped, sum(d.stopped_value) AS stopped_value
      FROM public.dashboard_stock_day d
     WHERE d.economic_group_id = v_group AND d.deleted_at IS NULL AND d.branch_id = ANY (v_branches)
       AND d.day IN (v_cur_day, v_prev_to) AND f_product IS NULL
       AND (f_category IS NULL OR d.category_id = f_category)
       AND (f_manufacturer IS NULL OR d.manufacturer_key = f_manufacturer)
     GROUP BY d.day
  ),
  -- Agora (fim de período hoje ou depois) ou a foto do dia escolhido.
  cur AS (
    SELECT CASE WHEN v_cur_day = v_today THEN (SELECT COALESCE(sum(st.cost_value), 0) FROM st) ELSE (SELECT s.cost_value FROM snap s WHERE s.day = v_cur_day) END AS cost_value,
           CASE WHEN v_cur_day = v_today THEN (SELECT COALESCE(sum(st.price_value), 0) FROM st) ELSE (SELECT s.price_value FROM snap s WHERE s.day = v_cur_day) END AS price_value,
           CASE WHEN v_cur_day = v_today THEN (SELECT count(*) FILTER (WHERE st.quantity > 0) FROM st) ELSE (SELECT s.products_with_stock FROM snap s WHERE s.day = v_cur_day) END AS products_with_stock,
           CASE WHEN v_cur_day = v_today THEN (SELECT count(*) FILTER (WHERE st.quantity <= 0 AND st.sold_30d > 0) FROM st) ELSE (SELECT s.rupture FROM snap s WHERE s.day = v_cur_day) END AS rupture,
           CASE WHEN v_cur_day = v_today THEN (SELECT count(*) FILTER (WHERE st.quantity > 0 AND (st.last_sale_day IS NULL OR st.last_sale_day <= v_today - 90)) FROM st) ELSE (SELECT s.stopped FROM snap s WHERE s.day = v_cur_day) END AS stopped,
           CASE WHEN v_cur_day = v_today THEN (SELECT COALESCE(sum(st.cost_value) FILTER (WHERE st.quantity > 0 AND (st.last_sale_day IS NULL OR st.last_sale_day <= v_today - 90)), 0) FROM st) ELSE (SELECT s.stopped_value FROM snap s WHERE s.day = v_cur_day) END AS stopped_value
  ),
  prev AS (SELECT s.* FROM snap s WHERE s.day = v_prev_to),
  -- Vendas dos dois períodos (para a cobertura e o giro), com os mesmos filtros do estoque.
  sold AS (
    SELECT sum(l.total) FILTER (WHERE l.day >= p_from) AS revenue, sum(l.total) FILTER (WHERE l.day < p_from) AS previous_revenue,
           sum(l.cost) FILTER (WHERE l.day >= p_from) AS cost, sum(l.cost) FILTER (WHERE l.day < p_from) AS previous_cost
      FROM public.mv_dash_sale_line l
     WHERE l.economic_group_id = v_group AND l.branch_id = ANY (v_branches) AND l.day BETWEEN v_prev_from AND p_to
       AND l.canceled_day IS NULL
       AND (f_category IS NULL OR l.category_id = f_category)
       AND (f_manufacturer IS NULL OR l.manufacturer_key = f_manufacturer)
       AND (f_product IS NULL OR l.product_id = f_product)
  ),
  bt AS (
    SELECT b.*, b.expires_on - v_today AS days_left FROM public.mv_dash_batch b
     WHERE b.economic_group_id = v_group AND b.branch_id = ANY (v_branches) AND b.expires_on <= v_today + 90
       AND (f_category IS NULL OR b.category_id = f_category)
       AND (f_manufacturer IS NULL OR b.manufacturer_key = f_manufacturer)
       AND (f_product IS NULL OR b.product_id = f_product)
  ),
  names AS (
    SELECT br.id, br.name FROM public.branch br WHERE br.id = ANY (v_branches)
  )
  SELECT pg_catalog.jsonb_build_object(
    'period', pg_catalog.jsonb_build_object('from', p_from, 'to', p_to, 'stock_day', v_cur_day),
    'previous', pg_catalog.jsonb_build_object('from', v_prev_from, 'to', v_prev_to),
    'refreshed_at', (SELECT pg_catalog.max(r.refreshed_at) FROM public.dashboard_refresh r WHERE r.deleted_at IS NULL),
    'can_cost', v_can_cost,
    'cards', pg_catalog.jsonb_build_object(
      'cost_value', CASE WHEN v_can_cost THEN pg_catalog.jsonb_build_object('current', cur.cost_value, 'previous', prev.cost_value) END,
      'price_value', pg_catalog.jsonb_build_object('current', cur.price_value, 'previous', prev.price_value),
      'products_with_stock', pg_catalog.jsonb_build_object('current', cur.products_with_stock, 'previous', prev.products_with_stock),
      'rupture', pg_catalog.jsonb_build_object('current', cur.rupture, 'previous', prev.rupture),
      'stopped', pg_catalog.jsonb_build_object('current', cur.stopped, 'previous', prev.stopped,
        'current_value', CASE WHEN v_can_cost THEN cur.stopped_value END, 'previous_value', CASE WHEN v_can_cost THEN prev.stopped_value END),
      -- Dias que o estoque dura no ritmo de venda do período (a preço de venda).
      'coverage_days', pg_catalog.jsonb_build_object(
        'current', CASE WHEN COALESCE(sold.revenue, 0) > 0 THEN round(cur.price_value / (sold.revenue / v_days), 1) END,
        'previous', CASE WHEN COALESCE(sold.previous_revenue, 0) > 0 AND prev.price_value IS NOT NULL
                         THEN round(prev.price_value / (sold.previous_revenue / v_days), 1) END),
      'turnover', CASE WHEN v_can_cost THEN pg_catalog.jsonb_build_object(
        'current', CASE WHEN COALESCE(cur.cost_value, 0) > 0 THEN round(COALESCE(sold.cost, 0) / cur.cost_value, 2) END,
        'previous', CASE WHEN COALESCE(prev.cost_value, 0) > 0 THEN round(COALESCE(sold.previous_cost, 0) / prev.cost_value, 2) END) END,
      'expiring', pg_catalog.jsonb_build_object(
        'expired', (SELECT count(*) FROM bt WHERE bt.days_left < 0),
        'd30', (SELECT count(*) FROM bt WHERE bt.days_left BETWEEN 0 AND 30),
        'd60', (SELECT count(*) FROM bt WHERE bt.days_left BETWEEN 31 AND 60),
        'd90', (SELECT count(*) FROM bt WHERE bt.days_left BETWEEN 61 AND 90),
        'value', CASE WHEN v_can_cost THEN (SELECT COALESCE(sum(bt.cost_value), 0) FROM bt) END)
    ),
    'tables', pg_catalog.jsonb_build_object(
      -- Sem estoque e vendendo: os que mais venderam nos últimos 30 dias primeiro.
      'rupture', COALESCE((
        SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                 'product_id', r.product_id, 'product_name', r.product_name, 'branch_id', r.branch_id, 'branch_name', n.name,
                 'quantity', r.quantity, 'sold_30d', r.sold_30d, 'last_sale_day', r.last_sale_day)
                 ORDER BY r.sold_30d DESC, r.product_name)
          FROM (SELECT * FROM st WHERE st.quantity <= 0 AND st.sold_30d > 0 ORDER BY st.sold_30d DESC, st.product_name LIMIT 30) r
          JOIN names n ON n.id = r.branch_id), '[]'::jsonb),
      -- Com saldo e sem venda há 30 dias ou mais, nas faixas (o parado é a partir de 90).
      'stopped', COALESCE((
        SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                 'product_id', r.product_id, 'product_name', r.product_name, 'branch_id', r.branch_id, 'branch_name', n.name,
                 'quantity', r.quantity, 'last_sale_day', r.last_sale_day, 'days', r.days, 'band', r.band,
                 'cost_value', CASE WHEN v_can_cost THEN r.cost_value END, 'price_value', r.price_value)
                 ORDER BY r.value_order DESC NULLS LAST, r.product_name)
          FROM (SELECT st.*, v_today - st.last_sale_day AS days,
                       CASE WHEN st.last_sale_day IS NULL OR st.last_sale_day <= v_today - 180 THEN 180
                            WHEN st.last_sale_day <= v_today - 90 THEN 90
                            WHEN st.last_sale_day <= v_today - 60 THEN 60 ELSE 30 END AS band,
                       CASE WHEN v_can_cost THEN st.cost_value ELSE st.price_value END AS value_order
                  FROM st WHERE st.quantity > 0 AND (st.last_sale_day IS NULL OR st.last_sale_day <= v_today - 30)
                 ORDER BY CASE WHEN v_can_cost THEN st.cost_value ELSE st.price_value END DESC NULLS LAST, st.product_name LIMIT 50) r
          JOIN names n ON n.id = r.branch_id), '[]'::jsonb),
      'stopped_bands', (
        SELECT pg_catalog.jsonb_build_object(
                 'd30', count(*) FILTER (WHERE st.last_sale_day > v_today - 60),
                 'd60', count(*) FILTER (WHERE st.last_sale_day <= v_today - 60 AND st.last_sale_day > v_today - 90),
                 'd90', count(*) FILTER (WHERE st.last_sale_day <= v_today - 90 AND st.last_sale_day > v_today - 180),
                 'd180', count(*) FILTER (WHERE st.last_sale_day IS NULL OR st.last_sale_day <= v_today - 180))
          FROM st WHERE st.quantity > 0 AND (st.last_sale_day IS NULL OR st.last_sale_day <= v_today - 30)),
      -- Lotes vencidos e vencendo em até 90 dias, dos que vencem antes.
      'expiring', COALESCE((
        SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                 'product_id', r.product_id, 'product_name', r.product_name, 'branch_id', r.branch_id, 'branch_name', n.name,
                 'batch_number', r.batch_number, 'expires_on', r.expires_on, 'days_left', r.days_left, 'quantity', r.quantity,
                 'cost_value', CASE WHEN v_can_cost THEN r.cost_value END)
                 ORDER BY r.expires_on, r.product_name)
          FROM (SELECT * FROM bt ORDER BY bt.expires_on, bt.product_name LIMIT 50) r
          JOIN names n ON n.id = r.branch_id), '[]'::jsonb),
      -- Valor em estoque por categoria e por fabricante (a custo, ou a preço para quem não vê o custo).
      'categories', app.dashboard_rows((
        SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                 'key', g.category_id, 'label', COALESCE(c.name, 'Sem categoria'), 'current', g.current, 'previous', g.previous))
          FROM (SELECT x.category_id, sum(x.current) AS current, sum(x.previous) AS previous FROM (
                  SELECT st.category_id, CASE WHEN v_can_cost THEN st.cost_value ELSE st.price_value END AS current, NULL::numeric AS previous FROM st
                  UNION ALL
                  SELECT d.category_id, NULL, CASE WHEN v_can_cost THEN d.cost_value ELSE d.price_value END
                    FROM public.dashboard_stock_day d
                   WHERE d.economic_group_id = v_group AND d.deleted_at IS NULL AND d.branch_id = ANY (v_branches) AND d.day = v_prev_to
                     AND f_product IS NULL AND (f_category IS NULL OR d.category_id = f_category)
                     AND (f_manufacturer IS NULL OR d.manufacturer_key = f_manufacturer)) x
                 GROUP BY x.category_id) g
          LEFT JOIN public.product_category c ON c.id = g.category_id
         WHERE COALESCE(g.current, 0) > 0 OR COALESCE(g.previous, 0) > 0), 20),
      'manufacturers', app.dashboard_rows((
        SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                 'key', g.manufacturer_key, 'label', COALESCE(g.name, 'Sem fabricante'), 'current', g.current, 'previous', g.previous))
          FROM (SELECT x.manufacturer_key, max(x.name) AS name, sum(x.current) AS current, sum(x.previous) AS previous FROM (
                  SELECT st.manufacturer_key, st.manufacturer_name AS name,
                         CASE WHEN v_can_cost THEN st.cost_value ELSE st.price_value END AS current, NULL::numeric AS previous FROM st
                  UNION ALL
                  SELECT d.manufacturer_key, NULL, NULL, CASE WHEN v_can_cost THEN d.cost_value ELSE d.price_value END
                    FROM public.dashboard_stock_day d
                   WHERE d.economic_group_id = v_group AND d.deleted_at IS NULL AND d.branch_id = ANY (v_branches) AND d.day = v_prev_to
                     AND f_product IS NULL AND (f_category IS NULL OR d.category_id = f_category)
                     AND (f_manufacturer IS NULL OR d.manufacturer_key = f_manufacturer)) x
                 GROUP BY x.manufacturer_key) g
         WHERE COALESCE(g.current, 0) > 0 OR COALESCE(g.previous, 0) > 0), 20),
      'branches', app.dashboard_rows((
        SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('key', g.id, 'label', g.name, 'current', g.current, 'previous', g.previous))
          FROM (SELECT n.id, n.name,
                 (SELECT COALESCE(sum(CASE WHEN v_can_cost THEN st.cost_value ELSE st.price_value END), 0) FROM st WHERE st.branch_id = n.id) AS current,
                 (SELECT sum(CASE WHEN v_can_cost THEN d.cost_value ELSE d.price_value END)
                                FROM public.dashboard_stock_day d
                               WHERE d.branch_id = n.id AND d.deleted_at IS NULL AND d.day = v_prev_to AND f_product IS NULL
                                 AND (f_category IS NULL OR d.category_id = f_category)
                                 AND (f_manufacturer IS NULL OR d.manufacturer_key = f_manufacturer)) AS previous
                  FROM names n) g
         WHERE g.current > 0 OR COALESCE(g.previous, 0) > 0), 50)
    )
  ) INTO v_result
  FROM cur LEFT JOIN prev ON true CROSS JOIN sold;
  RETURN v_result;
END;
$$;
REVOKE ALL ON FUNCTION app.dashboard_stock(date, date, jsonb) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.dashboard_stock(date, date, jsonb) TO farmaerp_app;
