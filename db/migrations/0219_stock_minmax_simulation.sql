-- Calculadora de estoque, fase 3: estoque mínimo e máximo.
--
-- Mínimo = média limpa por dia × dias de mínimo da curva; máximo = média limpa por dia × dias de
-- máximo da curva. A média limpa é a da fase 2 (sem as vendas atípicas e sem os dias sem estoque),
-- dividida por 30. Os dias ficam gravados por subcategoria e curva, para a rede toda, com exceção por
-- filial. O mínimo e o máximo dos produtos ainda não são gravados: é simulação até a validação.

-- Dias de cobertura de uma subcategoria em cada curva. Sem filial: vale para a rede toda.
CREATE TABLE stock_coverage_rule (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  branch_id uuid REFERENCES branch (id),
  category_id uuid NOT NULL REFERENCES product_category (id),
  a_min_days smallint NOT NULL,
  a_max_days smallint NOT NULL,
  b_min_days smallint NOT NULL,
  b_max_days smallint NOT NULL,
  c_min_days smallint NOT NULL,
  c_max_days smallint NOT NULL,
  d_min_days smallint NOT NULL,
  d_max_days smallint NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid,
  CONSTRAINT stock_coverage_rule_days_check CHECK (
    a_min_days BETWEEN 1 AND a_max_days AND a_max_days <= 365
    AND b_min_days BETWEEN 1 AND b_max_days AND b_max_days <= 365
    AND c_min_days BETWEEN 1 AND c_max_days AND c_max_days <= 365
    AND d_min_days BETWEEN 1 AND d_max_days AND d_max_days <= 365)
);
CREATE UNIQUE INDEX stock_coverage_rule_group_key ON stock_coverage_rule (economic_group_id, category_id)
  WHERE branch_id IS NULL AND deleted_at IS NULL;
CREATE UNIQUE INDEX stock_coverage_rule_branch_key ON stock_coverage_rule (branch_id, category_id)
  WHERE branch_id IS NOT NULL AND deleted_at IS NULL;
CREATE INDEX stock_coverage_rule_category_idx ON stock_coverage_rule (category_id);
CREATE INDEX stock_coverage_rule_economic_group_id_idx ON stock_coverage_rule (economic_group_id);
CALL app.apply_table_standard('public.stock_coverage_rule');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON stock_coverage_rule
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns('economic_group_id', 'branch_id', 'category_id');
CREATE POLICY stock_coverage_rule_select ON stock_coverage_rule FOR SELECT TO farmaerp_app
  USING (economic_group_id = (SELECT app.current_user_group())
         AND (branch_id IS NULL OR branch_id = ANY ((SELECT app.permitted_branch_ids('products.view'))::uuid[])));
CREATE VIEW v_stock_coverage_rule WITH (security_invoker = true) AS
  SELECT * FROM stock_coverage_rule WHERE deleted_at IS NULL;

-- Os oito dias de um JSON ({aMin, aMax, bMin, bMax, cMin, cMax, dMin, dMax}), conferidos: inteiros de
-- 1 a 365, com o mínimo de cada curva até o máximo dela.
CREATE FUNCTION app.stock_coverage_days(p_data jsonb) RETURNS smallint[]
LANGUAGE plpgsql IMMUTABLE
SET search_path = ''
AS $$
DECLARE
  field text;
  days smallint[] := '{}';
