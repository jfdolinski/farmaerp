-- Up Migration

-- Tarefas: rotinas da loja que o sistema distribui sozinho e a equipe executa.
--   * A rotina (task_routine) diz o que fazer, para quais perfis e filiais, de quanto em quanto tempo
--     (de minutos a anos), a que horas começa, a tolerância para começar, o prazo para finalizar
--     depois de iniciada, o checklist, o que é obrigatório (itens, observação, foto, vídeo, áudio) e
--     quantos pontos vale.
--   * A rotina da API gera uma tarefa (task) por filial em cada ocorrência, com uma cópia do que a
--     rotina pedia naquele momento. Todos do perfil na filial veem; quem inicia fica responsável.
--   * Atrasada: ninguém começou dentro da tolerância, ou o prazo venceu depois de iniciada. A
--     atrasada ainda pode ser feita; só o gerente cancela, com motivo. Nada é apagado.
--   * Rotina com intervalo menor que uma hora não gera tarefa nova na filial enquanto a anterior não
--     foi iniciada (senão empilharia centenas).
--   * Os anexos ficam em arquivo no servidor; o banco guarda o registro (task_file).
-- Permissões por filial: tasks.configure (cadastrar rotinas) e tasks.review (acompanhar e cancelar).
-- Executar não pede permissão: basta ter um dos perfis da tarefa na filial.

INSERT INTO permission (code, module, name) VALUES
  ('tasks.configure', 'Tarefas', 'Cadastrar as rotinas de tarefas'),
  ('tasks.review', 'Tarefas', 'Acompanhar, avaliar e cancelar tarefas');

INSERT INTO role_permission (role_id, permission_id)
SELECT r.id, p.id
  FROM role r
 CROSS JOIN permission p
 WHERE r.deleted_at IS NULL AND r.system_key IS NULL AND r.name = 'Gerente'
   AND p.code IN ('tasks.configure', 'tasks.review')
   AND NOT EXISTS (
     SELECT 1 FROM role_permission own WHERE own.role_id = r.id AND own.permission_id = p.id AND own.deleted_at IS NULL
   );

-- O Gerente dos grupos novos também.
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
     'purchases.post', 'purchases.suggest', 'purchases.order', 'purchases.request', 'expenses.view', 'expenses.manage', 'expenses.configure', 'tasks.configure', 'tasks.review', 'releases.view', 'attendance.view', 'sales.margin_release', 'sync.view', 'sync.resolve', 'sales.sell', 'sales.view', 'sales.zero_stock_release', 'controlled.view', 'sales.quote', 'sales.return',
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

CREATE TABLE task_routine (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  title text NOT NULL CONSTRAINT task_routine_title_check CHECK (length(btrim(title)) BETWEEN 1 AND 120 AND title = btrim(title)),
  description text CONSTRAINT task_routine_description_check CHECK (length(description) BETWEEN 1 AND 2000),
  -- Perfis que recebem e filiais onde vale (conferidos ao gravar).
  role_ids uuid[] NOT NULL CONSTRAINT task_routine_role_ids_check CHECK (cardinality(role_ids) BETWEEN 1 AND 50),
  branch_ids uuid[] NOT NULL CONSTRAINT task_routine_branch_ids_check CHECK (cardinality(branch_ids) BETWEEN 1 AND 500),
  -- A cada [frequency_interval] minutos, horas, dias, semanas, meses ou anos.
  frequency_unit text NOT NULL CONSTRAINT task_routine_frequency_unit_check CHECK (frequency_unit IN ('minute', 'hour', 'day', 'week', 'month', 'year')),
  frequency_interval integer NOT NULL CONSTRAINT task_routine_frequency_interval_check CHECK (frequency_interval BETWEEN 1 AND 1000),
  -- Horário para começar; em minutos e horas, a janela do dia vai de start_time a end_time.
  start_time time NOT NULL,
  end_time time,
  -- Dias da semana em que vale (0 = domingo); vazio vale todos. Mês e ano seguem o dia de starts_on.
  weekdays smallint[] NOT NULL DEFAULT '{}' CONSTRAINT task_routine_weekdays_check CHECK (weekdays <@ ARRAY[0, 1, 2, 3, 4, 5, 6]::smallint[]),
  starts_on date NOT NULL,
  ends_on date,
  -- Minutos para alguém começar depois do horário, e para finalizar depois de iniciada.
  start_tolerance_minutes integer NOT NULL CONSTRAINT task_routine_start_tolerance_minutes_check CHECK (start_tolerance_minutes BETWEEN 1 AND 525600),
  duration_minutes integer NOT NULL CONSTRAINT task_routine_duration_minutes_check CHECK (duration_minutes BETWEEN 1 AND 525600),
  -- Checklist: [{id, label, kind: check|text|number, required}].
  items jsonb NOT NULL DEFAULT '[]'::jsonb CONSTRAINT task_routine_items_check CHECK (jsonb_typeof(items) = 'array'),
  note_required boolean NOT NULL DEFAULT false,
  photo_required boolean NOT NULL DEFAULT false,
  video_required boolean NOT NULL DEFAULT false,
  audio_required boolean NOT NULL DEFAULT false,
  points integer NOT NULL DEFAULT 0 CONSTRAINT task_routine_points_check CHECK (points BETWEEN 0 AND 100000),
  is_active boolean NOT NULL DEFAULT true,
  -- Próxima ocorrência a gerar (nula quando a vigência acabou).
  next_run_at timestamptz,
  created_by uuid REFERENCES user_account (id),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid,
  CONSTRAINT task_routine_period_check CHECK (ends_on IS NULL OR ends_on >= starts_on),
  CONSTRAINT task_routine_window_check CHECK (end_time IS NULL OR end_time > start_time)
);
CREATE INDEX task_routine_economic_group_id_idx ON task_routine (economic_group_id);
CREATE INDEX task_routine_next_run_at_idx ON task_routine (next_run_at) WHERE deleted_at IS NULL AND is_active AND next_run_at IS NOT NULL;
CALL app.apply_table_standard('public.task_routine');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON task_routine
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns('economic_group_id', 'created_by', 'deleted_at');
-- Vê a rotina quem a cadastra ou acompanha em alguma das filiais dela.
CREATE POLICY task_routine_select ON task_routine FOR SELECT TO farmaerp_app
  USING (economic_group_id = (SELECT app.current_user_group())
         AND (branch_ids && (SELECT app.permitted_branch_ids('tasks.configure'))::uuid[]
              OR branch_ids && (SELECT app.permitted_branch_ids('tasks.review'))::uuid[]));
CREATE VIEW v_task_routine WITH (security_invoker = true) AS SELECT * FROM task_routine WHERE deleted_at IS NULL;

