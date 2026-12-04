-- Up Migration

-- Etapa 6, entrega 6: comparecimento por geolocalização.
--   A filial ganha a localização (latitude, longitude) e o raio em metros. No app, o funcionário
--   toca em "Registrar presença"; o celular manda a posição daquele momento e a central confere se
--   ele está dentro do raio de uma filial em que está habilitado. Dentro, grava a presença.
--   Não é ponto: só a presença, sem saída e sem cálculo de horas.
--   A posição da pessoa não é guardada: ficam a filial, a hora, a distância e a precisão.
--   A presença é imutável. Quem vê a da equipe: attendance.view na filial; cada um vê as próprias.

INSERT INTO permission (code, module, name) VALUES
  ('attendance.view', 'Usuários', 'Ver o comparecimento da equipe na filial');

-- O Gerente dos grupos que já existem passa a ver o comparecimento da loja.
INSERT INTO role_permission (role_id, permission_id)
SELECT r.id, p.id
  FROM role r
 CROSS JOIN permission p
 WHERE r.name = 'Gerente' AND r.deleted_at IS NULL AND r.system_key IS NULL AND p.code = 'attendance.view'
   AND NOT EXISTS (
     SELECT 1 FROM role_permission rp WHERE rp.role_id = r.id AND rp.permission_id = p.id AND rp.deleted_at IS NULL
   );

-- E o dos grupos novos também (a função é a mesma de antes, com attendance.view no Gerente).
CREATE OR REPLACE FUNCTION app.create_default_roles(p_group_id uuid) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  manager_id uuid;
BEGIN
  INSERT INTO public.role (economic_group_id, name, description, system_key)
  VALUES (p_group_id, 'Administrador', 'Acesso total. Não pode ser alterado.', 'administrator');

  INSERT INTO public.role (economic_group_id, name, description)
  VALUES (p_group_id, 'Gerente', 'Urgências da loja: terminais e senhas temporárias.')
  RETURNING id INTO manager_id;

  INSERT INTO public.role (economic_group_id, name, description) VALUES
    (p_group_id, 'Farmacêutico', 'Libera a venda de controlados no PDV e confere o SNGPC.'),
    (p_group_id, 'Operador de caixa', 'Abre o caixa, vende e orça no PDV.'),
    (p_group_id, 'Balconista', 'Monta orçamentos no PDV para o caixa fechar a venda.');

  -- A liberação do custo e o desconto acima do produto ficam só com o Administrador.
  INSERT INTO public.role_permission (role_id, permission_id)
  SELECT manager_id, p.id
    FROM public.permission p
   WHERE p.code IN (
     'users.view', 'users.reset_password', 'terminals.view', 'terminals.request', 'terminals.block',
     'products.view', 'stock.view', 'stock.loss', 'stock.transfer', 'stock.batch_override',
     'customers.view', 'customers.manage', 'fiscal.certificate', 'purchases.view', 'purchases.manage',
     'purchases.post', 'releases.view', 'attendance.view', 'sync.view', 'sync.resolve', 'sales.sell', 'sales.view', 'sales.zero_stock_release', 'controlled.view', 'sales.quote', 'sales.return',
     'users.release_login', 'users.biometrics', 'credit.view', 'credit.manage', 'health_professionals.manage',
     'pdv.quote_clear', 'pdv.sale_cancel', 'pdv.self_service_cancel', 'pdv.customer_create', 'pdv.prescriber_create'
   );
  INSERT INTO public.role_permission (role_id, permission_id)
  SELECT r.id, p.id
    FROM public.role r
    JOIN public.permission p ON p.code IN ('sales.sell', 'sales.quote', 'pdv.quote_clear', 'pdv.customer_create', 'pdv.prescriber_create')
   WHERE r.economic_group_id = p_group_id AND r.name = 'Operador de caixa';
  INSERT INTO public.role_permission (role_id, permission_id)
  SELECT r.id, p.id
    FROM public.role r
    JOIN public.permission p ON p.code IN ('sales.quote', 'pdv.quote_clear', 'pdv.customer_create')
   WHERE r.economic_group_id = p_group_id AND r.name = 'Balconista';
  INSERT INTO public.role_permission (role_id, permission_id)
  SELECT r.id, p.id
    FROM public.role r
    JOIN public.permission p ON p.code IN ('sales.sell', 'sales.quote', 'controlled.dispense', 'controlled.view', 'sngpc.manage',
                                           'health_professionals.manage', 'pdv.quote_clear', 'pdv.sale_cancel',
                                           'pdv.self_service_cancel', 'pdv.customer_create', 'pdv.prescriber_create')
   WHERE r.economic_group_id = p_group_id AND r.name = 'Farmacêutico';
  PERFORM app.seed_manager_limits(manager_id, p_group_id);
