-- Calculadora de estoque, fase 2: média mensal sem as vendas atípicas (a venda esporádica muito acima
-- do padrão do produto) e sem os dias em que o produto ficou sem estoque. Só simulação: nada é gravado
-- e a curva ABC de verdade não muda.

-- Peso de cada dia do período no expediente dado: 1, 0,5 ou 0; no feriado vale o menor.
CREATE FUNCTION app.working_day_weights(p_branch_id uuid, p_from date, p_to date, p_calendar public.branch_calendar)
RETURNS TABLE (day date, weight numeric)
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT d.day,
         CASE WHEN app.national_holiday(d.day) IS NOT NULL OR EXISTS (
                SELECT 1 FROM public.holiday h
                 WHERE h.holiday_on = d.day AND h.deleted_at IS NULL AND h.economic_group_id = app.branch_group(p_branch_id)
                   AND (h.branch_id IS NULL OR h.branch_id = p_branch_id))
              THEN LEAST(d.weight, app.day_weight((p_calendar).holiday)) ELSE d.weight END
    FROM (
      SELECT s.day::date AS day,
             app.day_weight(CASE EXTRACT(dow FROM s.day)::integer
               WHEN 0 THEN (p_calendar).sunday WHEN 1 THEN (p_calendar).monday WHEN 2 THEN (p_calendar).tuesday
               WHEN 3 THEN (p_calendar).wednesday WHEN 4 THEN (p_calendar).thursday WHEN 5 THEN (p_calendar).friday
               ELSE (p_calendar).saturday END) AS weight
        FROM pg_catalog.generate_series(p_from::timestamp, p_to::timestamp, interval '1 day') AS s(day)
    ) d
$$;

-- A conta dos dias úteis passa a somar esses pesos (mesmo resultado de antes).
CREATE OR REPLACE FUNCTION app.working_days_detail(p_branch_id uuid, p_from date, p_to date, p_calendar public.branch_calendar)
RETURNS TABLE (total numeric, full_days integer, half_days integer, closed_days integer)
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT COALESCE(pg_catalog.sum(w.weight), 0),
         (pg_catalog.count(*) FILTER (WHERE w.weight = 1))::integer,
         (pg_catalog.count(*) FILTER (WHERE w.weight = 0.5))::integer,
         (pg_catalog.count(*) FILTER (WHERE w.weight = 0))::integer
    FROM app.working_day_weights(p_branch_id, p_from, p_to, p_calendar) w
$$;

-- Período e expediente de uma simulação, conferidos: periodDays (7 a 730), endOn (até ontem; sem ele,
-- ontem) e calendar (os oito campos; sem ele, o expediente gravado da filial).
CREATE FUNCTION app.simulation_window(p_branch_id uuid, p_data jsonb)
RETURNS TABLE (period_days integer, first_day date, last_day date, calendar public.branch_calendar)
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  field text;
  mode text;