CREATE TABLE task (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  branch_id uuid NOT NULL REFERENCES branch (id),
  routine_id uuid NOT NULL REFERENCES task_routine (id),
  -- Horário para começar e até quando alguém precisa ter começado.
  scheduled_at timestamptz NOT NULL,
  start_limit_at timestamptz NOT NULL,
  -- Cópia do que a rotina pedia quando a tarefa nasceu.
  title text NOT NULL,
  description text,
  role_ids uuid[] NOT NULL,
  items jsonb NOT NULL,
  note_required boolean NOT NULL,
  photo_required boolean NOT NULL,
  video_required boolean NOT NULL,
  audio_required boolean NOT NULL,
  points integer NOT NULL,
  duration_minutes integer NOT NULL,
  status text NOT NULL DEFAULT 'pending' CONSTRAINT task_status_check CHECK (status IN ('pending', 'in_progress', 'done', 'cancelled')),
  started_at timestamptz,
  started_by uuid REFERENCES user_account (id),
  -- Prazo para finalizar, contado do início.
  due_at timestamptz,
  finished_at timestamptz,
  -- Finalizada depois do prazo, ou iniciada depois da tolerância.
  finished_late boolean,
  -- Respostas do checklist: {id do item: true | texto | número}.
  answers jsonb NOT NULL DEFAULT '{}'::jsonb CONSTRAINT task_answers_check CHECK (jsonb_typeof(answers) = 'object'),
  note text CONSTRAINT task_note_check CHECK (length(note) BETWEEN 1 AND 4000),
  cancel_reason text,
  cancelled_at timestamptz,
  cancelled_by uuid REFERENCES user_account (id),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid,
  CONSTRAINT task_progress_check CHECK (
    (status = 'pending' AND started_at IS NULL AND started_by IS NULL AND finished_at IS NULL)
    OR (status = 'in_progress' AND started_at IS NOT NULL AND started_by IS NOT NULL AND due_at IS NOT NULL AND finished_at IS NULL)
    OR (status = 'done' AND started_by IS NOT NULL AND finished_at IS NOT NULL AND finished_late IS NOT NULL)
    OR (status = 'cancelled' AND cancelled_at IS NOT NULL AND cancel_reason IS NOT NULL))
);
CREATE UNIQUE INDEX task_occurrence_key ON task (routine_id, branch_id, scheduled_at) WHERE deleted_at IS NULL;
CREATE INDEX task_branch_open_idx ON task (branch_id, scheduled_at) WHERE deleted_at IS NULL AND status IN ('pending', 'in_progress');
CREATE INDEX task_branch_scheduled_idx ON task (branch_id, scheduled_at DESC);
CREATE INDEX task_started_by_idx ON task (started_by, finished_at DESC);
CREATE INDEX task_economic_group_id_idx ON task (economic_group_id);
CALL app.apply_table_standard('public.task');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON task
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns(
    'economic_group_id', 'branch_id', 'routine_id', 'scheduled_at', 'start_limit_at', 'title', 'description', 'role_ids', 'items',
    'note_required', 'photo_required', 'video_required', 'audio_required', 'points', 'duration_minutes', 'deleted_at');

-- A pessoa tem um dos perfis dados na filial (o perfil sem filial vale em todas as permitidas).
CREATE FUNCTION app.has_any_role(p_role_ids uuid[], p_branch_id uuid) RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT EXISTS (
    SELECT 1
      FROM public.user_account u
      JOIN public.user_role ur ON ur.user_id = u.id AND ur.deleted_at IS NULL
      JOIN public.role r ON r.id = ur.role_id AND r.deleted_at IS NULL
     WHERE u.id = app.current_user_id() AND u.deleted_at IS NULL AND u.is_active
       AND ur.role_id = ANY (p_role_ids)
       AND (ur.branch_id IS NULL OR ur.branch_id = p_branch_id))
  AND p_branch_id = ANY (app.allowed_branch_ids())
$$;

-- Vê a tarefa quem tem um dos perfis dela na filial, quem a iniciou e quem acompanha a filial.
CREATE POLICY task_select ON task FOR SELECT TO farmaerp_app
  USING (economic_group_id = (SELECT app.current_user_group())
         AND (started_by = (SELECT app.current_user_id())
              OR branch_id = ANY ((SELECT app.permitted_branch_ids('tasks.review'))::uuid[])
              OR app.has_any_role(role_ids, branch_id)));
CREATE VIEW v_task WITH (security_invoker = true) AS SELECT * FROM task WHERE deleted_at IS NULL;

CREATE TABLE task_file (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  branch_id uuid NOT NULL REFERENCES branch (id),
  task_id uuid NOT NULL REFERENCES task (id),
  kind text NOT NULL CONSTRAINT task_file_kind_check CHECK (kind IN ('photo', 'video', 'audio')),
  content_type text NOT NULL CONSTRAINT task_file_content_type_check CHECK (content_type ~ '^(image/(jpeg|png|webp)|video/(mp4|webm|quicktime)|audio/(mpeg|mp4|aac|ogg|webm|wav|x-m4a))$'),
  size bigint NOT NULL CONSTRAINT task_file_size_check CHECK (size BETWEEN 1 AND 104857600),
  sha256 text NOT NULL CONSTRAINT task_file_sha256_check CHECK (sha256 ~ '^[0-9a-f]{64}$'),
  created_by uuid NOT NULL REFERENCES user_account (id),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid,
  -- Foto até 10 MB, áudio até 20 MB, vídeo até 100 MB; o tipo do conteúdo bate com o do anexo.
  CONSTRAINT task_file_limit_check CHECK (
    (kind = 'photo' AND content_type LIKE 'image/%' AND size <= 10485760)
    OR (kind = 'audio' AND content_type LIKE 'audio/%' AND size <= 20971520)
    OR (kind = 'video' AND content_type LIKE 'video/%'))
);
CREATE INDEX task_file_task_id_idx ON task_file (task_id);
CREATE INDEX task_file_branch_id_idx ON task_file (branch_id);
CREATE INDEX task_file_economic_group_id_idx ON task_file (economic_group_id);
CALL app.apply_table_standard('public.task_file');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON task_file
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns(
    'economic_group_id', 'branch_id', 'task_id', 'kind', 'content_type', 'size', 'sha256', 'created_by');
CREATE POLICY task_file_select ON task_file FOR SELECT TO farmaerp_app
  USING (economic_group_id = (SELECT app.current_user_group())
         AND EXISTS (SELECT 1 FROM task t WHERE t.id = task_file.task_id));
CREATE VIEW v_task_file WITH (security_invoker = true) AS SELECT * FROM task_file WHERE deleted_at IS NULL;

-- A próxima ocorrência da rotina depois de um instante (hora de Brasília); nula quando a vigência acabou.
CREATE FUNCTION app.task_next_run(r public.task_routine, p_after timestamptz) RETURNS timestamptz
LANGUAGE plpgsql STABLE
SET search_path = ''
AS $$
DECLARE
  v_local timestamp := p_after AT TIME ZONE 'America/Sao_Paulo';
  v_day date := GREATEST(v_local::date, r.starts_on);
  v_dow integer;
  v_months integer;
  v_match boolean;
  v_step integer;
  v_first timestamp;
  v_candidate timestamp;
  v_start_dow integer := EXTRACT(dow FROM r.starts_on)::integer;