END;
$$;

ALTER TABLE branch
  ADD COLUMN latitude numeric(9, 6),
  ADD COLUMN longitude numeric(9, 6),
  ADD COLUMN attendance_radius_m integer,
  ADD CONSTRAINT branch_location_check CHECK (
    (latitude IS NULL AND longitude IS NULL AND attendance_radius_m IS NULL)
    OR (latitude IS NOT NULL AND longitude IS NOT NULL AND attendance_radius_m IS NOT NULL
        AND latitude BETWEEN -90 AND 90 AND longitude BETWEEN -180 AND 180 AND attendance_radius_m BETWEEN 30 AND 1000)
  );

-- A view da filial é recriada para enxergar as colunas novas.
CREATE OR REPLACE VIEW v_branch WITH (security_invoker = true) AS
  SELECT * FROM branch WHERE deleted_at IS NULL;

-- Define (ou tira, com tudo nulo) a localização da filial para o comparecimento.
CREATE FUNCTION app.set_branch_location(p_id uuid, p_latitude numeric, p_longitude numeric, p_radius integer) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  group_id uuid := app.require_structure_manage();
  v_clear boolean := p_latitude IS NULL AND p_longitude IS NULL AND p_radius IS NULL;
BEGIN
  IF NOT v_clear AND (p_latitude IS NULL OR p_longitude IS NULL OR p_radius IS NULL
      OR p_latitude NOT BETWEEN -90 AND 90 OR p_longitude NOT BETWEEN -180 AND 180 OR p_radius NOT BETWEEN 30 AND 1000) THEN
    RAISE EXCEPTION 'A localização da filial é inválida.'
      USING ERRCODE = 'FA548', DETAIL = pg_catalog.format('Latitude %s, longitude %s, raio %s.', p_latitude, p_longitude, p_radius);
  END IF;
  UPDATE public.branch b
     SET latitude = pg_catalog.round(p_latitude, 6), longitude = pg_catalog.round(p_longitude, 6), attendance_radius_m = p_radius
    FROM public.company c
   WHERE b.id = p_id AND b.deleted_at IS NULL AND c.id = b.company_id AND c.economic_group_id = group_id;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.' USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('branch %s.', p_id);
  END IF;
END;
$$;

CREATE TABLE attendance (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  branch_id uuid NOT NULL REFERENCES branch (id),
  user_id uuid NOT NULL REFERENCES user_account (id),
  occurred_at timestamptz NOT NULL DEFAULT now(),
  -- Distância até o ponto da filial e precisão informada pelo celular, em metros.
  distance_m integer NOT NULL CONSTRAINT attendance_distance_check CHECK (distance_m >= 0),
  accuracy_m integer NOT NULL CONSTRAINT attendance_accuracy_check CHECK (accuracy_m >= 0),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid
);
CREATE INDEX attendance_branch_id_idx ON attendance (branch_id, occurred_at);
CREATE INDEX attendance_user_id_idx ON attendance (user_id, occurred_at);
CREATE INDEX attendance_economic_group_id_idx ON attendance (economic_group_id);
CALL app.apply_table_standard('public.attendance');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON attendance
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns(
    'economic_group_id', 'branch_id', 'user_id', 'occurred_at', 'distance_m', 'accuracy_m', 'deleted_at');
CREATE POLICY attendance_select ON attendance FOR SELECT TO farmaerp_app
  USING (
    economic_group_id = (SELECT app.current_user_group())
    AND (user_id = (SELECT app.current_user_id()) OR branch_id = ANY ((SELECT app.permitted_branch_ids('attendance.view'))::uuid[]))
  );
CREATE VIEW v_attendance WITH (security_invoker = true) AS SELECT * FROM attendance WHERE deleted_at IS NULL;
GRANT SELECT ON attendance, v_attendance TO farmaerp_app;

-- Distância em metros entre dois pontos (haversine, raio médio da Terra).
CREATE FUNCTION app.distance_m(p_lat1 numeric, p_lon1 numeric, p_lat2 numeric, p_lon2 numeric) RETURNS integer
LANGUAGE sql IMMUTABLE
SET search_path = ''
AS $$
  SELECT pg_catalog.round(2 * 6371000 * pg_catalog.asin(pg_catalog.sqrt(LEAST(1::float8,
    pg_catalog.power(pg_catalog.sin(pg_catalog.radians((p_lat2 - p_lat1)::float8) / 2), 2)
    + pg_catalog.cos(pg_catalog.radians(p_lat1::float8)) * pg_catalog.cos(pg_catalog.radians(p_lat2::float8))
      * pg_catalog.power(pg_catalog.sin(pg_catalog.radians((p_lon2 - p_lon1)::float8) / 2), 2)
  ))))::integer
