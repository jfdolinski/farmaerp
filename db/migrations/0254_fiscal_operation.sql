-- Cadastro de operações (natureza da operação) do grupo, de entrada e de saída, com os parâmetros
-- que valem quando a operação é executada e os CFOP que fazem parte dela.
-- Esta etapa só cria o cadastro: as rotinas de nota (entrada, devolução, transferência, importação)
-- continuam com as regras atuais e passam a ler o cadastro numa etapa seguinte.

-- name é o texto que vai como natureza da operação (natOp) na nota: até 60 caracteres.
-- direction: entry (entrada) ou exit (saída); não muda depois de criada, porque os CFOP dependem dele.
-- purpose é a finalidade da NF-e (finNFe): 1 normal, 2 complementar, 3 ajuste, 4 devolução.
CREATE TABLE fiscal_operation (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  name text NOT NULL CONSTRAINT fiscal_operation_name_check CHECK (btrim(name) = name AND length(name) BETWEEN 1 AND 60),
  direction text NOT NULL CONSTRAINT fiscal_operation_direction_check CHECK (direction IN ('entry', 'exit')),
  kind text NOT NULL CONSTRAINT fiscal_operation_kind_check CHECK (kind IN (
    'sale', 'purchase', 'sale_return', 'purchase_return', 'transfer', 'bonus', 'shipment', 'shipment_return',
    'loss', 'consumption', 'other')),
  moves_stock boolean NOT NULL DEFAULT true,
  generates_finance boolean NOT NULL DEFAULT false,
  updates_cost boolean NOT NULL DEFAULT false,
  purpose smallint NOT NULL DEFAULT 1 CONSTRAINT fiscal_operation_purpose_check CHECK (purpose BETWEEN 1 AND 4),
  requires_reference boolean NOT NULL DEFAULT false,
  is_active boolean NOT NULL DEFAULT true,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid,
  -- Só a entrada mexe no custo do produto.
  CONSTRAINT fiscal_operation_cost_check CHECK (NOT updates_cost OR direction = 'entry')
);
CREATE UNIQUE INDEX fiscal_operation_name_key ON fiscal_operation (economic_group_id, direction, lower(name))
  WHERE deleted_at IS NULL;
CALL app.apply_table_standard('public.fiscal_operation');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON fiscal_operation
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns('economic_group_id', 'direction');
CREATE POLICY fiscal_operation_select ON fiscal_operation FOR SELECT TO farmaerp_app
  USING (economic_group_id = (SELECT app.current_user_group()));
CREATE VIEW v_fiscal_operation WITH (security_invoker = true) AS SELECT * FROM fiscal_operation WHERE deleted_at IS NULL;

-- CFOP da operação. No grupo, um CFOP pertence a uma única operação: assim a nota recebida é
-- classificada só pelo CFOP. Tirar um CFOP é exclusão lógica.
CREATE TABLE fiscal_operation_cfop (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  operation_id uuid NOT NULL REFERENCES fiscal_operation (id),
  cfop text NOT NULL CONSTRAINT fiscal_operation_cfop_cfop_check CHECK (cfop ~ '^[1-35-7][0-9]{3}$'),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid
);
CREATE UNIQUE INDEX fiscal_operation_cfop_key ON fiscal_operation_cfop (economic_group_id, cfop) WHERE deleted_at IS NULL;
CREATE INDEX fiscal_operation_cfop_operation_idx ON fiscal_operation_cfop (operation_id);
CALL app.apply_table_standard('public.fiscal_operation_cfop');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON fiscal_operation_cfop
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns('economic_group_id', 'operation_id', 'cfop');
CREATE POLICY fiscal_operation_cfop_select ON fiscal_operation_cfop FOR SELECT TO farmaerp_app
  USING (economic_group_id = (SELECT app.current_user_group()));
CREATE VIEW v_fiscal_operation_cfop WITH (security_invoker = true) AS
  SELECT * FROM fiscal_operation_cfop WHERE deleted_at IS NULL;

