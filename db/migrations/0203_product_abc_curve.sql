-- Up Migration

-- Curva ABC de produtos por filial, pela quantidade vendida.
--   Período: os últimos N dias da filial (padrão 120), terminando ontem (D-1).
--   Quantidade: vendas do PDV que não foram canceladas, mais as vendas importadas do sistema anterior,
--   menos as devoluções feitas no período.
--   Dias úteis: cada dia do período vale 1 (expediente normal), 0,5 (meio período) ou 0 (fechado),
--   conforme o expediente da filial em cada dia da semana e nos feriados. No feriado vale o menor dos
--   dois (domingo fechado continua fechado). Os feriados nacionais já vêm contados; estaduais e
--   municipais são cadastrados.
--   Média mensal = quantidade ÷ dias úteis × 30. A curva é a primeira faixa cujo mínimo a média
--   alcança (padrão A 10, B 5, C 2, D 0,01); abaixo da D, ou sem venda, o produto fica sem curva.
--   As faixas são da filial e podem ter exceção por subcategoria (último nível das categorias).
--   Cada curva tem o seu intervalo de recálculo (padrão A 7, B 5, C 3, D 2 dias): na vez dela, entram
--   os produtos que agora se encaixam nela e saem (para a curva certa) os que não se encaixam mais.
--   A rotina da API (a mesma da curva de clientes) roda de hora em hora.

INSERT INTO permission (code, module, name) VALUES
  ('products.abc_manage', 'Produtos', 'Configurar a curva ABC de produtos, o expediente e os feriados da filial');

INSERT INTO role_permission (role_id, permission_id)
SELECT r.id, p.id
  FROM role r
 CROSS JOIN permission p
 WHERE r.name = 'Gerente' AND r.deleted_at IS NULL AND r.system_key IS NULL
   AND p.code = 'products.abc_manage'
   AND NOT EXISTS (
     SELECT 1 FROM role_permission rp WHERE rp.role_id = r.id AND rp.permission_id = p.id AND rp.deleted_at IS NULL
   );

-- Expediente da filial: como ela abre em cada dia da semana e nos feriados.
CREATE TABLE branch_calendar (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  branch_id uuid NOT NULL REFERENCES branch (id),
  sunday text NOT NULL DEFAULT 'full' CONSTRAINT branch_calendar_sunday_check CHECK (sunday IN ('full', 'half', 'closed')),
  monday text NOT NULL DEFAULT 'full' CONSTRAINT branch_calendar_monday_check CHECK (monday IN ('full', 'half', 'closed')),
  tuesday text NOT NULL DEFAULT 'full' CONSTRAINT branch_calendar_tuesday_check CHECK (tuesday IN ('full', 'half', 'closed')),
  wednesday text NOT NULL DEFAULT 'full' CONSTRAINT branch_calendar_wednesday_check CHECK (wednesday IN ('full', 'half', 'closed')),
  thursday text NOT NULL DEFAULT 'full' CONSTRAINT branch_calendar_thursday_check CHECK (thursday IN ('full', 'half', 'closed')),
  friday text NOT NULL DEFAULT 'full' CONSTRAINT branch_calendar_friday_check CHECK (friday IN ('full', 'half', 'closed')),
  saturday text NOT NULL DEFAULT 'full' CONSTRAINT branch_calendar_saturday_check CHECK (saturday IN ('full', 'half', 'closed')),
  holiday text NOT NULL DEFAULT 'full' CONSTRAINT branch_calendar_holiday_check CHECK (holiday IN ('full', 'half', 'closed')),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid
);
CREATE UNIQUE INDEX branch_calendar_branch_key ON branch_calendar (branch_id) WHERE deleted_at IS NULL;
CREATE INDEX branch_calendar_economic_group_id_idx ON branch_calendar (economic_group_id);
CALL app.apply_table_standard('public.branch_calendar');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON branch_calendar
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns('economic_group_id', 'branch_id');
CREATE POLICY branch_calendar_select ON branch_calendar FOR SELECT TO farmaerp_app
  USING (economic_group_id = (SELECT app.current_user_group()) AND branch_id = ANY ((SELECT app.allowed_branch_ids())::uuid[]));
CREATE VIEW v_branch_calendar WITH (security_invoker = true) AS SELECT * FROM branch_calendar WHERE deleted_at IS NULL;

-- Feriados além dos nacionais: do grupo todo (sem filial) ou de uma filial só (municipal).
CREATE TABLE holiday (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  branch_id uuid REFERENCES branch (id),
  holiday_on date NOT NULL,
  name text NOT NULL CONSTRAINT holiday_name_check CHECK (name = btrim(name) AND length(name) BETWEEN 1 AND 80),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid
);
CREATE UNIQUE INDEX holiday_day_key
  ON holiday (economic_group_id, COALESCE(branch_id, '00000000-0000-0000-0000-000000000000'::uuid), holiday_on)
  WHERE deleted_at IS NULL;
CREATE INDEX holiday_branch_idx ON holiday (branch_id);
CALL app.apply_table_standard('public.holiday');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON holiday
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns('economic_group_id', 'branch_id', 'holiday_on');
CREATE POLICY holiday_select ON holiday FOR SELECT TO farmaerp_app
  USING (economic_group_id = (SELECT app.current_user_group())
         AND (branch_id IS NULL OR branch_id = ANY ((SELECT app.allowed_branch_ids())::uuid[])));
CREATE VIEW v_holiday WITH (security_invoker = true) AS SELECT * FROM holiday WHERE deleted_at IS NULL;

