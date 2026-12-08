-- Calculadora de estoque, fase 4: o mínimo e o máximo ficam gravados em cada produto, por filial.
--
-- A gravação usa os parâmetros oficiais da filial: o período e o expediente da curva ABC e o corte das
-- vendas atípicas guardado aqui. Depois da primeira gravação pela retaguarda, a rotina da curva ABC
-- refaz o mínimo e o máximo a cada recálculo. Produto travado à mão não é alterado pela conta.

-- Corte das vendas atípicas e rotina do mínimo e máximo na filial.
CREATE TABLE stock_minmax_setting (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  branch_id uuid NOT NULL REFERENCES branch (id),
  sensitivity numeric(3, 1) NOT NULL DEFAULT 3 CONSTRAINT stock_minmax_setting_sensitivity_check CHECK (sensitivity BETWEEN 2 AND 50),
  floor_quantity integer NOT NULL DEFAULT 10 CONSTRAINT stock_minmax_setting_floor_check CHECK (floor_quantity BETWEEN 1 AND 999999),
  min_sales smallint NOT NULL DEFAULT 5 CONSTRAINT stock_minmax_setting_min_sales_check CHECK (min_sales BETWEEN 3 AND 100),
  auto_enabled boolean NOT NULL DEFAULT false,
  last_run_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid
);
CREATE UNIQUE INDEX stock_minmax_setting_branch_key ON stock_minmax_setting (branch_id) WHERE deleted_at IS NULL;
CREATE INDEX stock_minmax_setting_economic_group_id_idx ON stock_minmax_setting (economic_group_id);
CALL app.apply_table_standard('public.stock_minmax_setting');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON stock_minmax_setting
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns('economic_group_id', 'branch_id');
CREATE POLICY stock_minmax_setting_select ON stock_minmax_setting FOR SELECT TO farmaerp_app
  USING (economic_group_id = (SELECT app.current_user_group())
         AND branch_id = ANY ((SELECT app.permitted_branch_ids('products.view'))::uuid[]));
CREATE VIEW v_stock_minmax_setting WITH (security_invoker = true) AS SELECT * FROM stock_minmax_setting WHERE deleted_at IS NULL;

-- Mínimo e máximo do produto na filial. minimum/maximum são os que valem; calculated_* são os da
-- última conta (iguais aos que valem, a não ser que o produto esteja travado à mão). Vazios: sem
-- mínimo e máximo (sem venda no período, sem curva ou sem dias na subcategoria).
CREATE TABLE product_stock_level (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  branch_id uuid NOT NULL REFERENCES branch (id),
  product_id uuid NOT NULL REFERENCES product (id),
  minimum integer,
  maximum integer,
  locked boolean NOT NULL DEFAULT false,
  calculated_minimum integer,
  calculated_maximum integer,
  average numeric(16, 4),
  curve text CONSTRAINT product_stock_level_curve_check CHECK (curve IN ('A', 'B', 'C', 'D')),
  min_days smallint,
  max_days smallint,
  calculated_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid,
  CONSTRAINT product_stock_level_range_check CHECK (
    (minimum IS NULL) = (maximum IS NULL) AND minimum >= 0 AND minimum <= maximum AND maximum <= 9999999),
  CONSTRAINT product_stock_level_calculated_check CHECK (
    (calculated_minimum IS NULL) = (calculated_maximum IS NULL) AND calculated_minimum >= 0
    AND calculated_minimum <= calculated_maximum AND calculated_maximum <= 9999999),
  CONSTRAINT product_stock_level_locked_check CHECK (NOT locked OR minimum IS NOT NULL)
);
CREATE UNIQUE INDEX product_stock_level_branch_product_key ON product_stock_level (branch_id, product_id) WHERE deleted_at IS NULL;
CREATE INDEX product_stock_level_product_idx ON product_stock_level (product_id);
CREATE INDEX product_stock_level_economic_group_id_idx ON product_stock_level (economic_group_id);
CALL app.apply_table_standard('public.product_stock_level');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON product_stock_level
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns('economic_group_id', 'branch_id', 'product_id');
CREATE POLICY product_stock_level_select ON product_stock_level FOR SELECT TO farmaerp_app
  USING (economic_group_id = (SELECT app.current_user_group())
         AND branch_id = ANY ((SELECT app.permitted_branch_ids('products.view'))::uuid[]));
