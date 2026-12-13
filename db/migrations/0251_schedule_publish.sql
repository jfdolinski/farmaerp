-- Escala da equipe, entrega 4: publicação e "Minha escala".
--   A grade (schedule_entry) é o rascunho do gerente. Publicar um período copia o que está na grade para
--   schedule_published, que é o que cada pessoa vê; o que o gerente mexer depois só chega à equipe na próxima
--   publicação. Cada publicação fica registrada (schedule_publication) com quem publicou, o período e quantas
--   pessoas tiveram a escala alterada; essas pessoas recebem um aviso no celular, de texto fixo.

CREATE TABLE schedule_publication (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  branch_id uuid NOT NULL REFERENCES branch (id),
  from_date date NOT NULL,
  to_date date NOT NULL,
  published_by uuid REFERENCES user_account (id),
  -- Pessoas que tiveram algum dia alterado nesta publicação.
  people integer NOT NULL DEFAULT 0 CONSTRAINT schedule_publication_people_check CHECK (people >= 0),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid,
  CONSTRAINT schedule_publication_range_check CHECK (to_date >= from_date AND to_date - from_date <= 61)
);
CREATE INDEX schedule_publication_branch_idx ON schedule_publication (branch_id, to_date) WHERE deleted_at IS NULL;
CREATE INDEX schedule_publication_economic_group_id_idx ON schedule_publication (economic_group_id);
CREATE INDEX schedule_publication_published_by_idx ON schedule_publication (published_by);
CALL app.apply_table_standard('public.schedule_publication');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON schedule_publication
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns('economic_group_id', 'branch_id', 'from_date', 'to_date', 'published_by', 'people', 'deleted_at');
CREATE POLICY schedule_publication_select ON schedule_publication FOR SELECT TO farmaerp_app
  USING (economic_group_id = (SELECT app.current_user_group())
         AND branch_id = ANY ((SELECT app.permitted_branch_ids('schedule.manage'))::uuid[]));
CREATE VIEW v_schedule_publication WITH (security_invoker = true) AS SELECT * FROM schedule_publication WHERE deleted_at IS NULL;

CREATE TABLE schedule_published (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  branch_id uuid NOT NULL REFERENCES branch (id),
  user_id uuid NOT NULL REFERENCES user_account (id),
  work_date date NOT NULL,
  publication_id uuid NOT NULL REFERENCES schedule_publication (id),
  kind text NOT NULL CONSTRAINT schedule_published_kind_check CHECK (kind IN ('work', 'off', 'vacation', 'sick')),
  shift_id uuid REFERENCES schedule_shift (id),
  role_id uuid REFERENCES role (id),
  start_time time,
  end_time time,
  break_minutes smallint NOT NULL DEFAULT 0 CONSTRAINT schedule_published_break_minutes_check CHECK (break_minutes BETWEEN 0 AND 180),
  break_start time,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid
);
CREATE UNIQUE INDEX schedule_published_person_day_key ON schedule_published (branch_id, user_id, work_date) WHERE deleted_at IS NULL;
CREATE INDEX schedule_published_user_date_idx ON schedule_published (user_id, work_date) WHERE deleted_at IS NULL;
CREATE INDEX schedule_published_economic_group_id_idx ON schedule_published (economic_group_id);
CREATE INDEX schedule_published_publication_id_idx ON schedule_published (publication_id);
CREATE INDEX schedule_published_shift_id_idx ON schedule_published (shift_id);
CREATE INDEX schedule_published_role_id_idx ON schedule_published (role_id);
CALL app.apply_table_standard('public.schedule_published');
-- O publicado não é editado: a nova publicação encerra a linha antiga e cria outra.
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON schedule_published
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns(
    'economic_group_id', 'branch_id', 'user_id', 'work_date', 'publication_id', 'kind', 'shift_id', 'role_id', 'start_time', 'end_time', 'break_minutes', 'break_start');
-- Cada pessoa vê a própria escala publicada; quem administra a escala vê a da filial.
CREATE POLICY schedule_published_select ON schedule_published FOR SELECT TO farmaerp_app
  USING (economic_group_id = (SELECT app.current_user_group())
         AND (user_id = (SELECT app.current_user_id())
              OR branch_id = ANY ((SELECT app.permitted_branch_ids('schedule.manage'))::uuid[])));
