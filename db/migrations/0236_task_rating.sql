-- Tarefas, entrega 2: avaliação do gerente, pontuação e ranking.
--
-- O gerente (tasks.review na filial) dá de 1 a 5 estrelas, com comentário opcional, à tarefa
-- finalizada por outra pessoa; pode corrigir a nota depois. Pontos da tarefa finalizada: pontos da
-- rotina x (no prazo 100%, com atraso 50%) x (nota / 5); sem avaliação, conta com nota cheia.
-- O ranking soma os pontos por pessoa, no mês em que a tarefa foi finalizada (horário de Brasília).

ALTER TABLE task
  ADD COLUMN rating smallint CONSTRAINT task_rating_check CHECK (rating BETWEEN 1 AND 5),
  ADD COLUMN rating_comment text CONSTRAINT task_rating_comment_check CHECK (length(rating_comment) BETWEEN 1 AND 1000),
  ADD COLUMN rated_at timestamptz,
  ADD COLUMN rated_by uuid REFERENCES user_account (id),
  ADD CONSTRAINT task_rated_check CHECK (
    (rating IS NULL) = (rated_at IS NULL) AND (rating IS NULL) = (rated_by IS NULL)
    AND (rating IS NOT NULL OR rating_comment IS NULL) AND (rating IS NULL OR status = 'done'));
CREATE INDEX task_ranking_idx ON task (branch_id, finished_at) WHERE deleted_at IS NULL AND status = 'done';
CREATE OR REPLACE VIEW v_task WITH (security_invoker = true) AS SELECT * FROM task WHERE deleted_at IS NULL;

-- Pontos que a tarefa vale para quem fez: só a finalizada pontua.
CREATE FUNCTION app.task_score(t public.task) RETURNS numeric
LANGUAGE sql IMMUTABLE
SET search_path = ''
AS $$
  SELECT CASE WHEN t.status = 'done'
              THEN pg_catalog.round(t.points * CASE WHEN t.finished_late THEN 0.5 ELSE 1 END * COALESCE(t.rating, 5) / 5.0, 1)
              ELSE 0 END;
$$;

CREATE OR REPLACE FUNCTION app.task_json(t public.task) RETURNS jsonb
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
    'rating', t.rating, 'rating_comment', t.rating_comment, 'rated_at', t.rated_at,
    'rated_by_name', (SELECT u.name FROM public.user_account u WHERE u.id = t.rated_by), 'score', app.task_score(t),
    'cancel_reason', t.cancel_reason, 'cancelled_at', t.cancelled_at,
    'cancelled_by_name', (SELECT u.name FROM public.user_account u WHERE u.id = t.cancelled_by),
    'role_names', (SELECT COALESCE(pg_catalog.jsonb_agg(r.name ORDER BY pg_catalog.lower(r.name)), '[]'::jsonb) FROM public.role r WHERE r.id = ANY (t.role_ids)),
    'mine', t.started_by IS NOT DISTINCT FROM app.current_user_id(),
    'can_review', app.has_permission('tasks.review', t.branch_id),
    'files', COALESCE((SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                         'id', f.id, 'kind', f.kind, 'content_type', f.content_type, 'size', f.size, 'created_at', f.created_at) ORDER BY f.created_at, f.id)
                         FROM public.task_file f WHERE f.task_id = t.id AND f.deleted_at IS NULL), '[]'::jsonb));
$$;

CREATE OR REPLACE FUNCTION app.my_tasks() RETURNS jsonb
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
    -- O mês da pessoa: tarefas finalizadas e pontos (a sem avaliação conta com nota cheia).
    'month', (SELECT pg_catalog.jsonb_build_object('done', pg_catalog.count(*), 'points', COALESCE(pg_catalog.sum(app.task_score(t)), 0))
                FROM public.task t
               WHERE t.economic_group_id = v_group AND t.deleted_at IS NULL AND t.status = 'done' AND t.started_by = v_user
                 AND t.finished_at >= (pg_catalog.date_trunc('month', pg_catalog.now() AT TIME ZONE 'America/Sao_Paulo') AT TIME ZONE 'America/Sao_Paulo')),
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