BEGIN
  IF p_data IS NULL OR pg_catalog.jsonb_typeof(p_data) IS DISTINCT FROM 'object' THEN
    RAISE EXCEPTION 'Os dias de cobertura do estoque são inválidos.' USING ERRCODE = 'FA254', DETAIL = 'Dias ausentes.';
  END IF;
  FOREACH field IN ARRAY ARRAY['aMin', 'aMax', 'bMin', 'bMax', 'cMin', 'cMax', 'dMin', 'dMax'] LOOP
    IF pg_catalog.jsonb_typeof(p_data -> field) IS DISTINCT FROM 'number' OR (p_data ->> field) !~ '^\d{1,3}$'
       OR (p_data ->> field)::integer NOT BETWEEN 1 AND 365 THEN
      RAISE EXCEPTION 'Os dias de cobertura do estoque são inválidos.' USING ERRCODE = 'FA254', DETAIL = pg_catalog.format('Campo %s.', field);
    END IF;
    days := days || (p_data ->> field)::smallint;
  END LOOP;
  IF days[1] > days[2] OR days[3] > days[4] OR days[5] > days[6] OR days[7] > days[8] THEN
    RAISE EXCEPTION 'Os dias de cobertura do estoque são inválidos.' USING ERRCODE = 'FA254', DETAIL = 'Mínimo acima do máximo.';
  END IF;
  RETURN days;
END;
$$;

-- Quem altera os dias: na filial, quem configura a curva nela; na rede (sem filial), quem configura
-- a curva em todas as filiais.
CREATE FUNCTION app.require_stock_coverage_manage(p_branch_id uuid) RETURNS void
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF p_branch_id IS NOT NULL THEN
    PERFORM app.require_product_abc_manage(p_branch_id);
  ELSIF app.current_user_group() IS NULL OR NOT app.has_permission('products.abc_manage') THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.'
      USING ERRCODE = 'FA002', DETAIL = 'Dias de cobertura da rede sem products.abc_manage em todas as filiais.';
  END IF;
END;
$$;

-- Subcategorias do grupo com os dias da rede e os da filial (vazios quando não há cadastro).
CREATE FUNCTION app.stock_coverage_rules(p_branch_id uuid) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  group_id uuid := app.current_user_group();
BEGIN
  IF p_branch_id IS NULL OR app.branch_group(p_branch_id) IS DISTINCT FROM group_id
     OR NOT app.has_permission('products.view', p_branch_id) THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.'
      USING ERRCODE = 'FA002', DETAIL = 'Dias de cobertura sem products.view.';
  END IF;
  RETURN pg_catalog.jsonb_build_object(
    'canManageGroup', app.has_permission('products.abc_manage'),
    'canManageBranch', app.has_permission('products.abc_manage', p_branch_id),
    'rules', COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
               'categoryId', sub.id, 'path', dep.name || ' › ' || cat.name || ' › ' || sub.name,
               'group', CASE WHEN g.id IS NULL THEN NULL ELSE pg_catalog.jsonb_build_object(
                 'aMin', g.a_min_days, 'aMax', g.a_max_days, 'bMin', g.b_min_days, 'bMax', g.b_max_days,
                 'cMin', g.c_min_days, 'cMax', g.c_max_days, 'dMin', g.d_min_days, 'dMax', g.d_max_days) END,
               'branch', CASE WHEN b.id IS NULL THEN NULL ELSE pg_catalog.jsonb_build_object(
                 'aMin', b.a_min_days, 'aMax', b.a_max_days, 'bMin', b.b_min_days, 'bMax', b.b_max_days,
                 'cMin', b.c_min_days, 'cMax', b.c_max_days, 'dMin', b.d_min_days, 'dMax', b.d_max_days) END)
             ORDER BY dep.name, cat.name, sub.name, sub.id)
        FROM public.product_category sub
        JOIN public.product_category cat ON cat.id = sub.parent_id
        JOIN public.product_category dep ON dep.id = cat.parent_id
        LEFT JOIN public.stock_coverage_rule g ON g.category_id = sub.id AND g.branch_id IS NULL AND g.deleted_at IS NULL
        LEFT JOIN public.stock_coverage_rule b ON b.category_id = sub.id AND b.branch_id = p_branch_id AND b.deleted_at IS NULL
       WHERE sub.level = 3 AND sub.deleted_at IS NULL AND sub.economic_group_id = group_id
    ), '[]'::jsonb)
  );
END;
$$;