BEGIN
  calendar := app.branch_calendar_of(p_branch_id);
  last_day := app.local_today() - 1;
  IF pg_catalog.jsonb_typeof(p_data) IS DISTINCT FROM 'object' THEN
    RAISE EXCEPTION 'Os parâmetros da curva ABC de produtos são inválidos.' USING ERRCODE = 'FA584', DETAIL = 'Simulação.';
  END IF;
  IF pg_catalog.jsonb_typeof(p_data -> 'periodDays') IS DISTINCT FROM 'number' OR (p_data ->> 'periodDays') !~ '^\d{1,3}$'
     OR (p_data ->> 'periodDays')::integer NOT BETWEEN 7 AND 730 THEN
    RAISE EXCEPTION 'Os parâmetros da curva ABC de produtos são inválidos.' USING ERRCODE = 'FA584', DETAIL = 'Campo periodDays.';
  END IF;
  period_days := (p_data ->> 'periodDays')::integer;
  IF p_data ? 'endOn' AND pg_catalog.jsonb_typeof(p_data -> 'endOn') <> 'null' THEN
    IF pg_catalog.jsonb_typeof(p_data -> 'endOn') <> 'string' OR (p_data ->> 'endOn') !~ '^\d{4}-\d{2}-\d{2}$' THEN
      RAISE EXCEPTION 'Os parâmetros da curva ABC de produtos são inválidos.' USING ERRCODE = 'FA584', DETAIL = 'Campo endOn.';
    END IF;
    BEGIN
      last_day := (p_data ->> 'endOn')::date;
    EXCEPTION WHEN datetime_field_overflow OR invalid_datetime_format THEN
      RAISE EXCEPTION 'Os parâmetros da curva ABC de produtos são inválidos.' USING ERRCODE = 'FA584', DETAIL = 'Campo endOn.';
    END;
    IF last_day > app.local_today() - 1 OR last_day < DATE '2000-01-01' THEN
      RAISE EXCEPTION 'Os parâmetros da curva ABC de produtos são inválidos.' USING ERRCODE = 'FA584', DETAIL = 'Campo endOn fora do intervalo.';
    END IF;
  END IF;
  first_day := last_day - (period_days - 1);
  IF p_data ? 'calendar' AND pg_catalog.jsonb_typeof(p_data -> 'calendar') <> 'null' THEN
    IF pg_catalog.jsonb_typeof(p_data -> 'calendar') <> 'object' THEN
      RAISE EXCEPTION 'Os parâmetros da curva ABC de produtos são inválidos.' USING ERRCODE = 'FA584', DETAIL = 'Campo calendar.';
    END IF;
    FOREACH field IN ARRAY ARRAY['sunday', 'monday', 'tuesday', 'wednesday', 'thursday', 'friday', 'saturday', 'holiday'] LOOP
      mode := p_data -> 'calendar' ->> field;
      IF mode IS NULL OR mode NOT IN ('full', 'half', 'closed') THEN
        RAISE EXCEPTION 'Os parâmetros da curva ABC de produtos são inválidos.' USING ERRCODE = 'FA584', DETAIL = pg_catalog.format('Campo calendar.%s.', field);
      END IF;
    END LOOP;
    calendar.sunday := p_data -> 'calendar' ->> 'sunday'; calendar.monday := p_data -> 'calendar' ->> 'monday';
    calendar.tuesday := p_data -> 'calendar' ->> 'tuesday'; calendar.wednesday := p_data -> 'calendar' ->> 'wednesday';
    calendar.thursday := p_data -> 'calendar' ->> 'thursday'; calendar.friday := p_data -> 'calendar' ->> 'friday';
    calendar.saturday := p_data -> 'calendar' ->> 'saturday'; calendar.holiday := p_data -> 'calendar' ->> 'holiday';
  END IF;
  RETURN NEXT;
END;
$$;

-- A simulação da curva passa a conferir o período e o expediente pela função comum.
CREATE OR REPLACE FUNCTION app.product_abc_simulate(p_branch_id uuid, p_data jsonb, p_search text DEFAULT NULL, p_only_changed boolean DEFAULT false)
RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  calendar public.branch_calendar := app.branch_calendar_of(p_branch_id);
  mins numeric[];
  period integer;
  last_day date := app.local_today() - 1;
  first_day date;
  days record;
  search text := NULLIF(pg_catalog.btrim(p_search), '');
  result jsonb;
  win record;
