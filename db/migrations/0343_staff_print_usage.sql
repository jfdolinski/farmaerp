-- Up Migration

-- Uso do sistema, terceira entrega: Suri Equipe e Suri Impressão.
--
-- O Suri Equipe usa a mesma função da retaguarda (app.record_screen_usage, app staff). O Suri Impressão
-- tem uma tela só e fica ligado sozinho: conta apenas os dias em que mandou sinal, uma linha por dia e
-- filial, à parte das telas abertas.

-- Igual à 0332, com o dia ligado.
CREATE OR REPLACE FUNCTION app.record_print_server_heartbeat(p_token_hash bytea, p_app_version text, p_printers text[]) RETURNS boolean
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  server public.print_server;
  today date := (pg_catalog.now() AT TIME ZONE 'America/Sao_Paulo')::date;
BEGIN
  UPDATE public.print_server p
     SET last_seen_at = pg_catalog.clock_timestamp(), app_version = p_app_version, printers = p_printers
   WHERE p.token_hash = p_token_hash AND p.deleted_at IS NULL
  RETURNING p.* INTO server;
  IF NOT FOUND THEN RETURN false; END IF;
  -- O sinal vem de minuto em minuto: só o primeiro do dia grava.
  IF NOT EXISTS (SELECT 1 FROM public.screen_usage u
                  WHERE u.economic_group_id = server.economic_group_id AND u.usage_day = today AND u.app = 'print'
                    AND u.user_id IS NULL AND u.terminal_id IS NULL AND u.branch_id = server.branch_id AND u.deleted_at IS NULL) THEN
    INSERT INTO public.screen_usage (economic_group_id, branch_id, usage_day, app, screen, opened_count, last_opened_at)
    VALUES (server.economic_group_id, server.branch_id, today, 'print', 'ligado', 1, pg_catalog.now())
    ON CONFLICT (economic_group_id, usage_day, app, user_id, terminal_id, branch_id, screen, tab) WHERE deleted_at IS NULL DO NOTHING;
  END IF;
  RETURN true;
END;
$$;

-- Igual à 0342, com o Suri Impressão à parte.
CREATE OR REPLACE FUNCTION app.screen_usage_board(p_from date, p_to date, p_group uuid DEFAULT NULL, p_app text DEFAULT NULL)
RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  previous_from date;
  -- O Suri Impressão ligado não é gente usando: sem filtro, fica fora das telas, dos dias e da última vez.
  v_apps text[] := CASE WHEN p_app IS NULL THEN ARRAY['web', 'pdv', 'staff', 'display'] ELSE ARRAY[p_app] END;
