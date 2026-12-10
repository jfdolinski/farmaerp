-- Ranking das tarefas aberto para toda a equipe. Cada pessoa vê posição, nome, tarefas finalizadas e
-- pontos nas filiais que acessa; atrasos, notas e pendências de avaliação continuam só com quem
-- acompanha as tarefas (tasks.review). p_filters: {month (aaaa-mm, padrão o mês atual), branch}.
CREATE OR REPLACE FUNCTION app.task_ranking(p_filters jsonb) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  f jsonb := COALESCE(p_filters, '{}'::jsonb);
  v_group uuid := app.current_user_group();
  v_user uuid := app.current_user_id();
  v_review uuid[] := app.permitted_branch_ids('tasks.review');
  v_branches uuid[];
  v_detailed boolean;
  v_month date;
  f_branch uuid;
  v_from timestamptz;
  v_to timestamptz;
BEGIN
  IF v_group IS NULL OR v_user IS NULL THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.' USING ERRCODE = 'FA002', DETAIL = 'Ranking sem usuário.';
  END IF;
  -- Filiais do ranking: as que a pessoa acessa e as que ela acompanha como gerente.
  SELECT COALESCE(pg_catalog.array_agg(DISTINCT x), '{}') INTO v_branches
    FROM pg_catalog.unnest(app.allowed_branch_ids() || v_review) AS x;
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
  -- Atrasos e notas dos colegas só aparecem quando todas as filiais do recorte são acompanhadas pela pessoa.
  v_detailed := pg_catalog.cardinality(v_review) > 0
                AND CASE WHEN f_branch IS NULL THEN v_branches <@ v_review ELSE f_branch = ANY (v_review) END;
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
      'detailed', v_detailed, 'me', v_user,
      'unrated', CASE WHEN v_detailed THEN (SELECT pg_catalog.count(*) FROM base b WHERE (b.t).rating IS NULL) ELSE 0 END,
      'rows', COALESCE((
        SELECT pg_catalog.jsonb_agg(
                 pg_catalog.jsonb_build_object('user_id', p.user_id, 'name', u.name, 'done', p.done, 'points', p.points)
                 || CASE WHEN v_detailed
                         THEN pg_catalog.jsonb_build_object('on_time', p.on_time, 'late', p.late, 'rated', p.rated, 'average_rating', p.average_rating)
                         ELSE '{}'::jsonb END
                 ORDER BY p.points DESC, p.done DESC, pg_catalog.lower(u.name), p.user_id)
          FROM people p JOIN public.user_account u ON u.id = p.user_id), '[]'::jsonb))
  );
END;
$$;

REVOKE ALL ON ALL FUNCTIONS IN SCHEMA app FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.task_ranking(jsonb) TO farmaerp_app;