$$;

-- Registra a presença de quem está na sessão. p_data: id (opcional), latitude, longitude,
-- accuracy (metros) e mocked (o celular avisou que a localização é simulada).
-- Devolve status "registered" (com a filial e a hora) ou "outside" (com a filial mais próxima e a
-- distância, sem gravar nada). Repetir o envio com o mesmo id, ou tocar de novo em menos de um
-- minuto na mesma filial, devolve a presença que já existe.
CREATE FUNCTION app.register_attendance(p_data jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_user uuid := app.current_user_id();
  v_id uuid;
  v_lat numeric;
  v_lon numeric;
  v_accuracy numeric;
  v_branch record;
  v_row public.attendance;
BEGIN
  IF v_user IS NULL THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.' USING ERRCODE = 'FA006', DETAIL = 'attendance sem usuário na sessão.';
  END IF;
  BEGIN
    v_id := NULLIF(p_data ->> 'id', '')::uuid;
    v_lat := (p_data ->> 'latitude')::numeric;
    v_lon := (p_data ->> 'longitude')::numeric;
    v_accuracy := (p_data ->> 'accuracy')::numeric;
  EXCEPTION WHEN invalid_text_representation OR numeric_value_out_of_range THEN
    v_lat := NULL;
  END;
  IF v_lat IS NULL OR v_lon IS NULL OR v_accuracy IS NULL OR v_lat NOT BETWEEN -90 AND 90 OR v_lon NOT BETWEEN -180 AND 180
      OR v_accuracy < 0 OR v_accuracy > 100000 OR pg_catalog.jsonb_typeof(COALESCE(p_data -> 'mocked', 'false'::jsonb)) <> 'boolean' THEN
    RAISE EXCEPTION 'Alguns dados informados são inválidos.' USING ERRCODE = 'FA005', DETAIL = 'Posição do comparecimento.';
  END IF;

  IF v_id IS NOT NULL THEN
    SELECT a.* INTO v_row FROM public.attendance a WHERE a.id = v_id;
    IF FOUND THEN
      IF v_row.user_id <> v_user THEN
        RAISE EXCEPTION 'Alguns dados informados são inválidos.' USING ERRCODE = 'FA005', DETAIL = pg_catalog.format('attendance %s já existe.', v_id);
      END IF;
      RETURN pg_catalog.jsonb_build_object('status', 'registered', 'id', v_row.id, 'occurredAt', v_row.occurred_at,
        'distanceM', v_row.distance_m, 'branchName', (SELECT b.name FROM public.branch b WHERE b.id = v_row.branch_id));
    END IF;
  END IF;

  IF COALESCE((p_data ->> 'mocked')::boolean, false) THEN
    RAISE EXCEPTION 'A localização do celular está sendo simulada.' USING ERRCODE = 'FA552', DETAIL = pg_catalog.format('Usuário %s.', v_user);
  END IF;

  -- A filial habilitada mais próxima, entre as que têm localização.
  SELECT b.id, b.name, b.attendance_radius_m AS radius, app.distance_m(v_lat, v_lon, b.latitude, b.longitude) AS distance
    INTO v_branch
    FROM public.branch b
   WHERE b.id = ANY (app.allowed_branch_ids()) AND b.deleted_at IS NULL AND b.latitude IS NOT NULL
   ORDER BY 4, b.id
   LIMIT 1;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Nenhuma das suas filiais tem a localização cadastrada.' USING ERRCODE = 'FA550', DETAIL = pg_catalog.format('Usuário %s.', v_user);
  END IF;
  IF v_accuracy > v_branch.radius THEN
    RAISE EXCEPTION 'A localização do celular está imprecisa.'
      USING ERRCODE = 'FA551', DETAIL = pg_catalog.format('Precisão %s m, raio %s m.', pg_catalog.round(v_accuracy), v_branch.radius);
  END IF;
  IF v_branch.distance > v_branch.radius THEN
    RETURN pg_catalog.jsonb_build_object('status', 'outside', 'branchName', v_branch.name, 'distanceM', v_branch.distance, 'radiusM', v_branch.radius);
  END IF;

  SELECT a.* INTO v_row FROM public.attendance a
   WHERE a.user_id = v_user AND a.branch_id = v_branch.id AND a.deleted_at IS NULL
     AND a.occurred_at > pg_catalog.now() - interval '1 minute'
   ORDER BY a.occurred_at DESC LIMIT 1;
  IF NOT FOUND THEN
    INSERT INTO public.attendance (id, economic_group_id, branch_id, user_id, distance_m, accuracy_m)
    VALUES (COALESCE(v_id, pg_catalog.uuidv7()), app.current_user_group(), v_branch.id, v_user, v_branch.distance, pg_catalog.round(v_accuracy)::integer)
    RETURNING * INTO v_row;
  END IF;
  RETURN pg_catalog.jsonb_build_object('status', 'registered', 'id', v_row.id, 'occurredAt', v_row.occurred_at,
    'distanceM', v_row.distance_m, 'branchName', v_branch.name);
END;
$$;

-- As últimas presenças de quem está na sessão.
CREATE FUNCTION app.my_attendance() RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT pg_catalog.jsonb_build_object('entries', COALESCE((
    SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('id', x.id, 'occurredAt', x.occurred_at, 'branchName', x.name) ORDER BY x.occurred_at DESC)
      FROM (
        SELECT a.id, a.occurred_at, b.name
          FROM public.attendance a
          JOIN public.branch b ON b.id = a.branch_id
         WHERE a.user_id = app.current_user_id() AND a.deleted_at IS NULL
         ORDER BY a.occurred_at DESC
         LIMIT 30
      ) x
  ), '[]'::jsonb))
