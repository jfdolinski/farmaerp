-- Up Migration

-- Cadastro de metas com crescimento padrão (Vendas › Cadastro de metas).
--
-- A rede define a base (mês anterior, mesmo mês do ano passado ou média dos 3 meses anteriores) e o
-- percentual de crescimento de cada indicador; a filial pode ter percentuais próprios. A rotina
-- sales_goals grava as metas do mês, da filial e de cada vendedor, sozinha.
--
-- Indicadores e onde a meta fica:
--   * revenue (faturamento): sales_goal, a que o Painel já lê;
--   * sales (número de vendas): sales_target, tipo coupons, a que Metas e a Escala já leem;
--   * avg_ticket, items_per_sale, single_item_pct, margin_pct e discount_pct: sales_ratio_goal.
--
-- Meta automática: generated_amount preenchido e igual ao valor. Mudar o valor por qualquer tela a torna
-- manual, e a rotina não mexe mais. Meta tirada à mão (excluída) também não volta sozinha.

ALTER TABLE sales_goal ADD COLUMN generated_amount numeric(14, 2);
ALTER TABLE sales_target ADD COLUMN generated_amount numeric(14, 3);

CREATE TABLE sales_ratio_goal (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  branch_id uuid NOT NULL REFERENCES branch (id),
  -- Primeiro dia do mês da meta.
  month date NOT NULL CONSTRAINT sales_ratio_goal_month_check CHECK (EXTRACT(DAY FROM month) = 1),
  -- Vazio: a meta da filial.
  seller_id uuid REFERENCES user_account (id),
  indicator text NOT NULL CONSTRAINT sales_ratio_goal_indicator_check
    CHECK (indicator IN ('avg_ticket', 'items_per_sale', 'single_item_pct', 'margin_pct', 'discount_pct')),
  amount numeric(14, 2) NOT NULL CONSTRAINT sales_ratio_goal_amount_check
    CHECK (amount > 0 AND amount <= 999999999.99 AND (indicator NOT IN ('single_item_pct', 'margin_pct', 'discount_pct') OR amount <= 100)),
  generated_amount numeric(14, 2),
  created_by uuid REFERENCES user_account (id),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid
);
CREATE UNIQUE INDEX sales_ratio_goal_key ON sales_ratio_goal (
  branch_id, month, COALESCE(seller_id, '00000000-0000-0000-0000-000000000000'::uuid), indicator) WHERE deleted_at IS NULL;
CREATE INDEX sales_ratio_goal_economic_group_id_idx ON sales_ratio_goal (economic_group_id, month);
CREATE INDEX sales_ratio_goal_seller_id_idx ON sales_ratio_goal (seller_id);
CALL app.apply_table_standard('public.sales_ratio_goal');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON sales_ratio_goal
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns('economic_group_id', 'branch_id', 'month', 'seller_id', 'indicator', 'created_by');
CREATE POLICY sales_ratio_goal_select ON sales_ratio_goal FOR SELECT TO farmaerp_app
  USING (economic_group_id = (SELECT app.current_user_group()) AND branch_id = ANY ((SELECT app.allowed_branch_ids())::uuid[]));
CREATE VIEW v_sales_ratio_goal WITH (security_invoker = true) AS SELECT * FROM sales_ratio_goal WHERE deleted_at IS NULL;
GRANT SELECT ON sales_ratio_goal, v_sales_ratio_goal TO farmaerp_app;

-- A base usada pela rede. Sem linha: mês anterior.
CREATE TABLE goal_growth_setting (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  base text NOT NULL CONSTRAINT goal_growth_setting_base_check CHECK (base IN ('previous_month', 'last_year', 'average_3_months')),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid
);
CREATE UNIQUE INDEX goal_growth_setting_key ON goal_growth_setting (economic_group_id) WHERE deleted_at IS NULL;
CALL app.apply_table_standard('public.goal_growth_setting');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON goal_growth_setting
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns('economic_group_id');
CREATE POLICY goal_growth_setting_select ON goal_growth_setting FOR SELECT TO farmaerp_app
  USING (economic_group_id = (SELECT app.current_user_group()));
CREATE VIEW v_goal_growth_setting WITH (security_invoker = true) AS SELECT * FROM goal_growth_setting WHERE deleted_at IS NULL;
GRANT SELECT ON goal_growth_setting, v_goal_growth_setting TO farmaerp_app;

