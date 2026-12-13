-- Up Migration

-- Escala da equipe, entrega 1: cadastros.
--   * Regras da filial (schedule_setting): horário de funcionamento de cada dia da semana, piso de
--     pessoas por perfil e faixa de horário, sobre-escala (quem rende chega N minutos antes de o
--     outro sair), mínimo de domingos de folga no mês e a tolerância das horas da semana.
--   * Turnos (schedule_shift): por filial e perfil, com período (manhã, tarde, noite), horário e
--     o intervalo (almoço ou descanso) com o horário sugerido. O gerente ajusta o intervalo de cada
--     pessoa em cada dia quando monta a escala (entrega seguinte).
--   * Dados da pessoa (schedule_person): carga semanal e turno preferido.
--   O turno não atravessa a meia-noite nesta versão.
-- Permissão por filial: schedule.manage (o Gerente recebe). Ver a própria escala não pede permissão.

INSERT INTO permission (code, module, name) VALUES
  ('schedule.manage', 'Escala', 'Montar a escala da equipe e cadastrar turnos e regras');

INSERT INTO role_permission (role_id, permission_id)
SELECT r.id, p.id
  FROM role r
 CROSS JOIN permission p
 WHERE r.deleted_at IS NULL AND r.system_key IS NULL AND r.name = 'Gerente' AND p.code = 'schedule.manage'
   AND NOT EXISTS (
     SELECT 1 FROM role_permission own WHERE own.role_id = r.id AND own.permission_id = p.id AND own.deleted_at IS NULL
   );

-- O Gerente dos grupos novos também (a função é a mesma de antes, com schedule.manage).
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
     'customers.view', 'customers.manage', 'fiscal.certificate', 'purchases.view', 'purchases.manage', 'purchases.receive', 'purchases.checkin_by_invoice',
     'purchases.post', 'purchases.suggest', 'purchases.order', 'purchases.request', 'expenses.view', 'expenses.manage', 'expenses.configure', 'tasks.configure', 'tasks.review', 'schedule.manage', 'releases.view', 'attendance.view', 'sales.margin_release', 'sync.view', 'sync.resolve', 'sales.sell', 'sales.view', 'sales.zero_stock_release', 'controlled.view', 'sales.quote', 'sales.return',
     'users.release_login', 'users.biometrics', 'credit.view', 'credit.manage', 'health_professionals.manage',
     'pdv.quote_clear', 'pdv.sale_cancel', 'pdv.self_service_cancel', 'pdv.customer_create', 'pdv.profit_indicator', 'pdv.prescriber_create'
   );
  INSERT INTO public.role_permission (role_id, permission_id)
  SELECT r.id, p.id
    FROM public.role r
    JOIN public.permission p ON p.code IN ('sales.sell', 'sales.quote', 'pdv.quote_clear', 'pdv.customer_create', 'pdv.profit_indicator', 'pdv.prescriber_create', 'purchases.request')
   WHERE r.economic_group_id = p_group_id AND r.name = 'Operador de caixa';
  INSERT INTO public.role_permission (role_id, permission_id)
  SELECT r.id, p.id
    FROM public.role r
    JOIN public.permission p ON p.code IN ('sales.quote', 'pdv.quote_clear', 'pdv.customer_create', 'pdv.profit_indicator', 'purchases.request')
   WHERE r.economic_group_id = p_group_id AND r.name = 'Balconista';
  INSERT INTO public.role_permission (role_id, permission_id)
  SELECT r.id, p.id
    FROM public.role r
    JOIN public.permission p ON p.code IN ('sales.sell', 'sales.quote', 'controlled.dispense', 'controlled.view', 'sngpc.manage',
                                           'health_professionals.manage', 'pdv.quote_clear', 'pdv.sale_cancel',
                                           'pdv.self_service_cancel', 'pdv.customer_create', 'pdv.profit_indicator', 'pdv.prescriber_create', 'purchases.request')
   WHERE r.economic_group_id = p_group_id AND r.name = 'Farmacêutico';
  PERFORM app.seed_manager_limits(manager_id, p_group_id);
END;
$function$;