BEGIN
  FOR i IN 0..4100 LOOP
    IF r.ends_on IS NOT NULL AND v_day > r.ends_on THEN
      RETURN NULL;
    END IF;
    v_dow := EXTRACT(dow FROM v_day)::integer;
    v_months := (EXTRACT(year FROM v_day)::integer - EXTRACT(year FROM r.starts_on)::integer) * 12
                + EXTRACT(month FROM v_day)::integer - EXTRACT(month FROM r.starts_on)::integer;
    v_match := CASE r.frequency_unit
      WHEN 'day' THEN (v_day - r.starts_on) % r.frequency_interval = 0 AND (r.weekdays = '{}' OR v_dow = ANY (r.weekdays))
      WHEN 'week' THEN ((v_day - (r.starts_on - v_start_dow)) / 7) % r.frequency_interval = 0
                       AND CASE WHEN r.weekdays = '{}' THEN v_dow = v_start_dow ELSE v_dow = ANY (r.weekdays) END
      WHEN 'month' THEN v_months % r.frequency_interval = 0
                        AND EXTRACT(day FROM v_day)::integer = LEAST(EXTRACT(day FROM r.starts_on)::integer,
                              EXTRACT(day FROM (pg_catalog.date_trunc('month', v_day) + interval '1 month - 1 day'))::integer)
      WHEN 'year' THEN v_months % (12 * r.frequency_interval) = 0
                       AND EXTRACT(day FROM v_day)::integer = LEAST(EXTRACT(day FROM r.starts_on)::integer,
                             EXTRACT(day FROM (pg_catalog.date_trunc('month', v_day) + interval '1 month - 1 day'))::integer)
      ELSE r.weekdays = '{}' OR v_dow = ANY (r.weekdays)
    END;
    IF v_match THEN
      v_first := v_day + r.start_time;
      IF r.frequency_unit IN ('minute', 'hour') THEN
        -- Várias no dia, do horário de começar até o fim da janela.
        v_step := r.frequency_interval * CASE r.frequency_unit WHEN 'hour' THEN 60 ELSE 1 END;
        v_candidate := CASE WHEN v_local < v_first THEN v_first
          ELSE v_first + pg_catalog.make_interval(mins => (pg_catalog.floor(EXTRACT(epoch FROM v_local - v_first) / 60 / v_step)::integer + 1) * v_step) END;
        IF v_candidate <= v_day + COALESCE(r.end_time, TIME '23:59:59') THEN
          RETURN v_candidate AT TIME ZONE 'America/Sao_Paulo';
        END IF;
      ELSIF v_first > v_local THEN
        RETURN v_first AT TIME ZONE 'America/Sao_Paulo';
      END IF;
    END IF;
    v_day := v_day + 1;
  END LOOP;
  RETURN NULL;
END;
$$;

-- Cria ou altera a rotina. p_data: {title, description, roles[], branches[], frequencyUnit,
-- frequencyInterval, startTime, endTime, weekdays[], startsOn, endsOn, startTolerance, duration,
-- items[{id, label, kind, required}], noteRequired, photoRequired, videoRequired, audioRequired,
-- points, isActive}. Pede tasks.configure em todas as filiais da rotina (as de antes e as novas).
CREATE FUNCTION app.save_task_routine(p_id uuid, p_data jsonb) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  d jsonb := COALESCE(p_data, '{}'::jsonb);
  v_group uuid := app.current_user_group();
  v_current public.task_routine;
  v_row public.task_routine;
  v_roles uuid[];
  v_branches uuid[];
  v_items jsonb;
  v_denied uuid;