-- Grava os dias da subcategoria: sem filial, os da rede; com filial, a exceção dela. Sem dados, tira o
-- cadastro (a filial volta a usar os da rede; a rede fica sem dias nessa subcategoria).
CREATE FUNCTION app.set_stock_coverage_rule(p_branch_id uuid, p_category_id uuid, p_data jsonb) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  group_id uuid := app.current_user_group();
  days smallint[];
BEGIN
  PERFORM app.require_stock_coverage_manage(p_branch_id);
  IF NOT EXISTS (
    SELECT 1 FROM public.product_category c
     WHERE c.id = p_category_id AND c.deleted_at IS NULL AND c.level = 3 AND c.economic_group_id = group_id
  ) THEN
    RAISE EXCEPTION 'Os dias de cobertura do estoque são inválidos.'
      USING ERRCODE = 'FA254', DETAIL = pg_catalog.format('product_category %s não é subcategoria do grupo.', p_category_id);
  END IF;
  IF p_data IS NULL OR pg_catalog.jsonb_typeof(p_data) = 'null' THEN
    UPDATE public.stock_coverage_rule r SET deleted_at = pg_catalog.now()
     WHERE r.economic_group_id = group_id AND r.category_id = p_category_id AND r.deleted_at IS NULL
       AND r.branch_id IS NOT DISTINCT FROM p_branch_id;
    RETURN;
  END IF;
  days := app.stock_coverage_days(p_data);
  UPDATE public.stock_coverage_rule r
     SET a_min_days = days[1], a_max_days = days[2], b_min_days = days[3], b_max_days = days[4],
         c_min_days = days[5], c_max_days = days[6], d_min_days = days[7], d_max_days = days[8]
   WHERE r.economic_group_id = group_id AND r.category_id = p_category_id AND r.deleted_at IS NULL
     AND r.branch_id IS NOT DISTINCT FROM p_branch_id;
  IF NOT FOUND THEN
    INSERT INTO public.stock_coverage_rule (economic_group_id, branch_id, category_id,
      a_min_days, a_max_days, b_min_days, b_max_days, c_min_days, c_max_days, d_min_days, d_max_days)
    VALUES (group_id, p_branch_id, p_category_id, days[1], days[2], days[3], days[4], days[5], days[6], days[7], days[8]);
  END IF;
END;
$$;

-- "Preencher as vazias com o padrão": dá os dias informados (sem dados, A 5/10, B 8/15, C 10/20 e
-- D 18/35) a toda subcategoria da rede que ainda não tem dias. Devolve quantas foram preenchidas.
CREATE FUNCTION app.fill_stock_coverage_rules(p_data jsonb) RETURNS integer
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  group_id uuid := app.current_user_group();
  days smallint[];
  filled integer;
BEGIN
  PERFORM app.require_stock_coverage_manage(NULL);
  days := app.stock_coverage_days(COALESCE(NULLIF(p_data, 'null'::jsonb),
    '{"aMin":5,"aMax":10,"bMin":8,"bMax":15,"cMin":10,"cMax":20,"dMin":18,"dMax":35}'::jsonb));
  INSERT INTO public.stock_coverage_rule (economic_group_id, branch_id, category_id,
    a_min_days, a_max_days, b_min_days, b_max_days, c_min_days, c_max_days, d_min_days, d_max_days)
  SELECT group_id, NULL, sub.id, days[1], days[2], days[3], days[4], days[5], days[6], days[7], days[8]
    FROM public.product_category sub
   WHERE sub.level = 3 AND sub.deleted_at IS NULL AND sub.economic_group_id = group_id
     AND NOT EXISTS (SELECT 1 FROM public.stock_coverage_rule r
                      WHERE r.category_id = sub.id AND r.branch_id IS NULL AND r.deleted_at IS NULL);
  GET DIAGNOSTICS filled = ROW_COUNT;
  RETURN filled;
END;
$$;