-- Parâmetros da curva de produtos na filial.
CREATE TABLE product_abc_setting (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  branch_id uuid NOT NULL REFERENCES branch (id),
  period_days smallint NOT NULL DEFAULT 120 CONSTRAINT product_abc_setting_period_check CHECK (period_days BETWEEN 7 AND 730),
  a_min numeric(9, 2) NOT NULL DEFAULT 10,
  b_min numeric(9, 2) NOT NULL DEFAULT 5,
  c_min numeric(9, 2) NOT NULL DEFAULT 2,
  d_min numeric(9, 2) NOT NULL DEFAULT 0.01,
  a_interval_days smallint NOT NULL DEFAULT 7,
  b_interval_days smallint NOT NULL DEFAULT 5,
  c_interval_days smallint NOT NULL DEFAULT 3,
  d_interval_days smallint NOT NULL DEFAULT 2,
  a_ran_at timestamptz,
  b_ran_at timestamptz,
  c_ran_at timestamptz,
  d_ran_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid,
  CONSTRAINT product_abc_setting_min_check CHECK (d_min >= 0.01 AND d_min < c_min AND c_min < b_min AND b_min < a_min AND a_min <= 999999),
  CONSTRAINT product_abc_setting_interval_check CHECK (
    a_interval_days BETWEEN 1 AND 365 AND b_interval_days BETWEEN 1 AND 365
    AND c_interval_days BETWEEN 1 AND 365 AND d_interval_days BETWEEN 1 AND 365
  )
);
CREATE UNIQUE INDEX product_abc_setting_branch_key ON product_abc_setting (branch_id) WHERE deleted_at IS NULL;
CREATE INDEX product_abc_setting_economic_group_id_idx ON product_abc_setting (economic_group_id);
CALL app.apply_table_standard('public.product_abc_setting');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON product_abc_setting
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns('economic_group_id', 'branch_id');
CREATE POLICY product_abc_setting_select ON product_abc_setting FOR SELECT TO farmaerp_app
  USING (economic_group_id = (SELECT app.current_user_group())
         AND branch_id = ANY ((SELECT app.permitted_branch_ids('products.view'))::uuid[]));
CREATE VIEW v_product_abc_setting WITH (security_invoker = true) AS SELECT * FROM product_abc_setting WHERE deleted_at IS NULL;

-- Faixas próprias de uma subcategoria na filial (no lugar das da filial).
CREATE TABLE product_abc_category_rule (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  branch_id uuid NOT NULL REFERENCES branch (id),
  category_id uuid NOT NULL REFERENCES product_category (id),
  a_min numeric(9, 2) NOT NULL,
  b_min numeric(9, 2) NOT NULL,
  c_min numeric(9, 2) NOT NULL,
  d_min numeric(9, 2) NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid,
  CONSTRAINT product_abc_category_rule_min_check CHECK (d_min >= 0.01 AND d_min < c_min AND c_min < b_min AND b_min < a_min AND a_min <= 999999)
);
CREATE UNIQUE INDEX product_abc_category_rule_key ON product_abc_category_rule (branch_id, category_id) WHERE deleted_at IS NULL;
CREATE INDEX product_abc_category_rule_category_idx ON product_abc_category_rule (category_id);
CREATE INDEX product_abc_category_rule_economic_group_id_idx ON product_abc_category_rule (economic_group_id);
CALL app.apply_table_standard('public.product_abc_category_rule');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON product_abc_category_rule
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns('economic_group_id', 'branch_id', 'category_id');
CREATE POLICY product_abc_category_rule_select ON product_abc_category_rule FOR SELECT TO farmaerp_app
  USING (economic_group_id = (SELECT app.current_user_group())
         AND branch_id = ANY ((SELECT app.permitted_branch_ids('products.view'))::uuid[]));
CREATE VIEW v_product_abc_category_rule WITH (security_invoker = true) AS
  SELECT * FROM product_abc_category_rule WHERE deleted_at IS NULL;

-- Curva de agora do produto na filial. Sem curva (curve vazio): já teve curva e deixou de vender.
CREATE TABLE product_abc (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  branch_id uuid NOT NULL REFERENCES branch (id),
  product_id uuid NOT NULL REFERENCES product (id),
  curve text CONSTRAINT product_abc_curve_check CHECK (curve IN ('A', 'B', 'C', 'D')),
  quantity numeric(16, 4) NOT NULL,
  working_days numeric(6, 1) NOT NULL CONSTRAINT product_abc_working_days_check CHECK (working_days >= 0),
  monthly_average numeric(16, 4) NOT NULL,
  calculated_at timestamptz NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid
);
CREATE UNIQUE INDEX product_abc_branch_product_key ON product_abc (branch_id, product_id) WHERE deleted_at IS NULL;
CREATE INDEX product_abc_product_idx ON product_abc (product_id);
CREATE INDEX product_abc_curve_idx ON product_abc (branch_id, curve) WHERE deleted_at IS NULL;
CREATE INDEX product_abc_economic_group_id_idx ON product_abc (economic_group_id);
CALL app.apply_table_standard('public.product_abc');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON product_abc
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns('economic_group_id', 'branch_id', 'product_id');
CREATE POLICY product_abc_select ON product_abc FOR SELECT TO farmaerp_app
  USING (economic_group_id = (SELECT app.current_user_group())
         AND branch_id = ANY ((SELECT app.permitted_branch_ids('products.view'))::uuid[]));
CREATE VIEW v_product_abc WITH (security_invoker = true) AS SELECT * FROM product_abc WHERE deleted_at IS NULL;

-- Histórico das mudanças de curva. Ninguém altera.
CREATE TABLE product_abc_event (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  branch_id uuid NOT NULL REFERENCES branch (id),
  product_id uuid NOT NULL REFERENCES product (id),
  from_curve text CONSTRAINT product_abc_event_from_check CHECK (from_curve IN ('A', 'B', 'C', 'D')),
  to_curve text CONSTRAINT product_abc_event_to_check CHECK (to_curve IN ('A', 'B', 'C', 'D')),
  quantity numeric(16, 4) NOT NULL,
  working_days numeric(6, 1) NOT NULL CONSTRAINT product_abc_event_working_days_check CHECK (working_days >= 0),
  monthly_average numeric(16, 4) NOT NULL,
  period_days smallint NOT NULL CONSTRAINT product_abc_event_period_check CHECK (period_days BETWEEN 7 AND 730),
  occurred_at timestamptz NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid,
  CONSTRAINT product_abc_event_change_check CHECK (from_curve IS DISTINCT FROM to_curve)
);
CREATE INDEX product_abc_event_product_idx ON product_abc_event (product_id, occurred_at DESC);
CREATE INDEX product_abc_event_branch_idx ON product_abc_event (branch_id, occurred_at DESC);
CREATE INDEX product_abc_event_economic_group_id_idx ON product_abc_event (economic_group_id);
CALL app.apply_table_standard('public.product_abc_event');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON product_abc_event
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns(
    'economic_group_id', 'branch_id', 'product_id', 'from_curve', 'to_curve', 'quantity', 'working_days', 'monthly_average',
    'period_days', 'occurred_at'
  );
