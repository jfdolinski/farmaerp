-- Monitoramento das rotinas automáticas da plataforma e rotinas de manutenção uma vez ao dia, de madrugada.
--
-- 1. routine: cada rotina automática da API. A diária tem a hora de Brasília em que roda (run_at); a
--    contínua é uma fila que continua respondendo na hora (e-mail, notas, tarefas).
-- 2. routine_run: uma linha por execução, com quando começou e terminou, a origem (automática ou
--    manual), a situação e quantos registros foram lidos, alterados e recusados. A rotina contínua só
--    grava a rodada que fez alguma coisa ou falhou; o sinal de vida fica em routine.last_seen_at.
-- 3. A rotina diária pergunta ao banco se é a hora (app.routine_claim): uma vez por dia, a partir de
--    run_at. Se a API estava fora do ar na hora, roda quando ela voltar. Falhou: tenta de novo depois
--    de 30 minutos, até 3 vezes no dia.
-- 4. A lista do Catálogo e as tabelas de NCM e NBS deixam de contar horas desde a última busca: a da
--    rotina vale uma vez por dia (data de Brasília).
-- A tela (Plataforma › Rotinas) lê tudo por app.routine_board, só para o administrador da plataforma.

CREATE TABLE routine (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  code text NOT NULL CONSTRAINT routine_code_check CHECK (code ~ '^[a-z][a-z0-9_]{1,39}$'),
  kind text NOT NULL CONSTRAINT routine_kind_check CHECK (kind IN ('daily', 'continuous')),
  -- Hora de Brasília a partir da qual a rotina diária roda.
  run_at time,
  -- Última vez que a API passou pela rotina, mesmo sem nada a fazer.
  last_seen_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid,
  CONSTRAINT routine_run_at_check CHECK ((kind = 'daily') = (run_at IS NOT NULL))
);
CREATE UNIQUE INDEX routine_code_key ON routine (code) WHERE deleted_at IS NULL;
CALL app.apply_table_standard('public.routine');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON routine
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns('code', 'deleted_at');
-- A aplicação lê e grava só pelas funções abaixo.
CREATE POLICY routine_select ON routine FOR SELECT TO farmaerp_app USING (false);
CREATE VIEW v_routine WITH (security_invoker = true) AS SELECT * FROM routine WHERE deleted_at IS NULL;
GRANT SELECT ON routine, v_routine TO farmaerp_app;

CREATE TABLE routine_run (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  routine_id uuid NOT NULL REFERENCES routine (id),
  trigger text NOT NULL CONSTRAINT routine_run_trigger_check CHECK (trigger IN ('schedule', 'manual')),
  -- ok: fez alterações; idle: rodou e não havia o que fazer; failed: não terminou.
  status text NOT NULL DEFAULT 'running' CONSTRAINT routine_run_status_check CHECK (status IN ('running', 'ok', 'idle', 'failed')),
  started_at timestamptz NOT NULL DEFAULT now(),
  finished_at timestamptz,
  read_count integer CONSTRAINT routine_run_read_count_check CHECK (read_count >= 0),
  changed_count integer CONSTRAINT routine_run_changed_count_check CHECK (changed_count >= 0),
  failed_count integer CONSTRAINT routine_run_failed_count_check CHECK (failed_count >= 0),
  error_code text CONSTRAINT routine_run_error_code_check CHECK (error_code ~ '^FA[0-9]{3}$'),
  -- Detalhe técnico, sem dado pessoal.
  message text CONSTRAINT routine_run_message_check CHECK (length(message) <= 500),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid,
  CONSTRAINT routine_run_finished_check CHECK ((status = 'running') = (finished_at IS NULL))
);
CREATE INDEX routine_run_routine_idx ON routine_run (routine_id, started_at DESC);
CREATE INDEX routine_run_started_idx ON routine_run (started_at DESC);
CALL app.apply_table_standard('public.routine_run');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON routine_run
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns('routine_id', 'trigger', 'started_at', 'deleted_at');
CREATE POLICY routine_run_select ON routine_run FOR SELECT TO farmaerp_app USING (false);
CREATE VIEW v_routine_run WITH (security_invoker = true) AS SELECT * FROM routine_run WHERE deleted_at IS NULL;
GRANT SELECT ON routine_run, v_routine_run TO farmaerp_app;