-- O CFOP segue o sentido da operação: 1, 2 e 3 são de entrada; 5, 6 e 7 são de saída.
-- O grupo da linha vem sempre da operação.
CREATE FUNCTION app.check_fiscal_operation_cfop() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_operation public.fiscal_operation;
BEGIN
  SELECT * INTO v_operation FROM public.fiscal_operation o WHERE o.id = NEW.operation_id;
  NEW.economic_group_id := v_operation.economic_group_id;
  IF (v_operation.direction = 'entry') IS DISTINCT FROM (pg_catalog.left(NEW.cfop, 1) IN ('1', '2', '3')) THEN
    RAISE EXCEPTION 'O CFOP não combina com o sentido da operação.' USING ERRCODE = 'FA325',
      DETAIL = pg_catalog.format('CFOP %s em operação de %s.', NEW.cfop, v_operation.direction);
  END IF;
  RETURN NEW;
END;
$$;
CREATE TRIGGER check_fiscal_operation_cfop BEFORE INSERT ON fiscal_operation_cfop
  FOR EACH ROW EXECUTE FUNCTION app.check_fiscal_operation_cfop();

-- Operações que o Suri já pratica, com os CFOP mais usados de cada uma. O grupo pode mudar tudo.
CREATE FUNCTION app.create_default_fiscal_operations(p_group_id uuid) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_row record;
  v_id uuid;
BEGIN
  IF EXISTS (SELECT 1 FROM public.fiscal_operation o WHERE o.economic_group_id = p_group_id) THEN
    RETURN;
  END IF;
  FOR v_row IN
    SELECT * FROM (VALUES
      ('COMPRA DE MERCADORIA', 'entry', 'purchase', true, true, true, 1, false, ARRAY['1102', '1403', '2102', '2403']),
      ('DEVOLUCAO DE VENDA', 'entry', 'sale_return', true, false, false, 4, true, ARRAY['1202', '1411', '2202', '2411']),
      ('TRANSFERENCIA DE MERCADORIA', 'entry', 'transfer', true, false, false, 1, false, ARRAY['1152', '1409', '2152', '2409']),
      ('VENDA', 'exit', 'sale', true, true, false, 1, false, ARRAY['5102', '5405', '6102', '6108']),
      ('DEVOLUCAO DE COMPRA', 'exit', 'purchase_return', true, false, false, 4, true, ARRAY['5202', '5411', '6202', '6411']),
      ('TRANSFERENCIA DE MERCADORIA', 'exit', 'transfer', true, false, false, 1, false, ARRAY['5152', '5409', '6152', '6409'])
    ) AS t(name, direction, kind, moves_stock, generates_finance, updates_cost, purpose, requires_reference, cfops)
  LOOP
    INSERT INTO public.fiscal_operation
      (economic_group_id, name, direction, kind, moves_stock, generates_finance, updates_cost, purpose, requires_reference)
    VALUES (p_group_id, v_row.name, v_row.direction, v_row.kind, v_row.moves_stock, v_row.generates_finance,
            v_row.updates_cost, v_row.purpose, v_row.requires_reference)
    RETURNING id INTO v_id;
    INSERT INTO public.fiscal_operation_cfop (economic_group_id, operation_id, cfop)
    SELECT p_group_id, v_id, c FROM pg_catalog.unnest(v_row.cfops) AS c;
  END LOOP;
END;
$$;
CREATE FUNCTION app.create_default_fiscal_operations_on_group() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  PERFORM app.create_default_fiscal_operations(NEW.id);
  RETURN NULL;
END;
$$;
CREATE TRIGGER create_default_fiscal_operations AFTER INSERT ON economic_group
  FOR EACH ROW EXECUTE FUNCTION app.create_default_fiscal_operations_on_group();
SELECT app.create_default_fiscal_operations(id) FROM economic_group WHERE deleted_at IS NULL;

-- Lista para a tela: as operações do grupo com os CFOP e se quem consulta pode alterar.
CREATE FUNCTION app.fiscal_operations() RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_group uuid := app.current_user_group();
BEGIN
  IF v_group IS NULL OR NOT (app.has_permission_anywhere('fiscal.view') OR app.has_permission_anywhere('fiscal.manage')) THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.' USING ERRCODE = 'FA002', DETAIL = 'Operações fiscais sem fiscal.view.';
  END IF;
  RETURN pg_catalog.jsonb_build_object(
    'can_manage', app.has_permission_anywhere('fiscal.manage'),
    'operations', COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
               'id', o.id, 'name', o.name, 'direction', o.direction, 'kind', o.kind, 'moves_stock', o.moves_stock,
               'generates_finance', o.generates_finance, 'updates_cost', o.updates_cost, 'purpose', o.purpose,
               'requires_reference', o.requires_reference, 'is_active', o.is_active,
               'cfops', COALESCE((SELECT pg_catalog.jsonb_agg(c.cfop ORDER BY c.cfop) FROM public.fiscal_operation_cfop c
                                   WHERE c.operation_id = o.id AND c.deleted_at IS NULL), '[]'::jsonb))
             ORDER BY o.direction, pg_catalog.lower(o.name))
        FROM public.fiscal_operation o WHERE o.economic_group_id = v_group AND o.deleted_at IS NULL), '[]'::jsonb));