$$;

-- Comparecimento de uma filial num dia (horário de Brasília): quem registrou presença (primeira,
-- última e quantas) e quem, entre os usuários ativos habilitados na filial, não registrou.
-- Sem filial informada, usa a primeira que a pessoa pode ver. Devolve também as filiais visíveis.
CREATE FUNCTION app.attendance_report(p_branch_id uuid, p_day date) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_day date := COALESCE(p_day, (pg_catalog.now() AT TIME ZONE 'America/Sao_Paulo')::date);
  v_from timestamptz := v_day::timestamp AT TIME ZONE 'America/Sao_Paulo';
  v_to timestamptz := (v_day + 1)::timestamp AT TIME ZONE 'America/Sao_Paulo';
  v_branches uuid[] := app.permitted_branch_ids('attendance.view');
  v_branch uuid := p_branch_id;
  v_list jsonb;
BEGIN
  IF pg_catalog.cardinality(v_branches) = 0 OR (v_branch IS NOT NULL AND NOT v_branch = ANY (v_branches)) THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.'
      USING ERRCODE = 'FA002', DETAIL = pg_catalog.format('attendance.view na filial %s.', v_branch);
  END IF;
  SELECT COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
           'id', b.id, 'name', b.name, 'hasLocation', b.latitude IS NOT NULL) ORDER BY b.name, b.id), '[]'::jsonb)
    INTO v_list
    FROM public.branch b WHERE b.id = ANY (v_branches) AND b.deleted_at IS NULL;
  IF v_branch IS NULL THEN
    SELECT b.id INTO v_branch FROM public.branch b WHERE b.id = ANY (v_branches) AND b.deleted_at IS NULL ORDER BY b.name, b.id LIMIT 1;
  END IF;
  RETURN pg_catalog.jsonb_build_object(
    'day', v_day,
    'branchId', v_branch,
    'branches', v_list,
    'present', COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
               'userId', x.user_id, 'name', x.name, 'first', x.first_at, 'last', x.last_at, 'count', x.n) ORDER BY x.first_at, x.name)
        FROM (
          SELECT a.user_id, u.name, pg_catalog.min(a.occurred_at) AS first_at, pg_catalog.max(a.occurred_at) AS last_at, pg_catalog.count(*) AS n
            FROM public.attendance a
            JOIN public.user_account u ON u.id = a.user_id
           WHERE a.branch_id = v_branch AND a.deleted_at IS NULL AND a.occurred_at >= v_from AND a.occurred_at < v_to
           GROUP BY a.user_id, u.name
        ) x
    ), '[]'::jsonb),
    'absent', COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('userId', u.id, 'name', u.name) ORDER BY u.name, u.id)
        FROM public.user_account u
       WHERE u.deleted_at IS NULL AND u.is_active
         AND EXISTS (SELECT 1 FROM public.user_branch ub WHERE ub.user_id = u.id AND ub.branch_id = v_branch AND ub.deleted_at IS NULL)
         AND NOT EXISTS (
           SELECT 1 FROM public.attendance a
            WHERE a.user_id = u.id AND a.branch_id = v_branch AND a.deleted_at IS NULL AND a.occurred_at >= v_from AND a.occurred_at < v_to
         )
    ), '[]'::jsonb)
  );
END;
$$;

GRANT EXECUTE ON FUNCTION app.set_branch_location(uuid, numeric, numeric, integer), app.register_attendance(jsonb),
  app.my_attendance(), app.attendance_report(uuid, date) TO farmaerp_app;

REVOKE ALL ON ALL FUNCTIONS IN SCHEMA app FROM PUBLIC;
