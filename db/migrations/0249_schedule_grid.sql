-- Escala da equipe, entrega 2: a grade.
-- schedule_entry guarda o que cada pessoa faz em cada dia (trabalho, folga, férias ou atestado), com o horário
-- e o intervalo daquele dia; schedule_day guarda os dias especiais da filial (feriado fechado ou horário diferente).
-- app.schedule_grid devolve o período com as conferências: cobertura abaixo do piso, intervalo sem cobertura,
-- sobre-escala, horas da semana, domingo de folga e trabalho fora do horário da loja. Aviso não impede gravar.

CREATE TABLE schedule_entry (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  branch_id uuid NOT NULL REFERENCES branch (id),
  user_id uuid NOT NULL REFERENCES user_account (id),
  work_date date NOT NULL,
  kind text NOT NULL CONSTRAINT schedule_entry_kind_check CHECK (kind IN ('work', 'off', 'vacation', 'sick')),
  shift_id uuid REFERENCES schedule_shift (id),
  role_id uuid REFERENCES role (id),
  start_time time,
  end_time time,
  break_minutes smallint NOT NULL DEFAULT 0 CONSTRAINT schedule_entry_break_minutes_check CHECK (break_minutes BETWEEN 0 AND 180),
  break_start time,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid,
  -- Só o dia de trabalho tem perfil, horário e intervalo.
  CONSTRAINT schedule_entry_shape_check CHECK (
    CASE WHEN kind = 'work' THEN role_id IS NOT NULL AND start_time IS NOT NULL AND end_time IS NOT NULL AND end_time > start_time
         ELSE shift_id IS NULL AND role_id IS NULL AND start_time IS NULL AND end_time IS NULL AND break_minutes = 0 END
  ),
  CONSTRAINT schedule_entry_break_check CHECK (
    CASE WHEN break_minutes = 0 THEN break_start IS NULL
         ELSE break_start IS NOT NULL AND break_start >= start_time AND break_start + make_interval(mins => break_minutes) <= end_time
              AND end_time - start_time > make_interval(mins => break_minutes) END
  )
);
CREATE UNIQUE INDEX schedule_entry_person_day_key ON schedule_entry (branch_id, user_id, work_date) WHERE deleted_at IS NULL;
CREATE INDEX schedule_entry_branch_date_idx ON schedule_entry (branch_id, work_date) WHERE deleted_at IS NULL;
CREATE INDEX schedule_entry_economic_group_id_idx ON schedule_entry (economic_group_id);
CREATE INDEX schedule_entry_user_id_idx ON schedule_entry (user_id);
CREATE INDEX schedule_entry_shift_id_idx ON schedule_entry (shift_id);
CREATE INDEX schedule_entry_role_id_idx ON schedule_entry (role_id);
CALL app.apply_table_standard('public.schedule_entry');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON schedule_entry
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns('economic_group_id', 'branch_id', 'user_id', 'work_date');
-- Por enquanto só quem administra a escala da filial vê a grade; a pessoa passa a ver a sua quando a escala for publicada.
CREATE POLICY schedule_entry_select ON schedule_entry FOR SELECT TO farmaerp_app
  USING (economic_group_id = (SELECT app.current_user_group())
         AND branch_id = ANY ((SELECT app.permitted_branch_ids('schedule.manage'))::uuid[]));
CREATE VIEW v_schedule_entry WITH (security_invoker = true) AS SELECT * FROM schedule_entry WHERE deleted_at IS NULL;