CREATE VIEW v_schedule_published WITH (security_invoker = true) AS SELECT * FROM schedule_published WHERE deleted_at IS NULL;
GRANT SELECT ON schedule_publication, v_schedule_publication, schedule_published, v_schedule_published TO farmaerp_app;

ALTER TABLE push_notification DROP CONSTRAINT push_notification_kind_check;
ALTER TABLE push_notification ADD CONSTRAINT push_notification_kind_check
  CHECK (kind IN ('support_message', 'release_request', 'support_call', 'task', 'schedule'));

-- O dia na grade é igual ao dia publicado?
CREATE FUNCTION app.schedule_same(e public.schedule_entry, p public.schedule_published) RETURNS boolean
LANGUAGE sql IMMUTABLE
SET search_path = ''
AS $$
  SELECT e.kind = p.kind AND e.shift_id IS NOT DISTINCT FROM p.shift_id AND e.role_id IS NOT DISTINCT FROM p.role_id
     AND e.start_time IS NOT DISTINCT FROM p.start_time AND e.end_time IS NOT DISTINCT FROM p.end_time
     AND e.break_minutes = p.break_minutes AND e.break_start IS NOT DISTINCT FROM p.break_start
$$;

-- Publica o período: o que está na grade passa a ser o que a equipe vê. Só mexe nos dias que mudaram.
CREATE FUNCTION app.publish_schedule(p_branch_id uuid, p_from date, p_to date) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  target public.branch := app.require_branch_permission('schedule.manage', p_branch_id);
  v_group uuid := app.current_user_group();
  v_id uuid;
  v_users uuid[];
  v_days integer;
  v_entries uuid[];
  v_published uuid[];
BEGIN
  IF p_from IS NULL OR p_to IS NULL OR p_to < p_from OR p_to - p_from > 61
     OR p_from < CURRENT_DATE - 400 OR p_to > CURRENT_DATE + 400 THEN
    RAISE EXCEPTION 'O período da publicação é inválido.' USING ERRCODE = 'FA318', DETAIL = 'Início e fim da publicação.';
  END IF;
  -- Uma publicação por vez na filial.
  PERFORM 1 FROM public.branch b WHERE b.id = target.id FOR UPDATE;

  SELECT COALESCE(pg_catalog.array_agg(DISTINCT COALESCE(e.user_id, p.user_id)), '{}'), pg_catalog.count(*),
         COALESCE(pg_catalog.array_agg(e.id) FILTER (WHERE e.id IS NOT NULL), '{}'),
         COALESCE(pg_catalog.array_agg(p.id) FILTER (WHERE p.id IS NOT NULL), '{}')
    INTO v_users, v_days, v_entries, v_published
    FROM (SELECT * FROM public.schedule_entry e
           WHERE e.branch_id = target.id AND e.work_date BETWEEN p_from AND p_to AND e.deleted_at IS NULL) e
    FULL JOIN (SELECT * FROM public.schedule_published p
                WHERE p.branch_id = target.id AND p.work_date BETWEEN p_from AND p_to AND p.deleted_at IS NULL) p
      ON p.user_id = e.user_id AND p.work_date = e.work_date
   WHERE e.id IS NULL OR p.id IS NULL OR NOT app.schedule_same(e, p);

  INSERT INTO public.schedule_publication (economic_group_id, branch_id, from_date, to_date, published_by, people)
  VALUES (v_group, target.id, p_from, p_to, app.current_user_id(), pg_catalog.cardinality(v_users))
  RETURNING id INTO v_id;
  UPDATE public.schedule_published SET deleted_at = pg_catalog.now()
   WHERE id = ANY (v_published);
  INSERT INTO public.schedule_published (economic_group_id, branch_id, user_id, work_date, publication_id, kind, shift_id, role_id,
                                         start_time, end_time, break_minutes, break_start)
  SELECT e.economic_group_id, e.branch_id, e.user_id, e.work_date, v_id, e.kind, e.shift_id, e.role_id, e.start_time, e.end_time, e.break_minutes, e.break_start
    FROM public.schedule_entry e
   WHERE e.id = ANY (v_entries);

  -- Aviso só para quem teve a escala alterada e tem aparelho com aviso ligado.
  PERFORM app.queue_push(v_group, u.id, 'schedule', v_id)
     FROM public.user_account u
    WHERE u.id = ANY (v_users) AND u.deleted_at IS NULL AND u.is_active AND EXISTS (SELECT 1 FROM app.push_devices_of(u.id));
  RETURN pg_catalog.jsonb_build_object('id', v_id, 'people', pg_catalog.cardinality(v_users), 'days', v_days);