-- As rotinas de manutenção rodam de madrugada, uma depois da outra; as filas continuam contínuas.
INSERT INTO routine (code, kind, run_at) VALUES
  ('catalog_products', 'daily', '02:00'),
  ('catalog_images', 'daily', '02:20'),
  ('catalog_fiscal_tables', 'daily', '02:40'),
  ('customer_abc', 'daily', '03:00'),
  ('pdv_habits', 'daily', '03:10'),
  ('scheduled_expenses', 'daily', '03:20'),
  ('support_files', 'daily', '03:30'),
  ('signup_purge', 'daily', '03:40'),
  ('catalog_requests', 'continuous', NULL),
  ('sale_mail', 'continuous', NULL),
  ('correction_mail', 'continuous', NULL),
  ('signup_mail', 'continuous', NULL),
  ('mail_inbox', 'continuous', NULL),
  ('push', 'continuous', NULL),
  ('tasks', 'continuous', NULL),
  ('imports', 'continuous', NULL),
  ('nfce_resend', 'continuous', NULL),
  ('dfe', 'continuous', NULL),
  ('sngpc', 'continuous', NULL),
  ('pbm', 'continuous', NULL),
  ('flow_orders', 'continuous', NULL),
  ('flow_delivery', 'continuous', NULL),
  ('dashboard', 'continuous', NULL),
  ('scheduled_prices', 'continuous', NULL),
  ('purchase_content', 'continuous', NULL);

-- As funções de gravação só valem dentro da rotina da API (sem usuário, com o contexto da rotina).
CREATE FUNCTION app.require_routine_worker() RETURNS void
LANGUAGE plpgsql STABLE
SET search_path = ''
AS $$
BEGIN
  IF app.current_user_id() IS NOT NULL OR COALESCE(pg_catalog.current_setting('app.worker', true), '') <> 'routines' THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.'
      USING ERRCODE = 'FA002', DETAIL = 'Função do registro das rotinas chamada fora dele.';
  END IF;
END;
$$;

CREATE FUNCTION app.routine_by_code(p_code text) RETURNS public.routine
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  target public.routine;
BEGIN
  SELECT * INTO target FROM public.routine r WHERE r.code = p_code AND r.deleted_at IS NULL;
  IF target.id IS NULL THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.' USING ERRCODE = 'FA006', DETAIL = 'routine.';
  END IF;
  RETURN target;
END;
$$;

-- Dia de Brasília de um momento.
CREATE FUNCTION app.routine_day(p_at timestamptz) RETURNS date
LANGUAGE sql IMMUTABLE
SET search_path = ''
AS $$ SELECT (p_at AT TIME ZONE 'America/Sao_Paulo')::date $$;

-- Sinal de vida da rotina (a API chama no máximo a cada poucos minutos).
CREATE FUNCTION app.routine_seen(p_code text) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  PERFORM app.require_routine_worker();
  UPDATE public.routine SET last_seen_at = pg_catalog.now() WHERE id = (app.routine_by_code(p_code)).id;
END;
$$;

-- A rotina diária pergunta se é a hora; a manual ("Executar agora") sempre pode, se não houver outra
-- rodando. Devolve o id da execução aberta, ou NULL quando não é para rodar agora.
CREATE FUNCTION app.routine_claim(p_code text, p_trigger text, p_now timestamptz DEFAULT now()) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  target public.routine;
  today date := app.routine_day(p_now);
  run_id uuid;