CREATE TABLE schedule_setting (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  branch_id uuid NOT NULL REFERENCES branch (id),
  -- Sete dias: [{weekday (0 = domingo), closed, open, close}], conferidos ao gravar.
  week_hours jsonb NOT NULL CONSTRAINT schedule_setting_week_hours_check CHECK (jsonb_typeof(week_hours) = 'array' AND jsonb_array_length(week_hours) = 7),
  -- Piso por perfil: [{roleId, from, to, people}], conferido ao gravar.
  floors jsonb NOT NULL DEFAULT '[]'::jsonb CONSTRAINT schedule_setting_floors_check CHECK (jsonb_typeof(floors) = 'array' AND jsonb_array_length(floors) <= 100),
  overlap_minutes smallint NOT NULL DEFAULT 5 CONSTRAINT schedule_setting_overlap_minutes_check CHECK (overlap_minutes BETWEEN 0 AND 60),
  min_sundays_off smallint NOT NULL DEFAULT 1 CONSTRAINT schedule_setting_min_sundays_off_check CHECK (min_sundays_off BETWEEN 0 AND 5),
  hours_tolerance_minutes smallint NOT NULL DEFAULT 60 CONSTRAINT schedule_setting_hours_tolerance_minutes_check CHECK (hours_tolerance_minutes BETWEEN 0 AND 600),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid
);
CREATE UNIQUE INDEX schedule_setting_branch_key ON schedule_setting (branch_id) WHERE deleted_at IS NULL;
CREATE INDEX schedule_setting_economic_group_id_idx ON schedule_setting (economic_group_id);
CALL app.apply_table_standard('public.schedule_setting');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON schedule_setting
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns('economic_group_id', 'branch_id', 'deleted_at');
-- As regras e os turnos da filial são vistos por quem trabalha nela (a própria escala depende deles).
CREATE POLICY schedule_setting_select ON schedule_setting FOR SELECT TO farmaerp_app
  USING (economic_group_id = (SELECT app.current_user_group()) AND branch_id = ANY ((SELECT app.allowed_branch_ids())::uuid[]));
CREATE VIEW v_schedule_setting WITH (security_invoker = true) AS SELECT * FROM schedule_setting WHERE deleted_at IS NULL;

CREATE TABLE schedule_shift (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  branch_id uuid NOT NULL REFERENCES branch (id),
  role_id uuid NOT NULL REFERENCES role (id),
  name text NOT NULL CONSTRAINT schedule_shift_name_check CHECK (length(btrim(name)) BETWEEN 1 AND 40 AND name = btrim(name)),
  period text NOT NULL CONSTRAINT schedule_shift_period_check CHECK (period IN ('morning', 'afternoon', 'night')),
  start_time time NOT NULL,
  end_time time NOT NULL,
  -- Intervalo (almoço ou descanso) em minutos e o horário sugerido para ele.
  break_minutes smallint NOT NULL DEFAULT 0 CONSTRAINT schedule_shift_break_minutes_check CHECK (break_minutes BETWEEN 0 AND 180),
  break_start time,
  is_active boolean NOT NULL DEFAULT true,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid,
  CONSTRAINT schedule_shift_hours_check CHECK (end_time > start_time),
  CONSTRAINT schedule_shift_break_check CHECK (
    CASE WHEN break_minutes = 0 THEN break_start IS NULL
         ELSE break_start IS NOT NULL AND break_start >= start_time AND break_start + make_interval(mins => break_minutes) <= end_time
              AND end_time - start_time > make_interval(mins => break_minutes) END
  )
);
CREATE INDEX schedule_shift_branch_id_idx ON schedule_shift (branch_id, role_id) WHERE deleted_at IS NULL;
CREATE INDEX schedule_shift_economic_group_id_idx ON schedule_shift (economic_group_id);
CREATE INDEX schedule_shift_role_id_idx ON schedule_shift (role_id);
CALL app.apply_table_standard('public.schedule_shift');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON schedule_shift
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns('economic_group_id', 'branch_id', 'role_id', 'deleted_at');
CREATE POLICY schedule_shift_select ON schedule_shift FOR SELECT TO farmaerp_app
  USING (economic_group_id = (SELECT app.current_user_group()) AND branch_id = ANY ((SELECT app.allowed_branch_ids())::uuid[]));
CREATE VIEW v_schedule_shift WITH (security_invoker = true) AS SELECT * FROM schedule_shift WHERE deleted_at IS NULL;