BEGIN
  IF p_id IS NOT NULL THEN
    SELECT * INTO v_current FROM public.task_routine t WHERE t.id = p_id AND t.economic_group_id = v_group AND t.deleted_at IS NULL FOR UPDATE;
    IF NOT FOUND THEN
      RAISE EXCEPTION 'O recurso solicitado não foi encontrado.' USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('task_routine %s.', p_id);
    END IF;
  END IF;
  BEGIN
    IF pg_catalog.jsonb_typeof(d -> 'roles') <> 'array' OR pg_catalog.jsonb_typeof(d -> 'branches') <> 'array'
       OR pg_catalog.jsonb_typeof(COALESCE(NULLIF(d -> 'items', 'null'::jsonb), '[]'::jsonb)) <> 'array'
       OR pg_catalog.jsonb_typeof(COALESCE(NULLIF(d -> 'weekdays', 'null'::jsonb), '[]'::jsonb)) <> 'array'
       OR COALESCE(d ->> 'startTime', '') !~ '^([01]\d|2[0-3]):[0-5]\d$'
       OR (COALESCE(d ->> 'endTime', '') <> '' AND (d ->> 'endTime') !~ '^([01]\d|2[0-3]):[0-5]\d$')
       OR COALESCE(d ->> 'startsOn', '') !~ '^\d{4}-\d{2}-\d{2}$'
       OR (COALESCE(d ->> 'endsOn', '') <> '' AND (d ->> 'endsOn') !~ '^\d{4}-\d{2}-\d{2}$') THEN
      RAISE EXCEPTION 'formato';
    END IF;
    SELECT pg_catalog.array_agg(DISTINCT x::uuid) INTO v_roles FROM pg_catalog.jsonb_array_elements_text(d -> 'roles') x;
    SELECT pg_catalog.array_agg(DISTINCT x::uuid) INTO v_branches FROM pg_catalog.jsonb_array_elements_text(d -> 'branches') x;
    v_row.title := pg_catalog.btrim(d ->> 'title');
    v_row.description := NULLIF(pg_catalog.btrim(COALESCE(d ->> 'description', '')), '');
    v_row.frequency_unit := d ->> 'frequencyUnit';
    v_row.frequency_interval := (d ->> 'frequencyInterval')::integer;
    v_row.start_time := (d ->> 'startTime')::time;
    v_row.end_time := NULLIF(d ->> 'endTime', '')::time;
    v_row.weekdays := COALESCE((SELECT pg_catalog.array_agg(DISTINCT x::smallint ORDER BY x::smallint)
                                  FROM pg_catalog.jsonb_array_elements_text(COALESCE(NULLIF(d -> 'weekdays', 'null'::jsonb), '[]'::jsonb)) x), '{}');
    v_row.starts_on := (d ->> 'startsOn')::date;
    v_row.ends_on := NULLIF(d ->> 'endsOn', '')::date;
    v_row.start_tolerance_minutes := (d ->> 'startTolerance')::integer;
    v_row.duration_minutes := (d ->> 'duration')::integer;
    v_row.note_required := COALESCE((d ->> 'noteRequired')::boolean, false);
    v_row.photo_required := COALESCE((d ->> 'photoRequired')::boolean, false);
    v_row.video_required := COALESCE((d ->> 'videoRequired')::boolean, false);
    v_row.audio_required := COALESCE((d ->> 'audioRequired')::boolean, false);
    v_row.points := COALESCE((d ->> 'points')::integer, 0);
    v_row.is_active := COALESCE((d ->> 'isActive')::boolean, true);
    -- Checklist: o item sem identificador ganha um; o que já tinha continua com o seu.
    SELECT COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
             'id', COALESCE((i.value ->> 'id')::uuid, pg_catalog.uuidv7()), 'label', pg_catalog.btrim(i.value ->> 'label'),
             'kind', i.value ->> 'kind', 'required', COALESCE((i.value ->> 'required')::boolean, false)) ORDER BY i.ordinality), '[]'::jsonb)
      INTO v_items
      FROM pg_catalog.jsonb_array_elements(COALESCE(NULLIF(d -> 'items', 'null'::jsonb), '[]'::jsonb)) WITH ORDINALITY AS i(value, ordinality);
  EXCEPTION WHEN OTHERS THEN
    RAISE EXCEPTION 'Os dados da rotina de tarefas são inválidos.' USING ERRCODE = 'FA277', DETAIL = 'Formato dos campos da rotina.';
  END;
  -- Permissão em todas as filiais: as que a rotina já tinha e as que passa a ter.
  SELECT b INTO v_denied FROM pg_catalog.unnest(COALESCE(v_branches, '{}') || COALESCE(v_current.branch_ids, '{}')) b
   WHERE app.branch_group(b) IS DISTINCT FROM v_group OR NOT app.has_permission('tasks.configure', b) LIMIT 1;
  IF v_group IS NULL OR v_denied IS NOT NULL OR v_branches IS NULL THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.'
      USING ERRCODE = 'FA002', DETAIL = pg_catalog.format('tasks.configure na filial %s.', v_denied);
  END IF;
  IF v_row.title IS NULL OR pg_catalog.length(v_row.title) NOT BETWEEN 1 AND 120 OR pg_catalog.length(v_row.description) > 2000
     OR v_roles IS NULL OR pg_catalog.cardinality(v_roles) > 50 OR pg_catalog.cardinality(v_branches) > 500
     OR EXISTS (SELECT 1 FROM pg_catalog.unnest(v_roles) x
                 WHERE NOT EXISTS (SELECT 1 FROM public.role r WHERE r.id = x AND r.economic_group_id = v_group AND r.deleted_at IS NULL))
     OR EXISTS (SELECT 1 FROM pg_catalog.unnest(v_branches) x
                 WHERE NOT EXISTS (SELECT 1 FROM public.branch b WHERE b.id = x AND b.deleted_at IS NULL))
     OR v_row.frequency_unit IS NULL OR v_row.frequency_unit NOT IN ('minute', 'hour', 'day', 'week', 'month', 'year')
     OR v_row.frequency_interval IS NULL OR v_row.frequency_interval NOT BETWEEN 1 AND 1000
     OR NOT (v_row.weekdays <@ ARRAY[0, 1, 2, 3, 4, 5, 6]::smallint[])
     OR v_row.starts_on NOT BETWEEN DATE '2000-01-01' AND DATE '2100-01-01' OR v_row.ends_on < v_row.starts_on OR v_row.ends_on > DATE '2100-01-01'
     OR v_row.end_time <= v_row.start_time
     OR v_row.start_tolerance_minutes IS NULL OR v_row.start_tolerance_minutes NOT BETWEEN 1 AND 525600
     OR v_row.duration_minutes IS NULL OR v_row.duration_minutes NOT BETWEEN 1 AND 525600
     OR v_row.points NOT BETWEEN 0 AND 100000
     OR pg_catalog.jsonb_array_length(v_items) > 50
     OR EXISTS (SELECT 1 FROM pg_catalog.jsonb_array_elements(v_items) i
                 WHERE pg_catalog.length(COALESCE(i ->> 'label', '')) NOT BETWEEN 1 AND 200 OR COALESCE(i ->> 'kind', '') NOT IN ('check', 'text', 'number'))
     OR (SELECT pg_catalog.count(DISTINCT i ->> 'id') FROM pg_catalog.jsonb_array_elements(v_items) i) <> pg_catalog.jsonb_array_length(v_items) THEN
    RAISE EXCEPTION 'Os dados da rotina de tarefas são inválidos.' USING ERRCODE = 'FA277', DETAIL = 'Título, perfis, filiais, frequência, horários, prazos, pontos ou checklist.';
  END IF;

  IF p_id IS NULL THEN
    INSERT INTO public.task_routine (economic_group_id, title, description, role_ids, branch_ids, frequency_unit, frequency_interval, start_time,
                                     end_time, weekdays, starts_on, ends_on, start_tolerance_minutes, duration_minutes, items, note_required,
                                     photo_required, video_required, audio_required, points, is_active, created_by)
    VALUES (v_group, v_row.title, v_row.description, v_roles, v_branches, v_row.frequency_unit, v_row.frequency_interval, v_row.start_time,
            v_row.end_time, v_row.weekdays, v_row.starts_on, v_row.ends_on, v_row.start_tolerance_minutes, v_row.duration_minutes, v_items,
            v_row.note_required, v_row.photo_required, v_row.video_required, v_row.audio_required, v_row.points, v_row.is_active, app.current_user_id())
    RETURNING * INTO v_row;
  ELSE
    UPDATE public.task_routine
       SET title = v_row.title, description = v_row.description, role_ids = v_roles, branch_ids = v_branches,
           frequency_unit = v_row.frequency_unit, frequency_interval = v_row.frequency_interval, start_time = v_row.start_time,
           end_time = v_row.end_time, weekdays = v_row.weekdays, starts_on = v_row.starts_on, ends_on = v_row.ends_on,
           start_tolerance_minutes = v_row.start_tolerance_minutes, duration_minutes = v_row.duration_minutes, items = v_items,
           note_required = v_row.note_required, photo_required = v_row.photo_required, video_required = v_row.video_required,
           audio_required = v_row.audio_required, points = v_row.points, is_active = v_row.is_active
     WHERE id = p_id
    RETURNING * INTO v_row;
  END IF;
  -- A próxima ocorrência sempre a partir de agora: nada é gerado para trás.
  UPDATE public.task_routine SET next_run_at = app.task_next_run(v_row, pg_catalog.now()) WHERE id = v_row.id;
  RETURN v_row.id;
END;
$$;

-- As rotinas das filiais em que a pessoa cadastra, com os perfis e as filiais para o formulário.
CREATE FUNCTION app.task_routines() RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_group uuid := app.current_user_group();
  v_branches uuid[] := app.permitted_branch_ids('tasks.configure');
