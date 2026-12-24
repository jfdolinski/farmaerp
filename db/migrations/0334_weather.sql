-- Clima por filial, para cruzar com as vendas no painel (pedido de 24/12/2026; entrega 1).
--
-- 1. weather_station: as estações automáticas do INMET (código, nome, UF, coordenadas e se está
--    operante). É da plataforma inteira, sem grupo: o clima não é dado de cliente.
-- 2. weather_day: o clima de um dia numa estação (chuva em mm, temperatura mínima, média e máxima).
-- 3. A filial usa as estações operantes mais próximas da localização dela (latitude e longitude do
--    cadastro), até 3 e a no máximo 150 km. Em cada dia vale a mais próxima que tem dado: estação do
--    INMET fica fora do ar com frequência.
-- 4. Rotina diária `weather` (04:30, de madrugada): a API busca a lista de estações e os dias que
--    faltam (os últimos 90, que é o que o INMET entrega) das estações em uso e grava pelas funções
--    daqui. Os 3 últimos dias são buscados de novo: o dado chega bruto e é completado depois.
-- 5. app.dashboard_weather: o clima de cada dia do período nas filiais do filtro (média das filiais)
--    e quais filiais estão sem clima (sem localização no cadastro ou sem estação por perto).

CREATE TABLE weather_station (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  -- Código da estação no INMET (CD_ESTACAO), ex.: A807.
  code text NOT NULL CONSTRAINT weather_station_code_check CHECK (code ~ '^[A-Z0-9]{3,10}$'),
  name text NOT NULL CONSTRAINT weather_station_name_check CHECK (length(name) BETWEEN 1 AND 120 AND name = upper(name)),
  state text CONSTRAINT weather_station_state_check CHECK (state ~ '^[A-Z]{2}$'),
  latitude numeric(9, 6) NOT NULL CONSTRAINT weather_station_latitude_check CHECK (latitude BETWEEN -90 AND 90),
  longitude numeric(9, 6) NOT NULL CONSTRAINT weather_station_longitude_check CHECK (longitude BETWEEN -180 AND 180),
  -- Estação em pane ou desativada não é escolhida para filial nenhuma.
  operating boolean NOT NULL DEFAULT true,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid
);
CREATE UNIQUE INDEX weather_station_code_key ON weather_station (code);
CALL app.apply_table_standard('public.weather_station');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON weather_station
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns('code', 'deleted_at');
-- A aplicação lê e grava só pelas funções abaixo.
CREATE POLICY weather_station_select ON weather_station FOR SELECT TO farmaerp_app USING (false);
CREATE VIEW v_weather_station WITH (security_invoker = true) AS SELECT * FROM weather_station WHERE deleted_at IS NULL;
GRANT SELECT ON weather_station, v_weather_station TO farmaerp_app;

CREATE TABLE weather_day (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  weather_station_id uuid NOT NULL REFERENCES weather_station (id),
  day date NOT NULL,
  rain_mm numeric(6, 1) CONSTRAINT weather_day_rain_mm_check CHECK (rain_mm BETWEEN 0 AND 2000),
  temp_min numeric(4, 1) CONSTRAINT weather_day_temp_min_check CHECK (temp_min BETWEEN -40 AND 60),
  temp_avg numeric(4, 1) CONSTRAINT weather_day_temp_avg_check CHECK (temp_avg BETWEEN -40 AND 60),
  temp_max numeric(4, 1) CONSTRAINT weather_day_temp_max_check CHECK (temp_max BETWEEN -40 AND 60),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid,
  -- Dia sem medida nenhuma não vira linha.
  CONSTRAINT weather_day_measure_check CHECK (num_nonnulls(rain_mm, temp_min, temp_avg, temp_max) > 0)
);
CREATE UNIQUE INDEX weather_day_station_day_key ON weather_day (weather_station_id, day);
CREATE INDEX weather_day_day_idx ON weather_day (day);
CALL app.apply_table_standard('public.weather_day');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON weather_day
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns('weather_station_id', 'day', 'deleted_at');
CREATE POLICY weather_day_select ON weather_day FOR SELECT TO farmaerp_app USING (false);
CREATE VIEW v_weather_day WITH (security_invoker = true) AS SELECT * FROM weather_day WHERE deleted_at IS NULL;
GRANT SELECT ON weather_day, v_weather_day TO farmaerp_app;