BEGIN
  PERFORM app.require_routine_worker();
  IF p_trigger NOT IN ('schedule', 'manual') THEN
    RAISE EXCEPTION 'Alguns dados informados são inválidos.' USING ERRCODE = 'FA005', DETAIL = 'Origem da execução da rotina.';
  END IF;
  target := app.routine_by_code(p_code);
  IF target.kind <> 'daily' THEN
    RAISE EXCEPTION 'Alguns dados informados são inválidos.' USING ERRCODE = 'FA005', DETAIL = 'Rotina contínua não tem execução marcada.';
  END IF;
  PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtext('routine:' || target.code));
  UPDATE public.routine SET last_seen_at = p_now WHERE id = target.id;
  -- Execução que ficou pela metade (a API caiu no meio) vira falha.
  UPDATE public.routine_run SET status = 'failed', finished_at = p_now, message = 'Interrompida.'
   WHERE routine_id = target.id AND status = 'running' AND started_at < p_now - interval '2 hours';
  IF EXISTS (SELECT 1 FROM public.routine_run r WHERE r.routine_id = target.id AND r.status = 'running') THEN
    RETURN NULL;
  END IF;
  IF p_trigger = 'schedule' THEN
    IF (p_now AT TIME ZONE 'America/Sao_Paulo')::time < target.run_at THEN
      RETURN NULL;
    END IF;
    -- Já rodou hoje (pela rotina ou por alguém): só amanhã.
    IF EXISTS (
      SELECT 1 FROM public.routine_run r
       WHERE r.routine_id = target.id AND r.status IN ('ok', 'idle') AND app.routine_day(r.started_at) = today
    ) THEN
      RETURN NULL;
    END IF;
    -- Falhou: espera 30 minutos (do começo da tentativa) e desiste depois de 3 tentativas da rotina no dia.
    IF EXISTS (
      SELECT 1 FROM public.routine_run r
       WHERE r.routine_id = target.id AND r.status = 'failed' AND r.started_at > p_now - interval '30 minutes'
    ) OR (
      SELECT pg_catalog.count(*) FROM public.routine_run r
       WHERE r.routine_id = target.id AND r.status = 'failed' AND r.trigger = 'schedule' AND app.routine_day(r.started_at) = today
    ) >= 3 THEN
      RETURN NULL;
    END IF;
  END IF;
  INSERT INTO public.routine_run (routine_id, trigger, started_at) VALUES (target.id, p_trigger, p_now) RETURNING id INTO run_id;
  RETURN run_id;
END;
$$;

-- Números de uma execução: {read, changed, failed}, todos opcionais.
CREATE FUNCTION app.routine_count(p_counts jsonb, p_key text) RETURNS integer
LANGUAGE sql IMMUTABLE
SET search_path = ''
AS $$
  SELECT CASE WHEN pg_catalog.jsonb_typeof(p_counts -> p_key) = 'number'
              THEN GREATEST(0, LEAST(2147483647, pg_catalog.round((p_counts ->> p_key)::numeric)))::integer END
$$;

-- Fecha a execução aberta por app.routine_claim. Sem falha, a situação sai dos números: alterou ou
-- recusou algo é "ok"; nada é "idle".
CREATE FUNCTION app.routine_finish(p_run_id uuid, p_failed boolean, p_counts jsonb, p_error_code text, p_message text) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  counts jsonb := COALESCE(p_counts, '{}'::jsonb);
BEGIN
  PERFORM app.require_routine_worker();
  UPDATE public.routine_run r
     SET status = CASE WHEN p_failed THEN 'failed'
                       WHEN COALESCE(app.routine_count(counts, 'changed'), 0) + COALESCE(app.routine_count(counts, 'failed'), 0) > 0 THEN 'ok'
                       ELSE 'idle' END,
         finished_at = pg_catalog.clock_timestamp(),
         read_count = app.routine_count(counts, 'read'),
         changed_count = app.routine_count(counts, 'changed'),
         failed_count = app.routine_count(counts, 'failed'),
         error_code = CASE WHEN p_error_code ~ '^FA[0-9]{3}$' THEN p_error_code END,
         message = NULLIF(pg_catalog.left(pg_catalog.btrim(COALESCE(p_message, '')), 500), '')
   WHERE r.id = p_run_id AND r.status = 'running';
  IF NOT FOUND THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.' USING ERRCODE = 'FA006', DETAIL = 'routine_run.';
  END IF;