BEGIN
  IF v_group IS NULL OR pg_catalog.cardinality(v_branches) = 0 THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.' USING ERRCODE = 'FA002', DETAIL = 'Rotinas sem tasks.configure.';
  END IF;
  RETURN pg_catalog.jsonb_build_object(
    'roles', COALESCE((SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('id', r.id, 'name', r.name) ORDER BY pg_catalog.lower(r.name))
                         FROM public.role r WHERE r.economic_group_id = v_group AND r.deleted_at IS NULL), '[]'::jsonb),
    'branches', COALESCE((SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('id', b.id, 'name', b.name) ORDER BY b.name)
                            FROM public.branch b WHERE b.id = ANY (v_branches) AND b.deleted_at IS NULL), '[]'::jsonb),
    'routines', COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
               'id', t.id, 'title', t.title, 'description', t.description, 'role_ids', t.role_ids, 'branch_ids', t.branch_ids,
               'role_names', (SELECT COALESCE(pg_catalog.jsonb_agg(r.name ORDER BY pg_catalog.lower(r.name)), '[]'::jsonb) FROM public.role r WHERE r.id = ANY (t.role_ids)),
               'branch_names', (SELECT COALESCE(pg_catalog.jsonb_agg(b.name ORDER BY b.name), '[]'::jsonb) FROM public.branch b WHERE b.id = ANY (t.branch_ids)),
               'frequency_unit', t.frequency_unit, 'frequency_interval', t.frequency_interval,
               'start_time', pg_catalog.to_char(t.start_time, 'HH24:MI'), 'end_time', pg_catalog.to_char(t.end_time, 'HH24:MI'),
               'weekdays', t.weekdays, 'starts_on', t.starts_on, 'ends_on', t.ends_on,
               'start_tolerance_minutes', t.start_tolerance_minutes, 'duration_minutes', t.duration_minutes, 'items', t.items,
               'note_required', t.note_required, 'photo_required', t.photo_required, 'video_required', t.video_required,
               'audio_required', t.audio_required, 'points', t.points, 'is_active', t.is_active, 'next_run_at', t.next_run_at,
               -- Só altera quem cadastra em todas as filiais da rotina.
               'can_edit', t.branch_ids <@ v_branches)
               ORDER BY t.is_active DESC, pg_catalog.lower(t.title), t.id)
        FROM public.task_routine t
       WHERE t.economic_group_id = v_group AND t.deleted_at IS NULL AND t.branch_ids && v_branches), '[]'::jsonb));
END;
$$;

CREATE FUNCTION app.require_task_worker() RETURNS void
LANGUAGE plpgsql STABLE
SET search_path = ''
AS $$
BEGIN
  IF app.current_user_id() IS NOT NULL OR COALESCE(pg_catalog.current_setting('app.worker', true), '') <> 'tasks' THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.'
      USING ERRCODE = 'FA002', DETAIL = 'Geração de tarefas fora da rotina.';
  END IF;
END;
$$;

-- A rotina da API gera as tarefas das ocorrências que chegaram: uma por filial. Não gera para trás:
-- depois de uma parada, nasce só a ocorrência guardada e a próxima é calculada a partir de agora.
CREATE FUNCTION app.generate_tasks() RETURNS integer
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  r public.task_routine;
  v_count integer := 0;
  v_rows integer;
BEGIN
  PERFORM app.require_task_worker();
  FOR r IN
    SELECT * FROM public.task_routine t
     WHERE t.deleted_at IS NULL AND t.is_active AND t.next_run_at IS NOT NULL AND t.next_run_at <= pg_catalog.now()
     ORDER BY t.next_run_at LIMIT 500
     FOR UPDATE SKIP LOCKED
  LOOP
    INSERT INTO public.task (economic_group_id, branch_id, routine_id, scheduled_at, start_limit_at, title, description, role_ids, items,
                             note_required, photo_required, video_required, audio_required, points, duration_minutes)
    SELECT r.economic_group_id, b.id, r.id, r.next_run_at, r.next_run_at + pg_catalog.make_interval(mins => r.start_tolerance_minutes),
           r.title, r.description, r.role_ids, r.items, r.note_required, r.photo_required, r.video_required, r.audio_required, r.points, r.duration_minutes
      FROM public.branch b
     WHERE b.id = ANY (r.branch_ids) AND b.deleted_at IS NULL
       -- De minuto em minuto não empilha: enquanto a anterior não foi iniciada, não nasce outra.
       AND NOT (r.frequency_unit = 'minute' AND r.frequency_interval < 60
                AND EXISTS (SELECT 1 FROM public.task p
                             WHERE p.routine_id = r.id AND p.branch_id = b.id AND p.status = 'pending' AND p.deleted_at IS NULL))
    ON CONFLICT DO NOTHING;
    GET DIAGNOSTICS v_rows = ROW_COUNT;
    v_count := v_count + v_rows;
    UPDATE public.task_routine SET next_run_at = app.task_next_run(r, pg_catalog.now()) WHERE id = r.id;
  END LOOP;
  RETURN v_count;
END;
$$;

-- Situação para a tela: a pendente fora da tolerância e a iniciada fora do prazo estão atrasadas.
CREATE FUNCTION app.task_situation(t public.task) RETURNS text
LANGUAGE sql STABLE
SET search_path = ''
AS $$
  SELECT CASE WHEN t.status = 'pending' AND pg_catalog.now() > t.start_limit_at THEN 'late'
              WHEN t.status = 'in_progress' AND pg_catalog.now() > t.due_at THEN 'late'
              ELSE t.status END;
$$;

-- Percentual de preenchimento: itens do checklist, mais a observação e cada tipo de anexo quando
-- obrigatórios. Sem nada a preencher, vale 100 quando finalizada.
CREATE FUNCTION app.task_percent(t public.task) RETURNS integer
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  WITH part AS (
    SELECT (t.answers -> (i ->> 'id')) IS NOT NULL AS filled FROM pg_catalog.jsonb_array_elements(t.items) i
    UNION ALL SELECT t.note IS NOT NULL WHERE t.note_required
    UNION ALL SELECT EXISTS (SELECT 1 FROM public.task_file f WHERE f.task_id = t.id AND f.deleted_at IS NULL AND f.kind = k.kind)
                FROM (VALUES ('photo', t.photo_required), ('video', t.video_required), ('audio', t.audio_required)) AS k(kind, required)
               WHERE k.required
  )
  SELECT CASE WHEN pg_catalog.count(*) = 0 THEN CASE WHEN t.status = 'done' THEN 100 ELSE 0 END
              ELSE (pg_catalog.count(*) FILTER (WHERE filled) * 100 / pg_catalog.count(*))::integer END
    FROM part;
$$;