-- As médias de cada produto vendido no período (a conta da fase 2, num lugar só): a de hoje, a sem
-- as vendas atípicas e a sem as atípicas e sem os dias sem estoque.
CREATE FUNCTION app.product_average_rows(p_branch_id uuid, p_from date, p_to date, p_calendar public.branch_calendar,
                                         p_sensitivity numeric, p_floor numeric, p_min_sales integer)
RETURNS TABLE (product_id uuid, quantity numeric, sales_count integer, typical numeric, limit_quantity numeric,
               atypical_sales integer, atypical_quantity numeric, zero_days numeric, zero_calendar_days integer,
               average_today numeric, average_clean numeric, average_available numeric)
LANGUAGE sql STABLE
SET search_path = ''
AS $$
  WITH days AS (
    SELECT d.total FROM app.working_days_detail(p_branch_id, p_from, p_to, p_calendar) d
  ), sold AS (
    SELECT q.product_id, q.quantity FROM app.product_abc_quantities(p_branch_id, p_from, p_to) q
  ), units AS (
    SELECT u.product_id, pg_catalog.max(u.sales_count) AS sales_count, pg_catalog.max(u.typical) AS typical,
           pg_catalog.max(u.limit_quantity) AS limit_quantity,
           (pg_catalog.count(*) FILTER (WHERE u.atypical))::integer AS atypical_sales,
           COALESCE(pg_catalog.sum(u.quantity - u.returned) FILTER (WHERE u.atypical), 0) AS atypical_quantity
      FROM app.product_sale_units(p_branch_id, p_from, p_to, p_sensitivity, p_floor, p_min_sales) u
     GROUP BY u.product_id
  ), weights AS (
    SELECT w.day, w.weight FROM app.working_day_weights(p_branch_id, p_from, p_to, p_calendar) w
  ), zero AS (
    SELECT z.product_id, pg_catalog.sum(w.weight) AS zero_days, pg_catalog.count(*)::integer AS zero_calendar_days
      FROM app.product_zero_stock_ranges(p_branch_id, p_from, p_to) z
      JOIN weights w ON w.day BETWEEN z.from_day AND z.to_day
     GROUP BY z.product_id
  ), measured AS (
    SELECT s.product_id, s.quantity::numeric AS quantity, COALESCE(u.sales_count, 0)::integer AS sales_count,
           u.typical::numeric AS typical, u.limit_quantity::numeric AS limit_quantity,
           COALESCE(u.atypical_sales, 0) AS atypical_sales, COALESCE(u.atypical_quantity, 0)::numeric AS atypical_quantity,
           COALESCE(z.zero_days, 0)::numeric AS zero_days, COALESCE(z.zero_calendar_days, 0) AS zero_calendar_days
      FROM sold s
      LEFT JOIN units u ON u.product_id = s.product_id
      LEFT JOIN zero z ON z.product_id = s.product_id
  )
  SELECT m.product_id, m.quantity, m.sales_count, m.typical, m.limit_quantity, m.atypical_sales, m.atypical_quantity,
         m.zero_days, m.zero_calendar_days,
         CASE WHEN days.total > 0 THEN pg_catalog.round(m.quantity / days.total * 30, 4) ELSE 0 END,
         CASE WHEN days.total > 0 THEN pg_catalog.round((m.quantity - m.atypical_quantity) / days.total * 30, 4) ELSE 0 END,
         CASE WHEN days.total - m.zero_days > 0
              THEN pg_catalog.round((m.quantity - m.atypical_quantity) / (days.total - m.zero_days) * 30, 4) ELSE 0 END
    FROM measured m CROSS JOIN days
$$;