END;
$$;

-- A escala publicada de quem está logado, em todas as filiais, de p_from por p_days dias.
CREATE FUNCTION app.my_schedule(p_from date, p_days integer) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_me uuid := app.current_user_id();
  v_group uuid := app.current_user_group();
  v_today date := (pg_catalog.now() AT TIME ZONE 'America/Sao_Paulo')::date;
  v_from date := COALESCE(p_from, v_today);
  v_to date;
BEGIN
  IF v_me IS NULL OR v_group IS NULL THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.' USING ERRCODE = 'FA002', DETAIL = 'Minha escala sem usuário.';
  END IF;
  IF p_days IS NULL OR p_days NOT BETWEEN 1 AND 62 OR v_from NOT BETWEEN v_today - 400 AND v_today + 400 THEN
    RAISE EXCEPTION 'O período da escala é inválido.' USING ERRCODE = 'FA317', DETAIL = 'Início ou quantidade de dias da minha escala.';
  END IF;
  v_to := v_from + p_days - 1;
  RETURN pg_catalog.jsonb_build_object(
    'from', v_from, 'to', v_to, 'today', v_today,
    'published_at', (SELECT pg_catalog.max(x.created_at) FROM public.schedule_published p JOIN public.schedule_publication x ON x.id = p.publication_id
                      WHERE p.user_id = v_me AND p.economic_group_id = v_group AND p.deleted_at IS NULL AND p.work_date BETWEEN v_from AND v_to),
    'days', (SELECT COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                      'date', p.work_date, 'branch_id', p.branch_id, 'branch_name', b.name, 'kind', p.kind,
                      'role_name', r.name, 'shift_name', s.name,
                      'start_time', pg_catalog.to_char(p.start_time, 'HH24:MI'), 'end_time', pg_catalog.to_char(p.end_time, 'HH24:MI'),
                      'break_minutes', p.break_minutes, 'break_start', pg_catalog.to_char(p.break_start, 'HH24:MI')) ORDER BY p.work_date, b.name), '[]'::jsonb)
               FROM public.schedule_published p
               JOIN public.branch b ON b.id = p.branch_id
               LEFT JOIN public.role r ON r.id = p.role_id
               LEFT JOIN public.schedule_shift s ON s.id = p.shift_id
              WHERE p.user_id = v_me AND p.economic_group_id = v_group AND p.deleted_at IS NULL AND p.work_date BETWEEN v_from AND v_to));
END;
$$;

CREATE OR REPLACE FUNCTION app.push_still_wanted(p_notification public.push_notification) RETURNS boolean
LANGUAGE sql STABLE
SET search_path = ''
AS $$
  SELECT EXISTS (SELECT 1 FROM public.user_account u WHERE u.id = p_notification.user_id AND u.deleted_at IS NULL AND u.is_active)
     AND CASE p_notification.kind
       WHEN 'support_message' THEN
         app.user_permission_codes(p_notification.user_id) ? 'support.chat'
         AND EXISTS (
           SELECT 1 FROM public.support_message m JOIN public.support_conversation c ON c.id = m.conversation_id
            WHERE c.user_id = p_notification.user_id AND c.deleted_at IS NULL AND m.deleted_at IS NULL
              AND m.from_support AND m.seq > c.user_read_seq)
       WHEN 'support_call' THEN
         -- Só enquanto ainda toca.
         app.user_permission_codes(p_notification.user_id) ? 'support.chat'
         AND EXISTS (
           SELECT 1 FROM public.support_call k
            WHERE k.id = p_notification.reference_id AND k.user_id = p_notification.user_id AND k.deleted_at IS NULL
              AND k.status = 'ringing' AND k.started_at > pg_catalog.now() - interval '45 seconds')
       WHEN 'task' THEN
         EXISTS (
           SELECT 1 FROM public.task t
            WHERE t.id = p_notification.reference_id AND t.deleted_at IS NULL AND t.status = 'pending'
              AND EXISTS (SELECT 1 FROM app.user_roles_at(p_notification.user_id, t.branch_id) r WHERE r.id = ANY (t.role_ids)))
       WHEN 'schedule' THEN
         EXISTS (SELECT 1 FROM public.schedule_publication p WHERE p.id = p_notification.reference_id AND p.deleted_at IS NULL)
       ELSE EXISTS (
           SELECT 1 FROM public.release_request r
            WHERE r.id = p_notification.reference_id AND r.deleted_at IS NULL AND r.status = 'pending'
              AND r.expires_at > pg_catalog.now()
              AND app.user_has_permission(p_notification.user_id, r.permission_code, r.branch_id))
     END