CREATE TABLE schedule_day (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  branch_id uuid NOT NULL REFERENCES branch (id),
  day date NOT NULL,
  closed boolean NOT NULL DEFAULT false,
  open_time time,
  close_time time,
  note text CONSTRAINT schedule_day_note_check CHECK (note IS NULL OR (length(btrim(note)) BETWEEN 1 AND 60 AND note = btrim(note))),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid,
  CONSTRAINT schedule_day_hours_check CHECK (
    CASE WHEN closed THEN open_time IS NULL AND close_time IS NULL
         ELSE open_time IS NOT NULL AND close_time IS NOT NULL AND close_time > open_time END
  )
);
CREATE UNIQUE INDEX schedule_day_branch_day_key ON schedule_day (branch_id, day) WHERE deleted_at IS NULL;
CREATE INDEX schedule_day_economic_group_id_idx ON schedule_day (economic_group_id);
CALL app.apply_table_standard('public.schedule_day');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON schedule_day
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns('economic_group_id', 'branch_id', 'day');
CREATE POLICY schedule_day_select ON schedule_day FOR SELECT TO farmaerp_app
  USING (economic_group_id = (SELECT app.current_user_group()) AND branch_id = ANY ((SELECT app.allowed_branch_ids())::uuid[]));
CREATE VIEW v_schedule_day WITH (security_invoker = true) AS SELECT * FROM schedule_day WHERE deleted_at IS NULL;
GRANT SELECT ON schedule_entry, v_schedule_entry, schedule_day, v_schedule_day TO farmaerp_app;

CREATE FUNCTION app.schedule_minutes(p_time time) RETURNS integer
LANGUAGE sql IMMUTABLE
SET search_path = ''
AS $$ SELECT (EXTRACT(hour FROM p_time) * 60 + EXTRACT(minute FROM p_time))::integer $$;

-- Grava o dia de uma pessoa. kind: work, off, vacation, sick ou clear (tira o que havia).
-- No trabalho, o turno dá o perfil, o horário e o intervalo; o que vier no pedido vale no lugar (o gerente ajusta o almoço do dia).
CREATE FUNCTION app.set_schedule_entry(p_branch_id uuid, p_user_id uuid, p_date date, p_data jsonb) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  d jsonb := COALESCE(p_data, '{}'::jsonb);
  target public.branch := app.require_branch_permission('schedule.manage', p_branch_id);
  v_group uuid := app.current_user_group();
  v_kind text := d ->> 'kind';
  v_shift public.schedule_shift;
  v_row public.schedule_entry;