BEGIN
  PERFORM app.require_product_abc_manage(p_branch_id);
  SELECT * INTO win FROM app.simulation_window(p_branch_id, p_data);
  period := win.period_days; first_day := win.first_day; last_day := win.last_day; calendar := win.calendar;
  mins := app.product_abc_mins(p_data);

  SELECT * INTO days FROM app.working_days_detail(p_branch_id, first_day, last_day, calendar);

  WITH sold AS (
    SELECT q.product_id, q.quantity FROM app.product_abc_quantities(p_branch_id, first_day, last_day) q
  ), current AS (
    SELECT a.product_id, a.curve FROM public.product_abc a
     WHERE a.branch_id = p_branch_id AND a.deleted_at IS NULL AND a.curve IS NOT NULL
  ), measured AS (
    SELECT COALESCE(s.product_id, c.product_id) AS product_id, c.curve AS current_curve, COALESCE(s.quantity, 0) AS quantity,
           CASE WHEN days.total > 0 THEN pg_catalog.round(COALESCE(s.quantity, 0) / days.total * 30, 4) ELSE 0 END AS average
      FROM sold s FULL JOIN current c ON c.product_id = s.product_id
  ), decided AS (
    SELECT m.product_id, m.current_curve, m.quantity, m.average, p.code, p.display_name AS name, p.search_text, cat.name AS category,
           r.id IS NOT NULL AS category_rule,
           COALESCE(r.a_min, mins[1]) AS a_min, COALESCE(r.b_min, mins[2]) AS b_min,
           COALESCE(r.c_min, mins[3]) AS c_min, COALESCE(r.d_min, mins[4]) AS d_min,
           CASE WHEN m.average >= COALESCE(r.a_min, mins[1]) THEN 'A'
                WHEN m.average >= COALESCE(r.b_min, mins[2]) THEN 'B'
                WHEN m.average >= COALESCE(r.c_min, mins[3]) THEN 'C'
                WHEN m.average >= COALESCE(r.d_min, mins[4]) THEN 'D' END AS simulated_curve
      FROM measured m
      JOIN public.product p ON p.id = m.product_id AND p.deleted_at IS NULL
      LEFT JOIN public.product_category cat ON cat.id = p.category_id
      LEFT JOIN public.product_abc_category_rule r
        ON r.branch_id = p_branch_id AND r.category_id = p.category_id AND r.deleted_at IS NULL
  ), listed AS (
    SELECT d.* FROM decided d
     WHERE (NOT COALESCE(p_only_changed, false) OR d.current_curve IS DISTINCT FROM d.simulated_curve)
       AND (search IS NULL
            OR d.search_text LIKE '%' || app.normalize_search(search) || '%'
            OR d.code::text = search
            OR EXISTS (SELECT 1 FROM public.product_barcode pb
                        WHERE pb.product_id = d.product_id AND pb.deleted_at IS NULL AND pb.code = search))
  )
  SELECT pg_catalog.jsonb_build_object(
    'periodDays', period, 'periodFrom', first_day, 'periodTo', last_day,
    'workingDays', days.total, 'fullDays', days.full_days, 'halfDays', days.half_days, 'closedDays', days.closed_days,
    'mins', pg_catalog.jsonb_build_object('aMin', mins[1], 'bMin', mins[2], 'cMin', mins[3], 'dMin', mins[4]),
    'total', (SELECT pg_catalog.count(*) FROM decided),
    'changed', (SELECT pg_catalog.count(*) FROM decided d WHERE d.current_curve IS DISTINCT FROM d.simulated_curve),
    'current', (SELECT pg_catalog.jsonb_build_object(
        'A', pg_catalog.count(*) FILTER (WHERE d.current_curve = 'A'), 'B', pg_catalog.count(*) FILTER (WHERE d.current_curve = 'B'),
        'C', pg_catalog.count(*) FILTER (WHERE d.current_curve = 'C'), 'D', pg_catalog.count(*) FILTER (WHERE d.current_curve = 'D'),
        'none', pg_catalog.count(*) FILTER (WHERE d.current_curve IS NULL)) FROM decided d),
    'simulated', (SELECT pg_catalog.jsonb_build_object(
        'A', pg_catalog.count(*) FILTER (WHERE d.simulated_curve = 'A'), 'B', pg_catalog.count(*) FILTER (WHERE d.simulated_curve = 'B'),
        'C', pg_catalog.count(*) FILTER (WHERE d.simulated_curve = 'C'), 'D', pg_catalog.count(*) FILTER (WHERE d.simulated_curve = 'D'),
        'none', pg_catalog.count(*) FILTER (WHERE d.simulated_curve IS NULL)) FROM decided d),
    'listed', (SELECT pg_catalog.count(*) FROM listed),
    'products', COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
               'id', t.product_id, 'code', t.code, 'name', t.name, 'category', t.category, 'quantity', t.quantity,
               'average', t.average, 'currentCurve', t.current_curve, 'simulatedCurve', t.simulated_curve,
               'categoryRule', t.category_rule, 'aMin', t.a_min, 'bMin', t.b_min, 'cMin', t.c_min, 'dMin', t.d_min)
             ORDER BY t.average DESC, t.name, t.product_id)
        FROM (SELECT * FROM listed l ORDER BY l.average DESC, l.name, l.product_id LIMIT 500) t
    ), '[]'::jsonb)
  ) INTO result;
  RETURN result;
END;
$$;