CREATE VIEW v_product_stock_level WITH (security_invoker = true) AS SELECT * FROM product_stock_level WHERE deleted_at IS NULL;

-- Histórico das mudanças do mínimo e do máximo que valem. Ninguém altera.
-- reason: save (gravado pela retaguarda), routine (rotina), lock (travado à mão) ou unlock (destravado).
CREATE TABLE product_stock_level_event (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  branch_id uuid NOT NULL REFERENCES branch (id),
  product_id uuid NOT NULL REFERENCES product (id),
  from_minimum integer,
  from_maximum integer,
  to_minimum integer,
  to_maximum integer,
  reason text NOT NULL CONSTRAINT product_stock_level_event_reason_check CHECK (reason IN ('save', 'routine', 'lock', 'unlock')),
  occurred_at timestamptz NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid
);
CREATE INDEX product_stock_level_event_product_idx ON product_stock_level_event (product_id, occurred_at DESC);
CREATE INDEX product_stock_level_event_branch_idx ON product_stock_level_event (branch_id, occurred_at DESC);
CREATE INDEX product_stock_level_event_economic_group_id_idx ON product_stock_level_event (economic_group_id);
CALL app.apply_table_standard('public.product_stock_level_event');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON product_stock_level_event
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns(
    'economic_group_id', 'branch_id', 'product_id', 'from_minimum', 'from_maximum', 'to_minimum', 'to_maximum', 'reason', 'occurred_at');
CREATE POLICY product_stock_level_event_select ON product_stock_level_event FOR SELECT TO farmaerp_app
  USING (economic_group_id = (SELECT app.current_user_group())
         AND branch_id = ANY ((SELECT app.permitted_branch_ids('products.view'))::uuid[]));
CREATE VIEW v_product_stock_level_event WITH (security_invoker = true) AS SELECT * FROM product_stock_level_event WHERE deleted_at IS NULL;

-- Parâmetros do mínimo e máximo da filial; sem cadastro, os padrões (rotina desligada).
CREATE FUNCTION app.stock_minmax_setting_of(p_branch_id uuid) RETURNS public.stock_minmax_setting
LANGUAGE plpgsql STABLE
SET search_path = ''
AS $$
DECLARE
  setting public.stock_minmax_setting;
BEGIN
  SELECT * INTO setting FROM public.stock_minmax_setting s WHERE s.branch_id = p_branch_id AND s.deleted_at IS NULL;
  IF NOT FOUND THEN
    setting.sensitivity := 3; setting.floor_quantity := 10; setting.min_sales := 5; setting.auto_enabled := false;
  END IF;
  RETURN setting;
END;
$$;

-- A conta do mínimo e do máximo (a da fase 3, num lugar só): para cada produto vendido no período, a
-- média limpa, a curva gravada, os dias da subcategoria, o mínimo, o máximo, o estoque e a situação.
CREATE FUNCTION app.stock_minmax_rows(p_branch_id uuid, p_from date, p_to date, p_calendar public.branch_calendar,
                                      p_sensitivity numeric, p_floor numeric, p_min_sales integer)
RETURNS TABLE (product_id uuid, code bigint, name text, search_text text, path text, curve text, average numeric,
               days_source text, min_days smallint, max_days smallint, minimum integer, maximum integer, stock numeric, status text)