CREATE TABLE schedule_person (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  user_id uuid NOT NULL REFERENCES user_account (id),
  -- Carga semanal em minutos (44 h = 2640) e o turno preferido; vazio = não informado.
  weekly_minutes integer CONSTRAINT schedule_person_weekly_minutes_check CHECK (weekly_minutes BETWEEN 60 AND 3600),
  preferred_period text CONSTRAINT schedule_person_preferred_period_check CHECK (preferred_period IN ('morning', 'afternoon', 'night')),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid
);
CREATE UNIQUE INDEX schedule_person_user_key ON schedule_person (user_id) WHERE deleted_at IS NULL;
CREATE INDEX schedule_person_economic_group_id_idx ON schedule_person (economic_group_id);
CALL app.apply_table_standard('public.schedule_person');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON schedule_person
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns('economic_group_id', 'user_id', 'deleted_at');
-- Cada um vê os seus dados; quem monta a escala de alguma filial vê os da rede.
CREATE POLICY schedule_person_select ON schedule_person FOR SELECT TO farmaerp_app
  USING (economic_group_id = (SELECT app.current_user_group())
         AND (user_id = (SELECT app.current_user_id())
              OR cardinality((SELECT app.permitted_branch_ids('schedule.manage'))::uuid[]) > 0));
CREATE VIEW v_schedule_person WITH (security_invoker = true) AS SELECT * FROM schedule_person WHERE deleted_at IS NULL;
GRANT SELECT ON schedule_setting, v_schedule_setting, schedule_shift, v_schedule_shift, schedule_person, v_schedule_person TO farmaerp_app;

-- "HH:MM" válido (00:00 a 23:59).
CREATE FUNCTION app.schedule_is_time(p_text text) RETURNS boolean
LANGUAGE sql IMMUTABLE
SET search_path = ''
AS $$ SELECT COALESCE(p_text, '') OPERATOR(pg_catalog.~) '^([01]\d|2[0-3]):[0-5]\d$' $$;

-- Horário padrão enquanto a filial não gravou o dela: todos os dias, das 08:00 às 22:00.
CREATE FUNCTION app.schedule_default_week() RETURNS jsonb
LANGUAGE sql IMMUTABLE
SET search_path = ''
AS $$
  SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('weekday', d, 'closed', false, 'open', '08:00', 'close', '22:00') ORDER BY d)
    FROM pg_catalog.generate_series(0, 6) d;
$$;

-- Grava as regras da escala da filial. p_data: {weekHours [{weekday, closed, open, close}] (os sete
-- dias), floors [{roleId, from, to, people}], overlapMinutes, minSundaysOff, hoursToleranceMinutes}.
CREATE FUNCTION app.save_schedule_setting(p_branch_id uuid, p_data jsonb) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  d jsonb := COALESCE(p_data, '{}'::jsonb);
  target public.branch := app.require_branch_permission('schedule.manage', p_branch_id);
  v_group uuid := app.current_user_group();
  v_week jsonb;
  v_floors jsonb;
  v_overlap integer;
  v_sundays integer;
  v_tolerance integer;