-- Percentual de crescimento por indicador. Filial vazia: o padrão da rede.
CREATE TABLE goal_growth (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  branch_id uuid REFERENCES branch (id),
  indicator text NOT NULL CONSTRAINT goal_growth_indicator_check
    CHECK (indicator IN ('revenue', 'sales', 'avg_ticket', 'items_per_sale', 'single_item_pct', 'margin_pct', 'discount_pct')),
  -- Negativo é redução (vendas com um item, desconto).
  percent numeric(6, 2) NOT NULL CONSTRAINT goal_growth_percent_check CHECK (percent > -100 AND percent <= 500),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid
);
CREATE UNIQUE INDEX goal_growth_key ON goal_growth (
  economic_group_id, COALESCE(branch_id, '00000000-0000-0000-0000-000000000000'::uuid), indicator) WHERE deleted_at IS NULL;
CREATE INDEX goal_growth_branch_id_idx ON goal_growth (branch_id);
CALL app.apply_table_standard('public.goal_growth');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON goal_growth
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns('economic_group_id', 'branch_id', 'indicator');
CREATE POLICY goal_growth_select ON goal_growth FOR SELECT TO farmaerp_app
  USING (economic_group_id = (SELECT app.current_user_group())
         AND (branch_id IS NULL OR branch_id = ANY ((SELECT app.allowed_branch_ids())::uuid[])));
CREATE VIEW v_goal_growth WITH (security_invoker = true) AS SELECT * FROM goal_growth WHERE deleted_at IS NULL;
GRANT SELECT ON goal_growth, v_goal_growth TO farmaerp_app;

-- ===== Funções internas (sem GRANT: só as de baixo chamam) =====

-- O período da base de um mês.
CREATE FUNCTION app.goal_base_period(p_group uuid, p_month date, OUT base text, OUT first_day date, OUT last_day date)
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT x.base,
         (p_month - CASE x.base WHEN 'last_year' THEN interval '12 months' WHEN 'average_3_months' THEN interval '3 months' ELSE interval '1 month' END)::date,
         CASE x.base WHEN 'last_year' THEN (p_month - interval '11 months')::date - 1 ELSE p_month - 1 END
    FROM (SELECT COALESCE((SELECT s.base FROM public.goal_growth_setting s WHERE s.economic_group_id = p_group AND s.deleted_at IS NULL),
                          'previous_month') AS base) x
$$;