LANGUAGE sql STABLE
SET search_path = ''
AS $$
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
      FROM app.product_average_rows(p_branch_id, p_from, p_to, p_calendar, p_sensitivity, p_floor, p_min_sales) m
      JOIN public.product p ON p.id = m.product_id AND p.deleted_at IS NULL
      LEFT JOIN public.product_abc pa ON pa.branch_id = p_branch_id AND pa.product_id = m.product_id AND pa.deleted_at IS NULL
      LEFT JOIN public.product_category sub ON sub.id = p.category_id AND sub.level = 3 AND sub.deleted_at IS NULL
      LEFT JOIN public.product_category cat ON cat.id = sub.parent_id
      LEFT JOIN public.product_category dep ON dep.id = cat.parent_id
      LEFT JOIN LATERAL (
        SELECT c.* FROM public.stock_coverage_rule c
         WHERE c.category_id = sub.id AND c.economic_group_id = app.branch_group(p_branch_id) AND c.deleted_at IS NULL
           AND (c.branch_id IS NULL OR c.branch_id = p_branch_id)
         ORDER BY c.branch_id NULLS LAST LIMIT 1
      ) rule ON true
  ), sized AS (
    SELECT m.*,
           CASE WHEN m.min_days IS NULL THEN NULL WHEN m.average <= 0 THEN 0
                ELSE LEAST(9999999, GREATEST(1, pg_catalog.ceil(m.average / 30 * m.min_days)))::integer END AS minimum
      FROM measured m
  ), decided AS (
    SELECT s.*,
           CASE WHEN s.max_days IS NULL THEN NULL WHEN s.average <= 0 THEN 0
                ELSE LEAST(9999999, GREATEST(s.minimum, pg_catalog.ceil(s.average / 30 * s.max_days)))::integer END AS maximum
      FROM sized s
  )
  SELECT d.product_id, d.code, d.name, d.search_text, d.path, d.curve, d.average, d.days_source, d.min_days, d.max_days,
         d.minimum, d.maximum, d.stock,
         CASE WHEN d.curve IS NULL THEN 'no_curve' WHEN d.min_days IS NULL THEN 'no_days'
              WHEN d.stock < d.minimum THEN 'below' WHEN d.stock > d.maximum THEN 'above' ELSE 'within' END
    FROM decided d
$$;

-- A simulação da fase 3 passa a usar a conta acima e mostra, ao lado, o que está gravado no produto.
CREATE OR REPLACE FUNCTION app.stock_minmax_simulate(p_branch_id uuid, p_data jsonb, p_search text DEFAULT NULL, p_status text DEFAULT NULL)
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
  IF p_status IS NOT NULL AND p_status NOT IN ('no_curve', 'no_days', 'below', 'within', 'above') THEN
    RAISE EXCEPTION 'Os dias de cobertura do estoque são inválidos.' USING ERRCODE = 'FA254', DETAIL = 'Filtro de situação.';
  END IF;
  SELECT * INTO win FROM app.simulation_window(p_branch_id, p_data);
  SELECT * INTO cut FROM app.product_average_cut(p_data);
  SELECT * INTO days FROM app.working_days_detail(p_branch_id, win.first_day, win.last_day, win.calendar);

  WITH judged AS (
    SELECT r.*, l.minimum AS saved_minimum, l.maximum AS saved_maximum, COALESCE(l.locked, false) AS locked
      FROM app.stock_minmax_rows(p_branch_id, win.first_day, win.last_day, win.calendar,
                                 cut.sensitivity, cut.floor_quantity, cut.min_sales) r
      LEFT JOIN public.product_stock_level l ON l.branch_id = p_branch_id AND l.product_id = r.product_id AND l.deleted_at IS NULL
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
               'stock', t.stock, 'status', t.status,
               'savedMinimum', t.saved_minimum, 'savedMaximum', t.saved_maximum, 'locked', t.locked)
             ORDER BY t.average DESC, t.name, t.product_id)
        FROM (SELECT * FROM listed l ORDER BY l.average DESC, l.name, l.product_id LIMIT 500) t
    ), '[]'::jsonb)
  ) INTO result;
  RETURN result;
END;
$$;

-- O que a gravação mudaria agora na filial, com os parâmetros oficiais: cada produto da conta e cada
-- produto que já tem mínimo e máximo gravados. change: none, new, removed, up, down ou locked.
CREATE FUNCTION app.stock_minmax_changes(p_branch_id uuid, p_at timestamptz)
RETURNS TABLE (product_id uuid, average numeric, curve text, min_days smallint, max_days smallint,
               new_minimum integer, new_maximum integer, level_id uuid, old_minimum integer, old_maximum integer,
               locked boolean, change text)
LANGUAGE plpgsql STABLE
SET search_path = ''
AS $$
#variable_conflict use_column
DECLARE
  abc public.product_abc_setting := app.product_abc_setting_of(p_branch_id);
  setting public.stock_minmax_setting := app.stock_minmax_setting_of(p_branch_id);
  last_day date := (p_at AT TIME ZONE 'America/Sao_Paulo')::date - 1;
  first_day date;
