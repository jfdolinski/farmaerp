-- Clima e vendas no painel (pedido de 24/12/2026; entrega 2 do clima).
--
-- 1. app.weather_branch_days: o clima de cada filial em cada dia (a estação mais próxima com dado).
-- 2. app.dashboard_weather_sales: quanto as vendas mudam em dia de chuva, de frio e de calor.
--    A conta tira o efeito do dia da semana: cada dia é comparado com a média do mesmo dia da semana,
--    na mesma filial, em todo o histórico com clima (até 400 dias). O efeito de um grupo de dias é a
--    venda somada desses dias sobre a venda esperada somada (soma sobre soma: dia sem venda da
--    categoria entra como zero, sem estourar a conta).
--    Faixas: seco (menos de 1 mm), chuva (1 mm ou mais), chuva forte (10 mm ou mais); pela máxima do
--    dia, frio (abaixo de 18°), ameno (18° a menos de 28°) e quente (28° ou mais).
--    Só mostra o grupo com pelo menos 5 dias, e o quadro com pelo menos 30 dias de venda com clima.
--    Por grupo de categoria (nível 2): chuva contra seco, frio contra ameno e quente contra ameno, só onde a diferença
--    passa de 15% e a categoria faz pelo menos 1% da venda.
-- 3. app.my_sales_alerts: cada alerta ganha a chuva e a máxima do dia, quando o INMET já entregou
--    (o dado do dia chega na madrugada seguinte).

CREATE FUNCTION app.weather_branch_days(p_branches uuid[], p_from date, p_to date)
RETURNS TABLE (branch_id uuid, day date, rain_mm numeric, temp_min numeric, temp_avg numeric, temp_max numeric)
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT DISTINCT ON (n.branch_id, d.day) n.branch_id, d.day, d.rain_mm, d.temp_min, d.temp_avg, d.temp_max
    FROM app.weather_branch_stations(p_branches) n
    JOIN public.weather_day d ON d.weather_station_id = n.weather_station_id AND d.deleted_at IS NULL AND d.day BETWEEN p_from AND p_to
   ORDER BY n.branch_id, d.day, n.station_rank
$$;

-- Efeito em % de um grupo de dias: venda somada sobre a esperada somada.
CREATE FUNCTION app.weather_effect(p_revenue numeric, p_expected numeric) RETURNS numeric
LANGUAGE sql IMMUTABLE
SET search_path = ''
AS $$ SELECT pg_catalog.round((p_revenue / NULLIF(p_expected, 0) - 1) * 100, 1) $$;

CREATE FUNCTION app.dashboard_weather_sales(p_filters jsonb) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_group uuid := app.current_user_group();
  f jsonb := COALESCE(p_filters, '{}'::jsonb);
  f_origin text := NULLIF(f ->> 'origin', '');
  f_branch uuid;
  v_branches uuid[];
  v_today date := (pg_catalog.now() AT TIME ZONE 'America/Sao_Paulo')::date;
  v_from date;
  v_result jsonb;