$$;

CREATE OR REPLACE FUNCTION app.schedule_grid(p_branch_id uuid, p_from date, p_days integer) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
-- A consulta é grande e roda sobre poucos dados: compilar com JIT custa segundos e não ganha nada.
SET jit = off
AS $$
DECLARE
  v_config jsonb;
  v_branch uuid;
  v_to date;
  v_week_from date;
  v_week_to date;
  v_overlap integer;
  v_tolerance integer;
  v_sundays integer;
  v_result jsonb;
  v_today date := (pg_catalog.now() AT TIME ZONE 'America/Sao_Paulo')::date;
  v_history_from timestamptz;
  v_history_to timestamptz;
  v_has_history boolean;
BEGIN
  IF p_from IS NULL OR p_days IS NULL OR p_days NOT BETWEEN 1 AND 42 OR p_from NOT BETWEEN CURRENT_DATE - 400 AND CURRENT_DATE + 400 THEN
    RAISE EXCEPTION 'O período da escala é inválido.' USING ERRCODE = 'FA317', DETAIL = 'Início ou quantidade de dias da grade.';
  END IF;
  v_config := app.schedule_config(p_branch_id);
  v_branch := (v_config -> 'branch' ->> 'id')::uuid;
  v_to := p_from + p_days - 1;
  v_week_from := pg_catalog.date_trunc('week', p_from::timestamp)::date;
  v_week_to := pg_catalog.date_trunc('week', v_to::timestamp)::date + 6;
  v_overlap := (v_config -> 'setting' ->> 'overlap_minutes')::integer;
  v_tolerance := (v_config -> 'setting' ->> 'hours_tolerance_minutes')::integer;
  v_sundays := (v_config -> 'setting' ->> 'min_sundays_off')::integer;

  -- A demanda usa as vendas das últimas 8 semanas completas, até ontem.
  v_history_from := (v_today - 56)::timestamp AT TIME ZONE 'America/Sao_Paulo';
  v_history_to := v_today::timestamp AT TIME ZONE 'America/Sao_Paulo';
  v_has_history := EXISTS (SELECT 1 FROM public.sale s
                            WHERE s.branch_id = v_branch AND s.deleted_at IS NULL AND s.canceled_at IS NULL
                              AND s.sold_at >= v_history_from AND s.sold_at < v_history_to);

  WITH people AS (
    SELECT (p ->> 'user_id')::uuid AS user_id, (p ->> 'weekly_minutes')::integer AS weekly_minutes, p ->> 'preferred_period' AS preferred_period
      FROM pg_catalog.jsonb_array_elements(v_config -> 'people') p
  ), week_hours AS (
    SELECT (h ->> 'weekday')::integer AS weekday, (h ->> 'closed')::boolean AS closed, (h ->> 'open')::time AS open_time, (h ->> 'close')::time AS close_time
      FROM pg_catalog.jsonb_array_elements(v_config -> 'setting' -> 'week_hours') h
  ), floors AS (
    SELECT (f ->> 'roleId')::uuid AS role_id, app.schedule_minutes((f ->> 'from')::time) AS from_min,
           app.schedule_minutes((f ->> 'to')::time) AS to_min, (f ->> 'people')::integer AS people, ord
      FROM pg_catalog.jsonb_array_elements(v_config -> 'setting' -> 'floors') WITH ORDINALITY AS t (f, ord)
  ), capacity AS (
    SELECT (c ->> 'roleId')::uuid AS role_id, (c ->> 'perHour')::integer AS per_hour
      FROM pg_catalog.jsonb_array_elements(v_config -> 'setting' -> 'coupon_capacity') c
  ), days AS (
    -- Do começo do primeiro mês ao fim do último: o domingo de folga e a meta de cupons são contados no mês inteiro.
    SELECT g::date AS day, EXTRACT(dow FROM g)::integer AS weekday,
           COALESCE(sd.closed, wh.closed) AS closed,
           CASE WHEN sd.id IS NOT NULL THEN sd.open_time ELSE wh.open_time END AS open_time,
           CASE WHEN sd.id IS NOT NULL THEN sd.close_time ELSE wh.close_time END AS close_time,
           sd.note, sd.id IS NOT NULL AS special
      FROM pg_catalog.generate_series(
             pg_catalog.date_trunc('month', v_week_from::timestamp),
             pg_catalog.date_trunc('month', v_week_to::timestamp) + interval '1 month - 1 day',
             interval '1 day') g
      JOIN week_hours wh ON wh.weekday = EXTRACT(dow FROM g)::integer
      LEFT JOIN public.schedule_day sd ON sd.branch_id = v_branch AND sd.day = g::date AND sd.deleted_at IS NULL
  ), entries AS (
    SELECT e.user_id, e.work_date, e.kind, e.shift_id, e.role_id, e.start_time, e.end_time, e.break_minutes, e.break_start,
           app.schedule_minutes(e.start_time) AS start_min, app.schedule_minutes(e.end_time) AS end_min,
           app.schedule_minutes(e.break_start) AS break_min,
           CASE WHEN e.kind = 'work' THEN app.schedule_minutes(e.end_time) - app.schedule_minutes(e.start_time) - e.break_minutes ELSE 0 END AS worked,
           CASE WHEN e.kind = 'work' THEN COALESCE(s.period, CASE WHEN e.start_time < '12:00' THEN 'morning' WHEN e.start_time < '18:00' THEN 'afternoon' ELSE 'night' END) END AS period
      FROM public.schedule_entry e
      LEFT JOIN public.schedule_shift s ON s.id = e.shift_id
     WHERE e.branch_id = v_branch AND e.deleted_at IS NULL
       AND e.work_date BETWEEN (SELECT pg_catalog.min(day) FROM days) AND (SELECT pg_catalog.max(day) FROM days)
  ), work AS (
    SELECT * FROM entries WHERE kind = 'work'
  ), history AS (
    -- Média de cupons por dia da semana e hora.
    SELECT EXTRACT(dow FROM s.sold_at AT TIME ZONE 'America/Sao_Paulo')::integer AS weekday,
           EXTRACT(hour FROM s.sold_at AT TIME ZONE 'America/Sao_Paulo')::integer AS hour,
           pg_catalog.count(*)::numeric / 8 AS coupons
      FROM public.sale s
     WHERE s.branch_id = v_branch AND s.deleted_at IS NULL AND s.canceled_at IS NULL
       AND s.sold_at >= v_history_from AND s.sold_at < v_history_to
     GROUP BY 1, 2
  ), day_hours AS (
    -- As horas em que a loja abre em cada dia, com o peso de cada uma; sem histórico, todas pesam igual.
    SELECT d.day, h AS hour, CASE WHEN v_has_history THEN COALESCE(hi.coupons, 0) ELSE 1 END AS weight
      FROM days d
      CROSS JOIN LATERAL pg_catalog.generate_series(app.schedule_minutes(d.open_time) / 60, (app.schedule_minutes(d.close_time) - 1) / 60) h
      LEFT JOIN history hi ON hi.weekday = d.weekday AND hi.hour = h
     WHERE NOT d.closed
  ), goals AS (
    SELECT t.month, t.amount FROM public.sales_target t
     WHERE t.branch_id = v_branch AND t.kind = 'coupons' AND t.seller_id IS NULL AND t.deleted_at IS NULL
  ), demand AS (
    -- Cupons esperados por hora: a meta do mês repartida pelo peso de cada hora; sem meta, a própria média do histórico.
    SELECT dh.day, dh.hour,
           CASE WHEN g.amount IS NOT NULL
                  THEN g.amount * dh.weight / NULLIF(pg_catalog.sum(dh.weight) OVER (PARTITION BY pg_catalog.date_trunc('month', dh.day::timestamp)), 0)
                WHEN v_has_history THEN dh.weight END AS coupons
      FROM day_hours dh
      LEFT JOIN goals g ON g.month = pg_catalog.date_trunc('month', dh.day::timestamp)::date
  ), demand_roles AS (
    SELECT dm.day, dm.hour, c.role_id, pg_catalog.ceil(dm.coupons / c.per_hour)::integer AS people
      FROM demand dm CROSS JOIN capacity c
     WHERE dm.coupons > 0
  ), needs AS (
    -- Pessoas necessárias por perfil em cada faixa de 5 minutos: o maior entre o piso e a demanda de cupons.
    -- Só nos dias que já têm alguém escalado (dia vazio ainda não foi montado).
    SELECT d.day, r.role_id, m,
           COALESCE((SELECT pg_catalog.max(f.people) FROM floors f WHERE f.role_id = r.role_id AND f.from_min <= m AND f.to_min >= m + 5), 0) AS floor_people,
           COALESCE((SELECT dr.people FROM demand_roles dr WHERE dr.day = d.day AND dr.role_id = r.role_id AND dr.hour = m / 60), 0) AS goal_people
      FROM days d
      JOIN (SELECT role_id FROM floors UNION SELECT role_id FROM capacity) r ON true
      CROSS JOIN LATERAL pg_catalog.generate_series(app.schedule_minutes(d.open_time), app.schedule_minutes(d.close_time) - 5, 5) m
     WHERE d.day BETWEEN p_from AND v_to AND NOT d.closed AND EXISTS (SELECT 1 FROM work w WHERE w.work_date = d.day)
  ), slots AS (
    SELECT n.day, n.role_id, GREATEST(n.floor_people, n.goal_people) AS people, n.goal_people > n.floor_people AS by_goal, n.m,
           (SELECT pg_catalog.count(*) FROM work w
             WHERE w.work_date = n.day AND w.role_id = n.role_id AND w.start_min <= n.m AND w.end_min >= n.m + 5) AS present,
           -- Intervalo de mais de 15 minutos (almoço) tira a pessoa do atendimento; o descanso curto não.
           (SELECT pg_catalog.count(*) FROM work w
             WHERE w.work_date = n.day AND w.role_id = n.role_id AND w.start_min <= n.m AND w.end_min >= n.m + 5
               AND NOT (w.break_minutes > 15 AND w.break_min < n.m + 5 AND w.break_min + w.break_minutes > n.m)) AS serving
      FROM needs n
     WHERE GREATEST(n.floor_people, n.goal_people) > 0
  ), gaps AS (
    SELECT day, role_id, people, by_goal, serving, present >= people AS by_break, m,
           m - 5 * pg_catalog.row_number() OVER (PARTITION BY day, role_id, people, by_goal, serving, present >= people ORDER BY m) AS island
      FROM slots WHERE serving < people
  ), coverage AS (
    SELECT pg_catalog.jsonb_build_object(
             'type', CASE WHEN by_break THEN 'break' ELSE 'coverage' END, 'date', day, 'role_id', role_id,
             'from', pg_catalog.to_char(pg_catalog.make_interval(mins => pg_catalog.min(m)), 'HH24:MI'),
             'to', pg_catalog.to_char(pg_catalog.make_interval(mins => pg_catalog.max(m) + 5), 'HH24:MI'),
             'have', serving, 'need', people, 'by_goal', by_goal) AS warning, day AS sort_day, pg_catalog.min(m) AS sort_min
      FROM gaps GROUP BY day, role_id, people, by_goal, serving, by_break, island
  ), handover AS (
    -- Quem sai precisa ter alguém do mesmo perfil que chegou pelo menos a sobre-escala antes.
    SELECT pg_catalog.jsonb_build_object(
             'type', 'overlap', 'date', a.work_date, 'role_id', a.role_id, 'user_id', a.user_id,
             'at', pg_catalog.to_char(a.end_time, 'HH24:MI'), 'have', pg_catalog.max(a.end_min - b.start_min), 'need', v_overlap) AS warning,
           a.work_date AS sort_day, a.end_min AS sort_min
      FROM work a
      JOIN work b ON b.work_date = a.work_date AND b.role_id = a.role_id AND b.user_id <> a.user_id
                 AND b.start_min > a.start_min AND b.end_min > a.end_min AND b.start_min <= a.end_min
     WHERE v_overlap > 0 AND a.work_date BETWEEN p_from AND v_to
     GROUP BY a.work_date, a.role_id, a.user_id, a.end_time, a.end_min
    HAVING pg_catalog.max(a.end_min - b.start_min) < v_overlap
  ), outside AS (
    -- Meia hora antes de abrir e depois de fechar é rotina de loja; além disso, ou em dia fechado, avisa.
    SELECT pg_catalog.jsonb_build_object('type', 'outside', 'date', w.work_date, 'user_id', w.user_id, 'closed', d.closed) AS warning,
           w.work_date AS sort_day, w.start_min AS sort_min
      FROM work w JOIN days d ON d.day = w.work_date
     WHERE w.work_date BETWEEN p_from AND v_to
       AND (d.closed OR w.start_min < app.schedule_minutes(d.open_time) - 30 OR w.end_min > app.schedule_minutes(d.close_time) + 30)
  ), weeks AS (
    SELECT g::date AS week_start FROM pg_catalog.generate_series(v_week_from::timestamp, v_week_to::timestamp, interval '7 days') g
  ), hours AS (
    SELECT wk.week_start, p.user_id, p.weekly_minutes,
           COALESCE(pg_catalog.sum(e.worked), 0)::integer AS minutes,
           COALESCE(pg_catalog.bool_or(e.kind IN ('vacation', 'sick')), false) AS away,
           EXISTS (SELECT 1 FROM work w WHERE w.work_date BETWEEN wk.week_start AND wk.week_start + 6) AS started
      FROM weeks wk
      CROSS JOIN people p
      LEFT JOIN entries e ON e.user_id = p.user_id AND e.work_date BETWEEN wk.week_start AND wk.week_start + 6
     GROUP BY wk.week_start, p.user_id, p.weekly_minutes
  ), hours_warning AS (
    SELECT pg_catalog.jsonb_build_object('type', 'hours', 'week', week_start, 'user_id', user_id, 'minutes', minutes, 'expected', weekly_minutes) AS warning,
           week_start AS sort_day, 0 AS sort_min
      FROM hours
     WHERE weekly_minutes IS NOT NULL AND started AND NOT away AND pg_catalog.abs(minutes - weekly_minutes) > v_tolerance
  ), months AS (
    SELECT DISTINCT pg_catalog.date_trunc('month', day::timestamp)::date AS month_start
      FROM days WHERE day BETWEEN p_from AND v_to AND weekday = 0
  ), sundays AS (
    SELECT m.month_start, p.user_id,
           (SELECT pg_catalog.count(*) FROM days d
             WHERE d.weekday = 0 AND d.day >= m.month_start AND d.day < m.month_start + interval '1 month'
               AND NOT EXISTS (SELECT 1 FROM work w WHERE w.user_id = p.user_id AND w.work_date = d.day))::integer AS off
      FROM months m CROSS JOIN people p
     WHERE EXISTS (SELECT 1 FROM work w WHERE w.user_id = p.user_id AND w.work_date >= m.month_start AND w.work_date < m.month_start + interval '1 month')
  ), sunday_warning AS (
    SELECT pg_catalog.jsonb_build_object('type', 'sunday', 'month', month_start, 'user_id', user_id, 'have', off, 'need', v_sundays) AS warning,
           month_start AS sort_day, 0 AS sort_min
      FROM sundays WHERE off < v_sundays
  ), warnings AS (
    SELECT * FROM coverage UNION ALL SELECT * FROM handover UNION ALL SELECT * FROM outside
    UNION ALL SELECT * FROM hours_warning UNION ALL SELECT * FROM sunday_warning
  )
  SELECT pg_catalog.jsonb_build_object(
    'from', p_from, 'to', v_to,
    'days', (SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                      'date', d.day, 'weekday', d.weekday, 'closed', d.closed,
                      'open', pg_catalog.to_char(d.open_time, 'HH24:MI'), 'close', pg_catalog.to_char(d.close_time, 'HH24:MI'),
                      'note', d.note, 'special', d.special) ORDER BY d.day)
               FROM days d WHERE d.day BETWEEN p_from AND v_to),
    'entries', (SELECT COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                         'user_id', e.user_id, 'date', e.work_date, 'kind', e.kind, 'shift_id', e.shift_id, 'role_id', e.role_id,
                         'start_time', pg_catalog.to_char(e.start_time, 'HH24:MI'), 'end_time', pg_catalog.to_char(e.end_time, 'HH24:MI'),
                         'break_minutes', e.break_minutes, 'break_start', pg_catalog.to_char(e.break_start, 'HH24:MI'),
                         'worked_minutes', e.worked, 'period', e.period,
                         'off_preference', COALESCE(e.period <> p.preferred_period, false)) ORDER BY e.work_date, e.user_id), '[]'::jsonb)
                  FROM entries e LEFT JOIN people p ON p.user_id = e.user_id
                 WHERE e.work_date BETWEEN p_from AND v_to),
    'hours', (SELECT COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                       'week', h.week_start, 'user_id', h.user_id, 'minutes', h.minutes, 'away', h.away) ORDER BY h.week_start, h.user_id), '[]'::jsonb)
                FROM hours h),
    'sundays', (SELECT COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                         'month', s.month_start, 'user_id', s.user_id, 'off', s.off) ORDER BY s.month_start, s.user_id), '[]'::jsonb)
                  FROM sundays s),
    'has_history', v_has_history,
    'coupon_goals', (SELECT COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('month', g.month, 'amount', g.amount) ORDER BY g.month), '[]'::jsonb)
                       FROM goals g WHERE g.month IN (SELECT pg_catalog.date_trunc('month', d.day::timestamp)::date FROM days d WHERE d.day BETWEEN p_from AND v_to)),
    'demand', (SELECT COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                        'date', dm.day, 'hour', dm.hour, 'coupons', pg_catalog.round(dm.coupons, 1),
                        'roles', (SELECT COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('role_id', dr.role_id, 'people', dr.people) ORDER BY dr.role_id), '[]'::jsonb)
                                    FROM demand_roles dr WHERE dr.day = dm.day AND dr.hour = dm.hour)) ORDER BY dm.day, dm.hour), '[]'::jsonb)
                 FROM demand dm WHERE dm.day BETWEEN p_from AND v_to AND dm.coupons IS NOT NULL
                  AND EXISTS (SELECT 1 FROM capacity)),
    'warnings', (SELECT COALESCE(pg_catalog.jsonb_agg(w.warning ORDER BY w.sort_day, w.sort_min, w.warning ->> 'type'), '[]'::jsonb) FROM warnings w)
  ) INTO v_result;
  -- O que mudou na grade desde a última publicação: dias de pessoas que estão diferentes do que a equipe vê.
  RETURN v_config || v_result || pg_catalog.jsonb_build_object('publication', pg_catalog.jsonb_build_object(
    'pending', (
      SELECT pg_catalog.count(*)
        FROM (SELECT * FROM public.schedule_entry e
               WHERE e.branch_id = v_branch AND e.work_date BETWEEN p_from AND v_to AND e.deleted_at IS NULL) e
        FULL JOIN (SELECT * FROM public.schedule_published p
                    WHERE p.branch_id = v_branch AND p.work_date BETWEEN p_from AND v_to AND p.deleted_at IS NULL) p
          ON p.user_id = e.user_id AND p.work_date = e.work_date
       WHERE e.id IS NULL OR p.id IS NULL OR NOT app.schedule_same(e, p)),
    'last_at', (SELECT pg_catalog.max(x.created_at) FROM public.schedule_publication x
                 WHERE x.branch_id = v_branch AND x.deleted_at IS NULL AND x.from_date <= v_to AND x.to_date >= p_from)));
END;
$$;

REVOKE ALL ON ALL FUNCTIONS IN SCHEMA app FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.publish_schedule(uuid, date, date), app.my_schedule(date, integer), app.schedule_grid(uuid, date, integer) TO farmaerp_app;