BEGIN
  first_day := last_day - (abc.period_days - 1);
  RETURN QUERY
  WITH calc AS (
    SELECT r.product_id, r.average, r.curve, r.min_days, r.max_days,
           CASE WHEN r.status IN ('below', 'within', 'above') THEN r.minimum END AS minimum,
           CASE WHEN r.status IN ('below', 'within', 'above') THEN r.maximum END AS maximum
      FROM app.stock_minmax_rows(p_branch_id, first_day, last_day, app.branch_calendar_of(p_branch_id),
                                 setting.sensitivity, setting.floor_quantity, setting.min_sales::integer) r
  ), level AS (
    SELECT l.id, l.product_id, l.minimum, l.maximum, l.locked
      FROM public.product_stock_level l WHERE l.branch_id = p_branch_id AND l.deleted_at IS NULL
  )
  SELECT COALESCE(c.product_id, l.product_id), c.average, c.curve, c.min_days, c.max_days, c.minimum, c.maximum,
         l.id, l.minimum, l.maximum, COALESCE(l.locked, false),
         CASE WHEN COALESCE(l.locked, false) THEN 'locked'
              WHEN l.minimum IS NOT DISTINCT FROM c.minimum AND l.maximum IS NOT DISTINCT FROM c.maximum THEN 'none'
              WHEN l.minimum IS NULL THEN 'new'
              WHEN c.minimum IS NULL THEN 'removed'
              WHEN c.maximum > l.maximum OR (c.maximum = l.maximum AND c.minimum > l.minimum) THEN 'up'
              ELSE 'down' END
    FROM calc c FULL JOIN level l ON l.product_id = c.product_id;
END;
$$;

-- Grava a conta na filial: atualiza o calculado de todos e o que vale dos não travados, com histórico.
CREATE FUNCTION app.stock_minmax_apply(p_branch_id uuid, p_at timestamptz, p_reason text) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  group_id uuid := app.branch_group(p_branch_id);
  result jsonb;
BEGIN
  IF NOT EXISTS (SELECT 1 FROM public.stock_minmax_setting s WHERE s.branch_id = p_branch_id AND s.deleted_at IS NULL) THEN
    INSERT INTO public.stock_minmax_setting (economic_group_id, branch_id) VALUES (group_id, p_branch_id);
  END IF;
  WITH ch AS MATERIALIZED (
    SELECT * FROM app.stock_minmax_changes(p_branch_id, p_at)
  ), updated AS (
    UPDATE public.product_stock_level l
       SET calculated_minimum = ch.new_minimum, calculated_maximum = ch.new_maximum, average = ch.average, curve = ch.curve,
           min_days = ch.min_days, max_days = ch.max_days, calculated_at = p_at,
           minimum = CASE WHEN l.locked THEN l.minimum ELSE ch.new_minimum END,
           maximum = CASE WHEN l.locked THEN l.maximum ELSE ch.new_maximum END
      FROM ch WHERE l.id = ch.level_id
    RETURNING 1
  ), inserted AS (
    INSERT INTO public.product_stock_level (economic_group_id, branch_id, product_id, minimum, maximum, calculated_minimum,
                                            calculated_maximum, average, curve, min_days, max_days, calculated_at)
    SELECT group_id, p_branch_id, ch.product_id, ch.new_minimum, ch.new_maximum, ch.new_minimum, ch.new_maximum,
           ch.average, ch.curve, ch.min_days, ch.max_days, p_at
      FROM ch WHERE ch.level_id IS NULL AND ch.new_minimum IS NOT NULL
    RETURNING 1
  ), logged AS (
    INSERT INTO public.product_stock_level_event (economic_group_id, branch_id, product_id, from_minimum, from_maximum,
                                                  to_minimum, to_maximum, reason, occurred_at)
    SELECT group_id, p_branch_id, ch.product_id, ch.old_minimum, ch.old_maximum, ch.new_minimum, ch.new_maximum, p_reason, p_at
      FROM ch WHERE ch.change IN ('new', 'removed', 'up', 'down')
    RETURNING 1
  )
  SELECT pg_catalog.jsonb_build_object(
    'total', (SELECT pg_catalog.count(*) FROM ch WHERE ch.new_minimum IS NOT NULL),
    'changed', (SELECT pg_catalog.count(*) FROM logged),
    'new', (SELECT pg_catalog.count(*) FROM ch WHERE ch.change = 'new'),
    'removed', (SELECT pg_catalog.count(*) FROM ch WHERE ch.change = 'removed'),
    'up', (SELECT pg_catalog.count(*) FROM ch WHERE ch.change = 'up'),
    'down', (SELECT pg_catalog.count(*) FROM ch WHERE ch.change = 'down'),
    'locked', (SELECT pg_catalog.count(*) FROM ch WHERE ch.change = 'locked'),
    'touched', (SELECT pg_catalog.count(*) FROM updated) + (SELECT pg_catalog.count(*) FROM inserted)
  ) - 'touched' INTO result;
  UPDATE public.stock_minmax_setting s SET last_run_at = p_at WHERE s.branch_id = p_branch_id AND s.deleted_at IS NULL;
  RETURN result;