CREATE POLICY product_abc_event_select ON product_abc_event FOR SELECT TO farmaerp_app
  USING (economic_group_id = (SELECT app.current_user_group())
         AND branch_id = ANY ((SELECT app.permitted_branch_ids('products.view'))::uuid[]));
CREATE VIEW v_product_abc_event WITH (security_invoker = true) AS SELECT * FROM product_abc_event WHERE deleted_at IS NULL;

-- Domingo de Páscoa do ano (calendário gregoriano).
CREATE FUNCTION app.easter_date(p_year integer) RETURNS date
LANGUAGE plpgsql IMMUTABLE
SET search_path = ''
AS $$
DECLARE
  a integer := p_year % 19;
  b integer := p_year / 100;
  c integer := p_year % 100;
  d integer := b / 4;
  e integer := b % 4;
  f integer := (b + 8) / 25;
  g integer := (b - f + 1) / 3;
  h integer := (19 * a + b - d - g + 15) % 30;
  i integer := c / 4;
  k integer := c % 4;
  l integer := (32 + 2 * e + 2 * i - h - k) % 7;
  m integer := (a + 11 * h + 22 * l) / 451;
BEGIN
  RETURN pg_catalog.make_date(p_year, (h + l - 7 * m + 114) / 31, (h + l - 7 * m + 114) % 31 + 1);
END;
$$;

-- Nome do feriado nacional do dia; vazio quando não é.
CREATE FUNCTION app.national_holiday(p_day date) RETURNS text
LANGUAGE sql IMMUTABLE
SET search_path = ''
AS $$
  SELECT CASE
    WHEN p_day = app.easter_date(EXTRACT(year FROM p_day)::integer) - 2 THEN 'Sexta-feira Santa'
    ELSE CASE pg_catalog.to_char(p_day, 'MM-DD')
      WHEN '01-01' THEN 'Confraternização Universal'
      WHEN '04-21' THEN 'Tiradentes'
      WHEN '05-01' THEN 'Dia do Trabalho'
      WHEN '09-07' THEN 'Independência do Brasil'
      WHEN '10-12' THEN 'Nossa Senhora Aparecida'
      WHEN '11-02' THEN 'Finados'
      WHEN '11-15' THEN 'Proclamação da República'
      WHEN '11-20' THEN CASE WHEN p_day >= DATE '2024-01-01' THEN 'Consciência Negra' END
      WHEN '12-25' THEN 'Natal'
    END
  END
$$;

-- Peso do expediente no dia: normal 1, meio período 0,5, fechado 0.
CREATE FUNCTION app.day_weight(p_mode text) RETURNS numeric
LANGUAGE sql IMMUTABLE
SET search_path = ''
AS $$
  SELECT CASE p_mode WHEN 'closed' THEN 0 WHEN 'half' THEN 0.5 ELSE 1 END::numeric
$$;

-- Expediente da filial: o gravado ou o padrão (abre todos os dias, o dia todo).
CREATE FUNCTION app.branch_calendar_of(p_branch_id uuid) RETURNS public.branch_calendar
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  found public.branch_calendar;
BEGIN
  SELECT * INTO found FROM public.branch_calendar c WHERE c.branch_id = p_branch_id AND c.deleted_at IS NULL;
  IF found.id IS NULL THEN
    found.branch_id := p_branch_id;
    found.sunday := 'full'; found.monday := 'full'; found.tuesday := 'full'; found.wednesday := 'full';
    found.thursday := 'full'; found.friday := 'full'; found.saturday := 'full'; found.holiday := 'full';
  END IF;
  RETURN found;
END;
$$;

-- Dias úteis da filial entre as duas datas (inclusive): soma dos pesos de cada dia.
CREATE FUNCTION app.branch_working_days(p_branch_id uuid, p_from date, p_to date) RETURNS numeric
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT COALESCE(pg_catalog.sum(
           CASE WHEN app.national_holiday(d.day) IS NOT NULL OR EXISTS (
                  SELECT 1 FROM public.holiday h
                   WHERE h.holiday_on = d.day AND h.deleted_at IS NULL AND h.economic_group_id = app.branch_group(p_branch_id)
                     AND (h.branch_id IS NULL OR h.branch_id = p_branch_id))
                THEN LEAST(d.weight, app.day_weight(cal.holiday)) ELSE d.weight END), 0)
    FROM app.branch_calendar_of(p_branch_id) cal
   CROSS JOIN LATERAL (
     SELECT s.day::date AS day,
            app.day_weight(CASE EXTRACT(dow FROM s.day)::integer
              WHEN 0 THEN cal.sunday WHEN 1 THEN cal.monday WHEN 2 THEN cal.tuesday WHEN 3 THEN cal.wednesday
              WHEN 4 THEN cal.thursday WHEN 5 THEN cal.friday ELSE cal.saturday END) AS weight
       FROM pg_catalog.generate_series(p_from::timestamp, p_to::timestamp, interval '1 day') AS s(day)
   ) d
$$;

-- Parâmetros da filial: os gravados ou os padrões (120 dias; A 10, B 5, C 2, D 0,01; 7, 5, 3 e 2 dias).
CREATE FUNCTION app.product_abc_setting_of(p_branch_id uuid) RETURNS public.product_abc_setting
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  found public.product_abc_setting;
BEGIN
  SELECT * INTO found FROM public.product_abc_setting s WHERE s.branch_id = p_branch_id AND s.deleted_at IS NULL;
  IF found.id IS NULL THEN
    found.branch_id := p_branch_id;
    found.period_days := 120;
    found.a_min := 10; found.b_min := 5; found.c_min := 2; found.d_min := 0.01;
    found.a_interval_days := 7; found.b_interval_days := 5; found.c_interval_days := 3; found.d_interval_days := 2;
  END IF;
  RETURN found;
