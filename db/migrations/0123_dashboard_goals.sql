-- Up Migration

-- Painel, parte 6: metas e horários.
--   Metas de faturamento por mês, para a filial e, se quiser, para cada vendedor dela. Lançadas por
--   quem tem goals.manage na filial; tirar a meta é exclusão lógica. O painel mostra a meta, o
--   atingido no mês, o %, quanto falta por dia e a projeção até o fim do mês no ritmo de agora.
--   Horários: faturamento e vendas por dia da semana e hora (Brasília), para a escala.
-- Vendas que contam: as que valem (não canceladas), pelo total da venda.

INSERT INTO permission (code, module, name) VALUES
  ('goals.manage', 'Vendas', 'Lançar as metas de vendas das filiais e dos vendedores');

CREATE TABLE sales_goal (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  branch_id uuid NOT NULL REFERENCES branch (id),
  -- Primeiro dia do mês da meta.
  month date NOT NULL CONSTRAINT sales_goal_month_check CHECK (EXTRACT(DAY FROM month) = 1),
  -- Vazio: a meta da filial.
  seller_id uuid REFERENCES user_account (id),
  amount numeric(14, 2) NOT NULL CONSTRAINT sales_goal_amount_check CHECK (amount > 0 AND amount <= 999999999.99),
  created_by uuid REFERENCES user_account (id),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid
);
CREATE UNIQUE INDEX sales_goal_key ON sales_goal (branch_id, month, COALESCE(seller_id, '00000000-0000-0000-0000-000000000000'::uuid))
  WHERE deleted_at IS NULL;
CREATE INDEX sales_goal_economic_group_id_idx ON sales_goal (economic_group_id, month);
CREATE INDEX sales_goal_seller_id_idx ON sales_goal (seller_id);
CALL app.apply_table_standard('public.sales_goal');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON sales_goal
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns('economic_group_id', 'branch_id', 'month', 'seller_id', 'created_by');
CREATE POLICY sales_goal_select ON sales_goal FOR SELECT TO farmaerp_app
  USING (economic_group_id = (SELECT app.current_user_group()) AND branch_id = ANY (app.allowed_branch_ids()));
CREATE VIEW v_sales_goal WITH (security_invoker = true) AS SELECT * FROM sales_goal WHERE deleted_at IS NULL;
GRANT SELECT ON sales_goal, v_sales_goal TO farmaerp_app;

-- Lança, muda ou tira (valor vazio) a meta do mês da filial ou de um vendedor dela.
CREATE FUNCTION app.set_sales_goal(p_branch_id uuid, p_month date, p_seller_id uuid, p_amount numeric) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_group uuid;
  v_month date := pg_catalog.date_trunc('month', p_month)::date;
  v_id uuid;
BEGIN
  SELECT c.economic_group_id INTO v_group FROM public.branch b JOIN public.company c ON c.id = b.company_id
   WHERE b.id = p_branch_id AND b.deleted_at IS NULL AND c.economic_group_id = app.current_user_group();
  IF NOT FOUND THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.' USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('branch %s.', p_branch_id);
  END IF;
  IF NOT app.has_permission('goals.manage', p_branch_id) THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.' USING ERRCODE = 'FA002', DETAIL = pg_catalog.format('goals.manage na filial %s.', p_branch_id);
  END IF;
  IF p_month IS NULL OR p_month < DATE '2020-01-01' OR p_month > (pg_catalog.now() AT TIME ZONE 'America/Sao_Paulo')::date + 400 THEN
    RAISE EXCEPTION 'A meta é inválida.' USING ERRCODE = 'FA661', DETAIL = 'Mês da meta.';
  END IF;
  IF p_amount IS NOT NULL AND (p_amount <= 0 OR p_amount <> pg_catalog.round(p_amount, 2)) THEN
    RAISE EXCEPTION 'A meta é inválida.' USING ERRCODE = 'FA661', DETAIL = 'Valor da meta.';
  END IF;
  IF p_seller_id IS NOT NULL AND NOT EXISTS (
    SELECT 1 FROM public.user_account u WHERE u.id = p_seller_id AND u.economic_group_id = v_group AND u.deleted_at IS NULL
  ) THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.' USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('user_account %s.', p_seller_id);
  END IF;
  SELECT g.id INTO v_id FROM public.sales_goal g
   WHERE g.branch_id = p_branch_id AND g.month = v_month AND g.seller_id IS NOT DISTINCT FROM p_seller_id AND g.deleted_at IS NULL
   FOR UPDATE;
  IF p_amount IS NULL THEN
    UPDATE public.sales_goal SET deleted_at = pg_catalog.now() WHERE id = v_id;
    RETURN NULL;
  END IF;
  IF v_id IS NOT NULL THEN
    UPDATE public.sales_goal SET amount = p_amount WHERE id = v_id AND amount <> p_amount;
    RETURN v_id;
  END IF;
  INSERT INTO public.sales_goal (economic_group_id, branch_id, month, seller_id, amount, created_by)
  VALUES (v_group, p_branch_id, v_month, p_seller_id, p_amount, app.current_user_id())
  RETURNING id INTO v_id;
  RETURN v_id;