INSERT INTO routine (code, kind, run_at) VALUES ('weather', 'daily', '04:30');

-- As funções de gravação só valem dentro da rotina da API (sem usuário, com o contexto dela).
CREATE FUNCTION app.require_weather_worker() RETURNS void
LANGUAGE plpgsql STABLE
SET search_path = ''
AS $$
BEGIN
  IF app.current_user_id() IS NOT NULL OR COALESCE(pg_catalog.current_setting('app.worker', true), '') <> 'weather' THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.' USING ERRCODE = 'FA002', DETAIL = 'Clima fora da rotina.';
  END IF;
END;
$$;

-- Distância em km entre dois pontos (haversine).
CREATE FUNCTION app.weather_distance_km(p_lat1 numeric, p_lon1 numeric, p_lat2 numeric, p_lon2 numeric) RETURNS numeric
LANGUAGE sql IMMUTABLE
SET search_path = ''
AS $$
  SELECT pg_catalog.round((12742 * pg_catalog.asin(pg_catalog.sqrt(LEAST(1::double precision,
           pg_catalog.power(pg_catalog.sin(pg_catalog.radians((p_lat2 - p_lat1)::double precision) / 2), 2)
           + pg_catalog.cos(pg_catalog.radians(p_lat1::double precision)) * pg_catalog.cos(pg_catalog.radians(p_lat2::double precision))
             * pg_catalog.power(pg_catalog.sin(pg_catalog.radians((p_lon2 - p_lon1)::double precision) / 2), 2)))))::numeric, 1)
$$;

-- As estações de cada filial com localização: operantes, até 3, a no máximo 150 km, da mais próxima
-- para a mais distante. Uso interno das funções abaixo.
CREATE FUNCTION app.weather_branch_stations(p_branches uuid[])
RETURNS TABLE (branch_id uuid, weather_station_id uuid, station_rank integer, distance_km numeric)
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT b.id, n.id, n.station_rank::integer, n.distance_km
    FROM public.branch b
    CROSS JOIN LATERAL (
      SELECT s.id, s.distance_km, pg_catalog.row_number() OVER (ORDER BY s.distance_km, s.code) AS station_rank
        FROM (SELECT st.id, st.code, app.weather_distance_km(b.latitude, b.longitude, st.latitude, st.longitude) AS distance_km
                FROM public.weather_station st
               WHERE st.deleted_at IS NULL AND st.operating
                 -- Corte barato antes da conta: 150 km não passam de 1,5 grau de latitude.
                 AND st.latitude BETWEEN b.latitude - 1.5 AND b.latitude + 1.5) s
       WHERE s.distance_km <= 150
       ORDER BY s.distance_km, s.code
       LIMIT 3
    ) n
   WHERE b.deleted_at IS NULL AND b.latitude IS NOT NULL AND b.longitude IS NOT NULL
     AND (p_branches IS NULL OR b.id = ANY (p_branches))
$$;