END;
$$;

-- Quantidade vendida de cada produto na filial entre as duas datas (inclusive), no horário de Brasília:
-- vendas do PDV não canceladas e vendas importadas, menos as devoluções feitas no período.
CREATE FUNCTION app.product_abc_quantities(p_branch_id uuid, p_from date, p_to date)
RETURNS TABLE (product_id uuid, quantity numeric)
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  WITH bounds AS (
    SELECT p_from::timestamp AT TIME ZONE 'America/Sao_Paulo' AS since,
           (p_to + 1)::timestamp AT TIME ZONE 'America/Sao_Paulo' AS until
  )
  SELECT x.product_id, pg_catalog.sum(x.quantity)
    FROM (
      SELECT si.product_id, si.quantity
        FROM public.sale s
        JOIN public.sale_item si ON si.sale_id = s.id AND si.deleted_at IS NULL
       CROSS JOIN bounds b
       WHERE s.branch_id = p_branch_id AND s.deleted_at IS NULL AND s.canceled_at IS NULL
         AND s.sold_at >= b.since AND s.sold_at < b.until
      UNION ALL
      SELECT ii.product_id, ii.quantity
        FROM public.imported_sale i
        JOIN public.imported_sale_item ii ON ii.imported_sale_id = i.id AND ii.deleted_at IS NULL
       CROSS JOIN bounds b
       WHERE i.branch_id = p_branch_id AND i.deleted_at IS NULL AND i.canceled_at IS NULL
         AND i.emitted_at >= b.since AND i.emitted_at < b.until
      UNION ALL
      SELECT si.product_id, -ri.quantity
        FROM public.sale_return r
        JOIN public.sale_return_item ri ON ri.sale_return_id = r.id AND ri.deleted_at IS NULL
        JOIN public.sale_item si ON si.id = ri.sale_item_id
       CROSS JOIN bounds b
       WHERE r.branch_id = p_branch_id AND r.deleted_at IS NULL
         AND r.returned_at >= b.since AND r.returned_at < b.until
    ) x
   GROUP BY x.product_id
$$;

-- Recalcula uma curva da filial: entram os produtos que agora se encaixam nela e saem (para a curva
-- certa, ou para sem curva) os que estavam nela e não se encaixam mais. Devolve quantos mudaram.
CREATE FUNCTION app.product_abc_recalculate(p_branch_id uuid, p_curve text, p_at timestamptz) RETURNS integer
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  setting public.product_abc_setting := app.product_abc_setting_of(p_branch_id);
  group_id uuid := app.branch_group(p_branch_id);
  last_day date;
  first_day date;
  days numeric;
  changed integer := 0;
BEGIN
  IF p_curve IS NULL OR p_curve NOT IN ('A', 'B', 'C', 'D') OR group_id IS NULL THEN
    RAISE EXCEPTION 'Alguns dados informados são inválidos.' USING ERRCODE = 'FA005', DETAIL = 'Curva ABC de produtos.';
  END IF;
  last_day := (p_at AT TIME ZONE 'America/Sao_Paulo')::date - 1;
  first_day := last_day - (setting.period_days - 1);
  days := app.branch_working_days(p_branch_id, first_day, last_day);

  WITH sold AS (
    SELECT q.product_id, q.quantity FROM app.product_abc_quantities(p_branch_id, first_day, last_day) q
  ), current AS (
    SELECT a.product_id, a.curve FROM public.product_abc a WHERE a.branch_id = p_branch_id AND a.deleted_at IS NULL
  ), measured AS (
    SELECT COALESCE(s.product_id, c.product_id) AS product_id, c.product_id IS NOT NULL AS has_row, c.curve AS old_curve,
           COALESCE(s.quantity, 0) AS quantity,
           CASE WHEN days > 0 THEN pg_catalog.round(COALESCE(s.quantity, 0) / days * 30, 4) ELSE 0 END AS average
      FROM sold s FULL JOIN current c ON c.product_id = s.product_id
  ), decided AS (
    SELECT m.*,
           CASE WHEN m.average >= COALESCE(r.a_min, setting.a_min) THEN 'A'
                WHEN m.average >= COALESCE(r.b_min, setting.b_min) THEN 'B'
                WHEN m.average >= COALESCE(r.c_min, setting.c_min) THEN 'C'
                WHEN m.average >= COALESCE(r.d_min, setting.d_min) THEN 'D' END AS new_curve
      FROM measured m
      JOIN public.product p ON p.id = m.product_id
      LEFT JOIN public.product_abc_category_rule r
        ON r.branch_id = p_branch_id AND r.category_id = p.category_id AND r.deleted_at IS NULL
  ), target AS (
    SELECT * FROM decided d WHERE d.new_curve = p_curve OR (d.has_row AND d.old_curve = p_curve)
  ), saved AS (
    INSERT INTO public.product_abc AS a (economic_group_id, branch_id, product_id, curve, quantity, working_days, monthly_average, calculated_at)
    SELECT group_id, p_branch_id, t.product_id, t.new_curve, t.quantity, days, t.average, p_at FROM target t
    ON CONFLICT (branch_id, product_id) WHERE deleted_at IS NULL
    DO UPDATE SET curve = EXCLUDED.curve, quantity = EXCLUDED.quantity, working_days = EXCLUDED.working_days,
                  monthly_average = EXCLUDED.monthly_average, calculated_at = EXCLUDED.calculated_at
    RETURNING 1
  ), logged AS (
    INSERT INTO public.product_abc_event (
      economic_group_id, branch_id, product_id, from_curve, to_curve, quantity, working_days, monthly_average, period_days, occurred_at
    )
    SELECT group_id, p_branch_id, t.product_id, t.old_curve, t.new_curve, t.quantity, days, t.average, setting.period_days, p_at
      FROM target t WHERE t.old_curve IS DISTINCT FROM t.new_curve
    RETURNING 1
  )
  SELECT pg_catalog.count(*)::integer INTO changed FROM logged;

  IF setting.id IS NULL THEN
    INSERT INTO public.product_abc_setting (economic_group_id, branch_id) VALUES (group_id, p_branch_id) RETURNING * INTO setting;
  END IF;
  UPDATE public.product_abc_setting s
     SET a_ran_at = CASE WHEN p_curve = 'A' THEN p_at ELSE s.a_ran_at END,
         b_ran_at = CASE WHEN p_curve = 'B' THEN p_at ELSE s.b_ran_at END,
         c_ran_at = CASE WHEN p_curve = 'C' THEN p_at ELSE s.c_ran_at END,
         d_ran_at = CASE WHEN p_curve = 'D' THEN p_at ELSE s.d_ran_at END
   WHERE s.id = setting.id;
  RETURN changed;