END;
$$;

-- Cria (p_id nulo) ou altera uma operação. p_data: name, direction (só na criação), kind, movesStock,
-- generatesFinance, updatesCost, purpose, requiresReference, isActive e cfops (a lista completa:
-- o que não vier é retirado da operação).
CREATE FUNCTION app.save_fiscal_operation(p_id uuid, p_data jsonb) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_group uuid := app.current_user_group();
  v_name text := pg_catalog.btrim(pg_catalog.regexp_replace(COALESCE(p_data ->> 'name', ''), '\s+', ' ', 'g'));
  v_direction text := p_data ->> 'direction';
  v_kind text := p_data ->> 'kind';
  v_cfops text[];
  v_key text;
  v_id uuid;
BEGIN
  IF v_group IS NULL OR NOT app.has_permission_anywhere('fiscal.manage') THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.' USING ERRCODE = 'FA002', DETAIL = 'Operação fiscal sem fiscal.manage.';
  END IF;
  IF p_id IS NOT NULL THEN
    SELECT o.direction INTO v_direction FROM public.fiscal_operation o
     WHERE o.id = p_id AND o.economic_group_id = v_group AND o.deleted_at IS NULL
       FOR UPDATE;
    IF NOT FOUND THEN
      RAISE EXCEPTION 'O recurso solicitado não foi encontrado.' USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('fiscal_operation %s.', p_id);
    END IF;
  END IF;
  FOREACH v_key IN ARRAY ARRAY['movesStock', 'generatesFinance', 'updatesCost', 'requiresReference', 'isActive'] LOOP
    IF p_data ? v_key AND pg_catalog.jsonb_typeof(p_data -> v_key) <> 'boolean' THEN
      RAISE EXCEPTION 'Os dados da operação são inválidos.' USING ERRCODE = 'FA323', DETAIL = pg_catalog.format('Campo %s.', v_key);
    END IF;
  END LOOP;
  IF pg_catalog.length(v_name) NOT BETWEEN 1 AND 60
     OR v_direction IS NULL OR v_direction NOT IN ('entry', 'exit')
     OR v_kind IS NULL OR v_kind NOT IN ('sale', 'purchase', 'sale_return', 'purchase_return', 'transfer', 'bonus', 'shipment',
                                         'shipment_return', 'loss', 'consumption', 'other')
     OR (p_data ? 'purpose' AND (pg_catalog.jsonb_typeof(p_data -> 'purpose') <> 'number' OR (p_data ->> 'purpose') NOT IN ('1', '2', '3', '4')))
     OR (p_data ? 'cfops' AND pg_catalog.jsonb_typeof(p_data -> 'cfops') <> 'array')
     OR pg_catalog.jsonb_array_length(COALESCE(p_data -> 'cfops', '[]'::jsonb)) > 200
     OR EXISTS (SELECT 1 FROM pg_catalog.jsonb_array_elements(COALESCE(p_data -> 'cfops', '[]'::jsonb)) e
                 WHERE pg_catalog.jsonb_typeof(e) <> 'string' OR (e #>> '{}') !~ '^[1-35-7][0-9]{3}$')
     OR (COALESCE((p_data ->> 'updatesCost')::boolean, false) AND v_direction <> 'entry') THEN
    RAISE EXCEPTION 'Os dados da operação são inválidos.' USING ERRCODE = 'FA323', DETAIL = 'Nome, sentido, tipo, finalidade, custo ou CFOP.';
  END IF;
  SELECT COALESCE(pg_catalog.array_agg(DISTINCT e #>> '{}'), '{}') INTO v_cfops
    FROM pg_catalog.jsonb_array_elements(COALESCE(p_data -> 'cfops', '[]'::jsonb)) e;
  IF EXISTS (SELECT 1 FROM pg_catalog.unnest(v_cfops) AS c
              WHERE (v_direction = 'entry') IS DISTINCT FROM (pg_catalog.left(c, 1) IN ('1', '2', '3'))) THEN
    RAISE EXCEPTION 'O CFOP não combina com o sentido da operação.' USING ERRCODE = 'FA325', DETAIL = 'CFOP de outro sentido na lista.';
  END IF;
  IF EXISTS (SELECT 1 FROM public.fiscal_operation o
              WHERE o.economic_group_id = v_group AND o.deleted_at IS NULL AND o.direction = v_direction
                AND pg_catalog.lower(o.name) = pg_catalog.lower(v_name) AND o.id IS DISTINCT FROM p_id) THEN
    RAISE EXCEPTION 'Já existe uma operação com este nome.' USING ERRCODE = 'FA324', DETAIL = 'Nome repetido no grupo e no sentido.';
  END IF;
  IF EXISTS (SELECT 1 FROM public.fiscal_operation_cfop c
              WHERE c.economic_group_id = v_group AND c.deleted_at IS NULL AND c.cfop = ANY (v_cfops)
                AND c.operation_id IS DISTINCT FROM p_id) THEN
    RAISE EXCEPTION 'Um dos CFOP já pertence a outra operação.' USING ERRCODE = 'FA326', DETAIL = 'CFOP repetido no grupo.';
  END IF;
  IF p_id IS NULL THEN
    INSERT INTO public.fiscal_operation
      (economic_group_id, name, direction, kind, moves_stock, generates_finance, updates_cost, purpose, requires_reference, is_active)
    VALUES (v_group, v_name, v_direction, v_kind, COALESCE((p_data ->> 'movesStock')::boolean, true),
            COALESCE((p_data ->> 'generatesFinance')::boolean, false), COALESCE((p_data ->> 'updatesCost')::boolean, false),
            COALESCE((p_data ->> 'purpose')::smallint, 1), COALESCE((p_data ->> 'requiresReference')::boolean, false),
            COALESCE((p_data ->> 'isActive')::boolean, true))
    RETURNING id INTO v_id;
  ELSE
    UPDATE public.fiscal_operation o
       SET name = v_name, kind = v_kind,
           moves_stock = COALESCE((p_data ->> 'movesStock')::boolean, o.moves_stock),
           generates_finance = COALESCE((p_data ->> 'generatesFinance')::boolean, o.generates_finance),
           updates_cost = COALESCE((p_data ->> 'updatesCost')::boolean, o.updates_cost),
           purpose = COALESCE((p_data ->> 'purpose')::smallint, o.purpose),
           requires_reference = COALESCE((p_data ->> 'requiresReference')::boolean, o.requires_reference),
           is_active = COALESCE((p_data ->> 'isActive')::boolean, o.is_active)
     WHERE o.id = p_id
    RETURNING o.id INTO v_id;
  END IF;
  IF p_data ? 'cfops' OR p_id IS NULL THEN
    UPDATE public.fiscal_operation_cfop c SET deleted_at = pg_catalog.now()
     WHERE c.operation_id = v_id AND c.deleted_at IS NULL AND NOT (c.cfop = ANY (v_cfops));
    INSERT INTO public.fiscal_operation_cfop (economic_group_id, operation_id, cfop)
    SELECT v_group, v_id, c FROM pg_catalog.unnest(v_cfops) AS c
     WHERE NOT EXISTS (SELECT 1 FROM public.fiscal_operation_cfop x
                        WHERE x.operation_id = v_id AND x.cfop = c AND x.deleted_at IS NULL);
  END IF;
  RETURN v_id;
END;
$$;

-- Operação ativa do grupo a que um CFOP pertence (nulo quando nenhuma): é por aqui que as rotinas
-- de nota vão ler os parâmetros.
CREATE FUNCTION app.fiscal_operation_for_cfop(p_group_id uuid, p_cfop text) RETURNS uuid
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT o.id
    FROM public.fiscal_operation_cfop c
    JOIN public.fiscal_operation o ON o.id = c.operation_id AND o.deleted_at IS NULL AND o.is_active
   WHERE c.economic_group_id = p_group_id AND c.cfop = p_cfop AND c.deleted_at IS NULL
$$;

REVOKE ALL ON ALL FUNCTIONS IN SCHEMA app FROM PUBLIC;
GRANT SELECT ON fiscal_operation, v_fiscal_operation, fiscal_operation_cfop, v_fiscal_operation_cfop TO farmaerp_app;
GRANT EXECUTE ON FUNCTION app.fiscal_operations(), app.save_fiscal_operation(uuid, jsonb) TO farmaerp_app;