BEGIN
  IF NOT EXISTS (SELECT 1 FROM public.user_account u
                   JOIN public.user_branch ub ON ub.user_id = u.id AND ub.branch_id = target.id AND ub.deleted_at IS NULL
                  WHERE u.id = p_user_id AND u.economic_group_id = v_group AND u.deleted_at IS NULL) THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.' USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('user_account %s na filial.', p_user_id);
  END IF;
  IF p_date IS NULL OR p_date NOT BETWEEN CURRENT_DATE - 400 AND CURRENT_DATE + 400
     OR v_kind IS NULL OR v_kind NOT IN ('work', 'off', 'vacation', 'sick', 'clear') THEN
    RAISE EXCEPTION 'O lançamento da escala é inválido.' USING ERRCODE = 'FA315', DETAIL = 'Data ou tipo do lançamento.';
  END IF;
  IF v_kind = 'clear' THEN
    UPDATE public.schedule_entry SET deleted_at = pg_catalog.now()
     WHERE branch_id = target.id AND user_id = p_user_id AND work_date = p_date AND deleted_at IS NULL;
    RETURN;
  END IF;
  v_row.break_minutes := 0;
  IF v_kind = 'work' THEN
    BEGIN
      IF COALESCE(d ->> 'shiftId', '') <> '' THEN
        SELECT * INTO v_shift FROM public.schedule_shift s WHERE s.id = (d ->> 'shiftId')::uuid AND s.branch_id = target.id AND s.deleted_at IS NULL;
        IF NOT FOUND THEN
          RAISE EXCEPTION 'turno';
        END IF;
      END IF;
      IF (COALESCE(d ->> 'startTime', '') <> '' AND NOT app.schedule_is_time(d ->> 'startTime'))
         OR (COALESCE(d ->> 'endTime', '') <> '' AND NOT app.schedule_is_time(d ->> 'endTime'))
         OR (COALESCE(d ->> 'breakStart', '') <> '' AND NOT app.schedule_is_time(d ->> 'breakStart')) THEN
        RAISE EXCEPTION 'formato';
      END IF;
      v_row.shift_id := v_shift.id;
      v_row.role_id := COALESCE(v_shift.role_id, NULLIF(d ->> 'roleId', '')::uuid);
      v_row.start_time := COALESCE(NULLIF(d ->> 'startTime', '')::time, v_shift.start_time);
      v_row.end_time := COALESCE(NULLIF(d ->> 'endTime', '')::time, v_shift.end_time);
      v_row.break_minutes := COALESCE(NULLIF(d ->> 'breakMinutes', '')::integer, v_shift.break_minutes, 0);
      v_row.break_start := CASE WHEN v_row.break_minutes > 0 THEN COALESCE(NULLIF(d ->> 'breakStart', '')::time, v_shift.break_start) END;
    EXCEPTION WHEN OTHERS THEN
      RAISE EXCEPTION 'O lançamento da escala é inválido.' USING ERRCODE = 'FA315', DETAIL = 'Formato dos campos do lançamento.';
    END;
    IF v_row.role_id IS NULL OR v_row.start_time IS NULL OR v_row.end_time IS NULL OR v_row.end_time <= v_row.start_time
       OR v_row.break_minutes NOT BETWEEN 0 AND 180
       OR (v_row.break_minutes > 0 AND (v_row.break_start IS NULL OR v_row.break_start < v_row.start_time
                                        OR v_row.break_start + pg_catalog.make_interval(mins => v_row.break_minutes) > v_row.end_time
                                        OR v_row.end_time - v_row.start_time <= pg_catalog.make_interval(mins => v_row.break_minutes)))
       OR NOT EXISTS (SELECT 1 FROM public.role r WHERE r.id = v_row.role_id AND r.economic_group_id = v_group AND r.deleted_at IS NULL) THEN
      RAISE EXCEPTION 'O lançamento da escala é inválido.' USING ERRCODE = 'FA315', DETAIL = 'Perfil, horário ou intervalo do lançamento.';
    END IF;
  END IF;
  INSERT INTO public.schedule_entry (economic_group_id, branch_id, user_id, work_date, kind, shift_id, role_id, start_time, end_time, break_minutes, break_start)
  VALUES (v_group, target.id, p_user_id, p_date, v_kind, v_row.shift_id, v_row.role_id, v_row.start_time, v_row.end_time, v_row.break_minutes, v_row.break_start)
  ON CONFLICT (branch_id, user_id, work_date) WHERE deleted_at IS NULL
  DO UPDATE SET kind = EXCLUDED.kind, shift_id = EXCLUDED.shift_id, role_id = EXCLUDED.role_id, start_time = EXCLUDED.start_time,
                end_time = EXCLUDED.end_time, break_minutes = EXCLUDED.break_minutes, break_start = EXCLUDED.break_start;
END;
$$;

-- Dia especial da filial: fechado (feriado) ou com horário diferente. clear volta ao horário normal do dia da semana.
CREATE FUNCTION app.set_schedule_day(p_branch_id uuid, p_date date, p_data jsonb) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  d jsonb := COALESCE(p_data, '{}'::jsonb);
  target public.branch := app.require_branch_permission('schedule.manage', p_branch_id);
  v_closed boolean;
  v_open time;
  v_close time;
  v_note text := NULLIF(pg_catalog.btrim(COALESCE(d ->> 'note', '')), '');