-- Avalia (ou corrige a avaliação de) uma tarefa finalizada. Quem fez não avalia a própria tarefa.
CREATE FUNCTION app.rate_task(p_task_id uuid, p_rating integer, p_comment text) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_task public.task;
  v_comment text := NULLIF(pg_catalog.btrim(COALESCE(p_comment, '')), '');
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
  IF p_rating IS NULL OR p_rating NOT BETWEEN 1 AND 5 OR pg_catalog.length(v_comment) > 1000 THEN
    RAISE EXCEPTION 'A avaliação da tarefa é inválida.' USING ERRCODE = 'FA290', DETAIL = 'Nota de 1 a 5 e comentário de até 1000 caracteres.';
  END IF;
  IF v_task.status <> 'done' THEN
    RAISE EXCEPTION 'Só a tarefa finalizada pode ser avaliada.' USING ERRCODE = 'FA291', DETAIL = pg_catalog.format('task %s em %s.', p_task_id, v_task.status);
  END IF;
  IF v_task.started_by = app.current_user_id() THEN
    RAISE EXCEPTION 'Você não pode avaliar a tarefa que você mesmo fez.' USING ERRCODE = 'FA292', DETAIL = pg_catalog.format('task %s.', p_task_id);
  END IF;
  UPDATE public.task SET rating = p_rating, rating_comment = v_comment, rated_at = pg_catalog.now(), rated_by = app.current_user_id()
   WHERE id = v_task.id RETURNING * INTO v_task;
  RETURN app.task_json(v_task);
END;
$$;

-- Ranking do mês: pontos por pessoa nas filiais que o gerente acompanha. p_filters: {month
-- (aaaa-mm, padrão o mês atual), branch}. O mês é o da finalização, no horário de Brasília.
CREATE FUNCTION app.task_ranking(p_filters jsonb) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  f jsonb := COALESCE(p_filters, '{}'::jsonb);
  v_group uuid := app.current_user_group();
  v_branches uuid[] := app.permitted_branch_ids('tasks.review');
  v_month date;
  f_branch uuid;
  v_from timestamptz;
  v_to timestamptz;
BEGIN
  IF v_group IS NULL OR pg_catalog.cardinality(v_branches) = 0 THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.' USING ERRCODE = 'FA002', DETAIL = 'Ranking sem tasks.review.';
  END IF;
  BEGIN
    IF COALESCE(f ->> 'month', '') <> '' AND (f ->> 'month') !~ '^\d{4}-(0[1-9]|1[0-2])$' THEN
      RAISE EXCEPTION 'mês';
    END IF;
    v_month := COALESCE((NULLIF(f ->> 'month', '') || '-01')::date, pg_catalog.date_trunc('month', pg_catalog.now() AT TIME ZONE 'America/Sao_Paulo')::date);
    f_branch := NULLIF(f ->> 'branch', '')::uuid;
  EXCEPTION WHEN OTHERS THEN
    RAISE EXCEPTION 'Alguns dados informados são inválidos.' USING ERRCODE = 'FA005', DETAIL = 'Filtro do ranking.';
  END;
  v_from := v_month::timestamp AT TIME ZONE 'America/Sao_Paulo';
  v_to := (v_month + interval '1 month')::timestamp AT TIME ZONE 'America/Sao_Paulo';
  RETURN (
    WITH base AS (
      SELECT t FROM public.task t
       WHERE t.economic_group_id = v_group AND t.deleted_at IS NULL AND t.status = 'done' AND t.branch_id = ANY (v_branches)
         AND (f_branch IS NULL OR t.branch_id = f_branch) AND t.finished_at >= v_from AND t.finished_at < v_to
    ), people AS (
      SELECT (b.t).started_by AS user_id, pg_catalog.count(*) AS done,
             pg_catalog.count(*) FILTER (WHERE NOT (b.t).finished_late) AS on_time,
             pg_catalog.count(*) FILTER (WHERE (b.t).finished_late) AS late,
             pg_catalog.count((b.t).rating) AS rated, pg_catalog.round(pg_catalog.avg((b.t).rating), 1) AS average_rating,
             pg_catalog.sum(app.task_score(b.t)) AS points
        FROM base b GROUP BY (b.t).started_by
    )
    SELECT pg_catalog.jsonb_build_object(
      'month', pg_catalog.to_char(v_month, 'YYYY-MM'),
      'branches', (SELECT COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('id', b.id, 'name', b.name) ORDER BY b.name), '[]'::jsonb)
                     FROM public.branch b WHERE b.id = ANY (v_branches) AND b.deleted_at IS NULL),
      'unrated', (SELECT pg_catalog.count(*) FROM base b WHERE (b.t).rating IS NULL),
      'rows', COALESCE((
        SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                 'user_id', p.user_id, 'name', u.name, 'done', p.done, 'on_time', p.on_time, 'late', p.late, 'rated', p.rated,
                 'average_rating', p.average_rating, 'points', p.points)
                 ORDER BY p.points DESC, p.done DESC, pg_catalog.lower(u.name), p.user_id)
          FROM people p JOIN public.user_account u ON u.id = p.user_id), '[]'::jsonb))
  );
END;
$$;

REVOKE ALL ON ALL FUNCTIONS IN SCHEMA app FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.rate_task(uuid, integer, text), app.task_ranking(jsonb) TO farmaerp_app;
