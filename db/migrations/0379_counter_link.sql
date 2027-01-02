-- Up Migration

-- Suri Contador ligado ao Suri (pedido de 02/01/2027). O celular do balcão ou da porta manda para a
-- central só números: horário, resultado e espera de cada atendimento, o tempo em que esteve contando
-- e a saúde do aparelho (bateria e temperatura). Nenhuma imagem e nada que identifique a pessoa.
--   A retaguarda gera um código de uso único para a filial; o celular troca o código por uma chave
--   própria, e a central guarda só o resumo (SHA-256) dos dois.
CREATE TABLE counter_device (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  branch_id uuid NOT NULL REFERENCES branch (id),
  name text NOT NULL CONSTRAINT counter_device_name_check CHECK (pg_catalog.length(pg_catalog.btrim(name)) BETWEEN 1 AND 60),
  code_hash text NOT NULL CONSTRAINT counter_device_code_hash_check CHECK (code_hash ~ '^[0-9a-f]{64}$'),
  code_expires_at timestamptz NOT NULL,
  -- Vazio: o código ainda não foi usado.
  token_hash text CONSTRAINT counter_device_token_hash_check CHECK (token_hash ~ '^[0-9a-f]{64}$'),
  linked_at timestamptz,
  station text CONSTRAINT counter_device_station_check CHECK (station IN ('desk', 'door')),
  app_version text CONSTRAINT counter_device_app_version_check CHECK (pg_catalog.length(app_version) BETWEEN 1 AND 50),
  -- Último sinal: se está contando (câmera aberta e função escolhida) e o que vê agora.
  last_seen_at timestamptz,
  is_counting boolean NOT NULL DEFAULT false,
  waiting_now smallint CONSTRAINT counter_device_waiting_now_check CHECK (waiting_now BETWEEN 0 AND 200),
  staff_now smallint CONSTRAINT counter_device_staff_now_check CHECK (staff_now BETWEEN 0 AND 200),
  battery_percent smallint CONSTRAINT counter_device_battery_percent_check CHECK (battery_percent BETWEEN 0 AND 100),
  is_charging boolean,
  -- Graus Celsius da bateria, a medida de temperatura que todo Android dá.
  temperature numeric(4,1) CONSTRAINT counter_device_temperature_check CHECK (temperature BETWEEN -40 AND 120),
  frame_rate numeric(4,1) CONSTRAINT counter_device_frame_rate_check CHECK (frame_rate BETWEEN 0 AND 100),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid,
  CONSTRAINT counter_device_linked_check CHECK ((token_hash IS NULL) = (linked_at IS NULL))
);
CREATE UNIQUE INDEX counter_device_code_hash_key ON counter_device (code_hash);
CREATE UNIQUE INDEX counter_device_token_hash_key ON counter_device (token_hash);
CREATE INDEX counter_device_branch_id_idx ON counter_device (branch_id);
CREATE INDEX counter_device_economic_group_id_idx ON counter_device (economic_group_id);
CALL app.apply_table_standard('public.counter_device');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON counter_device
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns('economic_group_id', 'branch_id', 'code_hash');
CREATE TRIGGER a_uppercase_text BEFORE INSERT OR UPDATE OF name ON counter_device
  FOR EACH ROW EXECUTE FUNCTION app.uppercase_text('name');
CREATE POLICY counter_device_select ON counter_device FOR SELECT TO farmaerp_app
  USING (branch_id = ANY ((SELECT app.permitted_branch_ids('terminals.view'))::uuid[]));
-- Os resumos do código e da chave não saem nas consultas.
GRANT SELECT (id, economic_group_id, branch_id, name, code_expires_at, linked_at, station, app_version, last_seen_at, is_counting,
              waiting_now, staff_now, battery_percent, is_charging, temperature, frame_rate,
              created_at, updated_at, deleted_at, version, updated_by, trace_id) ON counter_device TO farmaerp_app;