END;
$$;

-- Rodada de uma rotina contínua que fez alguma coisa ou falhou: uma linha já fechada.
CREATE FUNCTION app.routine_record(p_code text, p_started_at timestamptz, p_failed boolean, p_counts jsonb, p_error_code text, p_message text)
RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  target public.routine;
  counts jsonb := COALESCE(p_counts, '{}'::jsonb);
  finished timestamptz := pg_catalog.clock_timestamp();
  run_id uuid;
BEGIN
  PERFORM app.require_routine_worker();
  target := app.routine_by_code(p_code);
  UPDATE public.routine SET last_seen_at = finished WHERE id = target.id;
  INSERT INTO public.routine_run (routine_id, trigger, status, started_at, finished_at, read_count, changed_count, failed_count, error_code, message)
  VALUES (
    target.id, 'schedule',
    CASE WHEN p_failed THEN 'failed'
         WHEN COALESCE(app.routine_count(counts, 'changed'), 0) + COALESCE(app.routine_count(counts, 'failed'), 0) > 0 THEN 'ok'
         ELSE 'idle' END,
    LEAST(COALESCE(p_started_at, finished), finished), finished,
    app.routine_count(counts, 'read'), app.routine_count(counts, 'changed'), app.routine_count(counts, 'failed'),
    CASE WHEN p_error_code ~ '^FA[0-9]{3}$' THEN p_error_code END,
    NULLIF(pg_catalog.left(pg_catalog.btrim(COALESCE(p_message, '')), 500), '')
  ) RETURNING id INTO run_id;
  RETURN run_id;
END;
$$;

-- A tela Plataforma › Rotinas: a situação de cada rotina e as execuções do período (as 2.000 mais
-- recentes). p_code e p_status filtram só a lista de execuções.
CREATE FUNCTION app.routine_board(p_from date, p_to date, p_code text DEFAULT NULL, p_status text DEFAULT NULL, p_now timestamptz DEFAULT now())
RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  today date := app.routine_day(p_now);
  clock time := (p_now AT TIME ZONE 'America/Sao_Paulo')::time;
  v_from date := COALESCE(p_from, today);
  v_to date := COALESCE(p_to, today);