-- Base, crescimento e meta calculada de cada filial e vendedor. As vendas que valem são as do Painel
-- (as importadas entram na filial; não têm vendedor). A venda conta inteira para o vendedor dela, como
-- na meta de faturamento e na de cupons. Faturamento e número de vendas são proporcionais aos dias do
-- mês; na média, só contam os meses em que houve venda. Sem base ou sem percentual, não há meta.
CREATE FUNCTION app.goal_suggestions(p_group uuid, p_month date, p_branches uuid[])
RETURNS TABLE (branch_id uuid, seller_id uuid, indicator text, base_value numeric, growth numeric, suggested numeric)
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  WITH period AS (
    SELECT p.first_day, p.last_day, EXTRACT(DAY FROM p_month + interval '1 month' - interval '1 day')::numeric AS month_days
      FROM app.goal_base_period(p_group, p_month) p
  ),
  lines AS (
    SELECT c.branch_id, c.seller_id, pg_catalog.date_trunc('month', c.day)::date AS sale_month, c.sale_id,
           l.total, l.quantity, l.gross, l.discount, l.cost, l.sale_products
      FROM period p
      JOIN public.mv_dash_customer_sale c ON c.economic_group_id = p_group AND c.branch_id = ANY (p_branches) AND c.day BETWEEN p.first_day AND p.last_day
      JOIN public.mv_dash_sale_line l ON l.sale_id = c.sale_id
  ),
  monthly AS (
    SELECT x.branch_id, x.seller_id, GROUPING(x.seller_id) = 1 AS whole, x.sale_month,
           pg_catalog.sum(x.total) AS revenue, pg_catalog.count(DISTINCT x.sale_id) AS sales,
           pg_catalog.count(DISTINCT x.sale_id) FILTER (WHERE x.sale_products = 1) AS single,
           pg_catalog.sum(x.quantity) AS items, pg_catalog.sum(x.gross) AS gross, pg_catalog.sum(x.discount) AS discount,
           pg_catalog.sum(x.total) FILTER (WHERE x.cost IS NOT NULL) AS costed, pg_catalog.sum(x.cost) AS cost
      FROM lines x
     GROUP BY GROUPING SETS ((x.branch_id, x.sale_month), (x.branch_id, x.seller_id, x.sale_month))
  ),
  pooled AS (
    SELECT m.branch_id, m.seller_id, m.whole,
           pg_catalog.sum(m.revenue) AS revenue, pg_catalog.sum(m.sales) AS sales, pg_catalog.sum(m.single) AS single,
           pg_catalog.sum(m.items) AS items, pg_catalog.sum(m.gross) AS gross, pg_catalog.sum(m.discount) AS discount,
           pg_catalog.sum(m.costed) AS costed, pg_catalog.sum(m.cost) AS cost,
           pg_catalog.sum(EXTRACT(DAY FROM m.sale_month + interval '1 month' - interval '1 day')::numeric) AS days
      FROM monthly m
     WHERE m.whole OR (m.seller_id IS NOT NULL AND app.can_be_terminal_seller(m.seller_id, m.branch_id) AND EXISTS (
             SELECT 1 FROM public.user_account u WHERE u.id = m.seller_id AND u.economic_group_id = p_group AND u.is_active AND u.deleted_at IS NULL))
     GROUP BY m.branch_id, m.seller_id, m.whole
  ),
  measured AS (
    SELECT t.branch_id, t.seller_id, v.indicator, v.base_value
      FROM pooled t
     CROSS JOIN period p
     CROSS JOIN LATERAL (VALUES
       ('revenue', t.revenue * p.month_days / t.days),
       ('sales', t.sales * p.month_days / t.days),
       ('avg_ticket', t.revenue / NULLIF(t.sales, 0)),
       ('items_per_sale', t.items / NULLIF(t.sales, 0)),
       ('single_item_pct', 100.0 * t.single / NULLIF(t.sales, 0)),
       ('margin_pct', 100.0 * (t.costed - t.cost) / NULLIF(t.costed, 0)),
       ('discount_pct', 100.0 * t.discount / NULLIF(t.gross, 0))
     ) AS v (indicator, base_value)
     WHERE v.base_value > 0
  ),
  grown AS (
    SELECT m.*, g.percent,
           -- Sem percentual não há meta (LEAST ignora o nulo e devolveria o teto).
           CASE WHEN g.percent IS NULL THEN NULL
                WHEN m.indicator = 'sales' THEN pg_catalog.round(m.base_value * (100 + g.percent) / 100)
                WHEN m.indicator LIKE '%\_pct' THEN LEAST(100, pg_catalog.round(m.base_value * (100 + g.percent) / 100, 2))
                ELSE LEAST(999999999.99, pg_catalog.round(m.base_value * (100 + g.percent) / 100, 2)) END AS goal
      FROM measured m
      LEFT JOIN LATERAL (
        SELECT gg.percent FROM public.goal_growth gg
         WHERE gg.economic_group_id = p_group AND gg.deleted_at IS NULL AND gg.indicator = m.indicator
           AND (gg.branch_id = m.branch_id OR gg.branch_id IS NULL)
         ORDER BY gg.branch_id NULLS LAST LIMIT 1
      ) g ON true
  )
  SELECT g.branch_id, g.seller_id, g.indicator, pg_catalog.round(g.base_value, 2), g.percent, CASE WHEN g.goal > 0 THEN g.goal END
    FROM grown g
$$;

-- As metas do mês dos sete indicadores. live falso: a meta foi tirada à mão.
CREATE FUNCTION app.goal_current(p_group uuid, p_month date, p_branches uuid[])
RETURNS TABLE (branch_id uuid, seller_id uuid, indicator text, amount numeric, automatic boolean, live boolean)
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT DISTINCT ON (x.branch_id, x.seller_id, x.indicator)
         x.branch_id, x.seller_id, x.indicator, x.amount, x.generated_amount IS NOT NULL AND x.generated_amount = x.amount, x.deleted_at IS NULL
    FROM (
      SELECT g.branch_id, g.seller_id, 'revenue' AS indicator, g.amount, g.generated_amount, g.deleted_at
        FROM public.sales_goal g WHERE g.economic_group_id = p_group AND g.month = p_month AND g.branch_id = ANY (p_branches)
      UNION ALL
      SELECT t.branch_id, t.seller_id, 'sales', t.amount, t.generated_amount, t.deleted_at
        FROM public.sales_target t WHERE t.economic_group_id = p_group AND t.month = p_month AND t.branch_id = ANY (p_branches) AND t.kind = 'coupons'
      UNION ALL
      SELECT r.branch_id, r.seller_id, r.indicator, r.amount, r.generated_amount, r.deleted_at
        FROM public.sales_ratio_goal r WHERE r.economic_group_id = p_group AND r.month = p_month AND r.branch_id = ANY (p_branches)
    ) x
   ORDER BY x.branch_id, x.seller_id, x.indicator, x.deleted_at DESC NULLS FIRST
$$;