-- Cada venda de cada produto na filial no período (PDV não cancelada e importada), com o que foi
-- devolvido dela dentro do período, o padrão do produto e se a venda é atípica.
-- Padrão: a quantidade que 75% das vendas do produto não passam. Limite: o maior entre o piso e o
-- padrão × sensibilidade. É atípica a venda acima do limite, quando o produto tem vendas bastante
-- no período para se conhecer o padrão.
CREATE FUNCTION app.product_sale_units(
  p_branch_id uuid, p_from date, p_to date, p_sensitivity numeric, p_floor numeric, p_min_sales integer
)
RETURNS TABLE (
  product_id uuid, sale_id uuid, origin text, sold_at timestamptz, number bigint, quantity numeric, returned numeric,
  sales_count integer, typical numeric, limit_quantity numeric, atypical boolean
)
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  WITH bounds AS (
    SELECT p_from::timestamp AT TIME ZONE 'America/Sao_Paulo' AS since,
           (p_to + 1)::timestamp AT TIME ZONE 'America/Sao_Paulo' AS until
  ), units AS (
    SELECT si.product_id, s.id AS sale_id, 'pdv'::text AS origin, s.sold_at, s.number, pg_catalog.sum(si.quantity) AS quantity,
           COALESCE((
             SELECT pg_catalog.sum(ri.quantity)
               FROM public.sale_return r
               JOIN public.sale_return_item ri ON ri.sale_return_id = r.id AND ri.deleted_at IS NULL
               JOIN public.sale_item rsi ON rsi.id = ri.sale_item_id
              WHERE r.sale_id = s.id AND r.deleted_at IS NULL AND rsi.product_id = si.product_id
                AND r.returned_at >= b.since AND r.returned_at < b.until), 0) AS returned
      FROM public.sale s
      JOIN public.sale_item si ON si.sale_id = s.id AND si.deleted_at IS NULL
     CROSS JOIN bounds b
     WHERE s.branch_id = p_branch_id AND s.deleted_at IS NULL AND s.canceled_at IS NULL
       AND s.sold_at >= b.since AND s.sold_at < b.until
     GROUP BY si.product_id, s.id, s.sold_at, s.number, b.since, b.until
    UNION ALL
    SELECT ii.product_id, i.id, 'imported', i.emitted_at, i.number, pg_catalog.sum(ii.quantity), 0
      FROM public.imported_sale i
      JOIN public.imported_sale_item ii ON ii.imported_sale_id = i.id AND ii.deleted_at IS NULL
     CROSS JOIN bounds b
     WHERE i.branch_id = p_branch_id AND i.deleted_at IS NULL AND i.canceled_at IS NULL
       AND i.emitted_at >= b.since AND i.emitted_at < b.until
     GROUP BY ii.product_id, i.id, i.emitted_at, i.number
  ), pattern AS (
    SELECT u.product_id, pg_catalog.count(*)::integer AS sales_count,
           (percentile_cont(0.75) WITHIN GROUP (ORDER BY u.quantity))::numeric AS typical
      FROM units u GROUP BY u.product_id
  )
  SELECT u.product_id, u.sale_id, u.origin, u.sold_at, u.number, u.quantity, u.returned,
         p.sales_count, pg_catalog.round(p.typical, 3), pg_catalog.round(GREATEST(p_floor, p.typical * p_sensitivity), 3),
         p.sales_count >= p_min_sales AND u.quantity > GREATEST(p_floor, p.typical * p_sensitivity)
    FROM units u JOIN pattern p ON p.product_id = u.product_id
$$;