END;
$$;

-- Rotina (de hora em hora, junto com a de clientes): as curvas que venceram em todas as filiais.
-- Filial sem parâmetros usa os padrões e, na primeira vez, calcula as quatro.
CREATE FUNCTION app.product_abc_run_due(p_at timestamptz) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  branch_row record;
  setting public.product_abc_setting;
  runs integer := 0;
  changed integer := 0;
BEGIN
  PERFORM app.require_abc_worker();
  FOR branch_row IN
    SELECT b.id FROM public.branch b JOIN public.company c ON c.id = b.company_id
     WHERE b.deleted_at IS NULL AND c.deleted_at IS NULL ORDER BY b.id
  LOOP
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
  END LOOP;
  RETURN pg_catalog.jsonb_build_object('runs', runs, 'changed', changed);
END;
$$;

-- Quem configura a curva de produtos na filial.
CREATE FUNCTION app.require_product_abc_manage(p_branch_id uuid) RETURNS void
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF p_branch_id IS NULL OR app.branch_group(p_branch_id) IS DISTINCT FROM app.current_user_group()
     OR NOT app.has_permission('products.abc_manage', p_branch_id) THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.'
      USING ERRCODE = 'FA002', DETAIL = 'Curva ABC de produtos sem products.abc_manage.';
  END IF;
END;
$$;

-- As quatro faixas de um JSON ({aMin, bMin, cMin, dMin}), conferidas.
CREATE FUNCTION app.product_abc_mins(p_data jsonb) RETURNS numeric[]
LANGUAGE plpgsql IMMUTABLE
SET search_path = ''
AS $$
DECLARE
  field text;
  mins numeric[] := '{}';
BEGIN
  FOREACH field IN ARRAY ARRAY['aMin', 'bMin', 'cMin', 'dMin'] LOOP
    IF pg_catalog.jsonb_typeof(p_data -> field) IS DISTINCT FROM 'number' OR (p_data ->> field) !~ '^\d{1,6}(\.\d{1,2})?$' THEN
      RAISE EXCEPTION 'Os parâmetros da curva ABC de produtos são inválidos.' USING ERRCODE = 'FA584', DETAIL = pg_catalog.format('Campo %s.', field);
    END IF;
    mins := mins || (p_data ->> field)::numeric;
  END LOOP;
  IF NOT (mins[4] >= 0.01 AND mins[4] < mins[3] AND mins[3] < mins[2] AND mins[2] < mins[1]) THEN
    RAISE EXCEPTION 'Os parâmetros da curva ABC de produtos são inválidos.' USING ERRCODE = 'FA584', DETAIL = 'Faixas fora de ordem.';
  END IF;
  RETURN mins;
END;
$$;

-- Retaguarda: parâmetros, expediente, período de agora e contagem por curva das filiais que a pessoa vê.
CREATE FUNCTION app.product_abc_settings()
RETURNS TABLE (
  branch_id uuid, branch_name text, period_days smallint, a_min numeric, b_min numeric, c_min numeric, d_min numeric,
  a_interval_days smallint, b_interval_days smallint, c_interval_days smallint, d_interval_days smallint,
  a_ran_at timestamptz, b_ran_at timestamptz, c_ran_at timestamptz, d_ran_at timestamptz,
  a_count integer, b_count integer, c_count integer, d_count integer,
  period_from date, period_to date, working_days numeric, calendar jsonb, can_manage boolean
)
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT b.id, b.name, s.period_days, s.a_min, s.b_min, s.c_min, s.d_min,
         s.a_interval_days, s.b_interval_days, s.c_interval_days, s.d_interval_days,
         s.a_ran_at, s.b_ran_at, s.c_ran_at, s.d_ran_at,
         n.a, n.b, n.c, n.d,
         app.local_today() - s.period_days, app.local_today() - 1,
         app.branch_working_days(b.id, app.local_today() - s.period_days, app.local_today() - 1),
         pg_catalog.jsonb_build_object('sunday', cal.sunday, 'monday', cal.monday, 'tuesday', cal.tuesday, 'wednesday', cal.wednesday,
           'thursday', cal.thursday, 'friday', cal.friday, 'saturday', cal.saturday, 'holiday', cal.holiday),
         app.has_permission('products.abc_manage', b.id)
    FROM public.branch b
    JOIN public.company c ON c.id = b.company_id
    CROSS JOIN LATERAL app.product_abc_setting_of(b.id) s
    CROSS JOIN LATERAL app.branch_calendar_of(b.id) cal
    CROSS JOIN LATERAL (
      SELECT (pg_catalog.count(*) FILTER (WHERE a.curve = 'A'))::integer AS a, (pg_catalog.count(*) FILTER (WHERE a.curve = 'B'))::integer AS b,
             (pg_catalog.count(*) FILTER (WHERE a.curve = 'C'))::integer AS c, (pg_catalog.count(*) FILTER (WHERE a.curve = 'D'))::integer AS d
        FROM public.product_abc a WHERE a.branch_id = b.id AND a.deleted_at IS NULL
    ) n
   WHERE b.deleted_at IS NULL AND c.economic_group_id = app.current_user_group() AND app.has_permission('products.view', b.id)
   ORDER BY b.name, b.id
$$;