-- Grava uma meta na tabela dela. Valor vazio tira a meta; p_generated preenchido marca como automática.
CREATE FUNCTION app.goal_put(p_group uuid, p_branch uuid, p_month date, p_seller uuid, p_indicator text, p_amount numeric, p_generated numeric) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF p_indicator = 'revenue' THEN
    UPDATE public.sales_goal g
       SET amount = COALESCE(p_amount, g.amount), generated_amount = CASE WHEN p_amount IS NULL THEN g.generated_amount ELSE p_generated END,
           deleted_at = CASE WHEN p_amount IS NULL THEN pg_catalog.now() END
     WHERE g.branch_id = p_branch AND g.month = p_month AND g.seller_id IS NOT DISTINCT FROM p_seller AND g.deleted_at IS NULL;
    IF NOT FOUND AND p_amount IS NOT NULL THEN
      INSERT INTO public.sales_goal (economic_group_id, branch_id, month, seller_id, amount, generated_amount, created_by)
      VALUES (p_group, p_branch, p_month, p_seller, p_amount, p_generated, app.current_user_id());
    END IF;
  ELSIF p_indicator = 'sales' THEN
    UPDATE public.sales_target t
       SET amount = COALESCE(p_amount, t.amount), generated_amount = CASE WHEN p_amount IS NULL THEN t.generated_amount ELSE p_generated END,
           deleted_at = CASE WHEN p_amount IS NULL THEN pg_catalog.now() END
     WHERE t.branch_id = p_branch AND t.month = p_month AND t.seller_id IS NOT DISTINCT FROM p_seller AND t.kind = 'coupons' AND t.deleted_at IS NULL;
    IF NOT FOUND AND p_amount IS NOT NULL THEN
      INSERT INTO public.sales_target (economic_group_id, branch_id, month, seller_id, kind, measure, amount, generated_amount, created_by)
      VALUES (p_group, p_branch, p_month, p_seller, 'coupons', 'quantity', p_amount, p_generated, app.current_user_id());
    END IF;
  ELSE
    UPDATE public.sales_ratio_goal r
       SET amount = COALESCE(p_amount, r.amount), generated_amount = CASE WHEN p_amount IS NULL THEN r.generated_amount ELSE p_generated END,
           deleted_at = CASE WHEN p_amount IS NULL THEN pg_catalog.now() END
     WHERE r.branch_id = p_branch AND r.month = p_month AND r.seller_id IS NOT DISTINCT FROM p_seller AND r.indicator = p_indicator AND r.deleted_at IS NULL;
    IF NOT FOUND AND p_amount IS NOT NULL THEN
      INSERT INTO public.sales_ratio_goal (economic_group_id, branch_id, month, seller_id, indicator, amount, generated_amount, created_by)
      VALUES (p_group, p_branch, p_month, p_seller, p_indicator, p_amount, p_generated, app.current_user_id());
    END IF;
  END IF;
END;
$$;

-- Cria as metas que faltam e, com p_recalculate, refaz as automáticas. Nunca mexe na meta alterada ou
-- tirada à mão. Devolve quantas mudou.
CREATE FUNCTION app.goal_fill(p_group uuid, p_month date, p_branches uuid[], p_recalculate boolean) RETURNS integer
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  r record;
  v_changed integer := 0;
BEGIN
  PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtext('goals:' || p_group::text));
  FOR r IN
    SELECT s.branch_id, s.seller_id, s.indicator, s.suggested
      FROM app.goal_suggestions(p_group, p_month, p_branches) s
      LEFT JOIN app.goal_current(p_group, p_month, p_branches) c
        ON c.branch_id = s.branch_id AND c.indicator = s.indicator
       AND COALESCE(c.seller_id, '00000000-0000-0000-0000-000000000000'::uuid) = COALESCE(s.seller_id, '00000000-0000-0000-0000-000000000000'::uuid)
     WHERE s.suggested IS NOT NULL
       AND (c.branch_id IS NULL OR (p_recalculate AND c.live AND c.automatic AND c.amount <> s.suggested))
  LOOP
    PERFORM app.goal_put(p_group, r.branch_id, p_month, r.seller_id, r.indicator, r.suggested, r.suggested);
    v_changed := v_changed + 1;
  END LOOP;
  RETURN v_changed;
END;
$$;

-- Quem mexe no padrão da rede: goals.manage em todas as filiais do grupo.
CREATE FUNCTION app.can_manage_network_goals() RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT COALESCE(pg_catalog.bool_and(app.has_permission('goals.manage', b.id)), false)
    FROM public.branch b JOIN public.company c ON c.id = b.company_id
   WHERE c.economic_group_id = app.current_user_group() AND b.deleted_at IS NULL
$$;