-- O que o celular contou, um registro por atendimento ou por passagem na porta. Não muda depois de gravado.
CREATE TABLE counter_event (
  -- Criado pelo celular: o reenvio não conta duas vezes.
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  branch_id uuid NOT NULL REFERENCES branch (id),
  device_id uuid NOT NULL REFERENCES counter_device (id),
  -- Balcão: atendido, foi embora sem atendimento, sumiu da imagem. Porta: entrou, saiu.
  kind text NOT NULL CONSTRAINT counter_event_kind_check CHECK (kind IN ('attended', 'walked_out', 'unknown', 'entered', 'left')),
  -- Balcão: a chegada do cliente. Porta: a passagem.
  happened_at timestamptz NOT NULL,
  waited_seconds integer CONSTRAINT counter_event_waited_seconds_check CHECK (waited_seconds BETWEEN 0 AND 86400),
  -- Quem foi embora: não havia atendente, estavam ocupados ou havia um livre.
  staff text CONSTRAINT counter_event_staff_check CHECK (staff IN ('none', 'busy', 'free')),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid,
  CONSTRAINT counter_event_shape_check CHECK (
    (waited_seconds IS NOT NULL) = (kind IN ('attended', 'walked_out')) AND (staff IS NOT NULL) = (kind = 'walked_out'))
);
CREATE INDEX counter_event_branch_idx ON counter_event (branch_id, happened_at);
CREATE INDEX counter_event_device_id_idx ON counter_event (device_id);
CREATE INDEX counter_event_economic_group_id_idx ON counter_event (economic_group_id);
CALL app.apply_table_standard('public.counter_event');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON counter_event
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns(
    'economic_group_id', 'branch_id', 'device_id', 'kind', 'happened_at', 'waited_seconds', 'staff');
CREATE POLICY counter_event_select ON counter_event FOR SELECT TO farmaerp_app
  USING (branch_id = ANY ((SELECT app.permitted_branch_ids('sales.view'))::uuid[]));
CREATE VIEW v_counter_event WITH (security_invoker = true) AS SELECT * FROM counter_event WHERE deleted_at IS NULL;
GRANT SELECT ON counter_event, v_counter_event TO farmaerp_app;

-- Quanto o celular contou em cada período de 10 minutos, e a saúde dele ali. É o que permite comparar
-- com as vendas só do tempo em que ele estava contando.
CREATE TABLE counter_slot (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  branch_id uuid NOT NULL REFERENCES branch (id),
  device_id uuid NOT NULL REFERENCES counter_device (id),
  station text NOT NULL CONSTRAINT counter_slot_station_check CHECK (station IN ('desk', 'door')),
  starts_at timestamptz NOT NULL,
  counted_seconds smallint NOT NULL CONSTRAINT counter_slot_counted_seconds_check CHECK (counted_seconds BETWEEN 0 AND 600),
  min_battery smallint CONSTRAINT counter_slot_min_battery_check CHECK (min_battery BETWEEN 0 AND 100),
  max_temperature numeric(4,1) CONSTRAINT counter_slot_max_temperature_check CHECK (max_temperature BETWEEN -40 AND 120),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid
);
CREATE UNIQUE INDEX counter_slot_device_key ON counter_slot (device_id, starts_at, station);
CREATE INDEX counter_slot_branch_idx ON counter_slot (branch_id, starts_at);
CREATE INDEX counter_slot_economic_group_id_idx ON counter_slot (economic_group_id);
CALL app.apply_table_standard('public.counter_slot');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON counter_slot
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns('economic_group_id', 'branch_id', 'device_id', 'station', 'starts_at');
-- A saúde do aparelho aparece em Terminais; o tempo contado, no Painel.
CREATE POLICY counter_slot_select ON counter_slot FOR SELECT TO farmaerp_app
  USING (branch_id = ANY ((SELECT app.permitted_branch_ids('terminals.view'))::uuid[])
      OR branch_id = ANY ((SELECT app.permitted_branch_ids('sales.view'))::uuid[]));
CREATE VIEW v_counter_slot WITH (security_invoker = true) AS SELECT * FROM counter_slot WHERE deleted_at IS NULL;
GRANT SELECT ON counter_slot, v_counter_slot TO farmaerp_app;