-- Troca os parâmetros da filial. Os intervalos novos valem na próxima rodada da rotina.
CREATE FUNCTION app.set_product_abc_settings(p_branch_id uuid, p_data jsonb) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  group_id uuid := app.branch_group(p_branch_id);
  field text;
  mins numeric[];
BEGIN
  PERFORM app.require_product_abc_manage(p_branch_id);
  IF pg_catalog.jsonb_typeof(p_data) IS DISTINCT FROM 'object' THEN
    RAISE EXCEPTION 'Os parâmetros da curva ABC de produtos são inválidos.' USING ERRCODE = 'FA584', DETAIL = 'Parâmetros.';
  END IF;
  FOREACH field IN ARRAY ARRAY['periodDays', 'aIntervalDays', 'bIntervalDays', 'cIntervalDays', 'dIntervalDays'] LOOP
    IF pg_catalog.jsonb_typeof(p_data -> field) IS DISTINCT FROM 'number' OR (p_data ->> field) !~ '^\d{1,3}$' THEN
      RAISE EXCEPTION 'Os parâmetros da curva ABC de produtos são inválidos.' USING ERRCODE = 'FA584', DETAIL = pg_catalog.format('Campo %s.', field);
    END IF;
  END LOOP;
  mins := app.product_abc_mins(p_data);
  IF NOT EXISTS (SELECT 1 FROM public.product_abc_setting s WHERE s.branch_id = p_branch_id AND s.deleted_at IS NULL) THEN
    INSERT INTO public.product_abc_setting (economic_group_id, branch_id) VALUES (group_id, p_branch_id);
  END IF;
  UPDATE public.product_abc_setting s
     SET period_days = (p_data ->> 'periodDays')::smallint,
         a_min = mins[1], b_min = mins[2], c_min = mins[3], d_min = mins[4],
         a_interval_days = (p_data ->> 'aIntervalDays')::smallint,
         b_interval_days = (p_data ->> 'bIntervalDays')::smallint,
         c_interval_days = (p_data ->> 'cIntervalDays')::smallint,
         d_interval_days = (p_data ->> 'dIntervalDays')::smallint
   WHERE s.branch_id = p_branch_id AND s.deleted_at IS NULL;
END;
$$;

-- Subcategorias do grupo com as faixas próprias na filial (vazias quando usa as da filial).
CREATE FUNCTION app.product_abc_category_rules(p_branch_id uuid)
RETURNS TABLE (category_id uuid, category_name text, path text, a_min numeric, b_min numeric, c_min numeric, d_min numeric)
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT sub.id, sub.name, dep.name || ' › ' || cat.name || ' › ' || sub.name, r.a_min, r.b_min, r.c_min, r.d_min
    FROM public.product_category sub
    JOIN public.product_category cat ON cat.id = sub.parent_id
    JOIN public.product_category dep ON dep.id = cat.parent_id
    LEFT JOIN public.product_abc_category_rule r ON r.category_id = sub.id AND r.branch_id = p_branch_id AND r.deleted_at IS NULL
   WHERE sub.level = 3 AND sub.deleted_at IS NULL AND sub.economic_group_id = app.current_user_group()
     AND app.branch_group(p_branch_id) = app.current_user_group() AND app.has_permission('products.view', p_branch_id)
   ORDER BY 3, sub.id
$$;

-- Grava as faixas da subcategoria na filial; sem dados, tira a exceção (volta a usar as da filial).
CREATE FUNCTION app.set_product_abc_category_rule(p_branch_id uuid, p_category_id uuid, p_data jsonb) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  group_id uuid := app.branch_group(p_branch_id);
  mins numeric[];
BEGIN
  PERFORM app.require_product_abc_manage(p_branch_id);
  IF NOT EXISTS (
    SELECT 1 FROM public.product_category c
     WHERE c.id = p_category_id AND c.deleted_at IS NULL AND c.level = 3 AND c.economic_group_id = group_id
  ) THEN
    RAISE EXCEPTION 'Escolha uma subcategoria para a exceção da curva ABC.'
      USING ERRCODE = 'FA587', DETAIL = pg_catalog.format('product_category %s.', p_category_id);
  END IF;
  IF p_data IS NULL OR pg_catalog.jsonb_typeof(p_data) = 'null' THEN
    UPDATE public.product_abc_category_rule r SET deleted_at = pg_catalog.now()
     WHERE r.branch_id = p_branch_id AND r.category_id = p_category_id AND r.deleted_at IS NULL;
    RETURN;
  END IF;
  IF pg_catalog.jsonb_typeof(p_data) IS DISTINCT FROM 'object' THEN
    RAISE EXCEPTION 'Os parâmetros da curva ABC de produtos são inválidos.' USING ERRCODE = 'FA584', DETAIL = 'Faixas da subcategoria.';
  END IF;
  mins := app.product_abc_mins(p_data);
  INSERT INTO public.product_abc_category_rule AS r (economic_group_id, branch_id, category_id, a_min, b_min, c_min, d_min)
  VALUES (group_id, p_branch_id, p_category_id, mins[1], mins[2], mins[3], mins[4])
  ON CONFLICT (branch_id, category_id) WHERE deleted_at IS NULL
  DO UPDATE SET a_min = EXCLUDED.a_min, b_min = EXCLUDED.b_min, c_min = EXCLUDED.c_min, d_min = EXCLUDED.d_min;
END;
$$;

-- "Recalcular agora": as quatro curvas da filial.
CREATE FUNCTION app.product_abc_recalculate_now(p_branch_id uuid) RETURNS jsonb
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
  RETURN pg_catalog.jsonb_build_object('changed', changed);
END;
$$;

-- Produtos da curva na filial (até 500), com busca por nome, código ou código de barras.
CREATE FUNCTION app.product_abc_products(p_branch_id uuid, p_curve text, p_search text DEFAULT NULL)
RETURNS TABLE (
  product_id uuid, code bigint, name text, category text, curve text, quantity numeric, working_days numeric,
  monthly_average numeric, calculated_at timestamptz
)
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT p.id, p.code, p.display_name, c.name, a.curve, a.quantity, a.working_days, a.monthly_average, a.calculated_at
    FROM public.product_abc a
    JOIN public.product p ON p.id = a.product_id AND p.deleted_at IS NULL
    LEFT JOIN public.product_category c ON c.id = p.category_id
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