BEGIN
  BEGIN
    f_branch := NULLIF(f ->> 'branch', '')::uuid;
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
  v_from := v_today - 400;

  WITH
  climate AS MATERIALIZED (
    SELECT w.branch_id, w.day, w.rain_mm, w.temp_max, EXTRACT(ISODOW FROM w.day)::integer AS weekday
      FROM app.weather_branch_days(v_branches, v_from, v_today - 1) w
  ),
  -- Venda por filial, dia e grupo de categoria (nível 2; o produto fica no nível 3), só dos dias com clima.
  line AS MATERIALIZED (
    SELECT l.branch_id, l.day, COALESCE(pc.parent_id, pc.id) AS category_id, pg_catalog.sum(l.total) AS revenue
      FROM public.mv_dash_sale_line l
      JOIN climate c ON c.branch_id = l.branch_id AND c.day = l.day
      LEFT JOIN public.product_category pc ON pc.id = l.category_id
     WHERE l.economic_group_id = v_group AND l.branch_id = ANY (v_branches) AND l.day BETWEEN v_from AND v_today - 1
       AND l.canceled_day IS NULL AND (f_origin IS NULL OR l.origin = f_origin)
     GROUP BY l.branch_id, l.day, COALESCE(pc.parent_id, pc.id)
  ),
  -- Dias em que a filial vendeu e tem clima, com as faixas do dia.
  open_day AS MATERIALIZED (
    SELECT c.branch_id, c.day, c.weekday, t.revenue,
           CASE WHEN c.rain_mm IS NULL THEN NULL WHEN c.rain_mm >= 1 THEN 'rain' ELSE 'dry' END AS rain_key,
           COALESCE(c.rain_mm >= 10, false) AS heavy,
           CASE WHEN c.temp_max IS NULL THEN NULL WHEN c.temp_max < 18 THEN 'cold' WHEN c.temp_max < 28 THEN 'mild' ELSE 'hot' END AS temp_key
      FROM climate c
      JOIN (SELECT l.branch_id, l.day, pg_catalog.sum(l.revenue) AS revenue FROM line l GROUP BY l.branch_id, l.day) t
        ON t.branch_id = c.branch_id AND t.day = c.day
  ),
  weekday_days AS (
    SELECT o.branch_id, o.weekday, pg_catalog.count(*) AS days, pg_catalog.sum(o.revenue) / pg_catalog.count(*) AS expected
      FROM open_day o GROUP BY o.branch_id, o.weekday
  ),
  -- Total: cada dia com a venda esperada do dia da semana.
  total_day AS (
    SELECT o.*, w.expected FROM open_day o JOIN weekday_days w ON w.branch_id = o.branch_id AND w.weekday = o.weekday
  ),
  bands AS (
    SELECT 'rain'::text AS dimension, d.rain_key AS key, 1 AS position, d.day, d.revenue, d.expected FROM total_day d WHERE d.rain_key = 'dry'
    UNION ALL SELECT 'rain', 'rain', 2, d.day, d.revenue, d.expected FROM total_day d WHERE d.rain_key = 'rain'
    UNION ALL SELECT 'rain', 'heavy', 3, d.day, d.revenue, d.expected FROM total_day d WHERE d.heavy
    UNION ALL SELECT 'temp', d.temp_key, CASE d.temp_key WHEN 'cold' THEN 1 WHEN 'mild' THEN 2 ELSE 3 END, d.day, d.revenue, d.expected
                FROM total_day d WHERE d.temp_key IS NOT NULL
  ),
  band_total AS (
    SELECT b.dimension, b.key, b.position, pg_catalog.count(DISTINCT b.day) AS days, pg_catalog.count(*) AS samples,
           pg_catalog.round(pg_catalog.sum(b.revenue) / pg_catalog.count(*), 2) AS revenue_avg,
           app.weather_effect(pg_catalog.sum(b.revenue), pg_catalog.sum(b.expected)) AS pct
      FROM bands b GROUP BY b.dimension, b.key, b.position
  ),
  -- Categoria: venda esperada = média da categoria no mesmo dia da semana da filial (dia sem venda dela conta zero).
  cat_expected AS (
    SELECT l.branch_id, o.weekday, l.category_id, pg_catalog.sum(l.revenue) / w.days AS expected
      FROM line l
      JOIN open_day o ON o.branch_id = l.branch_id AND o.day = l.day
      JOIN weekday_days w ON w.branch_id = o.branch_id AND w.weekday = o.weekday
     WHERE l.category_id IS NOT NULL
     GROUP BY l.branch_id, o.weekday, l.category_id, w.days
  ),
  cat_day AS (
    SELECT e.category_id, o.day, o.rain_key, o.temp_key, COALESCE(l.revenue, 0) AS revenue, e.expected
      FROM open_day o
      JOIN cat_expected e ON e.branch_id = o.branch_id AND e.weekday = o.weekday
      LEFT JOIN line l ON l.branch_id = o.branch_id AND l.day = o.day AND l.category_id = e.category_id
  ),
  cat_total AS (
    SELECT c.category_id, pg_catalog.sum(c.revenue) AS revenue,
           pg_catalog.sum(c.revenue) FILTER (WHERE c.rain_key = 'rain') / NULLIF(pg_catalog.sum(c.expected) FILTER (WHERE c.rain_key = 'rain'), 0) AS rain,
           pg_catalog.sum(c.revenue) FILTER (WHERE c.rain_key = 'dry') / NULLIF(pg_catalog.sum(c.expected) FILTER (WHERE c.rain_key = 'dry'), 0) AS dry,
           pg_catalog.sum(c.revenue) FILTER (WHERE c.temp_key = 'cold') / NULLIF(pg_catalog.sum(c.expected) FILTER (WHERE c.temp_key = 'cold'), 0) AS cold,
           pg_catalog.sum(c.revenue) FILTER (WHERE c.temp_key = 'mild') / NULLIF(pg_catalog.sum(c.expected) FILTER (WHERE c.temp_key = 'mild'), 0) AS mild,
           pg_catalog.sum(c.revenue) FILTER (WHERE c.temp_key = 'hot') / NULLIF(pg_catalog.sum(c.expected) FILTER (WHERE c.temp_key = 'hot'), 0) AS hot
      FROM cat_day c GROUP BY c.category_id
  ),
  enough AS (
    SELECT COALESCE(pg_catalog.max(b.days) FILTER (WHERE b.key = 'rain'), 0) >= 5 AND COALESCE(pg_catalog.max(b.days) FILTER (WHERE b.key = 'dry'), 0) >= 5 AS rain,
           COALESCE(pg_catalog.max(b.days) FILTER (WHERE b.key = 'cold'), 0) >= 5 AND COALESCE(pg_catalog.max(b.days) FILTER (WHERE b.key = 'mild'), 0) >= 5 AS cold,
           COALESCE(pg_catalog.max(b.days) FILTER (WHERE b.key = 'hot'), 0) >= 5 AND COALESCE(pg_catalog.max(b.days) FILTER (WHERE b.key = 'mild'), 0) >= 5 AS hot
      FROM band_total b
  ),
  cat_effect AS (
    SELECT c.category_id, c.revenue,
           CASE WHEN e.rain AND c.dry > 0 THEN pg_catalog.round((c.rain / c.dry - 1) * 100, 1) END AS rain_pct,
           CASE WHEN e.cold AND c.mild > 0 THEN pg_catalog.round((c.cold / c.mild - 1) * 100, 1) END AS cold_pct,
           CASE WHEN e.hot AND c.mild > 0 THEN pg_catalog.round((c.hot / c.mild - 1) * 100, 1) END AS hot_pct
      FROM cat_total c CROSS JOIN enough e
     WHERE c.revenue >= 0.01 * (SELECT pg_catalog.sum(o.revenue) FROM open_day o)
  ),
  span AS (
    SELECT pg_catalog.min(o.day) AS first_day, pg_catalog.max(o.day) AS last_day, pg_catalog.count(DISTINCT o.day) AS days FROM open_day o
  )
  SELECT pg_catalog.jsonb_build_object(
           'from', s.first_day, 'to', s.last_day, 'days', s.days, 'enough', s.days >= 30,
           'rain', CASE WHEN s.days >= 30 THEN COALESCE((SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                       'key', b.key, 'days', b.days, 'revenue_avg', b.revenue_avg, 'pct', CASE WHEN b.days >= 5 THEN b.pct END) ORDER BY b.position)
                     FROM band_total b WHERE b.dimension = 'rain'), '[]'::jsonb) ELSE '[]'::jsonb END,
           'temp', CASE WHEN s.days >= 30 THEN COALESCE((SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                       'key', b.key, 'days', b.days, 'revenue_avg', b.revenue_avg, 'pct', CASE WHEN b.days >= 5 THEN b.pct END) ORDER BY b.position)
                     FROM band_total b WHERE b.dimension = 'temp'), '[]'::jsonb) ELSE '[]'::jsonb END,
           'categories', CASE WHEN s.days >= 30 THEN COALESCE((SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                       'category_id', x.category_id, 'name', x.name, 'rain_pct', x.rain_pct, 'cold_pct', x.cold_pct, 'hot_pct', x.hot_pct)
                       ORDER BY x.strength DESC, x.name)
                     FROM (SELECT c.category_id, pc.name, c.rain_pct, c.cold_pct, c.hot_pct,
                                  GREATEST(pg_catalog.abs(COALESCE(c.rain_pct, 0)), pg_catalog.abs(COALESCE(c.cold_pct, 0)), pg_catalog.abs(COALESCE(c.hot_pct, 0))) AS strength
                             FROM cat_effect c JOIN public.product_category pc ON pc.id = c.category_id
                            ORDER BY strength DESC, pc.name LIMIT 12) x
                    WHERE x.strength >= 15), '[]'::jsonb) ELSE '[]'::jsonb END)
    INTO v_result
    FROM span s;
  RETURN v_result;