-- Situação de cada celular. Visto nos últimos 3 minutos: contando, ou ligado sem contar (app em ajuste,
-- câmera fechada). Código gerado e ainda válido: esperando o celular.
CREATE VIEW v_counter_device WITH (security_invoker = true) AS
  SELECT d.id, d.branch_id, b.name AS branch_name, d.name, d.station, d.app_version, d.linked_at, d.code_expires_at, d.last_seen_at,
         CASE WHEN d.linked_at IS NULL THEN 'pending'
              WHEN d.last_seen_at IS NULL OR d.last_seen_at < now() - interval '3 minutes' THEN 'offline'
              WHEN d.is_counting THEN 'counting' ELSE 'idle' END AS connectivity,
         d.battery_percent, d.is_charging, d.temperature, d.frame_rate,
         h.max_temperature AS max_temperature_24h, h.min_battery AS min_battery_24h, d.created_at
    FROM counter_device d
    JOIN branch b ON b.id = d.branch_id
    LEFT JOIN LATERAL (
      SELECT max(s.max_temperature) AS max_temperature, min(s.min_battery) AS min_battery
        FROM counter_slot s
       WHERE s.device_id = d.id AND s.starts_at >= now() - interval '24 hours' AND s.deleted_at IS NULL) h ON true
   WHERE d.deleted_at IS NULL AND (d.linked_at IS NOT NULL OR d.code_expires_at > now());
GRANT SELECT ON v_counter_device TO farmaerp_app;

-- Código para ligar um celular à filial: vale 15 minutos e uma vez só.
CREATE FUNCTION app.create_counter_link(p_branch_id uuid, p_name text, p_code_hash text) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_expires timestamptz := pg_catalog.now() + interval '15 minutes';
  v_id uuid;
BEGIN
  IF NOT app.has_permission('terminals.approve', p_branch_id) THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.' USING ERRCODE = 'FA002', DETAIL = 'terminals.approve';
  END IF;
  INSERT INTO public.counter_device (economic_group_id, branch_id, name, code_hash, code_expires_at)
  VALUES (app.branch_group(p_branch_id), p_branch_id, pg_catalog.btrim(p_name), p_code_hash, v_expires)
  RETURNING id INTO v_id;
  RETURN pg_catalog.jsonb_build_object('id', v_id, 'expiresAt', v_expires);
END;
$$;

-- O celular troca o código pela chave dele. Errado, vencido, usado ou cancelado: o mesmo erro.
CREATE FUNCTION app.redeem_counter_link(p_code_hash text, p_token_hash text, p_app_version text) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_result jsonb;
BEGIN
  UPDATE public.counter_device d
     SET token_hash = p_token_hash, linked_at = pg_catalog.now(), app_version = p_app_version
   WHERE d.code_hash = p_code_hash AND d.token_hash IS NULL AND d.deleted_at IS NULL AND d.code_expires_at > pg_catalog.now()
  RETURNING pg_catalog.jsonb_build_object('name', d.name, 'branch', (SELECT b.name FROM public.branch b WHERE b.id = d.branch_id))
    INTO v_result;
  IF v_result IS NULL OR p_token_hash IS NULL THEN
    RAISE EXCEPTION 'Este código do contador não vale mais.' USING ERRCODE = 'FA474', DETAIL = 'Código não encontrado, vencido ou já usado.';
  END IF;
  RETURN v_result;
END;
$$;

-- Sinal do celular, com o que ele contou desde o último. Sem usuário nem terminal: a chave é a
-- identidade. Falso: chave desconhecida ou celular removido. Reenviar os mesmos dados não muda nada.
CREATE FUNCTION app.record_counter_data(p_token_hash text, p_data jsonb) RETURNS boolean
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_now timestamptz := pg_catalog.clock_timestamp();
  v_device public.counter_device;
  v_skew interval := v_now - (p_data ->> 'sentAt')::timestamptz;