-- Curva do produto em cada filial que a pessoa vê, com as últimas mudanças.
CREATE FUNCTION app.product_abc_curves(p_product_id uuid)
RETURNS TABLE (
  branch_id uuid, branch_name text, curve text, quantity numeric, working_days numeric, monthly_average numeric,
  calculated_at timestamptz, history jsonb
)
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT b.id, b.name, a.curve, a.quantity, a.working_days, a.monthly_average, a.calculated_at,
         COALESCE((
           SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                    'from', e.from_curve, 'to', e.to_curve, 'monthlyAverage', e.monthly_average, 'occurredAt', e.occurred_at)
                    ORDER BY e.occurred_at DESC, e.id DESC)
             FROM (SELECT * FROM public.product_abc_event e
                    WHERE e.product_id = a.product_id AND e.branch_id = a.branch_id AND e.deleted_at IS NULL
                    ORDER BY e.occurred_at DESC, e.id DESC LIMIT 10) e), '[]'::jsonb)
    FROM public.product_abc a
    JOIN public.branch b ON b.id = a.branch_id
   WHERE a.product_id = p_product_id AND a.deleted_at IS NULL
     AND a.economic_group_id = app.current_user_group() AND app.has_permission('products.view', a.branch_id)
   ORDER BY b.name
$$;

-- Troca o expediente da filial ({sunday..saturday, holiday}: full, half ou closed).
CREATE FUNCTION app.set_branch_calendar(p_branch_id uuid, p_data jsonb) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  group_id uuid := app.branch_group(p_branch_id);
  field text;
BEGIN
  PERFORM app.require_product_abc_manage(p_branch_id);
  IF pg_catalog.jsonb_typeof(p_data) IS DISTINCT FROM 'object' THEN
    RAISE EXCEPTION 'O expediente ou o feriado informado é inválido.' USING ERRCODE = 'FA585', DETAIL = 'Expediente.';
  END IF;
  FOREACH field IN ARRAY ARRAY['sunday', 'monday', 'tuesday', 'wednesday', 'thursday', 'friday', 'saturday', 'holiday'] LOOP
    IF pg_catalog.jsonb_typeof(p_data -> field) IS DISTINCT FROM 'string' OR (p_data ->> field) NOT IN ('full', 'half', 'closed') THEN
      RAISE EXCEPTION 'O expediente ou o feriado informado é inválido.' USING ERRCODE = 'FA585', DETAIL = pg_catalog.format('Campo %s.', field);
    END IF;
  END LOOP;
  IF NOT EXISTS (SELECT 1 FROM public.branch_calendar c WHERE c.branch_id = p_branch_id AND c.deleted_at IS NULL) THEN
    INSERT INTO public.branch_calendar (economic_group_id, branch_id) VALUES (group_id, p_branch_id);
  END IF;
  UPDATE public.branch_calendar c
     SET sunday = p_data ->> 'sunday', monday = p_data ->> 'monday', tuesday = p_data ->> 'tuesday',
         wednesday = p_data ->> 'wednesday', thursday = p_data ->> 'thursday', friday = p_data ->> 'friday',
         saturday = p_data ->> 'saturday', holiday = p_data ->> 'holiday'
   WHERE c.branch_id = p_branch_id AND c.deleted_at IS NULL;
END;
$$;

-- Feriados do ano: os nacionais (já contados) e os cadastrados que a pessoa vê.
CREATE FUNCTION app.holidays(p_year integer)
RETURNS TABLE (id uuid, holiday_on date, name text, branch_id uuid, branch_name text, is_national boolean, can_manage boolean)
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT NULL::uuid, d.day::date, app.national_holiday(d.day::date), NULL::uuid, NULL::text, true, false
    FROM pg_catalog.generate_series(pg_catalog.make_date(p_year, 1, 1)::timestamp, pg_catalog.make_date(p_year, 12, 31)::timestamp, interval '1 day') AS d(day)
   WHERE p_year BETWEEN 2000 AND 2100 AND app.current_user_group() IS NOT NULL AND app.national_holiday(d.day::date) IS NOT NULL
  UNION ALL
  SELECT h.id, h.holiday_on, h.name, h.branch_id, b.name, false, app.has_permission('products.abc_manage', h.branch_id)
    FROM public.holiday h
    LEFT JOIN public.branch b ON b.id = h.branch_id
   WHERE h.deleted_at IS NULL AND h.economic_group_id = app.current_user_group()
     AND p_year BETWEEN 2000 AND 2100 AND EXTRACT(year FROM h.holiday_on)::integer = p_year
     AND (h.branch_id IS NULL OR h.branch_id = ANY (app.allowed_branch_ids()))
   ORDER BY 2, 3
$$;

-- Cadastra um feriado: de uma filial (quem configura a curva nela) ou do grupo todo (quem configura
-- em todas as filiais).
CREATE FUNCTION app.add_holiday(p_branch_id uuid, p_day date, p_name text) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  group_id uuid := app.current_user_group();
  clean text := pg_catalog.btrim(COALESCE(p_name, ''));
  new_id uuid;
BEGIN
  IF p_branch_id IS NOT NULL THEN
    PERFORM app.require_product_abc_manage(p_branch_id);
  ELSIF group_id IS NULL OR NOT app.has_permission('products.abc_manage') THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.'
      USING ERRCODE = 'FA002', DETAIL = 'Feriado do grupo sem products.abc_manage em todas as filiais.';
  END IF;
  IF p_day IS NULL OR p_day NOT BETWEEN DATE '2000-01-01' AND DATE '2100-12-31' OR length(clean) NOT BETWEEN 1 AND 80 THEN
    RAISE EXCEPTION 'O expediente ou o feriado informado é inválido.' USING ERRCODE = 'FA585', DETAIL = 'Feriado.';
  END IF;
  IF app.national_holiday(p_day) IS NOT NULL OR EXISTS (
    SELECT 1 FROM public.holiday h
     WHERE h.economic_group_id = group_id AND h.holiday_on = p_day AND h.deleted_at IS NULL
       AND (h.branch_id IS NULL OR h.branch_id IS NOT DISTINCT FROM p_branch_id)
  ) THEN
    RAISE EXCEPTION 'Já existe um feriado nesse dia.' USING ERRCODE = 'FA586', DETAIL = pg_catalog.format('Feriado em %s.', p_day);
  END IF;
  INSERT INTO public.holiday (economic_group_id, branch_id, holiday_on, name)
  VALUES (group_id, p_branch_id, p_day, clean) RETURNING id INTO new_id;
  RETURN new_id;