BEGIN
  PERFORM app.require_platform_admin();
  IF v_to < v_from OR v_to - v_from > 366 OR (p_status IS NOT NULL AND p_status NOT IN ('running', 'ok', 'idle', 'failed')) THEN
    RAISE EXCEPTION 'Alguns dados informados são inválidos.' USING ERRCODE = 'FA005', DETAIL = 'Filtros das rotinas.';
  END IF;
  RETURN pg_catalog.jsonb_build_object(
    'now', p_now,
    'from', v_from,
    'to', v_to,
    'routines', COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
               'code', r.code,
               'kind', r.kind,
               'run_at', pg_catalog.to_char(r.run_at, 'HH24:MI'),
               'last_seen_at', r.last_seen_at,
               'last_run', (SELECT pg_catalog.jsonb_build_object('status', x.status, 'trigger', x.trigger, 'started_at', x.started_at,
                                     'finished_at', x.finished_at, 'changed', x.changed_count, 'message', x.message)
                              FROM public.routine_run x WHERE x.routine_id = r.id AND x.deleted_at IS NULL
                             ORDER BY x.started_at DESC LIMIT 1),
               'last_ok_at', (SELECT pg_catalog.max(x.started_at) FROM public.routine_run x
                               WHERE x.routine_id = r.id AND x.deleted_at IS NULL AND x.status IN ('ok', 'idle')),
               'runs_today', t.runs,
               'failed_today', t.failed,
               'done_today', t.done,
               -- Diária: passou uma hora da marcada e ainda não rodou hoje.
               'late', r.kind = 'daily' AND NOT t.done AND clock >= r.run_at AND clock - r.run_at > interval '1 hour',
               -- Contínua: a API não passa por ela há mais de 2 horas (a mais espaçada roda de hora em hora) ou nunca passou.
               'silent', r.kind = 'continuous' AND (r.last_seen_at IS NULL OR r.last_seen_at < p_now - interval '2 hours'),
               'next_run_at', CASE WHEN r.kind = 'daily' THEN
                   ((CASE WHEN t.done THEN today + 1 ELSE today END + r.run_at) AT TIME ZONE 'America/Sao_Paulo') END
             ) ORDER BY r.kind DESC, r.run_at, r.code)
        FROM public.routine r
        CROSS JOIN LATERAL (
          SELECT pg_catalog.count(*)::integer AS runs,
                 (pg_catalog.count(*) FILTER (WHERE x.status = 'failed'))::integer AS failed,
                 COALESCE(pg_catalog.bool_or(x.status IN ('ok', 'idle')), false) AS done
            FROM public.routine_run x
           WHERE x.routine_id = r.id AND x.deleted_at IS NULL
             AND x.started_at >= (today::timestamp AT TIME ZONE 'America/Sao_Paulo')
             AND x.started_at < ((today + 1)::timestamp AT TIME ZONE 'America/Sao_Paulo')
        ) t
       WHERE r.deleted_at IS NULL
    ), '[]'::jsonb),
    'runs', COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.to_jsonb(x) ORDER BY x.started_at DESC)
        FROM (
          SELECT run.id, r.code, r.kind, run.trigger, run.status, run.started_at, run.finished_at,
                 run.read_count, run.changed_count, run.failed_count, run.error_code, run.message
            FROM public.routine_run run JOIN public.routine r ON r.id = run.routine_id
           WHERE run.deleted_at IS NULL
             AND run.started_at >= (v_from::timestamp AT TIME ZONE 'America/Sao_Paulo')
             AND run.started_at < ((v_to + 1)::timestamp AT TIME ZONE 'America/Sao_Paulo')
             AND (p_code IS NULL OR r.code = p_code)
             AND (p_status IS NULL OR run.status = p_status)
           ORDER BY run.started_at DESC LIMIT 2000
        ) x
    ), '[]'::jsonb)
  );
END;
$$;

REVOKE ALL ON FUNCTION app.require_routine_worker(), app.routine_by_code(text), app.routine_day(timestamptz), app.routine_seen(text),
  app.routine_claim(text, text, timestamptz), app.routine_count(jsonb, text), app.routine_finish(uuid, boolean, jsonb, text, text),
  app.routine_record(text, timestamptz, boolean, jsonb, text, text), app.routine_board(date, date, text, text, timestamptz) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.routine_seen(text), app.routine_claim(text, text, timestamptz),
  app.routine_finish(uuid, boolean, jsonb, text, text), app.routine_record(text, timestamptz, boolean, jsonb, text, text),
  app.routine_board(date, date, text, text, timestamptz) TO farmaerp_app;

-- ===== Catálogo: a busca da rotina vale uma vez por dia (data de Brasília), sem contar horas =====

