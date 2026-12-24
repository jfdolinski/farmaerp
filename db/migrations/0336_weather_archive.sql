-- Clima: carga pelos pacotes anuais do INMET (pedido de 24/12/2026).
--
-- A API do INMET só entrega os dados por estação com token. Os pacotes anuais de todas as estações
-- automáticas (portal.inmet.gov.br/dadoshistoricos, um ZIP por ano) são abertos e o do ano corrente
-- é republicado de tempos em tempos. A rotina `weather` passa a ler deles o que falta:
--
-- 1. weather_archive_load: qual versão (ETag) do pacote de cada ano já foi lida para cada estação.
--    A rotina só baixa o pacote de novo quando ele mudou ou quando uma filial passou a usar uma
--    estação que ainda não foi lida.
-- 2. app.weather_archive_wanted: as estações em uso que ainda não leram essa versão do pacote.
-- 3. app.weather_archive_done: marca a estação como lida nessa versão.
-- Os dias entram pela mesma app.weather_put_days (até 400 dias para trás, o que o painel usa).

CREATE TABLE weather_archive_load (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  weather_station_id uuid NOT NULL REFERENCES weather_station (id),
  year smallint NOT NULL CONSTRAINT weather_archive_load_year_check CHECK (year BETWEEN 2000 AND 2100),
  -- Versão do pacote no servidor do INMET (cabeçalho ETag ou, na falta, Last-Modified).
  etag text NOT NULL CONSTRAINT weather_archive_load_etag_check CHECK (length(etag) BETWEEN 1 AND 200),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid
);
CREATE UNIQUE INDEX weather_archive_load_station_year_key ON weather_archive_load (weather_station_id, year);
CALL app.apply_table_standard('public.weather_archive_load');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON weather_archive_load
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns('weather_station_id', 'year', 'deleted_at');
CREATE POLICY weather_archive_load_select ON weather_archive_load FOR SELECT TO farmaerp_app USING (false);
CREATE VIEW v_weather_archive_load WITH (security_invoker = true) AS SELECT * FROM weather_archive_load WHERE deleted_at IS NULL;
GRANT SELECT ON weather_archive_load, v_weather_archive_load TO farmaerp_app;

CREATE FUNCTION app.weather_archive_check(p_year integer, p_etag text) RETURNS void
LANGUAGE plpgsql STABLE
SET search_path = ''
AS $$
BEGIN
  PERFORM app.require_weather_worker();
  IF p_year IS NULL OR p_year NOT BETWEEN 2000 AND 2100 OR p_etag IS NULL OR pg_catalog.length(p_etag) NOT BETWEEN 1 AND 200 THEN
    RAISE EXCEPTION 'Alguns dados informados são inválidos.' USING ERRCODE = 'FA005', DETAIL = 'Pacote anual do clima.';
  END IF;
END;
$$;

-- Códigos das estações em uso pelas filiais que ainda não leram esta versão do pacote do ano.
CREATE FUNCTION app.weather_archive_wanted(p_year integer, p_etag text) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  PERFORM app.weather_archive_check(p_year, p_etag);
  RETURN COALESCE((
    SELECT pg_catalog.jsonb_agg(s.code ORDER BY s.code)
      FROM public.weather_station s
     WHERE s.id IN (SELECT bs.weather_station_id FROM app.weather_branch_stations(NULL) bs)
       AND NOT EXISTS (SELECT 1 FROM public.weather_archive_load l
                        WHERE l.weather_station_id = s.id AND l.year = p_year AND l.etag = p_etag AND l.deleted_at IS NULL)), '[]'::jsonb);
END;
$$;

CREATE FUNCTION app.weather_archive_done(p_year integer, p_code text, p_etag text) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_station uuid;
BEGIN
  PERFORM app.weather_archive_check(p_year, p_etag);
  SELECT s.id INTO v_station FROM public.weather_station s WHERE s.code = p_code AND s.deleted_at IS NULL;
  IF v_station IS NULL THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.' USING ERRCODE = 'FA006', DETAIL = 'weather_station.';
  END IF;
  UPDATE public.weather_archive_load SET etag = p_etag
   WHERE weather_station_id = v_station AND year = p_year AND etag IS DISTINCT FROM p_etag;
  INSERT INTO public.weather_archive_load (weather_station_id, year, etag)
  SELECT v_station, p_year, p_etag
   WHERE NOT EXISTS (SELECT 1 FROM public.weather_archive_load l WHERE l.weather_station_id = v_station AND l.year = p_year);
END;
$$;

REVOKE ALL ON ALL FUNCTIONS IN SCHEMA app FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.weather_archive_wanted(integer, text), app.weather_archive_done(integer, text, text) TO farmaerp_app;