BEGIN
  BEGIN
    IF pg_catalog.jsonb_typeof(d -> 'weekHours') <> 'array'
       OR pg_catalog.jsonb_typeof(COALESCE(NULLIF(d -> 'floors', 'null'::jsonb), '[]'::jsonb)) <> 'array' THEN
      RAISE EXCEPTION 'formato';
    END IF;
    SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
             'weekday', (h ->> 'weekday')::integer, 'closed', COALESCE((h ->> 'closed')::boolean, false),
             'open', CASE WHEN COALESCE((h ->> 'closed')::boolean, false) THEN NULL ELSE h ->> 'open' END,
             'close', CASE WHEN COALESCE((h ->> 'closed')::boolean, false) THEN NULL ELSE h ->> 'close' END) ORDER BY (h ->> 'weekday')::integer)
      INTO v_week FROM pg_catalog.jsonb_array_elements(d -> 'weekHours') h;
    SELECT COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
             'roleId', (f ->> 'roleId')::uuid, 'from', f ->> 'from', 'to', f ->> 'to', 'people', (f ->> 'people')::integer)
             ORDER BY (f ->> 'roleId'), f ->> 'from'), '[]'::jsonb)
      INTO v_floors FROM pg_catalog.jsonb_array_elements(COALESCE(NULLIF(d -> 'floors', 'null'::jsonb), '[]'::jsonb)) f;
    v_overlap := COALESCE((d ->> 'overlapMinutes')::integer, 5);
    v_sundays := COALESCE((d ->> 'minSundaysOff')::integer, 1);
    v_tolerance := COALESCE((d ->> 'hoursToleranceMinutes')::integer, 60);
  EXCEPTION WHEN OTHERS THEN
    RAISE EXCEPTION 'As regras da escala são inválidas.' USING ERRCODE = 'FA312', DETAIL = 'Formato dos campos das regras da escala.';
  END;
  IF v_week IS NULL OR pg_catalog.jsonb_array_length(v_week) <> 7
     OR (SELECT pg_catalog.count(DISTINCT h ->> 'weekday') FROM pg_catalog.jsonb_array_elements(v_week) h
          WHERE (h ->> 'weekday')::integer BETWEEN 0 AND 6) <> 7
     OR EXISTS (SELECT 1 FROM pg_catalog.jsonb_array_elements(v_week) h
                 WHERE NOT (h ->> 'closed')::boolean
                   AND (NOT app.schedule_is_time(h ->> 'open') OR NOT app.schedule_is_time(h ->> 'close') OR (h ->> 'close') <= (h ->> 'open')))
     OR NOT EXISTS (SELECT 1 FROM pg_catalog.jsonb_array_elements(v_week) h WHERE NOT (h ->> 'closed')::boolean)
     OR pg_catalog.jsonb_array_length(v_floors) > 100
     OR EXISTS (SELECT 1 FROM pg_catalog.jsonb_array_elements(v_floors) f
                 WHERE NOT app.schedule_is_time(f ->> 'from') OR NOT app.schedule_is_time(f ->> 'to') OR (f ->> 'to') <= (f ->> 'from')
                    OR (f ->> 'people') IS NULL OR (f ->> 'people')::integer NOT BETWEEN 1 AND 50
                    OR NOT EXISTS (SELECT 1 FROM public.role r
                                    WHERE r.id = (f ->> 'roleId')::uuid AND r.economic_group_id = v_group AND r.deleted_at IS NULL))
     OR v_overlap NOT BETWEEN 0 AND 60 OR v_sundays NOT BETWEEN 0 AND 5 OR v_tolerance NOT BETWEEN 0 AND 600 THEN
    RAISE EXCEPTION 'As regras da escala são inválidas.' USING ERRCODE = 'FA312', DETAIL = 'Horário da loja, piso por perfil, sobre-escala, domingos ou tolerância.';
  END IF;
  INSERT INTO public.schedule_setting (economic_group_id, branch_id, week_hours, floors, overlap_minutes, min_sundays_off, hours_tolerance_minutes)
  VALUES (v_group, target.id, v_week, v_floors, v_overlap, v_sundays, v_tolerance)
  ON CONFLICT (branch_id) WHERE deleted_at IS NULL
  DO UPDATE SET week_hours = EXCLUDED.week_hours, floors = EXCLUDED.floors, overlap_minutes = EXCLUDED.overlap_minutes,
                min_sundays_off = EXCLUDED.min_sundays_off, hours_tolerance_minutes = EXCLUDED.hours_tolerance_minutes;
END;
$$;

-- Cria (p_id nulo) ou altera um turno da filial. p_data: {roleId (só ao criar), name, period,
-- startTime, endTime, breakMinutes, breakStart, isActive}.
CREATE FUNCTION app.save_schedule_shift(p_id uuid, p_branch_id uuid, p_data jsonb) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  d jsonb := COALESCE(p_data, '{}'::jsonb);
  target public.branch := app.require_branch_permission('schedule.manage', p_branch_id);
  v_group uuid := app.current_user_group();
  v_current public.schedule_shift;
  v_row public.schedule_shift;