-- Grava a lista de estações do INMET. Linha ilegível é pulada. A estação que saiu da lista fica como
-- não operante (nunca é apagada: o histórico dela continua valendo).
CREATE FUNCTION app.weather_put_stations(p_rows jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_read integer := 0;
  v_changed integer := 0;
  v_count integer;
BEGIN
  PERFORM app.require_weather_worker();
  IF p_rows IS NULL OR pg_catalog.jsonb_typeof(p_rows) <> 'array' OR pg_catalog.jsonb_array_length(p_rows) > 5000 THEN
    RAISE EXCEPTION 'Alguns dados informados são inválidos.' USING ERRCODE = 'FA005', DETAIL = 'Lista de estações do clima.';
  END IF;
  CREATE TEMP TABLE weather_station_in ON COMMIT DROP AS
  SELECT DISTINCT ON (x.code) x.code, x.name, x.state, x.latitude, x.longitude, x.operating
    FROM (
      SELECT pg_catalog.upper(pg_catalog.btrim(r ->> 'code')) AS code,
             pg_catalog.upper(pg_catalog.left(pg_catalog.btrim(r ->> 'name'), 120)) AS name,
             NULLIF(pg_catalog.upper(pg_catalog.btrim(COALESCE(r ->> 'state', ''))), '') AS state,
             CASE WHEN r ->> 'latitude' ~ '^-?[0-9]{1,2}(\.[0-9]+)?$' THEN pg_catalog.round((r ->> 'latitude')::numeric, 6) END AS latitude,
             CASE WHEN r ->> 'longitude' ~ '^-?[0-9]{1,3}(\.[0-9]+)?$' THEN pg_catalog.round((r ->> 'longitude')::numeric, 6) END AS longitude,
             COALESCE(r ->> 'operating', 'true') = 'true' AS operating
        FROM pg_catalog.jsonb_array_elements(p_rows) AS r
       WHERE pg_catalog.jsonb_typeof(r) = 'object'
    ) x
   WHERE x.code ~ '^[A-Z0-9]{3,10}$' AND x.name <> '' AND (x.state IS NULL OR x.state ~ '^[A-Z]{2}$')
     AND x.latitude BETWEEN -90 AND 90 AND x.longitude BETWEEN -180 AND 180
   ORDER BY x.code;
  SELECT pg_catalog.count(*) INTO v_read FROM weather_station_in;
  -- Lista vazia ou quase vazia é resposta ruim do INMET: não desliga as estações por causa dela.
  IF v_read < 50 AND EXISTS (SELECT 1 FROM public.weather_station) THEN
    RETURN pg_catalog.jsonb_build_object('read', v_read, 'changed', 0);
  END IF;

  UPDATE public.weather_station s
     SET name = i.name, state = i.state, latitude = i.latitude, longitude = i.longitude, operating = i.operating
    FROM weather_station_in i
   WHERE s.code = i.code
     AND (s.name, s.state, s.latitude, s.longitude, s.operating) IS DISTINCT FROM (i.name, i.state, i.latitude, i.longitude, i.operating);
  GET DIAGNOSTICS v_count = ROW_COUNT;
  v_changed := v_changed + v_count;

  INSERT INTO public.weather_station (code, name, state, latitude, longitude, operating)
  SELECT i.code, i.name, i.state, i.latitude, i.longitude, i.operating
    FROM weather_station_in i
   WHERE NOT EXISTS (SELECT 1 FROM public.weather_station s WHERE s.code = i.code);
  GET DIAGNOSTICS v_count = ROW_COUNT;
  v_changed := v_changed + v_count;

  UPDATE public.weather_station s SET operating = false
   WHERE s.operating AND NOT EXISTS (SELECT 1 FROM weather_station_in i WHERE i.code = s.code);
  GET DIAGNOSTICS v_count = ROW_COUNT;
  v_changed := v_changed + v_count;

  DROP TABLE weather_station_in;
  RETURN pg_catalog.jsonb_build_object('read', v_read, 'changed', v_changed);
END;
$$;

-- O que a rotina precisa buscar: cada estação em uso por alguma filial, com o intervalo de dias que
-- falta (do último dia gravado menos 2 até ontem, no máximo 90 dias para trás).
CREATE FUNCTION app.weather_wanted(p_now timestamptz) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_today date := (p_now AT TIME ZONE 'America/Sao_Paulo')::date;
BEGIN
  PERFORM app.require_weather_worker();
  RETURN COALESCE((
    SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('code', w.code, 'from', w.start_day, 'to', v_today - 1) ORDER BY w.code)
      FROM (
        SELECT s.code,
               GREATEST(v_today - 90, COALESCE((SELECT pg_catalog.max(d.day) - 2 FROM public.weather_day d
                                                 WHERE d.weather_station_id = s.id AND d.deleted_at IS NULL), v_today - 90)) AS start_day
          FROM public.weather_station s
         WHERE s.id IN (SELECT bs.weather_station_id FROM app.weather_branch_stations(NULL) bs)
      ) w
     WHERE w.start_day <= v_today - 1), '[]'::jsonb);
END;
$$;

