-- Up Migration

-- Painel: comparar igual com igual (entrega 1).
--
-- Até aqui o painel comparava o período só com o imediatamente anterior de mesma duração, por dia
-- inteiro: "hoje às 10h" caía contra "ontem inteiro" e uma segunda contra um domingo. Agora o filtro
-- `compare` de app.dashboard escolhe com o que comparar:
--   * previous (padrão da função): o período imediatamente anterior, como antes;
--   * weekday: o mesmo período semanas atrás, para cada dia cair no mesmo dia da semana;
--   * business_day: o mesmo dia útil do mês anterior (1º com 1º, 5º com 5º). Dia útil é o dia em que
--     alguma das filiais vistas vendeu; vale para período dentro de um mês (se cruza meses, vale weekday);
--   * year: o mesmo período do ano passado, 52 semanas atrás (mesmo dia da semana).
-- E o filtro `cut` ("até a mesma hora"): quando o período termina hoje, o dia de comparação de hoje
-- entra só até a hora da última atualização dos dados. Para isso as visões do painel passam a guardar
-- a hora (day_time, canceled_time), além do dia.
-- O painel devolve também os feriados nacionais (app.holiday_name) e os dias fechados da filial
-- (schedule_day, da Escala) que caem no período ou na comparação.

-- Feriado nacional do dia (ou vazio). Carnaval entra por pesar no movimento, embora seja ponto facultativo.
CREATE FUNCTION app.holiday_name(p_day date) RETURNS text
LANGUAGE plpgsql IMMUTABLE
SET search_path = ''
AS $$
DECLARE
  y integer := EXTRACT(YEAR FROM p_day)::integer;
  -- Páscoa (algoritmo de Meeus/Jones/Butcher, calendário gregoriano).
  a integer := y % 19;
  b integer := y / 100;
  c integer := y % 100;
  h integer := (19 * a + b - b / 4 - (b - (b + 8) / 25 + 1) / 3 + 15) % 30;
  i integer := (32 + 2 * (b % 4) + 2 * (c / 4) - h - c % 4) % 7;
  m integer := (a + 11 * h + 22 * i) / 451;
  easter date := pg_catalog.make_date(y, (h + i - 7 * m + 114) / 31, (h + i - 7 * m + 114) % 31 + 1);
BEGIN
  RETURN CASE
    WHEN p_day = easter - 48 OR p_day = easter - 47 THEN 'CARNAVAL'
    WHEN p_day = easter - 2 THEN 'SEXTA-FEIRA SANTA'
    WHEN p_day = easter + 60 THEN 'CORPUS CHRISTI'
    ELSE CASE pg_catalog.to_char(p_day, 'MM-DD')
      WHEN '01-01' THEN 'CONFRATERNIZAÇÃO UNIVERSAL'
      WHEN '04-21' THEN 'TIRADENTES'
      WHEN '05-01' THEN 'DIA DO TRABALHO'
      WHEN '09-07' THEN 'INDEPENDÊNCIA'
      WHEN '10-12' THEN 'NOSSA SENHORA APARECIDA'
      WHEN '11-02' THEN 'FINADOS'
      WHEN '11-15' THEN 'PROCLAMAÇÃO DA REPÚBLICA'
      WHEN '11-20' THEN CASE WHEN y >= 2024 THEN 'CONSCIÊNCIA NEGRA' END
      WHEN '12-25' THEN 'NATAL'
    END
  END;
END;
$$;

-- ===== Visões do painel com a hora =====

DROP MATERIALIZED VIEW mv_dash_sale_line;
CREATE MATERIALIZED VIEW mv_dash_sale_line AS
  SELECT i.id AS sale_item_id, s.id AS sale_id, s.economic_group_id, s.branch_id,
         (s.sold_at AT TIME ZONE 'America/Sao_Paulo')::date AS day,
         (s.canceled_at AT TIME ZONE 'America/Sao_Paulo')::date AS canceled_day,
         -- Hora da venda e do cancelamento, para o corte "até a mesma hora".
         (s.sold_at AT TIME ZONE 'America/Sao_Paulo')::time AS day_time,
         (s.canceled_at AT TIME ZONE 'America/Sao_Paulo')::time AS canceled_time,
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
         (s.emitted_at AT TIME ZONE 'America/Sao_Paulo')::time,
         (s.canceled_at AT TIME ZONE 'America/Sao_Paulo')::time,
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

DROP MATERIALIZED VIEW mv_dash_purchase_line;
CREATE MATERIALIZED VIEW mv_dash_purchase_line AS
  SELECT it.id AS invoice_item_id, i.id AS invoice_id, i.economic_group_id, i.branch_id,
         (posted.at AT TIME ZONE 'America/Sao_Paulo')::date AS day,
         (posted.at AT TIME ZONE 'America/Sao_Paulo')::time AS day_time, i.supplier_id,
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
         (n.emitted_at AT TIME ZONE 'America/Sao_Paulo')::date,
         (n.emitted_at AT TIME ZONE 'America/Sao_Paulo')::time, n.supplier_id,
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

DROP MATERIALIZED VIEW mv_dash_return_line;
CREATE MATERIALIZED VIEW mv_dash_return_line AS
  SELECT ri.id AS return_item_id, r.id AS return_id, r.economic_group_id, r.branch_id,
         (r.returned_at AT TIME ZONE 'America/Sao_Paulo')::date AS day,
         (r.returned_at AT TIME ZONE 'America/Sao_Paulo')::time AS day_time,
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
         (n.emitted_at AT TIME ZONE 'America/Sao_Paulo')::time,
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

REVOKE ALL ON mv_dash_sale_line, mv_dash_purchase_line, mv_dash_return_line FROM PUBLIC;

-- ===== Dias de comparação =====

-- Para cada dia do período (na ordem), o dia com que ele é comparado; vazio quando não há. Uso interno
-- das funções do painel: as filiais já chegam conferidas.
CREATE FUNCTION app.dashboard_compare_days(p_from date, p_to date, p_mode text, p_branches uuid[]) RETURNS date[]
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

-- ===== Painel com a comparação escolhida =====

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
  RETURN v_result;
END;
$$;

REVOKE ALL ON ALL FUNCTIONS IN SCHEMA app FROM PUBLIC;