BEGIN
  IF p_date IS NULL OR p_date NOT BETWEEN CURRENT_DATE - 400 AND CURRENT_DATE + 400 THEN
    RAISE EXCEPTION 'O dia especial é inválido.' USING ERRCODE = 'FA316', DETAIL = 'Data do dia especial.';
  END IF;
  BEGIN
    IF COALESCE((d ->> 'clear')::boolean, false) THEN
      UPDATE public.schedule_day SET deleted_at = pg_catalog.now() WHERE branch_id = target.id AND day = p_date AND deleted_at IS NULL;
      RETURN;
    END IF;
    v_closed := COALESCE((d ->> 'closed')::boolean, false);
    IF NOT v_closed THEN
      IF NOT app.schedule_is_time(d ->> 'open') OR NOT app.schedule_is_time(d ->> 'close') THEN
        RAISE EXCEPTION 'formato';
      END IF;
      v_open := (d ->> 'open')::time;
      v_close := (d ->> 'close')::time;
    END IF;
  EXCEPTION WHEN OTHERS THEN
    RAISE EXCEPTION 'O dia especial é inválido.' USING ERRCODE = 'FA316', DETAIL = 'Formato dos campos do dia especial.';
  END;
  IF (NOT v_closed AND v_close <= v_open) OR pg_catalog.length(v_note) > 60 THEN
    RAISE EXCEPTION 'O dia especial é inválido.' USING ERRCODE = 'FA316', DETAIL = 'Horário ou descrição do dia especial.';
  END IF;
  INSERT INTO public.schedule_day (economic_group_id, branch_id, day, closed, open_time, close_time, note)
  VALUES (app.current_user_group(), target.id, p_date, v_closed, v_open, v_close, v_note)
  ON CONFLICT (branch_id, day) WHERE deleted_at IS NULL
  DO UPDATE SET closed = EXCLUDED.closed, open_time = EXCLUDED.open_time, close_time = EXCLUDED.close_time, note = EXCLUDED.note;
END;
$$;

-- Copia a semana que começa na segunda p_source para as p_weeks semanas a partir da segunda p_target.
-- Leva trabalho e folga; férias e atestado não são copiados, e os que já estão no destino ficam como estão.
CREATE FUNCTION app.copy_schedule_week(p_branch_id uuid, p_source date, p_target date, p_weeks integer) RETURNS integer
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  target public.branch := app.require_branch_permission('schedule.manage', p_branch_id);
  v_last date;
  v_count integer;
BEGIN
  IF p_source IS NULL OR p_target IS NULL OR p_weeks IS NULL OR p_weeks NOT BETWEEN 1 AND 8
     OR EXTRACT(isodow FROM p_source) <> 1 OR EXTRACT(isodow FROM p_target) <> 1 OR p_target <= p_source
     OR p_target + p_weeks * 7 - 1 > CURRENT_DATE + 400 OR p_source < CURRENT_DATE - 400 THEN
    RAISE EXCEPTION 'O período da escala é inválido.' USING ERRCODE = 'FA317', DETAIL = 'Semana de origem, destino ou quantidade de semanas.';
  END IF;
  v_last := p_target + p_weeks * 7 - 1;
  UPDATE public.schedule_entry SET deleted_at = pg_catalog.now()
   WHERE branch_id = target.id AND work_date BETWEEN p_target AND v_last AND kind IN ('work', 'off') AND deleted_at IS NULL;
  INSERT INTO public.schedule_entry (economic_group_id, branch_id, user_id, work_date, kind, shift_id, role_id, start_time, end_time, break_minutes, break_start)
  SELECT e.economic_group_id, e.branch_id, e.user_id, p_target + w * 7 + (e.work_date - p_source), e.kind, e.shift_id, e.role_id,
         e.start_time, e.end_time, e.break_minutes, e.break_start
    FROM public.schedule_entry e
    CROSS JOIN pg_catalog.generate_series(0, p_weeks - 1) w
   WHERE e.branch_id = target.id AND e.work_date BETWEEN p_source AND p_source + 6 AND e.kind IN ('work', 'off') AND e.deleted_at IS NULL
     AND EXISTS (SELECT 1 FROM public.user_branch ub WHERE ub.user_id = e.user_id AND ub.branch_id = target.id AND ub.deleted_at IS NULL)
     AND NOT EXISTS (SELECT 1 FROM public.schedule_entry x
                      WHERE x.branch_id = target.id AND x.user_id = e.user_id AND x.deleted_at IS NULL
                        AND x.work_date = p_target + w * 7 + (e.work_date - p_source));
  GET DIAGNOSTICS v_count = ROW_COUNT;
  RETURN v_count;