END;
$$;

-- Tira um feriado cadastrado (exclusão lógica).
CREATE FUNCTION app.remove_holiday(p_id uuid) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  found public.holiday;
BEGIN
  SELECT * INTO found FROM public.holiday h
   WHERE h.id = p_id AND h.deleted_at IS NULL AND h.economic_group_id = app.current_user_group();
  IF found.id IS NULL OR NOT app.has_permission('products.abc_manage', found.branch_id) THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.'
      USING ERRCODE = 'FA002', DETAIL = pg_catalog.format('Feriado %s.', p_id);
  END IF;
  UPDATE public.holiday h SET deleted_at = pg_catalog.now() WHERE h.id = p_id;
END;
$$;

-- O Gerente dos grupos novos também configura a curva de produtos.
CREATE OR REPLACE FUNCTION app.create_default_roles(p_group_id uuid)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  manager_id uuid;
BEGIN
  INSERT INTO public.role (economic_group_id, name, description, system_key)
  VALUES (p_group_id, 'Administrador', 'Acesso total. Não pode ser alterado.', 'administrator');

  INSERT INTO public.role (economic_group_id, name, description)
  VALUES (p_group_id, 'Gerente', 'Urgências da loja: terminais e senhas temporárias.')
  RETURNING id INTO manager_id;

  INSERT INTO public.role (economic_group_id, name, description) VALUES
    (p_group_id, 'Farmacêutico', 'Libera a venda de controlados no PDV e confere o SNGPC.'),
    (p_group_id, 'Operador de caixa', 'Abre o caixa, vende e orça no PDV.'),
    (p_group_id, 'Balconista', 'Monta orçamentos no PDV para o caixa fechar a venda.');

  -- A liberação do custo e o desconto acima do produto ficam só com o Administrador.
  INSERT INTO public.role_permission (role_id, permission_id)
  SELECT manager_id, p.id
    FROM public.permission p
   WHERE p.code IN (
     'users.view', 'users.reset_password', 'terminals.view', 'terminals.request', 'terminals.block',
     'products.view', 'products.abc_manage', 'stock.view', 'stock.sample_adjust', 'stock.sample_schedule', 'stock.sample_count', 'stock.loss', 'stock.transfer', 'stock.batch_override',
     'customers.view', 'customers.manage', 'fiscal.certificate', 'purchases.view', 'purchases.manage', 'purchases.receive',
     'purchases.post', 'releases.view', 'attendance.view', 'sales.margin_release', 'sync.view', 'sync.resolve', 'sales.sell', 'sales.view', 'sales.zero_stock_release', 'controlled.view', 'sales.quote', 'sales.return',
     'users.release_login', 'users.biometrics', 'credit.view', 'credit.manage', 'health_professionals.manage',
     'pdv.quote_clear', 'pdv.sale_cancel', 'pdv.self_service_cancel', 'pdv.customer_create', 'pdv.profit_indicator', 'pdv.prescriber_create'
   );
  INSERT INTO public.role_permission (role_id, permission_id)
  SELECT r.id, p.id
    FROM public.role r
    JOIN public.permission p ON p.code IN ('sales.sell', 'sales.quote', 'pdv.quote_clear', 'pdv.customer_create', 'pdv.profit_indicator', 'pdv.prescriber_create')
   WHERE r.economic_group_id = p_group_id AND r.name = 'Operador de caixa';
  INSERT INTO public.role_permission (role_id, permission_id)
  SELECT r.id, p.id
    FROM public.role r
    JOIN public.permission p ON p.code IN ('sales.quote', 'pdv.quote_clear', 'pdv.customer_create', 'pdv.profit_indicator')
   WHERE r.economic_group_id = p_group_id AND r.name = 'Balconista';
  INSERT INTO public.role_permission (role_id, permission_id)
  SELECT r.id, p.id
    FROM public.role r
    JOIN public.permission p ON p.code IN ('sales.sell', 'sales.quote', 'controlled.dispense', 'controlled.view', 'sngpc.manage',
                                           'health_professionals.manage', 'pdv.quote_clear', 'pdv.sale_cancel',
                                           'pdv.self_service_cancel', 'pdv.customer_create', 'pdv.profit_indicator', 'pdv.prescriber_create')
   WHERE r.economic_group_id = p_group_id AND r.name = 'Farmacêutico';
  PERFORM app.seed_manager_limits(manager_id, p_group_id);
END;
$function$;

GRANT SELECT ON branch_calendar, v_branch_calendar, holiday, v_holiday, product_abc_setting, v_product_abc_setting,
  product_abc_category_rule, v_product_abc_category_rule, product_abc, v_product_abc, product_abc_event, v_product_abc_event
TO farmaerp_app;

REVOKE ALL ON ALL FUNCTIONS IN SCHEMA app FROM PUBLIC;
GRANT EXECUTE ON FUNCTION
  app.product_abc_run_due(timestamptz),
  app.product_abc_settings(),
  app.set_product_abc_settings(uuid, jsonb),
  app.product_abc_category_rules(uuid),
  app.set_product_abc_category_rule(uuid, uuid, jsonb),
  app.product_abc_recalculate_now(uuid),
  app.product_abc_products(uuid, text, text),
  app.product_abc_curves(uuid),
  app.set_branch_calendar(uuid, jsonb),
  app.holidays(integer),
  app.add_holiday(uuid, date, text),
  app.remove_holiday(uuid)
TO farmaerp_app;