-- Grava os dias de uma estação. Medida fora do possível vira vazio; dia sem medida nenhuma é pulado.
CREATE FUNCTION app.weather_put_days(p_code text, p_rows jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_today date := (pg_catalog.now() AT TIME ZONE 'America/Sao_Paulo')::date;
  v_station uuid;
  v_read integer := 0;
  v_changed integer := 0;
  v_count integer;
BEGIN
  PERFORM app.require_weather_worker();
  SELECT s.id INTO v_station FROM public.weather_station s WHERE s.code = p_code AND s.deleted_at IS NULL;
  IF v_station IS NULL THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.' USING ERRCODE = 'FA006', DETAIL = 'weather_station.';
  END IF;
  IF p_rows IS NULL OR pg_catalog.jsonb_typeof(p_rows) <> 'array' OR pg_catalog.jsonb_array_length(p_rows) > 400 THEN
    RAISE EXCEPTION 'Alguns dados informados são inválidos.' USING ERRCODE = 'FA005', DETAIL = 'Dias do clima.';
  END IF;
  CREATE TEMP TABLE weather_day_in ON COMMIT DROP AS
  SELECT DISTINCT ON (x.day) x.day, x.rain_mm, x.temp_min, x.temp_avg, x.temp_max
    FROM (
      SELECT (r ->> 'day')::date AS day,
             app.weather_measure(r ->> 'rain_mm', 0, 2000) AS rain_mm,
             app.weather_measure(r ->> 'temp_min', -40, 60) AS temp_min,
             app.weather_measure(r ->> 'temp_avg', -40, 60) AS temp_avg,
             app.weather_measure(r ->> 'temp_max', -40, 60) AS temp_max
        FROM pg_catalog.jsonb_array_elements(p_rows) AS r
       WHERE pg_catalog.jsonb_typeof(r) = 'object' AND r ->> 'day' ~ '^[0-9]{4}-(0[1-9]|1[0-2])-(0[1-9]|[12][0-9]|3[01])$'
    ) x
   WHERE x.day BETWEEN v_today - 400 AND v_today AND pg_catalog.num_nonnulls(x.rain_mm, x.temp_min, x.temp_avg, x.temp_max) > 0
   ORDER BY x.day;
  SELECT pg_catalog.count(*) INTO v_read FROM weather_day_in;

  UPDATE public.weather_day d
     SET rain_mm = i.rain_mm, temp_min = i.temp_min, temp_avg = i.temp_avg, temp_max = i.temp_max
    FROM weather_day_in i
   WHERE d.weather_station_id = v_station AND d.day = i.day
     AND (d.rain_mm, d.temp_min, d.temp_avg, d.temp_max) IS DISTINCT FROM (i.rain_mm, i.temp_min, i.temp_avg, i.temp_max);
  GET DIAGNOSTICS v_count = ROW_COUNT;
  v_changed := v_changed + v_count;

  INSERT INTO public.weather_day (weather_station_id, day, rain_mm, temp_min, temp_avg, temp_max)
  SELECT v_station, i.day, i.rain_mm, i.temp_min, i.temp_avg, i.temp_max
    FROM weather_day_in i
   WHERE NOT EXISTS (SELECT 1 FROM public.weather_day d WHERE d.weather_station_id = v_station AND d.day = i.day);
  GET DIAGNOSTICS v_count = ROW_COUNT;
  v_changed := v_changed + v_count;

  DROP TABLE weather_day_in;
  RETURN pg_catalog.jsonb_build_object('read', v_read, 'changed', v_changed);
END;
$$;

-- Uma medida do INMET (texto) como número com uma casa, ou vazio se ilegível ou fora da faixa.
CREATE FUNCTION app.weather_measure(p_text text, p_min numeric, p_max numeric) RETURNS numeric
LANGUAGE sql IMMUTABLE
SET search_path = ''
AS $$
  SELECT CASE WHEN p_text ~ '^-?[0-9]{1,4}(\.[0-9]{1,6})?$' AND p_text::numeric BETWEEN p_min AND p_max
              THEN pg_catalog.round(p_text::numeric, 1) END
$$;

-- Clima do período no painel: um valor por dia (média das filiais do filtro; em cada filial vale a
-- estação mais próxima com dado no dia) e as filiais sem clima.
CREATE FUNCTION app.dashboard_weather(p_from date, p_to date, p_filters jsonb) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  f jsonb := COALESCE(p_filters, '{}'::jsonb);
  f_branch uuid;
  v_branches uuid[];
  v_days jsonb;
  v_sources jsonb;
  v_missing jsonb;
BEGIN
  BEGIN
    f_branch := NULLIF(f ->> 'branch', '')::uuid;
  EXCEPTION WHEN invalid_text_representation THEN
    RAISE EXCEPTION 'Alguns dados informados são inválidos.' USING ERRCODE = 'FA005', DETAIL = 'Filtro do painel.';
  END;
  IF p_from IS NULL OR p_to IS NULL OR p_to < p_from OR p_to - p_from > 400 THEN
    RAISE EXCEPTION 'Alguns dados informados são inválidos.' USING ERRCODE = 'FA005', DETAIL = 'Período do clima.';
  END IF;
  SELECT COALESCE(pg_catalog.array_agg(b) FILTER (WHERE app.has_permission('sales.view', b)), '{}')
    INTO v_branches
    FROM pg_catalog.unnest(app.allowed_branch_ids()) AS b
   WHERE f_branch IS NULL OR b = f_branch;
  IF pg_catalog.cardinality(v_branches) = 0 THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.' USING ERRCODE = 'FA002', DETAIL = 'Painel: sem vendas.';
  END IF;

  WITH
  near AS MATERIALIZED (SELECT * FROM app.weather_branch_stations(v_branches)),
  -- Em cada filial e dia, a estação mais próxima que tem dado.
  picked AS (
    SELECT DISTINCT ON (n.branch_id, d.day) n.branch_id, d.day, d.rain_mm, d.temp_min, d.temp_avg, d.temp_max
      FROM near n
      JOIN public.weather_day d ON d.weather_station_id = n.weather_station_id AND d.deleted_at IS NULL AND d.day BETWEEN p_from AND p_to
     ORDER BY n.branch_id, d.day, n.station_rank
  ),
  by_day AS (
    SELECT p.day, pg_catalog.round(pg_catalog.avg(p.rain_mm), 1) AS rain_mm, pg_catalog.round(pg_catalog.avg(p.temp_min), 1) AS temp_min,
           pg_catalog.round(pg_catalog.avg(p.temp_avg), 1) AS temp_avg, pg_catalog.round(pg_catalog.avg(p.temp_max), 1) AS temp_max,
           pg_catalog.count(*) AS branches
      FROM picked p GROUP BY p.day
  )
  SELECT COALESCE((SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
             'day', x.day, 'rain_mm', x.rain_mm, 'temp_min', x.temp_min, 'temp_avg', x.temp_avg, 'temp_max', x.temp_max,
             'branches', x.branches) ORDER BY x.day) FROM by_day x), '[]'::jsonb),
         COALESCE((SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
             'branch_id', b.id, 'branch', b.name, 'station', s.name, 'state', s.state, 'distance_km', n.distance_km) ORDER BY b.name)
            FROM near n JOIN public.branch b ON b.id = n.branch_id JOIN public.weather_station s ON s.id = n.weather_station_id
           WHERE n.station_rank = 1), '[]'::jsonb),
         COALESCE((SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
             'branch_id', b.id, 'branch', b.name,
             'reason', CASE WHEN b.latitude IS NULL THEN 'location' ELSE 'station' END) ORDER BY b.name)
            FROM public.branch b
           WHERE b.id = ANY (v_branches) AND b.deleted_at IS NULL
             AND NOT EXISTS (SELECT 1 FROM near n WHERE n.branch_id = b.id)), '[]'::jsonb)
    INTO v_days, v_sources, v_missing;

  RETURN pg_catalog.jsonb_build_object('from', p_from, 'to', p_to, 'days', v_days, 'sources', v_sources, 'missing', v_missing);
END;
$$;

REVOKE ALL ON ALL FUNCTIONS IN SCHEMA app FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.weather_put_stations(jsonb), app.weather_wanted(timestamptz), app.weather_put_days(text, jsonb),
  app.dashboard_weather(date, date, jsonb) TO farmaerp_app;