BEGIN
  -- Relógio do celular fora de hora: vale o da central. Diferença pequena é só o tempo do envio.
  IF v_skew BETWEEN interval '-2 minutes' AND interval '2 minutes' THEN
    v_skew := interval '0';
  END IF;
  UPDATE public.counter_device d
     SET last_seen_at = v_now,
         app_version = p_data ->> 'appVersion',
         station = COALESCE(p_data ->> 'station', d.station),
         is_counting = COALESCE((p_data ->> 'counting')::boolean, false),
         waiting_now = (p_data ->> 'waiting')::smallint,
         staff_now = (p_data ->> 'staff')::smallint,
         battery_percent = (p_data ->> 'battery')::smallint,
         is_charging = (p_data ->> 'charging')::boolean,
         temperature = (p_data ->> 'temperature')::numeric,
         frame_rate = (p_data ->> 'rate')::numeric
   WHERE d.token_hash = p_token_hash AND d.deleted_at IS NULL
  RETURNING d.* INTO v_device;
  IF v_device.id IS NULL THEN
    RETURN false;
  END IF;

  INSERT INTO public.counter_event (id, economic_group_id, branch_id, device_id, kind, happened_at, waited_seconds, staff)
  SELECT e.id, v_device.economic_group_id, v_device.branch_id, v_device.id, e.kind, e.at + v_skew, e.waited, e.staff
    FROM pg_catalog.jsonb_to_recordset(p_data -> 'events') AS e(id uuid, kind text, at timestamptz, waited integer, staff text)
  ON CONFLICT (id) DO NOTHING;

  INSERT INTO public.counter_slot AS c
    (economic_group_id, branch_id, device_id, station, starts_at, counted_seconds, min_battery, max_temperature)
  SELECT v_device.economic_group_id, v_device.branch_id, v_device.id, s.station,
         pg_catalog.date_bin(interval '10 minutes', s.at + v_skew, timestamptz '2000-01-01 00:00:00+00'),
         pg_catalog.max(s.seconds), pg_catalog.min(s.battery), pg_catalog.max(s.temperature)
    FROM pg_catalog.jsonb_to_recordset(p_data -> 'slots')
      AS s(station text, at timestamptz, seconds smallint, battery smallint, temperature numeric)
   GROUP BY 4, 5
  ON CONFLICT (device_id, starts_at, station) DO UPDATE
    SET counted_seconds = GREATEST(c.counted_seconds, EXCLUDED.counted_seconds),
        min_battery = LEAST(c.min_battery, EXCLUDED.min_battery),
        max_temperature = GREATEST(c.max_temperature, EXCLUDED.max_temperature)
    WHERE (c.counted_seconds, c.min_battery, c.max_temperature)
          IS DISTINCT FROM (GREATEST(c.counted_seconds, EXCLUDED.counted_seconds), LEAST(c.min_battery, EXCLUDED.min_battery),
                            GREATEST(c.max_temperature, EXCLUDED.max_temperature));
  RETURN true;
END;
$$;

-- Desliga o celular (ou cancela o código): a chave deixa de valer e os números dele continuam.
CREATE FUNCTION app.remove_counter_device(p_id uuid) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_branch uuid;
BEGIN
  SELECT d.branch_id INTO v_branch FROM public.counter_device d
   WHERE d.id = p_id AND d.deleted_at IS NULL AND d.economic_group_id = app.current_user_group()
     AND app.has_permission('terminals.view', d.branch_id)
     FOR UPDATE;
  IF v_branch IS NULL THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.' USING ERRCODE = 'FA006';
  END IF;
  IF NOT app.has_permission('terminals.revoke', v_branch) THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.' USING ERRCODE = 'FA002', DETAIL = 'terminals.revoke';
  END IF;
  UPDATE public.counter_device SET deleted_at = pg_catalog.now() WHERE id = p_id;
END;
$$;

-- Aba Movimento da loja do Painel: o que os celulares contaram, cruzado com as vendas feitas nos mesmos
-- períodos de 10 minutos em que havia celular contando naquela filial.
CREATE FUNCTION app.dashboard_counter(p_from date, p_to date, p_filters jsonb) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  f_branch uuid;
  v_branches uuid[];
  v_start timestamptz := p_from::timestamp AT TIME ZONE 'America/Sao_Paulo';
  v_end timestamptz := (p_to + 1)::timestamp AT TIME ZONE 'America/Sao_Paulo';