END;
$$;
REVOKE ALL ON FUNCTION app.set_sales_goal(uuid, date, uuid, numeric) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.set_sales_goal(uuid, date, uuid, numeric) TO farmaerp_app;

-- Metas do mês e o atingido, por filial e vendedor (para o painel e a tela das metas).
-- Quem vê: sales.view ou goals.manage na filial. p_filters: branch, seller.
CREATE FUNCTION app.dashboard_goals(p_month date, p_filters jsonb) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_group uuid := app.current_user_group();
  v_today date := (pg_catalog.now() AT TIME ZONE 'America/Sao_Paulo')::date;
  v_month date := pg_catalog.date_trunc('month', p_month)::date;
  v_end date;
  v_days integer;
  v_elapsed integer;
  f jsonb := COALESCE(p_filters, '{}'::jsonb);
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
  IF p_month IS NULL THEN
    RAISE EXCEPTION 'O período do painel é inválido.' USING ERRCODE = 'FA620', DETAIL = 'Mês das metas.';
  END IF;
  v_end := (v_month + interval '1 month' - interval '1 day')::date;
  v_days := v_end - v_month + 1;
  -- Dias já corridos do mês (o de hoje conta inteiro); mês passado: todos; futuro: nenhum.
  v_elapsed := GREATEST(0, LEAST(v_days, v_today - v_month + 1));

  SELECT COALESCE(pg_catalog.array_agg(b) FILTER (WHERE app.has_permission('sales.view', b) OR app.has_permission('goals.manage', b)), '{}')
    INTO v_branches
    FROM pg_catalog.unnest(app.allowed_branch_ids()) AS b
   WHERE f_branch IS NULL OR b = f_branch;
  IF pg_catalog.cardinality(v_branches) = 0 THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.' USING ERRCODE = 'FA002', DETAIL = 'Painel: sem metas.';
  END IF;

  RETURN (
    WITH
    sold AS (
      SELECT x.branch_id, x.seller_id, pg_catalog.sum(x.total) AS achieved, pg_catalog.count(*) AS sales
        FROM public.mv_dash_customer_sale x
       WHERE x.economic_group_id = v_group AND x.branch_id = ANY (v_branches) AND x.day BETWEEN v_month AND v_end
         AND (f_seller IS NULL OR x.seller_id = f_seller)
       GROUP BY x.branch_id, x.seller_id
    ),
    goals AS (
      SELECT g.* FROM public.sales_goal g
       WHERE g.economic_group_id = v_group AND g.deleted_at IS NULL AND g.month = v_month AND g.branch_id = ANY (v_branches)
    ),
    branch_rows AS (
      SELECT b.id AS branch_id, b.name,
             (SELECT g.amount FROM goals g WHERE g.branch_id = b.id AND g.seller_id IS NULL) AS goal,
             COALESCE((SELECT pg_catalog.sum(s.achieved) FROM sold s WHERE s.branch_id = b.id), 0) AS achieved,
             app.has_permission('goals.manage', b.id) AS can_manage
        FROM public.branch b WHERE b.id = ANY (v_branches)
    ),
    seller_rows AS (
      SELECT g.branch_id, g.seller_id, g.amount AS goal, COALESCE(s.achieved, 0) AS achieved, COALESCE(s.sales, 0) AS sales
        FROM goals g LEFT JOIN sold s ON s.branch_id = g.branch_id AND s.seller_id = g.seller_id
       WHERE g.seller_id IS NOT NULL AND (f_seller IS NULL OR g.seller_id = f_seller)
      UNION ALL
      -- Quem vendeu sem meta também aparece (meta vazia).
      SELECT s.branch_id, s.seller_id, NULL, s.achieved, s.sales FROM sold s
       WHERE NOT EXISTS (SELECT 1 FROM goals g WHERE g.branch_id = s.branch_id AND g.seller_id = s.seller_id)
    )
    SELECT pg_catalog.jsonb_build_object(
      'month', v_month, 'days', v_days, 'elapsed', v_elapsed, 'today', v_today,
      'refreshed_at', (SELECT pg_catalog.max(r.refreshed_at) FROM public.dashboard_refresh r WHERE r.deleted_at IS NULL),
      'total', (
        SELECT pg_catalog.jsonb_build_object(
          'goal', CASE WHEN f_seller IS NULL THEN pg_catalog.sum(br.goal) END,
          'achieved', pg_catalog.sum(br.achieved),
          'projection', CASE WHEN v_elapsed > 0 THEN pg_catalog.round(pg_catalog.sum(br.achieved) / v_elapsed * v_days, 2) END,
          'pct', CASE WHEN f_seller IS NULL AND pg_catalog.sum(br.goal) > 0
                      THEN pg_catalog.round(100 * pg_catalog.sum(br.achieved) / pg_catalog.sum(br.goal), 2) END,
          'per_day_left', CASE WHEN f_seller IS NULL AND v_days > v_elapsed AND pg_catalog.sum(br.goal) IS NOT NULL
                               THEN GREATEST(0, pg_catalog.round((pg_catalog.sum(br.goal) - pg_catalog.sum(br.achieved)) / (v_days - v_elapsed), 2)) END)
          FROM branch_rows br),
      'branches', COALESCE((
        SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                 'branch_id', br.branch_id, 'name', br.name, 'goal', br.goal, 'achieved', br.achieved, 'can_manage', br.can_manage,
                 'pct', CASE WHEN br.goal > 0 THEN pg_catalog.round(100 * br.achieved / br.goal, 2) END,
                 'projection', CASE WHEN v_elapsed > 0 THEN pg_catalog.round(br.achieved / v_elapsed * v_days, 2) END)
                 ORDER BY br.name)
          FROM branch_rows br), '[]'::jsonb),
      'sellers', COALESCE((
        SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                 'branch_id', sr.branch_id, 'branch_name', b.name, 'seller_id', sr.seller_id, 'name', u.name,
                 'goal', sr.goal, 'achieved', sr.achieved, 'sales', sr.sales,
                 'pct', CASE WHEN sr.goal > 0 THEN pg_catalog.round(100 * sr.achieved / sr.goal, 2) END,
                 'projection', CASE WHEN v_elapsed > 0 THEN pg_catalog.round(sr.achieved / v_elapsed * v_days, 2) END)
                 ORDER BY b.name, sr.achieved DESC, u.name)
          FROM seller_rows sr
          JOIN public.branch b ON b.id = sr.branch_id
          LEFT JOIN public.user_account u ON u.id = sr.seller_id), '[]'::jsonb)
    ));