CREATE FUNCTION app.goal_managed_branches(p_branch uuid) RETURNS uuid[]
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_branches uuid[];
BEGIN
  SELECT COALESCE(pg_catalog.array_agg(b.id), '{}') INTO v_branches
    FROM public.branch b
   WHERE b.id = ANY (app.allowed_branch_ids()) AND b.deleted_at IS NULL AND (p_branch IS NULL OR b.id = p_branch)
     AND app.has_permission('goals.manage', b.id);
  IF pg_catalog.cardinality(v_branches) = 0 THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.' USING ERRCODE = 'FA002', DETAIL = 'goals.manage no cadastro de metas.';
  END IF;
  RETURN v_branches;
END;
$$;

CREATE FUNCTION app.goal_month(p_month date) RETURNS date
LANGUAGE plpgsql STABLE
SET search_path = ''
AS $$
BEGIN
  IF p_month IS NULL OR p_month < DATE '2020-01-01' OR p_month > (pg_catalog.now() AT TIME ZONE 'America/Sao_Paulo')::date + 400 THEN
    RAISE EXCEPTION 'A meta é inválida.' USING ERRCODE = 'FA661', DETAIL = 'Mês da meta.';
  END IF;
  RETURN pg_catalog.date_trunc('month', p_month)::date;
END;
$$;

-- ===== Rotina =====

INSERT INTO routine (code, kind, run_at) VALUES ('sales_goals', 'daily', '04:00');

CREATE FUNCTION app.require_goal_worker() RETURNS void
LANGUAGE plpgsql STABLE
SET search_path = ''
AS $$
BEGIN
  IF app.current_user_id() IS NOT NULL OR COALESCE(pg_catalog.current_setting('app.worker', true), '') <> 'goals' THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.' USING ERRCODE = 'FA002', DETAIL = 'Metas automáticas fora da rotina.';
  END IF;
END;
$$;

-- Todo dia cria o que falta no mês (filial ou vendedor novo, rotina que não rodou no dia 1º); até o dia
-- 3 também refaz as automáticas, para entrar a venda do caixa que estava sem internet na virada.
CREATE FUNCTION app.goal_run_due(p_now timestamptz) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_day date := (p_now AT TIME ZONE 'America/Sao_Paulo')::date;
  v_month date := pg_catalog.date_trunc('month', v_day)::date;
  v_groups integer := 0;
  v_changed integer := 0;
  r record;
BEGIN
  PERFORM app.require_goal_worker();
  FOR r IN
    SELECT c.economic_group_id AS id, pg_catalog.array_agg(b.id) AS branches
      FROM public.branch b JOIN public.company c ON c.id = b.company_id
     WHERE b.deleted_at IS NULL
       AND EXISTS (SELECT 1 FROM public.goal_growth g WHERE g.economic_group_id = c.economic_group_id AND g.deleted_at IS NULL)
     GROUP BY c.economic_group_id
     ORDER BY c.economic_group_id
  LOOP
    v_groups := v_groups + 1;
    v_changed := v_changed + app.goal_fill(r.id, v_month, r.branches, EXTRACT(DAY FROM v_day) <= 3);
  END LOOP;
  RETURN pg_catalog.jsonb_build_object('groups', v_groups, 'changed', v_changed);
END;
$$;

-- ===== Tela =====

-- Tudo da tela: a base, os percentuais e, por filial e vendedor, a base, a meta calculada e a gravada.
-- Só as filiais com goals.manage. A margem só vem para quem vê o custo (purchases.view), como no Painel.
CREATE FUNCTION app.goal_sheet(p_month date, p_branch uuid DEFAULT NULL) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_group uuid := app.current_user_group();
  v_month date := app.goal_month(p_month);
  v_today date := (pg_catalog.now() AT TIME ZONE 'America/Sao_Paulo')::date;
  v_all uuid[] := app.goal_managed_branches(NULL);
  v_branches uuid[] := app.goal_managed_branches(p_branch);
  v_base record;