END;
$$;

-- A grade de p_days dias a partir de p_from, com tudo o que a tela precisa e os avisos das conferências.
CREATE FUNCTION app.schedule_grid(p_branch_id uuid, p_from date, p_days integer) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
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
  ), days AS (
    -- Do começo do primeiro mês ao fim do último: o domingo de folga é contado no mês inteiro.
    SELECT g::date AS day, EXTRACT(dow FROM g)::integer AS weekday,
           COALESCE(sd.closed, wh.closed) AS closed,
           CASE WHEN sd.id IS NOT NULL THEN sd.open_time ELSE wh.open_time END AS open_time,
           CASE WHEN sd.id IS NOT NULL THEN sd.close_time ELSE wh.close_time END AS close_time,
           sd.note, sd.id IS NOT NULL AS special
      FROM pg_catalog.generate_series(
             LEAST(pg_catalog.date_trunc('month', p_from::timestamp), v_week_from::timestamp),
             GREATEST(pg_catalog.date_trunc('month', v_to::timestamp) + interval '1 month - 1 day', v_week_to::timestamp),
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
  ), slots AS (
    -- Faixas de 5 minutos de cada piso, só nos dias que já têm alguém escalado (dia vazio ainda não foi montado).
    SELECT d.day, f.ord, f.role_id, f.people, m,
           (SELECT pg_catalog.count(*) FROM work w
             WHERE w.work_date = d.day AND w.role_id = f.role_id AND w.start_min <= m AND w.end_min >= m + 5) AS present,
           -- Intervalo de mais de 15 minutos (almoço) tira a pessoa do atendimento; o descanso curto não.
           (SELECT pg_catalog.count(*) FROM work w
             WHERE w.work_date = d.day AND w.role_id = f.role_id AND w.start_min <= m AND w.end_min >= m + 5
               AND NOT (w.break_minutes > 15 AND w.break_min < m + 5 AND w.break_min + w.break_minutes > m)) AS serving
      FROM days d
      JOIN floors f ON true
      CROSS JOIN LATERAL pg_catalog.generate_series(
        GREATEST(f.from_min, app.schedule_minutes(d.open_time)), LEAST(f.to_min, app.schedule_minutes(d.close_time)) - 5, 5) m
     WHERE d.day BETWEEN p_from AND v_to AND NOT d.closed AND EXISTS (SELECT 1 FROM work w WHERE w.work_date = d.day)
  ), gaps AS (
    SELECT day, ord, role_id, people, serving, present >= people AS by_break, m,
           m - 5 * pg_catalog.row_number() OVER (PARTITION BY day, ord, serving, present >= people ORDER BY m) AS island
      FROM slots WHERE serving < people
  ), coverage AS (
    SELECT pg_catalog.jsonb_build_object(
             'type', CASE WHEN by_break THEN 'break' ELSE 'coverage' END, 'date', day, 'role_id', role_id,
             'from', pg_catalog.to_char(pg_catalog.make_interval(mins => pg_catalog.min(m)), 'HH24:MI'),
             'to', pg_catalog.to_char(pg_catalog.make_interval(mins => pg_catalog.max(m) + 5), 'HH24:MI'),
             'have', serving, 'need', people) AS warning, day AS sort_day, pg_catalog.min(m) AS sort_min
      FROM gaps GROUP BY day, ord, role_id, people, serving, by_break, island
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
    'warnings', (SELECT COALESCE(pg_catalog.jsonb_agg(w.warning ORDER BY w.sort_day, w.sort_min, w.warning ->> 'type'), '[]'::jsonb) FROM warnings w)
  ) INTO v_result;
  RETURN v_config || v_result;
END;
$$;

REVOKE ALL ON ALL FUNCTIONS IN SCHEMA app FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.set_schedule_entry(uuid, uuid, date, jsonb), app.set_schedule_day(uuid, date, jsonb),
  app.copy_schedule_week(uuid, date, date, integer), app.schedule_grid(uuid, date, integer) TO farmaerp_app;
