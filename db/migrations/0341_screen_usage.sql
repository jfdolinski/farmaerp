-- Up Migration

-- Uso do sistema (pedido de 25/12/2026): quais telas os clientes abrem, quantas vezes e em qual
-- aplicativo, em Plataforma › Uso do sistema.
--
-- screen_usage guarda um contador por dia, e não uma linha por abertura: nada pode ser apagado
-- fisicamente, e uma linha por tela aberta cresceria sem fim. A linha é do dia (Brasília), do
-- aplicativo, da tela, da aba e de quem usou.
-- Só entra o código fixo da tela (na retaguarda, o caminho com o parâmetro no lugar do registro:
-- /vendas/[id]). O CHECK recusa número e identificador, então não há como gravar qual venda, cliente
-- ou produto foi aberto. A pessoa serve só para contar quantas usaram: nenhuma função devolve quem foi.
-- O administrador da plataforma dentro de um cliente não conta como uso dele (a API nem chama).

CREATE TABLE screen_usage (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  -- Dia do uso em Brasília; no PDV sem internet, o dia em que a tela foi aberta.
  usage_day date NOT NULL,
  app text NOT NULL CONSTRAINT screen_usage_app_check CHECK (app IN ('web', 'pdv', 'staff', 'display', 'print')),
  screen text NOT NULL CONSTRAINT screen_usage_screen_check CHECK (
    pg_catalog.char_length(screen) <= 100
    AND screen ~ '^(/|(/([a-z]+(-[a-z]+)*|\[[a-zA-Z]{1,30}\]))+|[a-z]+(-[a-z]+)*)$'),
  -- Aba aberta dentro da tela. Vazio: a própria tela, e é essa linha que conta as aberturas.
  tab text NOT NULL DEFAULT '' CONSTRAINT screen_usage_tab_check CHECK (
    pg_catalog.char_length(tab) <= 40 AND tab ~ '^([a-z]+(-[a-z]+)*)?$'),
  user_id uuid REFERENCES user_account (id),
  -- PDV e tela do cliente: de qual filial e terminal. A retaguarda não tem filial.
  branch_id uuid REFERENCES branch (id),
  terminal_id uuid REFERENCES terminal (id),
  opened_count integer NOT NULL CONSTRAINT screen_usage_opened_count_check CHECK (opened_count > 0),
  last_opened_at timestamptz NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid
);
CREATE UNIQUE INDEX screen_usage_key ON screen_usage
  (economic_group_id, usage_day, app, user_id, terminal_id, branch_id, screen, tab) NULLS NOT DISTINCT WHERE deleted_at IS NULL;
CREATE INDEX screen_usage_day_idx ON screen_usage (usage_day);
CREATE INDEX screen_usage_user_idx ON screen_usage (user_id, usage_day);
CALL app.apply_table_standard('public.screen_usage');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON screen_usage
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns(
    'economic_group_id', 'usage_day', 'app', 'screen', 'tab', 'user_id', 'branch_id', 'terminal_id', 'deleted_at');
-- A aplicação grava e lê só pelas funções abaixo.
CREATE POLICY screen_usage_select ON screen_usage FOR SELECT TO farmaerp_app USING (false);
CREATE VIEW v_screen_usage WITH (security_invoker = true) AS SELECT * FROM screen_usage WHERE deleted_at IS NULL;
GRANT SELECT ON screen_usage, v_screen_usage TO farmaerp_app;

-- Uma tela (ou aba) aberta por quem está com a sessão: retaguarda e Suri Equipe.
CREATE FUNCTION app.record_screen_usage(p_app text, p_screen text, p_tab text DEFAULT '') RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  me uuid := app.current_user_id();
  my_group uuid := app.current_user_group();
  today date := (pg_catalog.now() AT TIME ZONE 'America/Sao_Paulo')::date;
  v_tab text := COALESCE(p_tab, '');