-- Trechos de dias seguidos, dentro do período, em que o produto ficou sem estoque na filial: saldo
-- zerado ou negativo e nenhuma movimentação no dia. O saldo de cada dia é refeito de trás para a
-- frente pelas movimentações. Só vale a partir da primeira entrada do produto na filial (antes disso
-- o Suri não conhecia o estoque, como nas vendas importadas do sistema anterior).
CREATE FUNCTION app.product_zero_stock_ranges(p_branch_id uuid, p_from date, p_to date)
RETURNS TABLE (product_id uuid, from_day date, to_day date)
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  WITH first_in AS (
    SELECT m.product_id, pg_catalog.min((m.occurred_at AT TIME ZONE 'America/Sao_Paulo')::date) AS day
      FROM public.stock_movement m
     WHERE m.branch_id = p_branch_id AND m.deleted_at IS NULL AND m.quantity > 0 AND m.reversal_of IS NULL
     GROUP BY m.product_id
  ), balance AS (
    SELECT b.product_id, pg_catalog.sum(b.quantity) AS quantity
      FROM public.stock_balance b WHERE b.branch_id = p_branch_id AND b.deleted_at IS NULL GROUP BY b.product_id
  ), moved AS (
    SELECT m.product_id, (m.occurred_at AT TIME ZONE 'America/Sao_Paulo')::date AS day, pg_catalog.sum(m.quantity) AS net
      FROM public.stock_movement m
     WHERE m.branch_id = p_branch_id AND m.deleted_at IS NULL
       AND m.occurred_at >= p_from::timestamp AT TIME ZONE 'America/Sao_Paulo'
     GROUP BY 1, 2
  ), steps AS (
    -- Saldo no começo e no fim de cada dia com movimentação, e o dia anterior com movimentação.
    SELECT mv.product_id, mv.day,
           COALESCE(b.quantity, 0) - pg_catalog.sum(mv.net) OVER later AS before_day,
           COALESCE(b.quantity, 0) - pg_catalog.sum(mv.net) OVER later + mv.net AS after_day,
           pg_catalog.lag(mv.day) OVER (PARTITION BY mv.product_id ORDER BY mv.day) AS previous_day,
           pg_catalog.lead(mv.day) OVER (PARTITION BY mv.product_id ORDER BY mv.day) AS next_day
      FROM moved mv LEFT JOIN balance b ON b.product_id = mv.product_id
    WINDOW later AS (PARTITION BY mv.product_id ORDER BY mv.day DESC ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW)
  ), gaps AS (
    -- Entre uma movimentação e a anterior (ou o começo do período).
    SELECT s.product_id, COALESCE(s.previous_day + 1, p_from) AS from_day, s.day - 1 AS to_day
      FROM steps s WHERE s.before_day <= 0
    UNION ALL
    -- Depois da última movimentação.
    SELECT s.product_id, s.day + 1, p_to FROM steps s WHERE s.next_day IS NULL AND s.after_day <= 0
    UNION ALL
    -- Sem nenhuma movimentação desde o começo do período: o saldo de hoje vale para todos os dias.
    SELECT f.product_id, p_from, p_to
      FROM first_in f LEFT JOIN balance b ON b.product_id = f.product_id
     WHERE COALESCE(b.quantity, 0) <= 0 AND NOT EXISTS (SELECT 1 FROM moved mv WHERE mv.product_id = f.product_id)
  )
  SELECT g.product_id, GREATEST(g.from_day, p_from, f.day), LEAST(g.to_day, p_to)
    FROM gaps g JOIN first_in f ON f.product_id = g.product_id
   WHERE GREATEST(g.from_day, p_from, f.day) <= LEAST(g.to_day, p_to)
$$;

-- Parâmetros do corte das vendas atípicas: sensitivity (2 a 50; padrão 3), floor (piso do limite em
-- unidades, 1 a 999999; padrão 10) e minSales (vendas no período para haver corte, 3 a 100; padrão 5).
CREATE FUNCTION app.product_average_cut(p_data jsonb)
RETURNS TABLE (sensitivity numeric, floor_quantity numeric, min_sales integer)
LANGUAGE plpgsql IMMUTABLE
SET search_path = ''
AS $$
BEGIN
  sensitivity := 3; floor_quantity := 10; min_sales := 5;
  IF p_data ? 'sensitivity' THEN
    IF pg_catalog.jsonb_typeof(p_data -> 'sensitivity') IS DISTINCT FROM 'number' OR (p_data ->> 'sensitivity') !~ '^\d{1,2}(\.\d)?$'
       OR (p_data ->> 'sensitivity')::numeric NOT BETWEEN 2 AND 50 THEN
      RAISE EXCEPTION 'Os parâmetros da média mensal são inválidos.' USING ERRCODE = 'FA253', DETAIL = 'Campo sensitivity.';
    END IF;
    sensitivity := (p_data ->> 'sensitivity')::numeric;
  END IF;
  IF p_data ? 'floor' THEN
    IF pg_catalog.jsonb_typeof(p_data -> 'floor') IS DISTINCT FROM 'number' OR (p_data ->> 'floor') !~ '^\d{1,6}$'
       OR (p_data ->> 'floor')::numeric < 1 THEN
      RAISE EXCEPTION 'Os parâmetros da média mensal são inválidos.' USING ERRCODE = 'FA253', DETAIL = 'Campo floor.';
    END IF;
    floor_quantity := (p_data ->> 'floor')::numeric;
  END IF;
  IF p_data ? 'minSales' THEN
    IF pg_catalog.jsonb_typeof(p_data -> 'minSales') IS DISTINCT FROM 'number' OR (p_data ->> 'minSales') !~ '^\d{1,3}$'
       OR (p_data ->> 'minSales')::integer NOT BETWEEN 3 AND 100 THEN
      RAISE EXCEPTION 'Os parâmetros da média mensal são inválidos.' USING ERRCODE = 'FA253', DETAIL = 'Campo minSales.';
    END IF;
    min_sales := (p_data ->> 'minSales')::integer;
  END IF;
  RETURN NEXT;
