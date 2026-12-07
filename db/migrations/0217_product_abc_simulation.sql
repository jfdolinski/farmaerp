-- Calculadora da curva ABC de produtos (fase 1 da calculadora de estoque): refaz a conta da curva com
-- as vendas reais da filial e parâmetros de teste (período, data final, faixas e expediente), sem gravar
-- nada. A conta dos dias úteis passa a ter uma função só, usada pela curva de verdade e pela simulação.

-- Dias úteis entre as duas datas (inclusive) com um expediente dado: o total e quantos dias valeram
-- 1, 0,5 e 0. No feriado (nacional ou cadastrado para a filial ou o grupo) vale o menor peso.
CREATE FUNCTION app.working_days_detail(p_branch_id uuid, p_from date, p_to date, p_calendar public.branch_calendar)
RETURNS TABLE (total numeric, full_days integer, half_days integer, closed_days integer)
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT COALESCE(pg_catalog.sum(w.weight), 0),
         (pg_catalog.count(*) FILTER (WHERE w.weight = 1))::integer,
         (pg_catalog.count(*) FILTER (WHERE w.weight = 0.5))::integer,
         (pg_catalog.count(*) FILTER (WHERE w.weight = 0))::integer
    FROM (
      SELECT CASE WHEN app.national_holiday(d.day) IS NOT NULL OR EXISTS (
                    SELECT 1 FROM public.holiday h
                     WHERE h.holiday_on = d.day AND h.deleted_at IS NULL AND h.economic_group_id = app.branch_group(p_branch_id)
                       AND (h.branch_id IS NULL OR h.branch_id = p_branch_id))
                  THEN LEAST(d.weight, app.day_weight((p_calendar).holiday)) ELSE d.weight END AS weight
        FROM (
          SELECT s.day::date AS day,
                 app.day_weight(CASE EXTRACT(dow FROM s.day)::integer
                   WHEN 0 THEN (p_calendar).sunday WHEN 1 THEN (p_calendar).monday WHEN 2 THEN (p_calendar).tuesday
                   WHEN 3 THEN (p_calendar).wednesday WHEN 4 THEN (p_calendar).thursday WHEN 5 THEN (p_calendar).friday
                   ELSE (p_calendar).saturday END) AS weight
            FROM pg_catalog.generate_series(p_from::timestamp, p_to::timestamp, interval '1 day') AS s(day)
        ) d
    ) w
$$;

-- A curva de verdade usa a mesma conta, com o expediente gravado da filial.
CREATE OR REPLACE FUNCTION app.branch_working_days(p_branch_id uuid, p_from date, p_to date) RETURNS numeric
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT d.total FROM app.working_days_detail(p_branch_id, p_from, p_to, app.branch_calendar_of(p_branch_id)) d
$$;

-- Simulação da curva ABC da filial. p_data: periodDays (7 a 730), endOn (até ontem; sem ele, ontem),
-- aMin a dMin e calendar (os oito campos do expediente; sem ele, o da filial). As exceções por
-- subcategoria continuam valendo. Entram os produtos vendidos no período e os que têm curva hoje.
-- Devolve o período, os dias úteis, a contagem por curva (hoje e simulada) e até 500 produtos.
CREATE FUNCTION app.product_abc_simulate(p_branch_id uuid, p_data jsonb, p_search text DEFAULT NULL, p_only_changed boolean DEFAULT false)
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
  field text;
  mode text;
  search text := NULLIF(pg_catalog.btrim(p_search), '');
  result jsonb;
BEGIN
  PERFORM app.require_product_abc_manage(p_branch_id);
  IF pg_catalog.jsonb_typeof(p_data) IS DISTINCT FROM 'object' THEN
    RAISE EXCEPTION 'Os parâmetros da curva ABC de produtos são inválidos.' USING ERRCODE = 'FA584', DETAIL = 'Simulação.';
  END IF;
  IF pg_catalog.jsonb_typeof(p_data -> 'periodDays') IS DISTINCT FROM 'number' OR (p_data ->> 'periodDays') !~ '^\d{1,3}$'
     OR (p_data ->> 'periodDays')::integer NOT BETWEEN 7 AND 730 THEN
    RAISE EXCEPTION 'Os parâmetros da curva ABC de produtos são inválidos.' USING ERRCODE = 'FA584', DETAIL = 'Campo periodDays.';
  END IF;
  period := (p_data ->> 'periodDays')::integer;
  mins := app.product_abc_mins(p_data);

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
  first_day := last_day - (period - 1);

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

REVOKE ALL ON ALL FUNCTIONS IN SCHEMA app FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.product_abc_simulate(uuid, jsonb, text, boolean) TO farmaerp_app;
