-- Up Migration

-- Consultas lentas (organização do projeto, 26/12/2026): Plataforma › Consultas lentas mostra quais
-- rotas da API passaram de 1 segundo com os dados de verdade de cada cliente.
--
-- slow_request guarda um contador por dia, cliente e rota, e não uma linha por requisição: nada pode
-- ser apagado fisicamente, e uma linha por requisição cresceria sem fim (o mesmo desenho de
-- screen_usage). Só entra o modelo da rota, como está no código (/admin/purchase-invoices/:id/prices):
-- nunca o endereço chamado, os parâmetros nem quem chamou. O CHECK recusa identificador e número longo.

CREATE TABLE slow_request (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  -- Dia em Brasília.
  slow_day date NOT NULL,
  method text NOT NULL CONSTRAINT slow_request_method_check CHECK (method IN ('GET', 'POST', 'PUT', 'PATCH', 'DELETE')),
  route text NOT NULL CONSTRAINT slow_request_route_check CHECK (
    pg_catalog.char_length(route) <= 150
    AND route ~ '^(/(:?[a-zA-Z]+([-_.][a-zA-Z]+)*))+$'),
  request_count integer NOT NULL CONSTRAINT slow_request_request_count_check CHECK (request_count > 0),
  total_ms bigint NOT NULL CONSTRAINT slow_request_total_ms_check CHECK (total_ms > 0),
  max_ms integer NOT NULL CONSTRAINT slow_request_max_ms_check CHECK (max_ms > 0),
  last_at timestamptz NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid
);
CREATE UNIQUE INDEX slow_request_key ON slow_request (economic_group_id, slow_day, method, route) WHERE deleted_at IS NULL;
CREATE INDEX slow_request_day_idx ON slow_request (slow_day);
CALL app.apply_table_standard('public.slow_request');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON slow_request
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns('economic_group_id', 'slow_day', 'method', 'route', 'deleted_at');
-- A aplicação grava e lê só pelas funções abaixo.
CREATE POLICY slow_request_select ON slow_request FOR SELECT TO farmaerp_app USING (false);
CREATE VIEW v_slow_request WITH (security_invoker = true) AS SELECT * FROM slow_request WHERE deleted_at IS NULL;
GRANT SELECT ON slow_request, v_slow_request TO farmaerp_app;

-- Uma requisição lenta de quem está com a sessão (ou do terminal). Sem cliente identificado, não grava.
CREATE FUNCTION app.record_slow_request(p_method text, p_route text, p_ms integer) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  my_group uuid := COALESCE(
    app.current_user_group(),
    (SELECT c.economic_group_id FROM public.terminal t
       JOIN public.branch b ON b.id = t.branch_id
       JOIN public.company c ON c.id = b.company_id
      WHERE t.id = app.current_terminal_id()));
  today date := (pg_catalog.now() AT TIME ZONE 'America/Sao_Paulo')::date;
  -- Um tempo absurdo (relógio errado) não estraga a média: o teto é o corte da API, 2 minutos.
  v_ms integer := LEAST(p_ms, 120000);
BEGIN
  IF my_group IS NULL THEN
    RETURN;
  END IF;
  IF p_method IS NULL OR p_route IS NULL OR p_ms IS NULL OR p_ms <= 0 THEN
    RAISE EXCEPTION 'Alguns dados informados são inválidos.' USING ERRCODE = 'FA005', DETAIL = 'Requisição lenta.';
  END IF;
  -- As rotas do código são umas centenas: o limite só segura uma chamada montada à mão.
  IF NOT EXISTS (SELECT 1 FROM public.slow_request s
                  WHERE s.economic_group_id = my_group AND s.slow_day = today AND s.method = p_method AND s.route = p_route AND s.deleted_at IS NULL)
     AND (SELECT pg_catalog.count(*) FROM public.slow_request s WHERE s.economic_group_id = my_group AND s.slow_day = today) >= 1000 THEN
    RETURN;
  END IF;
  INSERT INTO public.slow_request AS s (economic_group_id, slow_day, method, route, request_count, total_ms, max_ms, last_at)
  VALUES (my_group, today, p_method, p_route, 1, v_ms, v_ms, pg_catalog.now())
  ON CONFLICT (economic_group_id, slow_day, method, route) WHERE deleted_at IS NULL
  DO UPDATE SET request_count = s.request_count + 1, total_ms = s.total_ms + EXCLUDED.total_ms,
                max_ms = GREATEST(s.max_ms, EXCLUDED.max_ms), last_at = pg_catalog.now();
END;
$$;

-- Plataforma › Consultas lentas: por rota (as piores primeiro) e por cliente. p_group filtra as rotas.
CREATE FUNCTION app.slow_request_board(p_from date, p_to date, p_group uuid DEFAULT NULL) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  PERFORM app.require_platform_admin();
  IF p_from IS NULL OR p_to IS NULL OR p_to < p_from OR p_to - p_from > 366 THEN
    RAISE EXCEPTION 'Alguns dados informados são inválidos.' USING ERRCODE = 'FA005', DETAIL = 'Filtros das consultas lentas.';
  END IF;
  RETURN (
    WITH slow AS MATERIALIZED (
      SELECT s.economic_group_id, s.slow_day, s.method, s.route, s.request_count, s.total_ms, s.max_ms, s.last_at
        FROM public.slow_request s
       WHERE s.slow_day BETWEEN p_from AND p_to AND s.deleted_at IS NULL
    )
    SELECT pg_catalog.jsonb_build_object(
      'from', p_from,
      'to', p_to,
      'since', (SELECT pg_catalog.min(s.slow_day) FROM public.slow_request s),
      'routes', COALESCE((
        SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                 'method', r.method, 'route', r.route, 'requests', r.requests, 'average_ms', r.average_ms, 'max_ms', r.max_ms,
                 'total_ms', r.total_ms, 'clients', r.clients, 'days', r.days, 'last_at', r.last_at)
               ORDER BY r.total_ms DESC, r.route, r.method)
          FROM (SELECT s.method, s.route, pg_catalog.sum(s.request_count) AS requests,
                       pg_catalog.round(pg_catalog.sum(s.total_ms) / pg_catalog.sum(s.request_count)) AS average_ms,
                       pg_catalog.max(s.max_ms) AS max_ms, pg_catalog.sum(s.total_ms) AS total_ms,
                       pg_catalog.count(DISTINCT s.economic_group_id) AS clients, pg_catalog.count(DISTINCT s.slow_day) AS days,
                       pg_catalog.max(s.last_at) AS last_at
                  FROM slow s WHERE p_group IS NULL OR s.economic_group_id = p_group
                 GROUP BY 1, 2) r), '[]'::jsonb),
      'clients', COALESCE((
        SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                 'group_id', g.id, 'name', g.name, 'requests', c.requests, 'routes', c.routes, 'max_ms', c.max_ms, 'last_at', c.last_at)
               ORDER BY c.requests DESC, g.name, g.id)
          FROM (SELECT s.economic_group_id, pg_catalog.sum(s.request_count) AS requests,
                       pg_catalog.count(DISTINCT (s.method, s.route)) AS routes, pg_catalog.max(s.max_ms) AS max_ms,
                       pg_catalog.max(s.last_at) AS last_at
                  FROM slow s GROUP BY 1) c
          JOIN public.economic_group g ON g.id = c.economic_group_id), '[]'::jsonb))
  );
END;
$$;

REVOKE ALL ON ALL FUNCTIONS IN SCHEMA app FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.record_slow_request(text, text, integer), app.slow_request_board(date, date, uuid) TO farmaerp_app;