-- A tarefa como a tela mostra (uso interno das consultas, que já conferiram quem pode ver).
CREATE FUNCTION app.task_json(t public.task) RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT pg_catalog.jsonb_build_object(
    'id', t.id, 'branch_id', t.branch_id, 'branch_name', (SELECT b.name FROM public.branch b WHERE b.id = t.branch_id),
    'routine_id', t.routine_id, 'title', t.title, 'description', t.description, 'scheduled_at', t.scheduled_at,
    'start_limit_at', t.start_limit_at, 'items', t.items, 'note_required', t.note_required, 'photo_required', t.photo_required,
    'video_required', t.video_required, 'audio_required', t.audio_required, 'points', t.points, 'duration_minutes', t.duration_minutes,
    'status', t.status, 'situation', app.task_situation(t), 'percent', app.task_percent(t),
    'started_at', t.started_at, 'started_by', t.started_by, 'started_by_name', (SELECT u.name FROM public.user_account u WHERE u.id = t.started_by),
    'due_at', t.due_at, 'finished_at', t.finished_at, 'finished_late', t.finished_late, 'answers', t.answers, 'note', t.note,
    'cancel_reason', t.cancel_reason, 'cancelled_at', t.cancelled_at,
    'cancelled_by_name', (SELECT u.name FROM public.user_account u WHERE u.id = t.cancelled_by),
    'role_names', (SELECT COALESCE(pg_catalog.jsonb_agg(r.name ORDER BY pg_catalog.lower(r.name)), '[]'::jsonb) FROM public.role r WHERE r.id = ANY (t.role_ids)),
    'mine', t.started_by IS NOT DISTINCT FROM app.current_user_id(),
    'can_review', app.has_permission('tasks.review', t.branch_id),
    'files', COALESCE((SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                         'id', f.id, 'kind', f.kind, 'content_type', f.content_type, 'size', f.size, 'created_at', f.created_at) ORDER BY f.created_at, f.id)
                         FROM public.task_file f WHERE f.task_id = t.id AND f.deleted_at IS NULL), '[]'::jsonb));
$$;

-- Minhas tarefas: as pendentes dos meus perfis nas minhas filiais, as que eu iniciei e as que
-- finalizei nos últimos 7 dias.
CREATE FUNCTION app.my_tasks() RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_group uuid := app.current_user_group();
  v_user uuid := app.current_user_id();
BEGIN
  IF v_group IS NULL OR v_user IS NULL THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.' USING ERRCODE = 'FA002', DETAIL = 'Minhas tarefas sem usuário.';
  END IF;
  RETURN pg_catalog.jsonb_build_object(
    'now', pg_catalog.now(),
    'open', COALESCE((
      SELECT pg_catalog.jsonb_agg(app.task_json(t) ORDER BY (t.status = 'in_progress') DESC, t.scheduled_at, t.id)
        FROM (SELECT * FROM public.task t
               WHERE t.economic_group_id = v_group AND t.deleted_at IS NULL
                 AND ((t.status = 'pending' AND t.branch_id = ANY (app.allowed_branch_ids()) AND app.has_any_role(t.role_ids, t.branch_id))
                      OR (t.status = 'in_progress' AND t.started_by = v_user))
               ORDER BY (t.status = 'in_progress') DESC, t.scheduled_at LIMIT 200) t), '[]'::jsonb),
    'done', COALESCE((
      SELECT pg_catalog.jsonb_agg(app.task_json(t) ORDER BY t.finished_at DESC, t.id)
        FROM (SELECT * FROM public.task t
               WHERE t.economic_group_id = v_group AND t.deleted_at IS NULL AND t.status = 'done' AND t.started_by = v_user
                 AND t.finished_at > pg_catalog.now() - interval '7 days'
               ORDER BY t.finished_at DESC LIMIT 50) t), '[]'::jsonb));
END;
$$;

-- A tarefa em andamento da própria pessoa, travada (uso interno).
CREATE FUNCTION app.my_running_task(p_task_id uuid) RETURNS public.task
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_task public.task;
BEGIN
  SELECT * INTO v_task FROM public.task t
   WHERE t.id = p_task_id AND t.economic_group_id = app.current_user_group() AND t.deleted_at IS NULL FOR UPDATE;
  IF NOT FOUND OR NOT (v_task.started_by IS NOT DISTINCT FROM app.current_user_id() OR app.has_any_role(v_task.role_ids, v_task.branch_id)
                       OR app.has_permission('tasks.review', v_task.branch_id)) THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.' USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('task %s.', p_task_id);
  END IF;
  IF v_task.status <> 'in_progress' OR v_task.started_by IS DISTINCT FROM app.current_user_id() THEN
    RAISE EXCEPTION 'Esta tarefa não pode mais ser alterada.' USING ERRCODE = 'FA278', DETAIL = pg_catalog.format('task %s em %s.', p_task_id, v_task.status);
  END IF;
  RETURN v_task;
END;
$$;

-- Inicia a tarefa: quem inicia fica responsável e o prazo começa a contar.
CREATE FUNCTION app.start_task(p_task_id uuid) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_task public.task;
BEGIN
  SELECT * INTO v_task FROM public.task t
   WHERE t.id = p_task_id AND t.economic_group_id = app.current_user_group() AND t.deleted_at IS NULL FOR UPDATE;
  IF NOT FOUND OR NOT (app.has_any_role(v_task.role_ids, v_task.branch_id) OR app.has_permission('tasks.review', v_task.branch_id)) THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.' USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('task %s.', p_task_id);
  END IF;
  IF NOT app.has_any_role(v_task.role_ids, v_task.branch_id) THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.'
      USING ERRCODE = 'FA002', DETAIL = pg_catalog.format('task %s: sem perfil na filial %s.', p_task_id, v_task.branch_id);
  END IF;
  IF v_task.status = 'in_progress' AND v_task.started_by IS DISTINCT FROM app.current_user_id() THEN
    RAISE EXCEPTION 'Esta tarefa já foi iniciada por outra pessoa.' USING ERRCODE = 'FA283', DETAIL = pg_catalog.format('task %s.', p_task_id);
  END IF;
  IF v_task.status <> 'pending' THEN
    RAISE EXCEPTION 'Esta tarefa não pode mais ser alterada.' USING ERRCODE = 'FA278', DETAIL = pg_catalog.format('task %s em %s.', p_task_id, v_task.status);
  END IF;
  UPDATE public.task
     SET status = 'in_progress', started_at = pg_catalog.now(), started_by = app.current_user_id(),
         due_at = pg_catalog.now() + pg_catalog.make_interval(mins => v_task.duration_minutes)
   WHERE id = v_task.id
  RETURNING * INTO v_task;
  RETURN app.task_json(v_task);
END;
$$;