BEGIN
  IF p_id IS NOT NULL THEN
    SELECT * INTO v_current FROM public.schedule_shift s WHERE s.id = p_id AND s.branch_id = target.id AND s.deleted_at IS NULL FOR UPDATE;
    IF NOT FOUND THEN
      RAISE EXCEPTION 'O recurso solicitado não foi encontrado.' USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('schedule_shift %s.', p_id);
    END IF;
  END IF;
  BEGIN
    IF NOT app.schedule_is_time(d ->> 'startTime') OR NOT app.schedule_is_time(d ->> 'endTime')
       OR (COALESCE(d ->> 'breakStart', '') <> '' AND NOT app.schedule_is_time(d ->> 'breakStart')) THEN
      RAISE EXCEPTION 'formato';
    END IF;
    v_row.role_id := COALESCE(v_current.role_id, (d ->> 'roleId')::uuid);
    v_row.name := pg_catalog.btrim(d ->> 'name');
    v_row.period := d ->> 'period';
    v_row.start_time := (d ->> 'startTime')::time;
    v_row.end_time := (d ->> 'endTime')::time;
    v_row.break_minutes := COALESCE((d ->> 'breakMinutes')::integer, 0);
    v_row.break_start := CASE WHEN v_row.break_minutes > 0 THEN NULLIF(d ->> 'breakStart', '')::time END;
    v_row.is_active := COALESCE((d ->> 'isActive')::boolean, true);
  EXCEPTION WHEN OTHERS THEN
    RAISE EXCEPTION 'Os dados do turno são inválidos.' USING ERRCODE = 'FA313', DETAIL = 'Formato dos campos do turno.';
  END;
  IF v_row.name IS NULL OR pg_catalog.length(v_row.name) NOT BETWEEN 1 AND 40
     OR v_row.period IS NULL OR v_row.period NOT IN ('morning', 'afternoon', 'night')
     OR v_row.end_time <= v_row.start_time
     OR v_row.break_minutes NOT BETWEEN 0 AND 180
     OR (v_row.break_minutes > 0 AND (v_row.break_start IS NULL OR v_row.break_start < v_row.start_time
                                      OR v_row.break_start + pg_catalog.make_interval(mins => v_row.break_minutes) > v_row.end_time
                                      OR v_row.end_time - v_row.start_time <= pg_catalog.make_interval(mins => v_row.break_minutes)))
     OR NOT EXISTS (SELECT 1 FROM public.role r WHERE r.id = v_row.role_id AND r.economic_group_id = v_group AND r.deleted_at IS NULL) THEN
    RAISE EXCEPTION 'Os dados do turno são inválidos.' USING ERRCODE = 'FA313', DETAIL = 'Perfil, nome, período, horário ou intervalo.';
  END IF;
  IF p_id IS NULL THEN
    INSERT INTO public.schedule_shift (economic_group_id, branch_id, role_id, name, period, start_time, end_time, break_minutes, break_start, is_active)
    VALUES (v_group, target.id, v_row.role_id, v_row.name, v_row.period, v_row.start_time, v_row.end_time, v_row.break_minutes, v_row.break_start, v_row.is_active)
    RETURNING * INTO v_row;
  ELSE
    UPDATE public.schedule_shift
       SET name = v_row.name, period = v_row.period, start_time = v_row.start_time, end_time = v_row.end_time,
           break_minutes = v_row.break_minutes, break_start = v_row.break_start, is_active = v_row.is_active
     WHERE id = p_id
    RETURNING * INTO v_row;
  END IF;
  RETURN v_row.id;
END;
$$;

-- Carga semanal e turno preferido de uma pessoa da filial. p_data: {weeklyMinutes, preferredPeriod}
-- (vazio = não informado).
CREATE FUNCTION app.set_schedule_person(p_branch_id uuid, p_user_id uuid, p_data jsonb) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  d jsonb := COALESCE(p_data, '{}'::jsonb);
  target public.branch := app.require_branch_permission('schedule.manage', p_branch_id);
  v_group uuid := app.current_user_group();
  v_minutes integer;
  v_period text;
BEGIN
  IF NOT EXISTS (SELECT 1 FROM public.user_account u
                   JOIN public.user_branch ub ON ub.user_id = u.id AND ub.branch_id = target.id AND ub.deleted_at IS NULL
                  WHERE u.id = p_user_id AND u.economic_group_id = v_group AND u.deleted_at IS NULL) THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.' USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('user_account %s na filial.', p_user_id);
  END IF;
  BEGIN
    v_minutes := NULLIF(d ->> 'weeklyMinutes', '')::integer;
    v_period := NULLIF(d ->> 'preferredPeriod', '');
  EXCEPTION WHEN OTHERS THEN
    RAISE EXCEPTION 'A carga semanal ou o turno preferido é inválido.' USING ERRCODE = 'FA314', DETAIL = 'Formato dos dados da pessoa na escala.';
  END;
  IF v_minutes NOT BETWEEN 60 AND 3600 OR v_period NOT IN ('morning', 'afternoon', 'night') THEN
    RAISE EXCEPTION 'A carga semanal ou o turno preferido é inválido.' USING ERRCODE = 'FA314', DETAIL = 'Carga de 1 a 60 horas; período manhã, tarde ou noite.';
  END IF;
  INSERT INTO public.schedule_person (economic_group_id, user_id, weekly_minutes, preferred_period)
  VALUES (v_group, p_user_id, v_minutes, v_period)
  ON CONFLICT (user_id) WHERE deleted_at IS NULL
  DO UPDATE SET weekly_minutes = EXCLUDED.weekly_minutes, preferred_period = EXCLUDED.preferred_period;
END;
$$;