CREATE OR REPLACE FUNCTION app.catalog_sync_start(p_trigger text, p_branch_id uuid) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  run_id uuid;
BEGIN
  PERFORM app.require_catalog_worker();
  PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtext('catalog_sync'));
  -- Cópia que ficou pela metade (a API caiu no meio) vira falha.
  UPDATE public.catalog_sync_run SET status = 'failed', finished_at = pg_catalog.now(), message = 'Interrompida.'
   WHERE status = 'running' AND started_at < pg_catalog.now() - interval '30 minutes';
  IF EXISTS (SELECT 1 FROM public.catalog_sync_run WHERE status = 'running') THEN
    RETURN NULL;
  END IF;
  -- Uma vez ao dia: a da rotina não busca a lista de novo se alguma busca já deu certo hoje.
  IF p_trigger = 'schedule' AND EXISTS (
    SELECT 1 FROM public.catalog_sync_run r
     WHERE r.status IN ('updated', 'unchanged') AND app.routine_day(r.started_at) = app.routine_day(pg_catalog.now())
  ) THEN
    RETURN NULL;
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.branch_catalog_key k WHERE k.branch_id = p_branch_id AND k.deleted_at IS NULL) THEN
    RAISE EXCEPTION 'A ligação com o Catálogo não está configurada.' USING ERRCODE = 'FA228', DETAIL = 'Filial sem chave do Catálogo.';
  END IF;
  INSERT INTO public.catalog_sync_run (trigger, branch_id) VALUES (p_trigger, p_branch_id) RETURNING id INTO run_id;
  RETURN pg_catalog.jsonb_build_object(
    'runId', run_id,
    -- A rodada do dia pula o produto sem estoque: a manual, que atualiza todos, só aceita "sem mudança"
    -- em relação à manual anterior.
    'etag', (SELECT r.etag FROM public.catalog_sync_run r WHERE r.status IN ('updated', 'unchanged') AND r.etag IS NOT NULL
                AND (p_trigger = 'schedule' OR r.trigger = 'manual')
              ORDER BY r.started_at DESC LIMIT 1),
    -- Impressão digital dos itens a atualizar (o resto da lista é descartado): na manual, todos os
    -- guardados; na do dia, só os vinculados a produto com estoque ou a serviço.
    'hashes', COALESCE((
      SELECT pg_catalog.jsonb_object_agg(cp.source_key, cp.external_hash) FROM public.catalog_product cp
       WHERE cp.source_key LIKE 'catalogo:%' AND cp.deleted_at IS NULL AND cp.external_removed_at IS NULL
         AND (p_trigger = 'manual' OR EXISTS (
           SELECT 1 FROM public.product p
            WHERE p.catalog_product_id = cp.id AND p.deleted_at IS NULL
              AND (cp.tax_type = 'service' OR p.kind = 'service' OR app.product_in_stock(p.id))))
    ), '{}'::jsonb)
  );
END;
$$;

CREATE OR REPLACE FUNCTION app.fiscal_download_start(p_kind text, p_trigger text) RETURNS boolean
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  row public.fiscal_table_download;
BEGIN
  PERFORM app.require_catalog_worker();
  IF p_kind NOT IN ('ncm', 'nbs') OR p_trigger NOT IN ('schedule', 'manual') THEN
    RAISE EXCEPTION 'Alguns dados informados são inválidos.' USING ERRCODE = 'FA005', DETAIL = 'Download das tabelas fiscais.';
  END IF;
  INSERT INTO public.fiscal_table_download (kind, status, started_at, finished_at)
  VALUES (p_kind, 'failed', pg_catalog.now(), pg_catalog.now())
  ON CONFLICT (kind) WHERE deleted_at IS NULL DO NOTHING;
  SELECT * INTO row FROM public.fiscal_table_download d WHERE d.kind = p_kind AND d.deleted_at IS NULL FOR UPDATE;
  IF row.status = 'running' AND row.started_at > pg_catalog.now() - interval '30 minutes' THEN
    RETURN false;
  END IF;
  -- Uma vez ao dia: a da rotina não baixa de novo a tabela que já veio inteira hoje.
  IF p_trigger = 'schedule' AND app.routine_day(row.last_ok_at) = app.routine_day(pg_catalog.now()) THEN
    RETURN false;
  END IF;
  UPDATE public.fiscal_table_download SET status = 'running', started_at = pg_catalog.now(), finished_at = NULL, message = NULL
   WHERE id = row.id;
  RETURN true;
END;
$$;