END;
$$;

-- Retaguarda: o que a gravação mudaria agora (nada é gravado).
CREATE FUNCTION app.stock_minmax_preview(p_branch_id uuid) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  abc public.product_abc_setting;
  result jsonb;
BEGIN
  PERFORM app.require_product_abc_manage(p_branch_id);
  abc := app.product_abc_setting_of(p_branch_id);
  SELECT pg_catalog.jsonb_build_object(
    'periodFrom', app.local_today() - abc.period_days, 'periodTo', app.local_today() - 1,
    'total', pg_catalog.count(*) FILTER (WHERE ch.new_minimum IS NOT NULL),
    'changed', pg_catalog.count(*) FILTER (WHERE ch.change IN ('new', 'removed', 'up', 'down')),
    'new', pg_catalog.count(*) FILTER (WHERE ch.change = 'new'),
    'removed', pg_catalog.count(*) FILTER (WHERE ch.change = 'removed'),
    'up', pg_catalog.count(*) FILTER (WHERE ch.change = 'up'),
    'down', pg_catalog.count(*) FILTER (WHERE ch.change = 'down'),
    'locked', pg_catalog.count(*) FILTER (WHERE ch.change = 'locked'))
    INTO result
    FROM app.stock_minmax_changes(p_branch_id, pg_catalog.now()) ch;
  RETURN result;
END;
$$;

-- "Gravar mínimo e máximo": grava a conta de agora na filial. A primeira gravação liga a rotina.
CREATE FUNCTION app.stock_minmax_save(p_branch_id uuid) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  first_time boolean;
  result jsonb;
BEGIN
  PERFORM app.require_product_abc_manage(p_branch_id);
  first_time := (app.stock_minmax_setting_of(p_branch_id)).last_run_at IS NULL;
  result := app.stock_minmax_apply(p_branch_id, pg_catalog.now(), 'save');
  IF first_time THEN
    UPDATE public.stock_minmax_setting s SET auto_enabled = true WHERE s.branch_id = p_branch_id AND s.deleted_at IS NULL;
  END IF;
  RETURN result;
END;
$$;

-- Retaguarda: corte das vendas atípicas, rotina e contagem do que está gravado na filial.
CREATE FUNCTION app.stock_minmax_settings(p_branch_id uuid) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  setting public.stock_minmax_setting;
BEGIN
  IF p_branch_id IS NULL OR app.branch_group(p_branch_id) IS DISTINCT FROM app.current_user_group()
     OR NOT app.has_permission('products.view', p_branch_id) THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.'
      USING ERRCODE = 'FA002', DETAIL = 'Mínimo e máximo sem products.view.';
  END IF;
  setting := app.stock_minmax_setting_of(p_branch_id);
  RETURN pg_catalog.jsonb_build_object(
    'sensitivity', setting.sensitivity, 'floor', setting.floor_quantity, 'minSales', setting.min_sales,
    'autoEnabled', setting.auto_enabled, 'lastRunAt', setting.last_run_at,
    'canManage', app.has_permission('products.abc_manage', p_branch_id),
    'saved', (SELECT pg_catalog.count(*) FROM public.product_stock_level l
               WHERE l.branch_id = p_branch_id AND l.deleted_at IS NULL AND l.minimum IS NOT NULL),
    'locked', (SELECT pg_catalog.count(*) FROM public.product_stock_level l
                WHERE l.branch_id = p_branch_id AND l.deleted_at IS NULL AND l.locked));
END;
$$;