BEGIN
  SELECT * INTO v_base FROM app.goal_base_period(v_group, v_month);
  RETURN (
    WITH
    suggestions AS (
      -- Base que ainda não fechou não serve de conta.
      SELECT s.* FROM app.goal_suggestions(v_group, v_month, v_branches) s WHERE v_base.last_day < v_today
    ),
    existing AS (SELECT c.* FROM app.goal_current(v_group, v_month, v_branches) c),
    cells AS (
      SELECT COALESCE(s.branch_id, e.branch_id) AS branch_id, COALESCE(s.seller_id, e.seller_id) AS seller_id,
             COALESCE(s.indicator, e.indicator) AS indicator, s.base_value, s.growth, s.suggested,
             CASE WHEN e.live THEN e.amount END AS amount, COALESCE(e.live AND e.automatic, false) AS automatic,
             COALESCE(NOT e.live, false) AS removed
        FROM suggestions s
        FULL JOIN existing e
          ON e.branch_id = s.branch_id AND e.indicator = s.indicator
         AND COALESCE(e.seller_id, '00000000-0000-0000-0000-000000000000'::uuid) = COALESCE(s.seller_id, '00000000-0000-0000-0000-000000000000'::uuid)
    ),
    people AS (
      SELECT b.id AS branch_id, NULL::uuid AS seller_id FROM public.branch b WHERE b.id = ANY (v_branches)
      UNION
      SELECT b.id, u.id FROM public.branch b
        JOIN public.user_account u ON u.economic_group_id = v_group AND u.is_active AND u.deleted_at IS NULL
       WHERE b.id = ANY (v_branches) AND app.can_be_terminal_seller(u.id, b.id)
      UNION
      SELECT c.branch_id, c.seller_id FROM cells c WHERE c.amount IS NOT NULL
    )
    SELECT pg_catalog.jsonb_build_object(
      'month', v_month, 'base', v_base.base, 'base_from', v_base.first_day, 'base_to', v_base.last_day,
      'base_closed', v_base.last_day < v_today,
      'can_generate', v_base.last_day < v_today AND v_month >= pg_catalog.date_trunc('month', v_today)::date,
      'can_network', app.can_manage_network_goals(),
      'branches', (SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('branch_id', b.id, 'name', b.name,
                            'can_cost', app.has_permission('purchases.view', b.id)) ORDER BY b.name, b.id)
                     FROM public.branch b WHERE b.id = ANY (v_all)),
      'growth', pg_catalog.jsonb_build_object(
        'network', COALESCE((SELECT pg_catalog.jsonb_object_agg(g.indicator, g.percent) FROM public.goal_growth g
                              WHERE g.economic_group_id = v_group AND g.branch_id IS NULL AND g.deleted_at IS NULL), '{}'::jsonb),
        'branches', COALESCE((SELECT pg_catalog.jsonb_object_agg(x.branch_id, x.percents) FROM (
                                SELECT g.branch_id, pg_catalog.jsonb_object_agg(g.indicator, g.percent) AS percents FROM public.goal_growth g
                                 WHERE g.economic_group_id = v_group AND g.branch_id = ANY (v_all) AND g.deleted_at IS NULL GROUP BY g.branch_id) x), '{}'::jsonb)),
      'rows', COALESCE((
        SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                 'branch_id', p.branch_id, 'branch_name', b.name, 'seller_id', p.seller_id, 'seller_name', u.name,
                 'goals', COALESCE((
                   SELECT pg_catalog.jsonb_object_agg(c.indicator, pg_catalog.jsonb_build_object(
                            'base', c.base_value, 'percent', c.growth, 'suggested', c.suggested, 'amount', c.amount,
                            'automatic', c.automatic, 'removed', c.removed))
                     FROM cells c
                    WHERE c.branch_id = p.branch_id AND c.seller_id IS NOT DISTINCT FROM p.seller_id
                      AND (c.indicator <> 'margin_pct' OR app.has_permission('purchases.view', c.branch_id))), '{}'::jsonb))
                 ORDER BY b.name, b.id, u.name NULLS FIRST, u.id)
          FROM people p
          JOIN public.branch b ON b.id = p.branch_id
          LEFT JOIN public.user_account u ON u.id = p.seller_id), '[]'::jsonb)
    ));
END;
$$;
GRANT EXECUTE ON FUNCTION app.goal_sheet(date, uuid) TO farmaerp_app;

-- Grava a base e os percentuais: {base, network: {indicador: percentual}, branches: {filial: {...}}}.
-- Só muda o que vier; percentual nulo tira (na filial, volta ao da rede).
CREATE FUNCTION app.save_goal_growth(p_data jsonb) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_group uuid := app.current_user_group();
  v_base text := p_data ->> 'base';
  v_branch uuid;
  v_percent numeric;
  r record;