-- Tudo o que a tela de cadastros da escala mostra de uma filial: regras, perfis (com quantas
-- pessoas cada um tem na filial), turnos e a equipe com a carga e o turno preferido. Sem filial
-- informada, a primeira em que a pessoa monta a escala.
CREATE FUNCTION app.schedule_config(p_branch_id uuid) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  target public.branch;
  v_group uuid := app.current_user_group();
  v_setting public.schedule_setting;
BEGIN
  -- Sem filial informada, abre a primeira (pelo nome) em que a pessoa monta a escala.
  target := app.require_branch_permission('schedule.manage', COALESCE(p_branch_id, (
    SELECT b.id FROM public.branch b
     WHERE b.id = ANY (app.permitted_branch_ids('schedule.manage')) AND b.deleted_at IS NULL ORDER BY b.name, b.id LIMIT 1)));
  SELECT * INTO v_setting FROM public.schedule_setting s WHERE s.branch_id = target.id AND s.deleted_at IS NULL;
  RETURN (
    WITH people AS (
      SELECT u.id, u.name,
             (SELECT COALESCE(pg_catalog.array_agg(r.id ORDER BY pg_catalog.lower(r.name)), '{}') FROM app.user_roles_at(u.id, target.id) r) AS role_ids
        FROM public.user_account u
       WHERE u.economic_group_id = v_group AND u.deleted_at IS NULL AND u.is_active
         AND EXISTS (SELECT 1 FROM public.user_branch ub WHERE ub.user_id = u.id AND ub.branch_id = target.id AND ub.deleted_at IS NULL)
    )
    SELECT pg_catalog.jsonb_build_object(
      'branch', pg_catalog.jsonb_build_object('id', target.id, 'name', target.name),
      'branches', (SELECT COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('id', b.id, 'name', b.name) ORDER BY b.name), '[]'::jsonb)
                     FROM public.branch b WHERE b.id = ANY (app.permitted_branch_ids('schedule.manage')) AND b.deleted_at IS NULL),
      'configured', v_setting.id IS NOT NULL,
      'setting', pg_catalog.jsonb_build_object(
        'week_hours', COALESCE(v_setting.week_hours, app.schedule_default_week()),
        'floors', COALESCE(v_setting.floors, '[]'::jsonb),
        'overlap_minutes', COALESCE(v_setting.overlap_minutes, 5),
        'min_sundays_off', COALESCE(v_setting.min_sundays_off, 1),
        'hours_tolerance_minutes', COALESCE(v_setting.hours_tolerance_minutes, 60)),
      'roles', (SELECT COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                         'id', r.id, 'name', r.name,
                         'people', (SELECT pg_catalog.count(*) FROM people p WHERE r.id = ANY (p.role_ids))) ORDER BY pg_catalog.lower(r.name)), '[]'::jsonb)
                  FROM public.role r WHERE r.economic_group_id = v_group AND r.deleted_at IS NULL),
      'shifts', (SELECT COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                          'id', s.id, 'role_id', s.role_id, 'role_name', r.name, 'name', s.name, 'period', s.period,
                          'start_time', pg_catalog.to_char(s.start_time, 'HH24:MI'), 'end_time', pg_catalog.to_char(s.end_time, 'HH24:MI'),
                          'break_minutes', s.break_minutes, 'break_start', pg_catalog.to_char(s.break_start, 'HH24:MI'), 'is_active', s.is_active)
                          ORDER BY pg_catalog.lower(r.name), s.start_time, s.name, s.id), '[]'::jsonb)
                   FROM public.schedule_shift s JOIN public.role r ON r.id = s.role_id
                  WHERE s.branch_id = target.id AND s.deleted_at IS NULL),
      'people', (SELECT COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                          'user_id', p.id, 'name', p.name, 'role_ids', pg_catalog.to_jsonb(p.role_ids),
                          'weekly_minutes', sp.weekly_minutes, 'preferred_period', sp.preferred_period) ORDER BY pg_catalog.lower(p.name), p.id), '[]'::jsonb)
                   FROM people p LEFT JOIN public.schedule_person sp ON sp.user_id = p.id AND sp.deleted_at IS NULL)
    )
  );
END;
$$;

REVOKE ALL ON ALL FUNCTIONS IN SCHEMA app FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.save_schedule_setting(uuid, jsonb), app.save_schedule_shift(uuid, uuid, jsonb),
  app.set_schedule_person(uuid, uuid, jsonb), app.schedule_config(uuid) TO farmaerp_app;