-- Troca o corte das vendas atípicas ({sensitivity, floor, minSales}) e liga ou desliga a rotina ({autoEnabled}).
CREATE FUNCTION app.set_stock_minmax_settings(p_branch_id uuid, p_data jsonb) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  cut record;
BEGIN
  PERFORM app.require_product_abc_manage(p_branch_id);
  IF pg_catalog.jsonb_typeof(p_data) IS DISTINCT FROM 'object' OR NOT p_data ?& ARRAY['sensitivity', 'floor', 'minSales', 'autoEnabled']
     OR pg_catalog.jsonb_typeof(p_data -> 'autoEnabled') IS DISTINCT FROM 'boolean' THEN
    RAISE EXCEPTION 'Os parâmetros da média mensal são inválidos.' USING ERRCODE = 'FA253', DETAIL = 'Parâmetros do mínimo e máximo.';
  END IF;
  SELECT * INTO cut FROM app.product_average_cut(p_data);
  IF NOT EXISTS (SELECT 1 FROM public.stock_minmax_setting s WHERE s.branch_id = p_branch_id AND s.deleted_at IS NULL) THEN
    INSERT INTO public.stock_minmax_setting (economic_group_id, branch_id) VALUES (app.branch_group(p_branch_id), p_branch_id);
  END IF;
  UPDATE public.stock_minmax_setting s
     SET sensitivity = cut.sensitivity, floor_quantity = cut.floor_quantity, min_sales = cut.min_sales,
         auto_enabled = (p_data ->> 'autoEnabled')::boolean
   WHERE s.branch_id = p_branch_id AND s.deleted_at IS NULL;
END;
$$;

-- Trava o mínimo e o máximo do produto na filial com os valores informados ({minimum, maximum}) ou,
-- sem dados, destrava: voltam a valer os da última conta.
CREATE FUNCTION app.set_product_stock_lock(p_branch_id uuid, p_product_id uuid, p_data jsonb) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  group_id uuid := app.branch_group(p_branch_id);
  level public.product_stock_level;
  field text;
  new_minimum integer;
  new_maximum integer;
BEGIN
  PERFORM app.require_product_abc_manage(p_branch_id);
  IF NOT EXISTS (SELECT 1 FROM public.product p WHERE p.id = p_product_id AND p.deleted_at IS NULL AND p.economic_group_id = group_id) THEN
    RAISE EXCEPTION 'O estoque mínimo e máximo informado é inválido.' USING ERRCODE = 'FA255', DETAIL = pg_catalog.format('product %s.', p_product_id);
  END IF;
  SELECT * INTO level FROM public.product_stock_level l
   WHERE l.branch_id = p_branch_id AND l.product_id = p_product_id AND l.deleted_at IS NULL FOR UPDATE;
  IF p_data IS NULL OR pg_catalog.jsonb_typeof(p_data) = 'null' THEN
    IF level.id IS NULL OR NOT level.locked THEN
      RETURN;
    END IF;
    UPDATE public.product_stock_level l
       SET locked = false, minimum = l.calculated_minimum, maximum = l.calculated_maximum WHERE l.id = level.id;
    INSERT INTO public.product_stock_level_event (economic_group_id, branch_id, product_id, from_minimum, from_maximum,
                                                  to_minimum, to_maximum, reason, occurred_at)
    VALUES (group_id, p_branch_id, p_product_id, level.minimum, level.maximum, level.calculated_minimum, level.calculated_maximum,
            'unlock', pg_catalog.now());
    RETURN;
  END IF;
  IF pg_catalog.jsonb_typeof(p_data) IS DISTINCT FROM 'object' THEN
    RAISE EXCEPTION 'O estoque mínimo e máximo informado é inválido.' USING ERRCODE = 'FA255', DETAIL = 'Dados ausentes.';
  END IF;
  FOREACH field IN ARRAY ARRAY['minimum', 'maximum'] LOOP
    IF pg_catalog.jsonb_typeof(p_data -> field) IS DISTINCT FROM 'number' OR (p_data ->> field) !~ '^\d{1,7}$' THEN
      RAISE EXCEPTION 'O estoque mínimo e máximo informado é inválido.' USING ERRCODE = 'FA255', DETAIL = pg_catalog.format('Campo %s.', field);
    END IF;
  END LOOP;
  new_minimum := (p_data ->> 'minimum')::integer;
  new_maximum := (p_data ->> 'maximum')::integer;
  IF new_minimum > new_maximum THEN
    RAISE EXCEPTION 'O estoque mínimo e máximo informado é inválido.' USING ERRCODE = 'FA255', DETAIL = 'Mínimo acima do máximo.';
  END IF;
  IF level.id IS NULL THEN
    INSERT INTO public.product_stock_level (economic_group_id, branch_id, product_id, minimum, maximum, locked)
    VALUES (group_id, p_branch_id, p_product_id, new_minimum, new_maximum, true);
  ELSE
    UPDATE public.product_stock_level l SET locked = true, minimum = new_minimum, maximum = new_maximum WHERE l.id = level.id;
  END IF;
  INSERT INTO public.product_stock_level_event (economic_group_id, branch_id, product_id, from_minimum, from_maximum,
                                                to_minimum, to_maximum, reason, occurred_at)
  VALUES (group_id, p_branch_id, p_product_id, level.minimum, level.maximum, new_minimum, new_maximum, 'lock', pg_catalog.now());