-- A simulação da fase 2 passa a usar a conta acima (mesmo resultado).
CREATE OR REPLACE FUNCTION app.product_average_simulate(p_branch_id uuid, p_data jsonb, p_search text DEFAULT NULL, p_only_affected boolean DEFAULT false)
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

  WITH decided AS (
    SELECT m.*, p.code, p.display_name AS name, p.search_text
      FROM app.product_average_rows(p_branch_id, win.first_day, win.last_day, win.calendar,
                                    cut.sensitivity, cut.floor_quantity, cut.min_sales) m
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

-- Simulação do estoque mínimo e máximo da filial: para cada produto vendido no período, a média limpa
-- (sem atípicas e sem dias sem estoque), a curva gravada, os dias da subcategoria (os da filial, quando
-- há; senão os da rede), o mínimo, o máximo, o estoque de agora e a situação:
--   no_curve (sem curva gravada), no_days (subcategoria sem dias), below, within ou above.
-- Arredonda para cima; com venda, o mínimo é pelo menos 1 e o máximo nunca fica abaixo do mínimo.
-- p_status filtra a lista. Devolve os totais e até 500 produtos.
CREATE FUNCTION app.stock_minmax_simulate(p_branch_id uuid, p_data jsonb, p_search text DEFAULT NULL, p_status text DEFAULT NULL)
RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  group_id uuid := app.branch_group(p_branch_id);
  win record;
  cut record;
  days record;
  search text := NULLIF(pg_catalog.btrim(p_search), '');
  result jsonb;
BEGIN
  PERFORM app.require_product_abc_manage(p_branch_id);
  IF p_status IS NOT NULL AND p_status NOT IN ('no_curve', 'no_days', 'below', 'within', 'above') THEN
    RAISE EXCEPTION 'Os dias de cobertura do estoque são inválidos.' USING ERRCODE = 'FA254', DETAIL = 'Filtro de situação.';
  END IF;
  SELECT * INTO win FROM app.simulation_window(p_branch_id, p_data);
  SELECT * INTO cut FROM app.product_average_cut(p_data);
  SELECT * INTO days FROM app.working_days_detail(p_branch_id, win.first_day, win.last_day, win.calendar);

  WITH measured AS (
    SELECT m.product_id, m.average_available AS average, p.code, p.display_name AS name, p.search_text,
           pa.curve, sub.id AS category_id,
           CASE WHEN sub.id IS NOT NULL THEN dep.name || ' › ' || cat.name || ' › ' || sub.name END AS path,
           CASE WHEN rule.id IS NULL THEN NULL WHEN rule.branch_id IS NULL THEN 'group' ELSE 'branch' END AS days_source,
           CASE pa.curve WHEN 'A' THEN rule.a_min_days WHEN 'B' THEN rule.b_min_days
                         WHEN 'C' THEN rule.c_min_days WHEN 'D' THEN rule.d_min_days END AS min_days,
           CASE pa.curve WHEN 'A' THEN rule.a_max_days WHEN 'B' THEN rule.b_max_days
                         WHEN 'C' THEN rule.c_max_days WHEN 'D' THEN rule.d_max_days END AS max_days,
           (SELECT COALESCE(pg_catalog.sum(sb.quantity), 0) FROM public.stock_balance sb
             WHERE sb.branch_id = p_branch_id AND sb.product_id = m.product_id AND sb.deleted_at IS NULL) AS stock
      FROM app.product_average_rows(p_branch_id, win.first_day, win.last_day, win.calendar,
                                    cut.sensitivity, cut.floor_quantity, cut.min_sales) m
      JOIN public.product p ON p.id = m.product_id AND p.deleted_at IS NULL
      LEFT JOIN public.product_abc pa ON pa.branch_id = p_branch_id AND pa.product_id = m.product_id AND pa.deleted_at IS NULL
      LEFT JOIN public.product_category sub ON sub.id = p.category_id AND sub.level = 3 AND sub.deleted_at IS NULL
      LEFT JOIN public.product_category cat ON cat.id = sub.parent_id
      LEFT JOIN public.product_category dep ON dep.id = cat.parent_id
      LEFT JOIN LATERAL (
        SELECT c.* FROM public.stock_coverage_rule c
         WHERE c.category_id = sub.id AND c.economic_group_id = group_id AND c.deleted_at IS NULL
           AND (c.branch_id IS NULL OR c.branch_id = p_branch_id)
         ORDER BY c.branch_id NULLS LAST LIMIT 1
      ) rule ON true
  ), sized AS (
    SELECT m.*,
           CASE WHEN m.min_days IS NULL THEN NULL WHEN m.average <= 0 THEN 0
                ELSE GREATEST(1, pg_catalog.ceil(m.average / 30 * m.min_days)) END AS minimum
      FROM measured m
  ), decided AS (
    SELECT s.*,
           CASE WHEN s.max_days IS NULL THEN NULL WHEN s.average <= 0 THEN 0
                ELSE GREATEST(s.minimum, pg_catalog.ceil(s.average / 30 * s.max_days)) END AS maximum
      FROM sized s
  ), judged AS (
    SELECT d.*,
           CASE WHEN d.curve IS NULL THEN 'no_curve' WHEN d.min_days IS NULL THEN 'no_days'
                WHEN d.stock < d.minimum THEN 'below' WHEN d.stock > d.maximum THEN 'above' ELSE 'within' END AS status
      FROM decided d
  ), listed AS (
    SELECT j.* FROM judged j
     WHERE (p_status IS NULL OR j.status = p_status)
       AND (search IS NULL
            OR j.search_text LIKE '%' || app.normalize_search(search) || '%'
            OR j.code::text = search
            OR EXISTS (SELECT 1 FROM public.product_barcode pb
                        WHERE pb.product_id = j.product_id AND pb.deleted_at IS NULL AND pb.code = search))
  )
  SELECT pg_catalog.jsonb_build_object(
    'periodDays', win.period_days, 'periodFrom', win.first_day, 'periodTo', win.last_day, 'workingDays', days.total,
    'total', (SELECT pg_catalog.count(*) FROM judged),
    'below', (SELECT pg_catalog.count(*) FROM judged j WHERE j.status = 'below'),
    'within', (SELECT pg_catalog.count(*) FROM judged j WHERE j.status = 'within'),
    'above', (SELECT pg_catalog.count(*) FROM judged j WHERE j.status = 'above'),
    'noCurve', (SELECT pg_catalog.count(*) FROM judged j WHERE j.status = 'no_curve'),
    'noDays', (SELECT pg_catalog.count(*) FROM judged j WHERE j.status = 'no_days'),
    'listed', (SELECT pg_catalog.count(*) FROM listed),
    'products', COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
               'id', t.product_id, 'code', t.code, 'name', t.name, 'path', t.path, 'curve', t.curve,
               'average', t.average, 'daysSource', CASE WHEN t.status IN ('no_curve', 'no_days') THEN NULL ELSE t.days_source END,
               'minDays', t.min_days, 'maxDays', t.max_days,
               'minimum', CASE WHEN t.status IN ('no_curve', 'no_days') THEN NULL ELSE t.minimum END,
               'maximum', CASE WHEN t.status IN ('no_curve', 'no_days') THEN NULL ELSE t.maximum END,
               'stock', t.stock, 'status', t.status)
             ORDER BY t.average DESC, t.name, t.product_id)
        FROM (SELECT * FROM listed l ORDER BY l.average DESC, l.name, l.product_id LIMIT 500) t
    ), '[]'::jsonb)
  ) INTO result;
  RETURN result;
END;
$$;

GRANT SELECT ON stock_coverage_rule, v_stock_coverage_rule TO farmaerp_app;

REVOKE ALL ON ALL FUNCTIONS IN SCHEMA app FROM PUBLIC;
GRANT EXECUTE ON FUNCTION
  app.stock_coverage_rules(uuid),
  app.set_stock_coverage_rule(uuid, uuid, jsonb),
  app.fill_stock_coverage_rules(jsonb),
  app.stock_minmax_simulate(uuid, jsonb, text, text)
TO farmaerp_app;