BEGIN
  IF v_group IS NULL THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.' USING ERRCODE = 'FA002', DETAIL = 'Crescimento sem usuário.';
  END IF;
  IF p_data IS NULL OR pg_catalog.jsonb_typeof(p_data) <> 'object'
     OR pg_catalog.jsonb_typeof(COALESCE(p_data -> 'network', '{}'::jsonb)) <> 'object'
     OR pg_catalog.jsonb_typeof(COALESCE(p_data -> 'branches', '{}'::jsonb)) <> 'object'
     OR EXISTS (SELECT 1 FROM pg_catalog.jsonb_each(CASE WHEN pg_catalog.jsonb_typeof(p_data -> 'branches') = 'object' THEN p_data -> 'branches' ELSE '{}'::jsonb END) e
                 WHERE pg_catalog.jsonb_typeof(e.value) <> 'object') THEN
    RAISE EXCEPTION 'Alguns dados informados são inválidos.' USING ERRCODE = 'FA005', DETAIL = 'Formato do crescimento das metas.';
  END IF;
  IF (v_base IS NOT NULL OR COALESCE(p_data -> 'network', '{}'::jsonb) <> '{}'::jsonb) AND NOT app.can_manage_network_goals() THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.' USING ERRCODE = 'FA002', DETAIL = 'Crescimento da rede exige goals.manage em todas as filiais.';
  END IF;
  PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtext('goals:' || v_group::text));

  IF v_base IS NOT NULL THEN
    IF v_base NOT IN ('previous_month', 'last_year', 'average_3_months') THEN
      RAISE EXCEPTION 'O crescimento das metas é inválido.' USING ERRCODE = 'FA396', DETAIL = 'Base das metas.';
    END IF;
    UPDATE public.goal_growth_setting s SET base = v_base WHERE s.economic_group_id = v_group AND s.deleted_at IS NULL;
    IF NOT FOUND THEN
      INSERT INTO public.goal_growth_setting (economic_group_id, base) VALUES (v_group, v_base);
    END IF;
  END IF;

  FOR r IN
    SELECT NULL::text AS branch, e.key AS indicator, e.value FROM pg_catalog.jsonb_each(COALESCE(p_data -> 'network', '{}'::jsonb)) e
    UNION ALL
    SELECT b.key, e.key, e.value FROM pg_catalog.jsonb_each(COALESCE(p_data -> 'branches', '{}'::jsonb)) b CROSS JOIN LATERAL pg_catalog.jsonb_each(b.value) e
  LOOP
    v_branch := NULL;
    IF r.branch IS NOT NULL THEN
      BEGIN
        v_branch := r.branch::uuid;
      EXCEPTION WHEN invalid_text_representation THEN
        RAISE EXCEPTION 'Alguns dados informados são inválidos.' USING ERRCODE = 'FA005', DETAIL = 'Filial do crescimento.';
      END;
      PERFORM app.goal_managed_branches(v_branch);
    END IF;
    IF r.indicator NOT IN ('revenue', 'sales', 'avg_ticket', 'items_per_sale', 'single_item_pct', 'margin_pct', 'discount_pct')
       OR pg_catalog.jsonb_typeof(r.value) NOT IN ('number', 'null') THEN
      RAISE EXCEPTION 'O crescimento das metas é inválido.' USING ERRCODE = 'FA396', DETAIL = 'Indicador ou percentual.';
    END IF;
    v_percent := (r.value #>> '{}')::numeric;
    IF v_percent <= -100 OR v_percent > 500 OR v_percent <> pg_catalog.round(v_percent, 2) THEN
      RAISE EXCEPTION 'O crescimento das metas é inválido.' USING ERRCODE = 'FA396', DETAIL = pg_catalog.format('Percentual de %s.', r.indicator);
    END IF;
    IF v_percent IS NULL THEN
      UPDATE public.goal_growth g SET deleted_at = pg_catalog.now()
       WHERE g.economic_group_id = v_group AND g.branch_id IS NOT DISTINCT FROM v_branch AND g.indicator = r.indicator AND g.deleted_at IS NULL;
    ELSE
      UPDATE public.goal_growth g SET percent = v_percent
       WHERE g.economic_group_id = v_group AND g.branch_id IS NOT DISTINCT FROM v_branch AND g.indicator = r.indicator AND g.deleted_at IS NULL;
      IF NOT FOUND THEN
        INSERT INTO public.goal_growth (economic_group_id, branch_id, indicator, percent) VALUES (v_group, v_branch, r.indicator, v_percent);
      END IF;
    END IF;
  END LOOP;
END;
$$;
GRANT EXECUTE ON FUNCTION app.save_goal_growth(jsonb) TO farmaerp_app;

-- "Gerar agora": cria as que faltam e refaz as automáticas do mês, nas filiais em que a pessoa lança metas.
CREATE FUNCTION app.generate_goals(p_month date, p_branch uuid DEFAULT NULL) RETURNS integer
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_group uuid := app.current_user_group();
  v_month date := app.goal_month(p_month);
  v_today date := (pg_catalog.now() AT TIME ZONE 'America/Sao_Paulo')::date;
  v_branches uuid[] := app.goal_managed_branches(p_branch);
BEGIN
  IF v_month < pg_catalog.date_trunc('month', v_today)::date THEN
    RAISE EXCEPTION 'A meta é inválida.' USING ERRCODE = 'FA661', DETAIL = 'Mês passado não gera metas automáticas.';
  END IF;
  IF (SELECT p.last_day FROM app.goal_base_period(v_group, v_month) p) >= v_today THEN
    RAISE EXCEPTION 'O período usado como base das metas ainda não terminou.' USING ERRCODE = 'FA394', DETAIL = pg_catalog.format('Metas de %s.', v_month);
  END IF;
  RETURN app.goal_fill(v_group, v_month, v_branches, true);
END;
$$;
GRANT EXECUTE ON FUNCTION app.generate_goals(date, uuid) TO farmaerp_app;

-- Grava as metas mudadas na tela, todas ou nenhuma: [{branch_id, seller_id, indicator, amount}].
-- Valor nulo tira a meta; automatic verdadeiro volta para a calculada.
CREATE FUNCTION app.save_goals(p_month date, p_rows jsonb) RETURNS integer
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_group uuid := app.current_user_group();
  v_month date := app.goal_month(p_month);
  v_today date := (pg_catalog.now() AT TIME ZONE 'America/Sao_Paulo')::date;
  v_managed uuid[] := app.goal_managed_branches(NULL);
  v_closed boolean;
  v_changed integer := 0;
  v_amount numeric;
  r record;
BEGIN
  IF p_rows IS NULL OR pg_catalog.jsonb_typeof(p_rows) <> 'array' OR pg_catalog.jsonb_array_length(p_rows) NOT BETWEEN 1 AND 2000 THEN
    RAISE EXCEPTION 'Alguns dados informados são inválidos.' USING ERRCODE = 'FA005', DETAIL = 'Lista de metas.';
  END IF;
  PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtext('goals:' || v_group::text));
  v_closed := (SELECT p.last_day FROM app.goal_base_period(v_group, v_month) p) < v_today;
  BEGIN
    FOR r IN
      SELECT x.branch_id, x.seller_id, x.indicator, x.amount, COALESCE(x.automatic, false) AS automatic, s.suggested
        FROM pg_catalog.jsonb_to_recordset(p_rows) AS x (branch_id uuid, seller_id uuid, indicator text, amount numeric, automatic boolean)
        LEFT JOIN app.goal_suggestions(v_group, v_month, v_managed) s
          ON v_closed AND s.branch_id = x.branch_id AND s.indicator = x.indicator
         AND COALESCE(s.seller_id, '00000000-0000-0000-0000-000000000000'::uuid) = COALESCE(x.seller_id, '00000000-0000-0000-0000-000000000000'::uuid)
    LOOP
      IF r.branch_id IS NULL OR NOT r.branch_id = ANY (v_managed)
         OR (r.indicator = 'margin_pct' AND NOT app.has_permission('purchases.view', r.branch_id)) THEN
        RAISE EXCEPTION 'Você não tem permissão para esta operação.' USING ERRCODE = 'FA002', DETAIL = pg_catalog.format('Meta de %s na filial %s.', r.indicator, r.branch_id);
      END IF;
      IF r.seller_id IS NOT NULL AND NOT EXISTS (
        SELECT 1 FROM public.user_account u WHERE u.id = r.seller_id AND u.economic_group_id = v_group AND u.deleted_at IS NULL) THEN
        RAISE EXCEPTION 'O recurso solicitado não foi encontrado.' USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('user_account %s.', r.seller_id);
      END IF;
      v_amount := CASE WHEN r.automatic THEN r.suggested ELSE r.amount END;
      IF r.indicator IS NULL OR r.indicator NOT IN ('revenue', 'sales', 'avg_ticket', 'items_per_sale', 'single_item_pct', 'margin_pct', 'discount_pct')
         OR (r.automatic AND v_amount IS NULL)
         OR v_amount <= 0 OR v_amount > (CASE WHEN r.indicator LIKE '%\_pct' THEN 100 ELSE 999999999.99 END)
         OR v_amount <> pg_catalog.round(v_amount, CASE WHEN r.indicator = 'sales' THEN 0 ELSE 2 END) THEN
        RAISE EXCEPTION 'A meta é inválida.' USING ERRCODE = 'FA661', DETAIL = pg_catalog.format('Valor da meta de %s.', r.indicator);
      END IF;
      PERFORM app.goal_put(v_group, r.branch_id, v_month, r.seller_id, r.indicator, v_amount, CASE WHEN r.automatic THEN v_amount END);
      v_changed := v_changed + 1;
    END LOOP;
  EXCEPTION WHEN invalid_text_representation OR numeric_value_out_of_range OR invalid_parameter_value THEN
    RAISE EXCEPTION 'Alguns dados informados são inválidos.' USING ERRCODE = 'FA005', DETAIL = 'Formato das metas.';
  END;
  RETURN v_changed;
END;
$$;
GRANT EXECUTE ON FUNCTION app.save_goals(date, jsonb) TO farmaerp_app;

REVOKE ALL ON ALL FUNCTIONS IN SCHEMA app FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.goal_run_due(timestamptz) TO farmaerp_app;