END;
$$;

-- Simulação da média mensal da filial: para cada produto vendido no período, a média de hoje (tudo o
-- que vendeu ÷ dias úteis × 30), a média sem as vendas atípicas e a média sem as atípicas e sem os
-- dias sem estoque. Devolve o período, os dias úteis, os totais e até 500 produtos.
CREATE FUNCTION app.product_average_simulate(p_branch_id uuid, p_data jsonb, p_search text DEFAULT NULL, p_only_affected boolean DEFAULT false)
RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  win record;
  cut record;
  days record;
  search text := NULLIF(pg_catalog.btrim(p_search), '');
  result jsonb;
BEGIN
  PERFORM app.require_product_abc_manage(p_branch_id);
  SELECT * INTO win FROM app.simulation_window(p_branch_id, p_data);
  SELECT * INTO cut FROM app.product_average_cut(p_data);
  SELECT * INTO days FROM app.working_days_detail(p_branch_id, win.first_day, win.last_day, win.calendar);

  WITH sold AS (
    SELECT q.product_id, q.quantity FROM app.product_abc_quantities(p_branch_id, win.first_day, win.last_day) q
  ), units AS (
    SELECT u.product_id, pg_catalog.max(u.sales_count) AS sales_count, pg_catalog.max(u.typical) AS typical,
           pg_catalog.max(u.limit_quantity) AS limit_quantity,
           (pg_catalog.count(*) FILTER (WHERE u.atypical))::integer AS atypical_sales,
           COALESCE(pg_catalog.sum(u.quantity - u.returned) FILTER (WHERE u.atypical), 0) AS atypical_quantity
      FROM app.product_sale_units(p_branch_id, win.first_day, win.last_day, cut.sensitivity, cut.floor_quantity, cut.min_sales) u
     GROUP BY u.product_id
  ), weights AS (
    SELECT w.day, w.weight FROM app.working_day_weights(p_branch_id, win.first_day, win.last_day, win.calendar) w
  ), zero AS (
    SELECT z.product_id, pg_catalog.sum(w.weight) AS zero_days, pg_catalog.count(*)::integer AS zero_calendar_days
      FROM app.product_zero_stock_ranges(p_branch_id, win.first_day, win.last_day) z
      JOIN weights w ON w.day BETWEEN z.from_day AND z.to_day
     GROUP BY z.product_id
  ), measured AS (
    SELECT s.product_id, s.quantity, COALESCE(u.sales_count, 0) AS sales_count, u.typical, u.limit_quantity,
           COALESCE(u.atypical_sales, 0) AS atypical_sales, COALESCE(u.atypical_quantity, 0) AS atypical_quantity,
           COALESCE(z.zero_days, 0) AS zero_days, COALESCE(z.zero_calendar_days, 0) AS zero_calendar_days
      FROM sold s
      LEFT JOIN units u ON u.product_id = s.product_id
      LEFT JOIN zero z ON z.product_id = s.product_id
  ), decided AS (
    SELECT m.*, p.code, p.display_name AS name, p.search_text,
           CASE WHEN days.total > 0 THEN pg_catalog.round(m.quantity / days.total * 30, 4) ELSE 0 END AS average_today,
           CASE WHEN days.total > 0 THEN pg_catalog.round((m.quantity - m.atypical_quantity) / days.total * 30, 4) ELSE 0 END AS average_clean,
           CASE WHEN days.total - m.zero_days > 0
                THEN pg_catalog.round((m.quantity - m.atypical_quantity) / (days.total - m.zero_days) * 30, 4) ELSE 0 END AS average_available
      FROM measured m
      JOIN public.product p ON p.id = m.product_id AND p.deleted_at IS NULL
  ), listed AS (
    SELECT d.* FROM decided d
     WHERE (NOT COALESCE(p_only_affected, false) OR d.atypical_sales > 0 OR d.zero_days > 0)
       AND (search IS NULL
            OR d.search_text LIKE '%' || app.normalize_search(search) || '%'
            OR d.code::text = search
            OR EXISTS (SELECT 1 FROM public.product_barcode pb
                        WHERE pb.product_id = d.product_id AND pb.deleted_at IS NULL AND pb.code = search))
  )
  SELECT pg_catalog.jsonb_build_object(
    'periodDays', win.period_days, 'periodFrom', win.first_day, 'periodTo', win.last_day,
    'workingDays', days.total, 'fullDays', days.full_days, 'halfDays', days.half_days, 'closedDays', days.closed_days,
    'cut', pg_catalog.jsonb_build_object('sensitivity', cut.sensitivity, 'floor', cut.floor_quantity, 'minSales', cut.min_sales),
    'total', (SELECT pg_catalog.count(*) FROM decided),
    'withAtypical', (SELECT pg_catalog.count(*) FROM decided d WHERE d.atypical_sales > 0),
    'withZeroDays', (SELECT pg_catalog.count(*) FROM decided d WHERE d.zero_days > 0),
    'listed', (SELECT pg_catalog.count(*) FROM listed),
    'products', COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
               'id', t.product_id, 'code', t.code, 'name', t.name, 'quantity', t.quantity, 'salesCount', t.sales_count,
               'typical', t.typical, 'limit', t.limit_quantity, 'atypicalSales', t.atypical_sales, 'atypicalQuantity', t.atypical_quantity,
               'zeroDays', t.zero_days, 'zeroCalendarDays', t.zero_calendar_days,
               'averageToday', t.average_today, 'averageClean', t.average_clean, 'averageAvailable', t.average_available)
             ORDER BY t.average_today DESC, t.name, t.product_id)
        FROM (SELECT * FROM listed l ORDER BY l.average_today DESC, l.name, l.product_id LIMIT 500) t
    ), '[]'::jsonb)
  ) INTO result;
  RETURN result;