BEGIN
  BEGIN
    f_branch := NULLIF(p_filters ->> 'branch', '')::uuid;
  EXCEPTION WHEN invalid_text_representation THEN
    RAISE EXCEPTION 'Alguns dados informados são inválidos.' USING ERRCODE = 'FA005', DETAIL = 'Filtro do painel.';
  END;
  IF p_from IS NULL OR p_to IS NULL OR p_to < p_from OR p_to - p_from > 366 THEN
    RAISE EXCEPTION 'O período do painel é inválido.' USING ERRCODE = 'FA620', DETAIL = pg_catalog.format('%s a %s.', p_from, p_to);
  END IF;
  SELECT COALESCE(pg_catalog.array_agg(b) FILTER (WHERE app.has_permission('sales.view', b)), '{}')
    INTO v_branches
    FROM pg_catalog.unnest(app.allowed_branch_ids()) AS b
   WHERE f_branch IS NULL OR b = f_branch;
  IF pg_catalog.cardinality(v_branches) = 0 THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.' USING ERRCODE = 'FA002', DETAIL = 'Painel: sem vendas.';
  END IF;
  RETURN (
    WITH
    event AS MATERIALIZED (
      SELECT e.* FROM public.counter_event e
       WHERE e.branch_id = ANY (v_branches) AND e.happened_at >= v_start AND e.happened_at < v_end AND e.deleted_at IS NULL
    ),
    slot AS MATERIALIZED (
      SELECT s.branch_id, s.starts_at, s.station, pg_catalog.sum(s.counted_seconds) AS seconds
        FROM public.counter_slot s
       WHERE s.branch_id = ANY (v_branches) AND s.starts_at >= v_start AND s.starts_at < v_end
         AND s.counted_seconds > 0 AND s.deleted_at IS NULL
       GROUP BY s.branch_id, s.starts_at, s.station
    ),
    sold AS MATERIALIZED (
      SELECT sl.branch_id, sl.starts_at, sl.station, x.total
        FROM slot sl
       CROSS JOIN LATERAL (
         SELECT s.total FROM public.sale s
          WHERE s.branch_id = sl.branch_id AND s.sold_at >= sl.starts_at AND s.sold_at < sl.starts_at + interval '10 minutes'
            AND s.deleted_at IS NULL AND s.canceled_at IS NULL
         UNION ALL
         SELECT i.total FROM public.imported_sale i
          WHERE i.branch_id = sl.branch_id AND i.emitted_at >= sl.starts_at AND i.emitted_at < sl.starts_at + interval '10 minutes'
            AND i.deleted_at IS NULL AND i.canceled_at IS NULL AND NOT app.dashboard_known_key(i.access_key)) x
    ),
    fact AS (
      SELECT e.branch_id, e.happened_at AS at, e.kind, e.waited_seconds, 0 AS desk_sales, 0::numeric AS desk_revenue, 0 AS door_sales,
             0 AS desk_seconds, 0 AS door_seconds
        FROM event e
      UNION ALL
      SELECT s.branch_id, s.starts_at, NULL, NULL, (s.station = 'desk')::integer, CASE WHEN s.station = 'desk' THEN s.total ELSE 0 END,
             (s.station = 'door')::integer, 0, 0
        FROM sold s
      UNION ALL
      SELECT s.branch_id, s.starts_at, NULL, NULL, 0, 0, 0, CASE WHEN s.station = 'desk' THEN s.seconds ELSE 0 END,
             CASE WHEN s.station = 'door' THEN s.seconds ELSE 0 END
        FROM slot s
    ),
    dated AS (
      SELECT f.*, (f.at AT TIME ZONE 'America/Sao_Paulo')::date AS day, EXTRACT(HOUR FROM f.at AT TIME ZONE 'America/Sao_Paulo')::integer AS hour
        FROM fact f
    ),
    grouped AS (
      SELECT d.day, d.hour, d.branch_id, GROUPING(d.day, d.hour, d.branch_id) AS level,
             pg_catalog.jsonb_build_object(
               'arrived', pg_catalog.count(*) FILTER (WHERE d.kind IN ('attended', 'walked_out', 'unknown')),
               'attended', pg_catalog.count(*) FILTER (WHERE d.kind = 'attended'),
               'walked_out', pg_catalog.count(*) FILTER (WHERE d.kind = 'walked_out'),
               'unknown', pg_catalog.count(*) FILTER (WHERE d.kind = 'unknown'),
               'wait_avg', pg_catalog.round(pg_catalog.avg(d.waited_seconds)),
               'wait_max', pg_catalog.max(d.waited_seconds),
               'sales', COALESCE(pg_catalog.sum(d.desk_sales), 0),
               'revenue', COALESCE(pg_catalog.sum(d.desk_revenue), 0),
               'seconds', COALESCE(pg_catalog.sum(d.desk_seconds), 0),
               'entered', pg_catalog.count(*) FILTER (WHERE d.kind = 'entered'),
               'left', pg_catalog.count(*) FILTER (WHERE d.kind = 'left'),
               'door_sales', COALESCE(pg_catalog.sum(d.door_sales), 0),
               'door_seconds', COALESCE(pg_catalog.sum(d.door_seconds), 0)) AS numbers
        FROM dated d
       GROUP BY GROUPING SETS ((), (d.day), (d.hour), (d.branch_id))
    )
    SELECT pg_catalog.jsonb_build_object(
      'period', pg_catalog.jsonb_build_object('from', p_from, 'to', p_to),
      'total', (SELECT g.numbers FROM grouped g WHERE g.level = 7),
      'days', COALESCE((SELECT pg_catalog.jsonb_agg(g.numbers || pg_catalog.jsonb_build_object('day', g.day) ORDER BY g.day)
                          FROM grouped g WHERE g.level = 3), '[]'::jsonb),
      'hours', COALESCE((SELECT pg_catalog.jsonb_agg(g.numbers || pg_catalog.jsonb_build_object('hour', g.hour) ORDER BY g.hour)
                           FROM grouped g WHERE g.level = 5), '[]'::jsonb),
      'branches', COALESCE((SELECT pg_catalog.jsonb_agg(g.numbers || pg_catalog.jsonb_build_object('branch_id', b.id, 'name', b.name) ORDER BY b.name, b.id)
                              FROM grouped g JOIN public.branch b ON b.id = g.branch_id WHERE g.level = 6), '[]'::jsonb),
      'reasons', (SELECT pg_catalog.jsonb_build_object(
                           'none', pg_catalog.count(*) FILTER (WHERE e.staff = 'none'),
                           'busy', pg_catalog.count(*) FILTER (WHERE e.staff = 'busy'),
                           'free', pg_catalog.count(*) FILTER (WHERE e.staff = 'free')) FROM event e),
      'walk_outs', COALESCE((
        SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                 'id', w.id, 'at', w.happened_at, 'waited', w.waited_seconds, 'staff', w.staff, 'branch', b.name, 'device', d.name)
                 ORDER BY w.happened_at DESC, w.id)
          FROM (SELECT * FROM event e WHERE e.kind = 'walked_out' ORDER BY e.happened_at DESC, e.id LIMIT 50) w
          JOIN public.branch b ON b.id = w.branch_id
          JOIN public.counter_device d ON d.id = w.device_id), '[]'::jsonb),
      -- Os celulares ligados agora, para saber se dá para confiar nos números de hoje.
      'devices', COALESCE((
        SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                 'id', d.id, 'name', d.name, 'branch', b.name, 'station', d.station, 'last_seen_at', d.last_seen_at,
                 'state', CASE WHEN d.last_seen_at IS NULL OR d.last_seen_at < pg_catalog.now() - interval '3 minutes' THEN 'offline'
                               WHEN d.is_counting THEN 'counting' ELSE 'idle' END,
                 'waiting', d.waiting_now, 'staff', d.staff_now) ORDER BY b.name, d.name, d.id)
          FROM public.counter_device d JOIN public.branch b ON b.id = d.branch_id
         WHERE d.branch_id = ANY (v_branches) AND d.linked_at IS NOT NULL AND d.deleted_at IS NULL), '[]'::jsonb)));
END;
$$;

REVOKE ALL ON ALL FUNCTIONS IN SCHEMA app FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.create_counter_link(uuid, text, text), app.redeem_counter_link(text, text, text),
  app.record_counter_data(text, jsonb), app.remove_counter_device(uuid), app.dashboard_counter(date, date, jsonb) TO farmaerp_app;