END;
$$;

-- Cadastro do produto: mínimo e máximo em cada filial que a pessoa vê, com o estoque e as últimas mudanças.
CREATE FUNCTION app.product_stock_levels(p_product_id uuid)
RETURNS TABLE (
  branch_id uuid, branch_name text, minimum integer, maximum integer, locked boolean, calculated_minimum integer,
  calculated_maximum integer, average numeric, curve text, min_days smallint, max_days smallint, calculated_at timestamptz,
  stock numeric, can_manage boolean, history jsonb
)
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT b.id, b.name, l.minimum, l.maximum, COALESCE(l.locked, false), l.calculated_minimum, l.calculated_maximum,
         l.average, l.curve, l.min_days, l.max_days, l.calculated_at,
         (SELECT COALESCE(pg_catalog.sum(sb.quantity), 0) FROM public.stock_balance sb
           WHERE sb.branch_id = b.id AND sb.product_id = p.id AND sb.deleted_at IS NULL),
         app.has_permission('products.abc_manage', b.id),
         COALESCE((
           SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                    'fromMinimum', e.from_minimum, 'fromMaximum', e.from_maximum, 'toMinimum', e.to_minimum,
                    'toMaximum', e.to_maximum, 'reason', e.reason, 'occurredAt', e.occurred_at)
                    ORDER BY e.occurred_at DESC, e.id DESC)
             FROM (SELECT * FROM public.product_stock_level_event e
                    WHERE e.product_id = p.id AND e.branch_id = b.id AND e.deleted_at IS NULL
                    ORDER BY e.occurred_at DESC, e.id DESC LIMIT 10) e), '[]'::jsonb)
    FROM public.product p
    JOIN public.branch b ON b.deleted_at IS NULL
    JOIN public.company c ON c.id = b.company_id AND c.economic_group_id = p.economic_group_id
    LEFT JOIN public.product_stock_level l ON l.branch_id = b.id AND l.product_id = p.id AND l.deleted_at IS NULL
   WHERE p.id = p_product_id AND p.deleted_at IS NULL AND p.economic_group_id = app.current_user_group()
     AND app.has_permission('products.view', b.id)
   ORDER BY b.name, b.id
$$;

-- A lista por curva passa a trazer o mínimo, o máximo e o estoque de agora.
DROP FUNCTION app.product_abc_products(uuid, text, text);
CREATE FUNCTION app.product_abc_products(p_branch_id uuid, p_curve text, p_search text DEFAULT NULL)
RETURNS TABLE (
  product_id uuid, code bigint, name text, category text, curve text, quantity numeric, working_days numeric,
  monthly_average numeric, calculated_at timestamptz, minimum integer, maximum integer, locked boolean, stock numeric
)
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT p.id, p.code, p.display_name, c.name, a.curve, a.quantity, a.working_days, a.monthly_average, a.calculated_at,
         l.minimum, l.maximum, COALESCE(l.locked, false),
         (SELECT COALESCE(pg_catalog.sum(sb.quantity), 0) FROM public.stock_balance sb
           WHERE sb.branch_id = p_branch_id AND sb.product_id = p.id AND sb.deleted_at IS NULL)
    FROM public.product_abc a
    JOIN public.product p ON p.id = a.product_id AND p.deleted_at IS NULL
    LEFT JOIN public.product_category c ON c.id = p.category_id
    LEFT JOIN public.product_stock_level l ON l.branch_id = a.branch_id AND l.product_id = a.product_id AND l.deleted_at IS NULL
   WHERE a.branch_id = p_branch_id AND a.deleted_at IS NULL AND a.curve IS NOT NULL AND (p_curve IS NULL OR a.curve = p_curve)
     AND a.economic_group_id = app.current_user_group() AND app.has_permission('products.view', p_branch_id)
     AND (NULLIF(pg_catalog.btrim(p_search), '') IS NULL
          OR p.search_text LIKE '%' || app.normalize_search(p_search) || '%'
          OR p.code::text = pg_catalog.btrim(p_search)
          OR EXISTS (SELECT 1 FROM public.product_barcode pb
                      WHERE pb.product_id = p.id AND pb.deleted_at IS NULL AND pb.code = pg_catalog.btrim(p_search)))
   ORDER BY a.monthly_average DESC, p.display_name, p.id
   LIMIT 500