END;
$$;

-- O que saiu da conta de um produto na simulação: as vendas atípicas (até 100, da maior para a menor)
-- e os trechos sem estoque, com os dias úteis de cada um.
CREATE FUNCTION app.product_average_detail(p_branch_id uuid, p_product_id uuid, p_data jsonb) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  win record;
  cut record;
BEGIN
  PERFORM app.require_product_abc_manage(p_branch_id);
  SELECT * INTO win FROM app.simulation_window(p_branch_id, p_data);
  SELECT * INTO cut FROM app.product_average_cut(p_data);
  RETURN pg_catalog.jsonb_build_object(
    'sales', COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
               'soldAt', t.sold_at, 'origin', t.origin, 'number', t.number, 'quantity', t.quantity, 'returned', t.returned)
             ORDER BY t.quantity DESC, t.sold_at)
        FROM (
          SELECT * FROM app.product_sale_units(p_branch_id, win.first_day, win.last_day, cut.sensitivity, cut.floor_quantity, cut.min_sales) u
           WHERE u.product_id = p_product_id AND u.atypical ORDER BY u.quantity DESC, u.sold_at LIMIT 100
        ) t), '[]'::jsonb),
    'zeroRanges', COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('from', z.from_day, 'to', z.to_day, 'workingDays', z.working_days) ORDER BY z.from_day)
        FROM (
          SELECT r.from_day, r.to_day,
                 (SELECT COALESCE(pg_catalog.sum(w.weight), 0)
                    FROM app.working_day_weights(p_branch_id, r.from_day, r.to_day, win.calendar) w) AS working_days
            FROM app.product_zero_stock_ranges(p_branch_id, win.first_day, win.last_day) r
           WHERE r.product_id = p_product_id ORDER BY r.from_day LIMIT 100
        ) z), '[]'::jsonb)
  );
END;
$$;

REVOKE ALL ON ALL FUNCTIONS IN SCHEMA app FROM PUBLIC;
GRANT EXECUTE ON FUNCTION
  app.product_average_simulate(uuid, jsonb, text, boolean),
  app.product_average_detail(uuid, uuid, jsonb)
TO farmaerp_app;