-- Guarda o que foi preenchido até agora. p_data: {answers: {id do item: valor}, note}.
-- Marcar vale true; texto, até 1000 letras; número, número. Vazio ou falso tira a resposta.
CREATE FUNCTION app.save_task(p_task_id uuid, p_data jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_task public.task := app.my_running_task(p_task_id);
  d jsonb := COALESCE(p_data, '{}'::jsonb);
  v_given jsonb := COALESCE(NULLIF(d -> 'answers', 'null'::jsonb), '{}'::jsonb);
  v_answers jsonb;
  v_note text := NULLIF(pg_catalog.btrim(COALESCE(d ->> 'note', '')), '');
BEGIN
  IF pg_catalog.jsonb_typeof(v_given) <> 'object' OR pg_catalog.length(v_note) > 4000
     OR EXISTS (SELECT 1 FROM pg_catalog.jsonb_each(v_given) a
                 WHERE NOT EXISTS (SELECT 1 FROM pg_catalog.jsonb_array_elements(v_task.items) i WHERE i ->> 'id' = a.key))
     OR EXISTS (SELECT 1 FROM pg_catalog.jsonb_array_elements(v_task.items) i
                 JOIN pg_catalog.jsonb_each(v_given) a ON a.key = i ->> 'id'
                WHERE pg_catalog.jsonb_typeof(a.value) <> 'null'
                  AND CASE i ->> 'kind' WHEN 'check' THEN pg_catalog.jsonb_typeof(a.value) <> 'boolean'
                                        WHEN 'number' THEN pg_catalog.jsonb_typeof(a.value) <> 'number'
                                        ELSE pg_catalog.jsonb_typeof(a.value) <> 'string' OR pg_catalog.length(a.value #>> '{}') > 1000 END) THEN
    RAISE EXCEPTION 'Os dados da tarefa são inválidos.' USING ERRCODE = 'FA281', DETAIL = 'Respostas do checklist ou observação.';
  END IF;
  SELECT COALESCE(pg_catalog.jsonb_object_agg(a.key, a.value), '{}'::jsonb) INTO v_answers
    FROM pg_catalog.jsonb_each(v_given) a
   WHERE pg_catalog.jsonb_typeof(a.value) <> 'null' AND a.value <> 'false'::jsonb
     AND NOT (pg_catalog.jsonb_typeof(a.value) = 'string' AND pg_catalog.btrim(a.value #>> '{}') = '');
  UPDATE public.task SET answers = v_answers, note = v_note WHERE id = v_task.id RETURNING * INTO v_task;
  RETURN app.task_json(v_task);
END;
$$;

-- Finaliza: guarda o que veio e confere os obrigatórios. Atrasada se passou do prazo ou se começou
-- depois da tolerância.
CREATE FUNCTION app.finish_task(p_task_id uuid, p_data jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_task public.task;
BEGIN
  PERFORM app.save_task(p_task_id, p_data);
  SELECT * INTO v_task FROM public.task t WHERE t.id = p_task_id;
  IF EXISTS (SELECT 1 FROM pg_catalog.jsonb_array_elements(v_task.items) i
              WHERE (i ->> 'required')::boolean AND (v_task.answers -> (i ->> 'id')) IS NULL)
     OR (v_task.note_required AND v_task.note IS NULL)
     OR EXISTS (SELECT 1 FROM (VALUES ('photo', v_task.photo_required), ('video', v_task.video_required), ('audio', v_task.audio_required)) AS k(kind, required)
                 WHERE k.required AND NOT EXISTS (SELECT 1 FROM public.task_file f WHERE f.task_id = v_task.id AND f.deleted_at IS NULL AND f.kind = k.kind)) THEN
    RAISE EXCEPTION 'Preencha os campos obrigatórios antes de finalizar a tarefa.' USING ERRCODE = 'FA279', DETAIL = pg_catalog.format('task %s.', p_task_id);
  END IF;
  UPDATE public.task
     SET status = 'done', finished_at = pg_catalog.now(),
         finished_late = pg_catalog.now() > due_at OR started_at > start_limit_at
   WHERE id = v_task.id
  RETURNING * INTO v_task;
  RETURN app.task_json(v_task);
END;
$$;

-- O gerente cancela a tarefa pendente ou em andamento, com motivo.
CREATE FUNCTION app.cancel_task(p_task_id uuid, p_reason text) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_task public.task;
  v_reason text := app.require_reason(p_reason);
BEGIN
  SELECT * INTO v_task FROM public.task t
   WHERE t.id = p_task_id AND t.economic_group_id = app.current_user_group() AND t.deleted_at IS NULL FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.' USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('task %s.', p_task_id);
  END IF;
  IF NOT app.has_permission('tasks.review', v_task.branch_id) THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.'
      USING ERRCODE = 'FA002', DETAIL = pg_catalog.format('tasks.review na filial %s.', v_task.branch_id);
  END IF;
  IF v_task.status NOT IN ('pending', 'in_progress') THEN
    RAISE EXCEPTION 'Esta tarefa não pode mais ser alterada.' USING ERRCODE = 'FA278', DETAIL = pg_catalog.format('task %s em %s.', p_task_id, v_task.status);
  END IF;
  UPDATE public.task SET status = 'cancelled', cancel_reason = v_reason, cancelled_at = pg_catalog.now(), cancelled_by = app.current_user_id()
   WHERE id = v_task.id;
END;
$$;

-- Confere o anexo antes de a API receber o arquivo: tarefa em andamento da pessoa, tipo, tamanho e
-- no máximo 10 anexos.
CREATE FUNCTION app.check_task_file(p_task_id uuid, p_kind text, p_content_type text, p_size bigint) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_task public.task := app.my_running_task(p_task_id);
BEGIN
  IF p_kind IS NULL OR p_content_type IS NULL OR p_size IS NULL OR p_size < 1
     OR NOT (CASE p_kind WHEN 'photo' THEN p_content_type ~ '^image/(jpeg|png|webp)$' AND p_size <= 10485760
                        WHEN 'audio' THEN p_content_type ~ '^audio/(mpeg|mp4|aac|ogg|webm|wav|x-m4a)$' AND p_size <= 20971520
                        WHEN 'video' THEN p_content_type ~ '^video/(mp4|webm|quicktime)$' AND p_size <= 104857600
                        ELSE false END)
     OR (SELECT pg_catalog.count(*) FROM public.task_file f WHERE f.task_id = v_task.id AND f.deleted_at IS NULL) >= 10 THEN
    RAISE EXCEPTION 'O anexo da tarefa é inválido.' USING ERRCODE = 'FA280', DETAIL = pg_catalog.format('task %s: tipo, tamanho ou limite.', p_task_id);
  END IF;
END;
$$;

-- Registra o anexo já recebido pela API (o arquivo fica guardado com o identificador devolvido).
CREATE FUNCTION app.add_task_file(p_task_id uuid, p_kind text, p_content_type text, p_size bigint, p_sha256 text) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_task public.task;
  v_id uuid;
BEGIN
  PERFORM app.check_task_file(p_task_id, p_kind, p_content_type, p_size);
  SELECT * INTO v_task FROM public.task t WHERE t.id = p_task_id;
  INSERT INTO public.task_file (economic_group_id, branch_id, task_id, kind, content_type, size, sha256, created_by)
  VALUES (v_task.economic_group_id, v_task.branch_id, v_task.id, p_kind, p_content_type, p_size, p_sha256, app.current_user_id())
  RETURNING id INTO v_id;
  RETURN pg_catalog.jsonb_build_object('id', v_id);
END;
$$;

-- Tira um anexo da tarefa em andamento (o registro continua, marcado como excluído).
CREATE FUNCTION app.remove_task_file(p_file_id uuid) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_task_id uuid;
BEGIN
  SELECT f.task_id INTO v_task_id FROM public.task_file f
   WHERE f.id = p_file_id AND f.economic_group_id = app.current_user_group() AND f.deleted_at IS NULL;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.' USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('task_file %s.', p_file_id);
  END IF;
  PERFORM app.my_running_task(v_task_id);
  UPDATE public.task_file SET deleted_at = pg_catalog.now() WHERE id = p_file_id;
END;
$$;

-- O tipo do anexo, para quem pode ver a tarefa: quem a iniciou, quem tem o perfil ou quem acompanha.
CREATE FUNCTION app.task_file_info(p_file_id uuid) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_info jsonb;
BEGIN
  SELECT pg_catalog.jsonb_build_object('content_type', f.content_type, 'kind', f.kind) INTO v_info
    FROM public.task_file f JOIN public.task t ON t.id = f.task_id
   WHERE f.id = p_file_id AND f.deleted_at IS NULL AND f.economic_group_id = app.current_user_group()
     AND (t.started_by IS NOT DISTINCT FROM app.current_user_id() OR app.has_permission('tasks.review', t.branch_id)
          OR app.has_any_role(t.role_ids, t.branch_id));
  IF v_info IS NULL THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.' USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('task_file %s.', p_file_id);
  END IF;
  RETURN v_info;
END;
$$;

-- Acompanhamento: as tarefas das filiais que a pessoa acompanha. p_filters: {from, to (dias do
-- horário da tarefa; padrão: hoje), branch, status: all|open|late|done|cancelled}.
CREATE FUNCTION app.tasks(p_filters jsonb) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  f jsonb := COALESCE(p_filters, '{}'::jsonb);
  v_group uuid := app.current_user_group();
  v_today date := (pg_catalog.now() AT TIME ZONE 'America/Sao_Paulo')::date;
  v_branches uuid[] := app.permitted_branch_ids('tasks.review');
  f_from date;
  f_to date;
  f_branch uuid;
  f_status text := COALESCE(NULLIF(f ->> 'status', ''), 'all');
  v_result jsonb;
BEGIN
  IF v_group IS NULL OR pg_catalog.cardinality(v_branches) = 0 THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.' USING ERRCODE = 'FA002', DETAIL = 'Tarefas sem tasks.review.';
  END IF;
  BEGIN
    IF (COALESCE(f ->> 'from', '') <> '' AND (f ->> 'from') !~ '^\d{4}-\d{2}-\d{2}$')
       OR (COALESCE(f ->> 'to', '') <> '' AND (f ->> 'to') !~ '^\d{4}-\d{2}-\d{2}$') THEN
      RAISE EXCEPTION 'dia';
    END IF;
    f_from := COALESCE(NULLIF(f ->> 'from', '')::date, v_today);
    f_to := COALESCE(NULLIF(f ->> 'to', '')::date, f_from);
    f_branch := NULLIF(f ->> 'branch', '')::uuid;
  EXCEPTION WHEN OTHERS THEN
    RAISE EXCEPTION 'Alguns dados informados são inválidos.' USING ERRCODE = 'FA005', DETAIL = 'Filtro das tarefas.';
  END;
  IF f_status NOT IN ('all', 'open', 'late', 'done', 'cancelled') OR f_to < f_from OR f_to - f_from > 92 THEN
    RAISE EXCEPTION 'Alguns dados informados são inválidos.' USING ERRCODE = 'FA005', DETAIL = 'Situação ou período das tarefas.';
  END IF;
  WITH base AS (
    SELECT t, app.task_situation(t) AS situation
      FROM public.task t
     WHERE t.economic_group_id = v_group AND t.deleted_at IS NULL AND t.branch_id = ANY (v_branches)
       AND (f_branch IS NULL OR t.branch_id = f_branch)
       AND t.scheduled_at >= (f_from::timestamp AT TIME ZONE 'America/Sao_Paulo')
       AND t.scheduled_at < ((f_to + 1)::timestamp AT TIME ZONE 'America/Sao_Paulo')
  )
  SELECT pg_catalog.jsonb_build_object(
    'from', f_from, 'to', f_to,
    'branches', (SELECT COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('id', b.id, 'name', b.name) ORDER BY b.name), '[]'::jsonb)
                   FROM public.branch b WHERE b.id = ANY (v_branches) AND b.deleted_at IS NULL),
    'summary', pg_catalog.jsonb_build_object(
      'total', pg_catalog.count(*), 'pending', pg_catalog.count(*) FILTER (WHERE x.situation = 'pending'),
      'in_progress', pg_catalog.count(*) FILTER (WHERE x.situation = 'in_progress'), 'late', pg_catalog.count(*) FILTER (WHERE x.situation = 'late'),
      'done', pg_catalog.count(*) FILTER (WHERE x.situation = 'done'), 'done_late', pg_catalog.count(*) FILTER (WHERE (x.t).finished_late),
      'cancelled', pg_catalog.count(*) FILTER (WHERE x.situation = 'cancelled')),
    'rows', COALESCE((
      SELECT pg_catalog.jsonb_agg(app.task_json(s.t) ORDER BY (s.t).scheduled_at DESC, (s.t).id)
        FROM (SELECT b.t FROM base b
               WHERE CASE f_status WHEN 'open' THEN b.situation IN ('pending', 'in_progress', 'late')
                                   WHEN 'late' THEN b.situation = 'late' OR (b.t).finished_late
                                   WHEN 'done' THEN b.situation = 'done'
                                   WHEN 'cancelled' THEN b.situation = 'cancelled'
                                   ELSE true END
               ORDER BY (b.t).scheduled_at DESC, (b.t).id LIMIT 500) s), '[]'::jsonb))
    INTO v_result
    FROM base x;
  RETURN v_result;
END;
$$;

GRANT SELECT ON task_routine, v_task_routine, task, v_task, task_file, v_task_file TO farmaerp_app;
REVOKE ALL ON ALL FUNCTIONS IN SCHEMA app FROM PUBLIC;
GRANT EXECUTE ON FUNCTION
  app.has_any_role(uuid[], uuid), app.save_task_routine(uuid, jsonb), app.task_routines(), app.generate_tasks(), app.my_tasks(),
  app.start_task(uuid), app.save_task(uuid, jsonb), app.finish_task(uuid, jsonb), app.cancel_task(uuid, text),
  app.check_task_file(uuid, text, text, bigint), app.add_task_file(uuid, text, text, bigint, text), app.remove_task_file(uuid),
  app.task_file_info(uuid), app.tasks(jsonb)
TO farmaerp_app;