BEGIN
  IF me IS NULL OR my_group IS NULL THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.' USING ERRCODE = 'FA002', DETAIL = 'Uso de tela sem usuário.';
  END IF;
  IF p_app IS NULL OR p_app NOT IN ('web', 'staff') OR p_screen IS NULL THEN
    RAISE EXCEPTION 'Alguns dados informados são inválidos.' USING ERRCODE = 'FA005', DETAIL = 'Uso de tela.';
  END IF;
  UPDATE public.screen_usage u
     SET opened_count = u.opened_count + 1, last_opened_at = pg_catalog.now()
   WHERE u.economic_group_id = my_group AND u.usage_day = today AND u.app = p_app AND u.user_id = me
     AND u.terminal_id IS NULL AND u.branch_id IS NULL AND u.screen = p_screen AND u.tab = v_tab AND u.deleted_at IS NULL;
  IF FOUND THEN RETURN; END IF;
  -- Telas e abas de verdade não passam de umas 200: o limite só segura uma chamada montada à mão.
  IF (SELECT pg_catalog.count(*) FROM public.screen_usage u WHERE u.user_id = me AND u.usage_day = today) >= 500 THEN RETURN; END IF;
  INSERT INTO public.screen_usage AS u (economic_group_id, usage_day, app, screen, tab, user_id, opened_count, last_opened_at)
  VALUES (my_group, today, p_app, p_screen, v_tab, me, 1, pg_catalog.now())
  ON CONFLICT (economic_group_id, usage_day, app, user_id, terminal_id, branch_id, screen, tab) WHERE deleted_at IS NULL
  DO UPDATE SET opened_count = u.opened_count + 1, last_opened_at = pg_catalog.now();
END;
$$;

-- Plataforma › Uso do sistema. Só números: aberturas, clientes, pessoas (quantidade) e a última vez.
-- O período anterior tem o mesmo tamanho e termina na véspera. p_group filtra telas e dias, não a
-- lista de clientes; p_app vale para tudo.
CREATE FUNCTION app.screen_usage_board(p_from date, p_to date, p_group uuid DEFAULT NULL, p_app text DEFAULT NULL)
RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  previous_from date;
BEGIN
  PERFORM app.require_platform_admin();
  IF p_from IS NULL OR p_to IS NULL OR p_to < p_from OR p_to - p_from > 366
     OR (p_app IS NOT NULL AND p_app NOT IN ('web', 'pdv', 'staff', 'display', 'print')) THEN
    RAISE EXCEPTION 'Alguns dados informados são inválidos.' USING ERRCODE = 'FA005', DETAIL = 'Filtros do uso do sistema.';
  END IF;
  previous_from := p_from - (p_to - p_from + 1);
  RETURN (
    WITH used AS MATERIALIZED (
      SELECT u.economic_group_id, u.usage_day, u.app, u.screen, u.tab, u.user_id, u.opened_count, u.last_opened_at
        FROM public.screen_usage u
       WHERE u.usage_day BETWEEN p_from AND p_to AND u.deleted_at IS NULL AND (p_app IS NULL OR u.app = p_app)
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
       WHERE u.usage_day BETWEEN previous_from AND p_from - 1 AND u.tab = '' AND u.deleted_at IS NULL AND (p_app IS NULL OR u.app = p_app)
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
                                   WHERE u.economic_group_id = g.id AND u.deleted_at IS NULL AND (p_app IS NULL OR u.app = p_app)
                                     AND u.usage_day = (SELECT pg_catalog.max(d.usage_day) FROM public.screen_usage d
                                                         WHERE d.economic_group_id = g.id AND d.deleted_at IS NULL AND (p_app IS NULL OR d.app = p_app))),
                 'days', COALESCE(t.days, 0),
                 'people', COALESCE(t.people, 0),
                 'opened', COALESCE(t.opened, 0),
                 'previous_opened', COALESCE(p.opened, 0),
                 'apps', COALESCE(b.apps, '{}'::jsonb)) ORDER BY COALESCE(t.opened, 0) DESC, g.name, g.id)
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
                 GROUP BY 1) d), '[]'::jsonb))
  );
END;
$$;

REVOKE ALL ON ALL FUNCTIONS IN SCHEMA app FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.record_screen_usage(text, text, text), app.screen_usage_board(date, date, uuid, text) TO farmaerp_app;