END;
$$;
REVOKE ALL ON FUNCTION app.dashboard_goals(date, jsonb) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.dashboard_goals(date, jsonb) TO farmaerp_app;

-- A view das vendas ganha o dia da semana e a hora (Brasília), para o mapa de horários.
DROP MATERIALIZED VIEW mv_dash_customer_sale;
CREATE MATERIALIZED VIEW mv_dash_customer_sale AS
  SELECT s.id AS sale_id, s.economic_group_id, s.branch_id, s.customer_id,
         COALESCE(s.seller_id, s.sold_by) AS seller_id,
         (s.sold_at AT TIME ZONE 'America/Sao_Paulo')::date AS day,
         EXTRACT(ISODOW FROM s.sold_at AT TIME ZONE 'America/Sao_Paulo')::smallint AS weekday,
         EXTRACT(HOUR FROM s.sold_at AT TIME ZONE 'America/Sao_Paulo')::smallint AS hour,
         s.total
    FROM sale s
   WHERE s.deleted_at IS NULL AND s.canceled_at IS NULL
WITH DATA;
CREATE UNIQUE INDEX mv_dash_customer_sale_key ON mv_dash_customer_sale (sale_id);
CREATE INDEX mv_dash_customer_sale_day_idx ON mv_dash_customer_sale (economic_group_id, day);
CREATE INDEX mv_dash_customer_sale_customer_idx ON mv_dash_customer_sale (customer_id, day) WHERE customer_id IS NOT NULL;
REVOKE ALL ON mv_dash_customer_sale FROM PUBLIC;

-- Mapa de horários do período: faturamento e vendas por dia da semana (1 segunda … 7 domingo) e
-- hora, e quantos dias de cada semana o período tem (para a média por dia). Filtros: filial e vendedor.
CREATE FUNCTION app.dashboard_hours(p_from date, p_to date, p_filters jsonb) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_group uuid := app.current_user_group();
  f jsonb := COALESCE(p_filters, '{}'::jsonb);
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
                 AND (f_seller IS NULL OR x.seller_id = f_seller)
               GROUP BY x.weekday, x.hour) c), '[]'::jsonb),
    'weekdays', (
      SELECT pg_catalog.jsonb_object_agg(w.weekday, w.days)
        FROM (SELECT EXTRACT(ISODOW FROM d)::int AS weekday, pg_catalog.count(*) AS days
                FROM pg_catalog.generate_series(p_from, p_to, interval '1 day') AS d GROUP BY 1) w));
END;
$$;
REVOKE ALL ON FUNCTION app.dashboard_hours(date, date, jsonb) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.dashboard_hours(date, date, jsonb) TO farmaerp_app;