BEGIN
  PERFORM app.require_platform_admin();
  IF p_from IS NULL OR p_to IS NULL OR p_to < p_from OR p_to - p_from > 366
     OR (p_app IS NOT NULL AND p_app NOT IN ('web', 'pdv', 'staff', 'display', 'print')) THEN
    RAISE EXCEPTION 'Alguns dados informados são inválidos.' USING ERRCODE = 'FA005', DETAIL = 'Filtros do uso do sistema.';
  END IF;
  previous_from := p_from - (p_to - p_from + 1);
  RETURN (
    WITH used AS MATERIALIZED (
      SELECT u.economic_group_id, u.branch_id, u.usage_day, u.app, u.screen, u.tab, u.user_id, u.opened_count, u.last_opened_at
        FROM public.screen_usage u
       WHERE u.usage_day BETWEEN p_from AND p_to AND u.deleted_at IS NULL AND u.app = ANY (v_apps)
    ), by_app AS (
      SELECT x.economic_group_id, pg_catalog.jsonb_object_agg(x.app, x.opened) AS apps
        FROM (SELECT u.economic_group_id, u.app, pg_catalog.sum(u.opened_count) AS opened
                FROM used u WHERE u.tab = '' GROUP BY 1, 2) x
       GROUP BY 1
    ), totals AS (
      SELECT u.economic_group_id, pg_catalog.count(DISTINCT u.usage_day) AS days, pg_catalog.count(DISTINCT u.user_id) AS people,
             pg_catalog.sum(u.opened_count) FILTER (WHERE u.tab = '') AS opened
        FROM used u GROUP BY 1
    ), previous AS (
      SELECT u.economic_group_id, pg_catalog.sum(u.opened_count) AS opened
        FROM public.screen_usage u
       WHERE u.usage_day BETWEEN previous_from AND p_from - 1 AND u.tab = '' AND u.deleted_at IS NULL AND u.app = ANY (v_apps)
       GROUP BY 1
    )
    SELECT pg_catalog.jsonb_build_object(
      'from', p_from,
      'to', p_to,
      'previous_from', previous_from,
      'previous_to', p_from - 1,
      -- Primeiro dia com contagem: antes dele não há com o que comparar.
      'since', (SELECT pg_catalog.min(u.usage_day) FROM public.screen_usage u),
      'clients', COALESCE((
        SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                 'group_id', g.id,
                 'name', g.name,
                 -- A última vez não depende do período: mostra há quanto tempo o cliente não usa.
                 'last_used_at', (SELECT pg_catalog.max(u.last_opened_at) FROM public.screen_usage u
                                   WHERE u.economic_group_id = g.id AND u.deleted_at IS NULL AND u.app = ANY (v_apps)
                                     AND u.usage_day = (SELECT pg_catalog.max(d.usage_day) FROM public.screen_usage d
                                                         WHERE d.economic_group_id = g.id AND d.deleted_at IS NULL AND d.app = ANY (v_apps))),
                 'days', COALESCE(t.days, 0),
                 'people', COALESCE(t.people, 0),
                 'opened', COALESCE(t.opened, 0),
                 'previous_opened', COALESCE(p.opened, 0),
                 'apps', COALESCE(b.apps, '{}'::jsonb),
                 'print_days', (SELECT pg_catalog.count(DISTINCT u.usage_day) FROM public.screen_usage u
                                 WHERE u.economic_group_id = g.id AND u.usage_day BETWEEN p_from AND p_to
                                   AND u.app = 'print' AND u.deleted_at IS NULL)) ORDER BY COALESCE(t.opened, 0) DESC, g.name, g.id)
          FROM public.economic_group g
          LEFT JOIN totals t ON t.economic_group_id = g.id
          LEFT JOIN previous p ON p.economic_group_id = g.id
          LEFT JOIN by_app b ON b.economic_group_id = g.id
         WHERE g.deleted_at IS NULL), '[]'::jsonb),
      'screens', COALESCE((
        SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                 'app', s.app, 'screen', s.screen, 'tab', s.tab, 'opened', s.opened, 'clients', s.clients,
                 'people', s.people, 'last_opened_at', s.last_opened_at) ORDER BY s.opened DESC, s.app, s.screen, s.tab)
          FROM (SELECT u.app, u.screen, u.tab, pg_catalog.sum(u.opened_count) AS opened,
                       pg_catalog.count(DISTINCT u.economic_group_id) AS clients, pg_catalog.count(DISTINCT u.user_id) AS people,
                       pg_catalog.max(u.last_opened_at) AS last_opened_at
                  FROM used u WHERE p_group IS NULL OR u.economic_group_id = p_group
                 GROUP BY 1, 2, 3) s), '[]'::jsonb),
      'days', COALESCE((
        SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('day', d.usage_day, 'opened', d.opened, 'people', d.people) ORDER BY d.usage_day)
          FROM (SELECT u.usage_day, COALESCE(pg_catalog.sum(u.opened_count) FILTER (WHERE u.tab = ''), 0) AS opened,
                       pg_catalog.count(DISTINCT u.user_id) AS people
                  FROM used u WHERE p_group IS NULL OR u.economic_group_id = p_group
                 GROUP BY 1) d), '[]'::jsonb),
      -- Só com o cliente escolhido. A retaguarda não tem filial e fica fora.
      'branches', COALESCE((
        SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                 'branch_id', x.branch_id, 'name', br.name, 'app', x.app, 'opened', x.opened, 'people', x.people,
                 'days', x.days, 'last_opened_at', x.last_opened_at) ORDER BY br.name, x.app)
          FROM (SELECT u.branch_id, u.app, pg_catalog.sum(u.opened_count) FILTER (WHERE u.tab = '') AS opened,
                       pg_catalog.count(DISTINCT u.user_id) AS people, pg_catalog.count(DISTINCT u.usage_day) AS days,
                       pg_catalog.max(u.last_opened_at) AS last_opened_at
                  FROM used u WHERE u.economic_group_id = p_group AND u.branch_id IS NOT NULL
                 GROUP BY 1, 2) x
          JOIN public.branch br ON br.id = x.branch_id), '[]'::jsonb))
  );
END;
$$;

REVOKE ALL ON ALL FUNCTIONS IN SCHEMA app FROM PUBLIC;