END;
$$;

-- Alertas: com a chuva e a máxima do dia, quando já há clima.
CREATE OR REPLACE FUNCTION app.my_sales_alerts() RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT pg_catalog.jsonb_build_object(
    'today', (pg_catalog.now() AT TIME ZONE 'America/Sao_Paulo')::date,
    'alerts', COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
      'id', a.id, 'branch_id', a.branch_id, 'branch', b.name, 'day', a.day, 'hour', a.hour,
      'so_far', a.so_far, 'expected', a.expected,
      'pct', pg_catalog.round((a.so_far / a.expected - 1) * 100, 1),
      'rain_mm', w.rain_mm, 'temp_max', w.temp_max) ORDER BY a.day DESC, b.name), '[]'::jsonb))
    FROM public.sales_alert a
    JOIN public.branch b ON b.id = a.branch_id
    LEFT JOIN LATERAL (SELECT d.rain_mm, d.temp_max FROM app.weather_branch_days(ARRAY[a.branch_id], a.day, a.day) d) w ON true
   WHERE a.economic_group_id = app.current_user_group() AND a.deleted_at IS NULL
     AND a.day >= (pg_catalog.now() AT TIME ZONE 'America/Sao_Paulo')::date - 6
     AND a.branch_id = ANY (app.allowed_branch_ids()) AND app.has_permission('sales.view', a.branch_id)
$$;

REVOKE ALL ON ALL FUNCTIONS IN SCHEMA app FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.dashboard_weather_sales(jsonb) TO farmaerp_app;