$$;

-- A rotina da curva refaz o mínimo e o máximo da filial que recalculou alguma curva, se a rotina dela
-- estiver ligada.
CREATE OR REPLACE FUNCTION app.product_abc_run_due(p_at timestamptz) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  branch_row record;
  setting public.product_abc_setting;
  runs integer := 0;
  changed integer := 0;
  before_runs integer;
BEGIN
  PERFORM app.require_abc_worker();
  FOR branch_row IN
    SELECT b.id FROM public.branch b JOIN public.company c ON c.id = b.company_id
     WHERE b.deleted_at IS NULL AND c.deleted_at IS NULL ORDER BY b.id
  LOOP
    before_runs := runs;
    setting := app.product_abc_setting_of(branch_row.id);
    IF setting.a_ran_at IS NULL OR setting.a_ran_at + pg_catalog.make_interval(days => setting.a_interval_days) <= p_at THEN
      changed := changed + app.product_abc_recalculate(branch_row.id, 'A', p_at);
      runs := runs + 1;
    END IF;
    IF setting.b_ran_at IS NULL OR setting.b_ran_at + pg_catalog.make_interval(days => setting.b_interval_days) <= p_at THEN
      changed := changed + app.product_abc_recalculate(branch_row.id, 'B', p_at);
      runs := runs + 1;
    END IF;
    IF setting.c_ran_at IS NULL OR setting.c_ran_at + pg_catalog.make_interval(days => setting.c_interval_days) <= p_at THEN
      changed := changed + app.product_abc_recalculate(branch_row.id, 'C', p_at);
      runs := runs + 1;
    END IF;
    IF setting.d_ran_at IS NULL OR setting.d_ran_at + pg_catalog.make_interval(days => setting.d_interval_days) <= p_at THEN
      changed := changed + app.product_abc_recalculate(branch_row.id, 'D', p_at);
      runs := runs + 1;
    END IF;
    IF runs > before_runs AND (app.stock_minmax_setting_of(branch_row.id)).auto_enabled THEN
      PERFORM app.stock_minmax_apply(branch_row.id, p_at, 'routine');
    END IF;
  END LOOP;
  RETURN pg_catalog.jsonb_build_object('runs', runs, 'changed', changed);
END;
$$;

-- "Recalcular agora" também refaz o mínimo e o máximo, se a rotina da filial estiver ligada.
CREATE OR REPLACE FUNCTION app.product_abc_recalculate_now(p_branch_id uuid) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  at timestamptz := pg_catalog.now();
  changed integer := 0;
BEGIN
  PERFORM app.require_product_abc_manage(p_branch_id);
  changed := app.product_abc_recalculate(p_branch_id, 'A', at) + app.product_abc_recalculate(p_branch_id, 'B', at)
           + app.product_abc_recalculate(p_branch_id, 'C', at) + app.product_abc_recalculate(p_branch_id, 'D', at);
  IF (app.stock_minmax_setting_of(p_branch_id)).auto_enabled THEN
    PERFORM app.stock_minmax_apply(p_branch_id, at, 'routine');
  END IF;
  RETURN pg_catalog.jsonb_build_object('changed', changed);
END;
$$;

GRANT SELECT ON stock_minmax_setting, v_stock_minmax_setting, product_stock_level, v_product_stock_level,
  product_stock_level_event, v_product_stock_level_event
TO farmaerp_app;

REVOKE ALL ON ALL FUNCTIONS IN SCHEMA app FROM PUBLIC;
GRANT EXECUTE ON FUNCTION
  app.stock_minmax_preview(uuid),
  app.stock_minmax_save(uuid),
  app.stock_minmax_settings(uuid),
  app.set_stock_minmax_settings(uuid, jsonb),
  app.set_product_stock_lock(uuid, uuid, jsonb),
  app.product_stock_levels(uuid),
  app.product_abc_products(uuid, text, text)
TO farmaerp_app;
