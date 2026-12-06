-- Up Migration

-- Contagem por amostra (acuracidade do estoque).
--   Na retaguarda, quem cuida do estoque agenda a contagem de uma filial: escolhe quem conta, a
--   data ou a repetição e as regras que montam a amostra:
--     * por categoria ou subcategoria, com a quantidade de produtos sorteados em cada uma;
--     * produtos com saldo e sem venda há N dias;
--     * produtos das vendas canceladas no período;
--     * produtos de todas as devoluções no período;
--     * produtos das notas de compra que precisaram de aprovação do supervisor (divergência da
--       conferência aceita ou custo liberado acima da tolerância).
--   No dia, o sistema monta a lista e ela aparece no Suri Equipe de quem foi escolhido. A contagem
--   é cega: o app não recebe o saldo. Na hora em que o item é contado, o banco guarda o saldo
--   daquele momento ao lado do contado.
--   A contagem não mexe no estoque. A diferença fica na retaguarda, com o motivo de cada produto
--   estar na amostra; quem tem stock.adjust ajusta (a API confirma a senha) ou mantém o saldo.
--   O Gerente passa a ter stock.adjust, dentro do limite de valor do perfil.
--   Produto controlado por lote não é ajustado por aqui: o ajuste dele é feito no Estoque, por lote.

INSERT INTO permission (code, module, name) VALUES
  ('stock.sample_schedule', 'Estoque', 'Agendar a contagem por amostra e ver a acuracidade'),
  ('stock.sample_count', 'Estoque', 'Fazer a contagem por amostra no Suri Equipe');

INSERT INTO role_permission (role_id, permission_id)
SELECT r.id, p.id
  FROM role r
 CROSS JOIN permission p
 WHERE r.name = 'Gerente' AND r.deleted_at IS NULL AND r.system_key IS NULL
   AND p.code IN ('stock.sample_schedule', 'stock.sample_count', 'stock.adjust')
   AND NOT EXISTS (
     SELECT 1 FROM role_permission rp WHERE rp.role_id = r.id AND rp.permission_id = p.id AND rp.deleted_at IS NULL
   );

-- O Gerente dos grupos novos também (a função é a mesma de antes, com as três permissões).
CREATE OR REPLACE FUNCTION app.create_default_roles(p_group_id uuid)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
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
     'products.view', 'stock.view', 'stock.adjust', 'stock.sample_schedule', 'stock.sample_count', 'stock.loss', 'stock.transfer', 'stock.batch_override',
     'customers.view', 'customers.manage', 'fiscal.certificate', 'purchases.view', 'purchases.manage', 'purchases.receive',
     'purchases.post', 'releases.view', 'attendance.view', 'sales.margin_release', 'sync.view', 'sync.resolve', 'sales.sell', 'sales.view', 'sales.zero_stock_release', 'controlled.view', 'sales.quote', 'sales.return',
     'users.release_login', 'users.biometrics', 'credit.view', 'credit.manage', 'health_professionals.manage',
     'pdv.quote_clear', 'pdv.sale_cancel', 'pdv.self_service_cancel', 'pdv.customer_create', 'pdv.profit_indicator', 'pdv.prescriber_create'
   );
  INSERT INTO public.role_permission (role_id, permission_id)
  SELECT r.id, p.id
    FROM public.role r
    JOIN public.permission p ON p.code IN ('sales.sell', 'sales.quote', 'pdv.quote_clear', 'pdv.customer_create', 'pdv.profit_indicator', 'pdv.prescriber_create')
   WHERE r.economic_group_id = p_group_id AND r.name = 'Operador de caixa';
  INSERT INTO public.role_permission (role_id, permission_id)
  SELECT r.id, p.id
    FROM public.role r
    JOIN public.permission p ON p.code IN ('sales.quote', 'pdv.quote_clear', 'pdv.customer_create', 'pdv.profit_indicator')
   WHERE r.economic_group_id = p_group_id AND r.name = 'Balconista';
  INSERT INTO public.role_permission (role_id, permission_id)
  SELECT r.id, p.id
    FROM public.role r
    JOIN public.permission p ON p.code IN ('sales.sell', 'sales.quote', 'controlled.dispense', 'controlled.view', 'sngpc.manage',
                                           'health_professionals.manage', 'pdv.quote_clear', 'pdv.sale_cancel',
                                           'pdv.self_service_cancel', 'pdv.customer_create', 'pdv.profit_indicator', 'pdv.prescriber_create')
   WHERE r.economic_group_id = p_group_id AND r.name = 'Farmacêutico';
  PERFORM app.seed_manager_limits(manager_id, p_group_id);
END;
$function$;

CREATE TABLE sample_count_schedule (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  branch_id uuid NOT NULL REFERENCES branch (id),
  name text NOT NULL CONSTRAINT sample_count_schedule_name_check CHECK (btrim(name) <> '' AND length(name) <= 80),
  -- Quem conta.
  assignee_id uuid NOT NULL REFERENCES user_account (id),
  frequency text NOT NULL CONSTRAINT sample_count_schedule_frequency_check CHECK (frequency IN ('once', 'daily', 'weekly', 'monthly')),
  -- Dia da próxima contagem (vazio: a contagem única já foi gerada).
  next_run_on date,
  active boolean NOT NULL DEFAULT true,
  -- Regras da amostra, já conferidas por app.sample_count_rules.
  rules jsonb NOT NULL CONSTRAINT sample_count_schedule_rules_check CHECK (jsonb_typeof(rules) = 'object'),
  created_by uuid REFERENCES user_account (id),
  last_generated_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid
);
CREATE INDEX sample_count_schedule_economic_group_id_idx ON sample_count_schedule (economic_group_id);
CREATE INDEX sample_count_schedule_branch_id_idx ON sample_count_schedule (branch_id);
CREATE INDEX sample_count_schedule_assignee_id_idx ON sample_count_schedule (assignee_id);
CREATE INDEX sample_count_schedule_due_idx ON sample_count_schedule (economic_group_id, next_run_on) WHERE active AND deleted_at IS NULL;
CALL app.apply_table_standard('public.sample_count_schedule');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON sample_count_schedule
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns('economic_group_id', 'branch_id', 'created_by');
CREATE POLICY sample_count_schedule_select ON sample_count_schedule FOR SELECT TO farmaerp_app
  USING (economic_group_id = (SELECT app.current_user_group()) AND branch_id = ANY ((SELECT app.allowed_branch_ids())::uuid[]));
CREATE VIEW v_sample_count_schedule WITH (security_invoker = true) AS SELECT * FROM sample_count_schedule WHERE deleted_at IS NULL;
GRANT SELECT ON sample_count_schedule, v_sample_count_schedule TO farmaerp_app;

CREATE TABLE sample_count (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  branch_id uuid NOT NULL REFERENCES branch (id),
  schedule_id uuid NOT NULL REFERENCES sample_count_schedule (id),
  name text NOT NULL CONSTRAINT sample_count_name_check CHECK (btrim(name) <> '' AND length(name) <= 80),
  assignee_id uuid NOT NULL REFERENCES user_account (id),
  due_on date NOT NULL,
  -- open: contando; counted: tudo contado, esperando a conferência; closed: conferida.
  status text NOT NULL DEFAULT 'open' CONSTRAINT sample_count_status_check CHECK (status IN ('open', 'counted', 'closed')),
  counted_at timestamptz,
  closed_at timestamptz,
  closed_by uuid REFERENCES user_account (id),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid,
  CONSTRAINT sample_count_closed_check CHECK ((status = 'closed') = (closed_at IS NOT NULL))
);
CREATE UNIQUE INDEX sample_count_schedule_day_key ON sample_count (schedule_id, due_on) WHERE deleted_at IS NULL;
CREATE INDEX sample_count_economic_group_id_idx ON sample_count (economic_group_id);
CREATE INDEX sample_count_branch_id_idx ON sample_count (branch_id, due_on DESC);
CREATE INDEX sample_count_assignee_idx ON sample_count (assignee_id) WHERE status = 'open' AND deleted_at IS NULL;
CREATE INDEX sample_count_closed_by_idx ON sample_count (closed_by);
CALL app.apply_table_standard('public.sample_count');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON sample_count
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns('economic_group_id', 'branch_id', 'schedule_id', 'assignee_id', 'due_on');
CREATE POLICY sample_count_select ON sample_count FOR SELECT TO farmaerp_app
  USING (economic_group_id = (SELECT app.current_user_group()) AND branch_id = ANY ((SELECT app.allowed_branch_ids())::uuid[]));
CREATE VIEW v_sample_count WITH (security_invoker = true) AS SELECT * FROM sample_count WHERE deleted_at IS NULL;
GRANT SELECT ON sample_count, v_sample_count TO farmaerp_app;

CREATE TABLE sample_count_item (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  branch_id uuid NOT NULL REFERENCES branch (id),
  count_id uuid NOT NULL REFERENCES sample_count (id),
  product_id uuid NOT NULL REFERENCES product (id),
  -- Por que o produto entrou na amostra: lista de {code, detail}.
  reasons jsonb NOT NULL CONSTRAINT sample_count_item_reasons_check CHECK (jsonb_typeof(reasons) = 'array' AND jsonb_array_length(reasons) > 0),
  counted_quantity numeric(14, 3) CONSTRAINT sample_count_item_quantity_check CHECK (counted_quantity >= 0 AND counted_quantity <= 9999999),
  -- Saldo da filial na hora em que o item foi contado.
  system_quantity numeric(14, 3),
  counted_at timestamptz,
  counted_by uuid REFERENCES user_account (id),
  -- adjusted: o estoque foi ajustado para o contado; kept: a diferença foi vista e o saldo ficou.
  resolution text CONSTRAINT sample_count_item_resolution_check CHECK (resolution IN ('adjusted', 'kept')),
  movement_id uuid REFERENCES stock_movement (id),
  resolved_at timestamptz,
  resolved_by uuid REFERENCES user_account (id),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid,
  CONSTRAINT sample_count_item_counted_check CHECK (
    (counted_quantity IS NULL) = (counted_at IS NULL) AND (counted_quantity IS NULL) = (system_quantity IS NULL)
    AND (counted_quantity IS NULL) = (counted_by IS NULL)
  ),
  CONSTRAINT sample_count_item_resolved_check CHECK (
    (resolution IS NULL) = (resolved_at IS NULL) AND (resolution IS NULL) = (resolved_by IS NULL)
    AND (resolution IS NULL OR counted_quantity IS NOT NULL) AND (movement_id IS NULL OR resolution = 'adjusted')
  )
);
CREATE UNIQUE INDEX sample_count_item_key ON sample_count_item (count_id, product_id) WHERE deleted_at IS NULL;
CREATE INDEX sample_count_item_economic_group_id_idx ON sample_count_item (economic_group_id);
CREATE INDEX sample_count_item_branch_id_idx ON sample_count_item (branch_id);
CREATE INDEX sample_count_item_product_id_idx ON sample_count_item (product_id);
CREATE INDEX sample_count_item_movement_id_idx ON sample_count_item (movement_id);
CREATE INDEX sample_count_item_counted_by_idx ON sample_count_item (counted_by);
CREATE INDEX sample_count_item_resolved_by_idx ON sample_count_item (resolved_by);
CALL app.apply_table_standard('public.sample_count_item');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON sample_count_item
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns('economic_group_id', 'branch_id', 'count_id', 'product_id', 'reasons');
CREATE POLICY sample_count_item_select ON sample_count_item FOR SELECT TO farmaerp_app
  USING (economic_group_id = (SELECT app.current_user_group()) AND branch_id = ANY ((SELECT app.allowed_branch_ids())::uuid[]));
CREATE VIEW v_sample_count_item WITH (security_invoker = true) AS SELECT * FROM sample_count_item WHERE deleted_at IS NULL;
GRANT SELECT ON sample_count_item, v_sample_count_item TO farmaerp_app;

-- Confere as regras e devolve só o que vale. Sem nenhuma regra ligada, ou com número fora do
-- limite, recusa.
CREATE FUNCTION app.sample_count_rules(p_rules jsonb, p_group_id uuid) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  entry jsonb;
  subcategories jsonb := '[]'::jsonb;
  category uuid;
  quantity integer;
  no_sale jsonb;
  days integer;
  period integer;
  canceled boolean := COALESCE((p_rules ->> 'canceledSales')::boolean, false);
  returns boolean := COALESCE((p_rules ->> 'returns')::boolean, false);
  invoices boolean := COALESCE((p_rules ->> 'releasedInvoices')::boolean, false);
BEGIN
  IF pg_catalog.jsonb_typeof(COALESCE(p_rules -> 'subcategories', '[]'::jsonb)) <> 'array'
     OR pg_catalog.jsonb_array_length(COALESCE(p_rules -> 'subcategories', '[]'::jsonb)) > 50 THEN
    RAISE EXCEPTION 'As regras da contagem são inválidas.' USING ERRCODE = 'FA573', DETAIL = 'Lista de categorias inválida.';
  END IF;
  FOR entry IN SELECT * FROM pg_catalog.jsonb_array_elements(COALESCE(p_rules -> 'subcategories', '[]'::jsonb)) LOOP
    category := (entry ->> 'categoryId')::uuid;
    quantity := (entry ->> 'quantity')::integer;
    IF quantity IS NULL OR quantity NOT BETWEEN 1 AND 200 OR NOT EXISTS (
      SELECT 1 FROM public.product_category c WHERE c.id = category AND c.economic_group_id = p_group_id AND c.deleted_at IS NULL
    ) THEN
      RAISE EXCEPTION 'As regras da contagem são inválidas.'
        USING ERRCODE = 'FA573', DETAIL = 'Categoria inexistente ou quantidade fora de 1 a 200.';
    END IF;
    subcategories := subcategories || pg_catalog.jsonb_build_object('categoryId', category, 'quantity', quantity);
  END LOOP;
  IF pg_catalog.jsonb_typeof(p_rules -> 'noSale') = 'object' THEN
    days := (p_rules -> 'noSale' ->> 'days')::integer;
    quantity := (p_rules -> 'noSale' ->> 'quantity')::integer;
    IF days IS NULL OR days NOT BETWEEN 1 AND 730 OR quantity IS NULL OR quantity NOT BETWEEN 1 AND 500 THEN
      RAISE EXCEPTION 'As regras da contagem são inválidas.'
        USING ERRCODE = 'FA573', DETAIL = 'Sem venda: dias fora de 1 a 730 ou quantidade fora de 1 a 500.';
    END IF;
    no_sale := pg_catalog.jsonb_build_object('days', days, 'quantity', quantity);
  END IF;
  period := COALESCE((p_rules ->> 'periodDays')::integer, 7);
  IF period NOT BETWEEN 1 AND 90 THEN
    RAISE EXCEPTION 'As regras da contagem são inválidas.' USING ERRCODE = 'FA573', DETAIL = 'Período fora de 1 a 90 dias.';
  END IF;
  IF pg_catalog.jsonb_array_length(subcategories) = 0 AND no_sale IS NULL AND NOT canceled AND NOT returns AND NOT invoices THEN
    RAISE EXCEPTION 'As regras da contagem são inválidas.' USING ERRCODE = 'FA573', DETAIL = 'Nenhuma regra escolhida.';
  END IF;
  RETURN pg_catalog.jsonb_build_object(
    'subcategories', subcategories, 'noSale', no_sale, 'canceledSales', canceled, 'returns', returns,
    'releasedInvoices', invoices, 'periodDays', period);
EXCEPTION WHEN invalid_text_representation OR numeric_value_out_of_range THEN
  RAISE EXCEPTION 'As regras da contagem são inválidas.' USING ERRCODE = 'FA573', DETAIL = 'Valor fora do formato.';
END;
$$;

-- Cria (p_id vazio) ou altera o agendamento. Quem conta precisa poder contar na filial.
CREATE FUNCTION app.save_sample_count_schedule(p_id uuid, p_data jsonb) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  group_id uuid := app.current_user_group();
  existing public.sample_count_schedule;
  branch uuid;
  assignee uuid := (p_data ->> 'assigneeId')::uuid;
  clean_name text := pg_catalog.btrim(COALESCE(p_data ->> 'name', ''));
  how_often text := p_data ->> 'frequency';
  start_on date := (p_data ->> 'startOn')::date;
  clean_rules jsonb;
  result_id uuid;
BEGIN
  IF p_id IS NOT NULL THEN
    SELECT * INTO existing FROM public.sample_count_schedule s
     WHERE s.id = p_id AND s.economic_group_id = group_id AND s.deleted_at IS NULL
     FOR UPDATE;
    IF NOT FOUND THEN
      RAISE EXCEPTION 'O recurso solicitado não foi encontrado.'
        USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('sample_count_schedule %s.', p_id);
    END IF;
    branch := existing.branch_id;
  ELSE
    branch := (p_data ->> 'branchId')::uuid;
  END IF;
  PERFORM app.require_branch_permission('stock.sample_schedule', branch);
  IF clean_name = '' OR pg_catalog.length(clean_name) > 80 OR how_often IS NULL
     OR how_often NOT IN ('once', 'daily', 'weekly', 'monthly') OR start_on IS NULL OR start_on < app.local_today() THEN
    RAISE EXCEPTION 'Alguns dados informados são inválidos.'
      USING ERRCODE = 'FA005', DETAIL = 'Nome, repetição ou data do agendamento inválidos.';
  END IF;
  IF assignee IS NULL OR NOT EXISTS (
    SELECT 1 FROM public.user_account u WHERE u.id = assignee AND u.economic_group_id = group_id AND u.deleted_at IS NULL
  ) OR NOT app.user_has_permission(assignee, 'stock.sample_count', branch) THEN
    RAISE EXCEPTION 'Esta pessoa não pode fazer a contagem nesta filial.'
      USING ERRCODE = 'FA574', DETAIL = pg_catalog.format('Usuário %s sem stock.sample_count na filial %s.', assignee, branch);
  END IF;
  clean_rules := app.sample_count_rules(p_data -> 'rules', group_id);
  IF p_id IS NULL THEN
    INSERT INTO public.sample_count_schedule (economic_group_id, branch_id, name, assignee_id, frequency, next_run_on, rules, created_by)
    VALUES (group_id, branch, clean_name, assignee, how_often, start_on, clean_rules, app.current_user_id())
    RETURNING id INTO result_id;
  ELSE
    UPDATE public.sample_count_schedule
       SET name = clean_name, assignee_id = assignee, frequency = how_often, next_run_on = start_on, rules = clean_rules, active = true
     WHERE id = p_id
    RETURNING id INTO result_id;
  END IF;
  RETURN result_id;
EXCEPTION WHEN invalid_text_representation OR datetime_field_overflow OR invalid_datetime_format THEN
  RAISE EXCEPTION 'Alguns dados informados são inválidos.' USING ERRCODE = 'FA005', DETAIL = 'Agendamento com valor fora do formato.';
END;
$$;

-- Liga ou desliga o agendamento (desligado não gera contagem).
CREATE FUNCTION app.set_sample_count_schedule_active(p_id uuid, p_active boolean) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  existing public.sample_count_schedule;
BEGIN
  SELECT * INTO existing FROM public.sample_count_schedule s
   WHERE s.id = p_id AND s.economic_group_id = app.current_user_group() AND s.deleted_at IS NULL
   FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.'
      USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('sample_count_schedule %s.', p_id);
  END IF;
  PERFORM app.require_branch_permission('stock.sample_schedule', existing.branch_id);
  UPDATE public.sample_count_schedule SET active = COALESCE(p_active, false) WHERE id = p_id;
END;
$$;

-- Monta a contagem do agendamento para o dia: aplica as regras, junta os motivos por produto e
-- grava a lista. Sem produto nenhum, não cria a contagem. Devolve o id (ou nulo).
CREATE FUNCTION app.build_sample_count(p_schedule public.sample_count_schedule, p_due_on date) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  rules jsonb := p_schedule.rules;
  since timestamptz := pg_catalog.now() - pg_catalog.make_interval(days => (p_schedule.rules ->> 'periodDays')::integer);
  no_sale_days integer := (p_schedule.rules -> 'noSale' ->> 'days')::integer;
  count_id uuid;
BEGIN
  IF EXISTS (SELECT 1 FROM public.sample_count c WHERE c.schedule_id = p_schedule.id AND c.due_on = p_due_on AND c.deleted_at IS NULL) THEN
    RETURN NULL;
  END IF;
  CREATE TEMPORARY TABLE IF NOT EXISTS pg_temp.sample_pick (product_id uuid, code text, detail text) ON COMMIT DROP;
  TRUNCATE pg_temp.sample_pick;

  -- Categoria ou subcategoria: sorteio entre os produtos dela (e das filhas) com saldo na filial.
  INSERT INTO pg_temp.sample_pick
  SELECT picked.product_id, 'subcategory', picked.category_name
    FROM pg_catalog.jsonb_array_elements(rules -> 'subcategories') AS rule
   CROSS JOIN LATERAL (
     WITH RECURSIVE tree AS (
       SELECT c.id, c.name FROM public.product_category c WHERE c.id = (rule ->> 'categoryId')::uuid AND c.deleted_at IS NULL
       UNION ALL
       SELECT c.id, t.name FROM public.product_category c JOIN tree t ON c.parent_id = t.id WHERE c.deleted_at IS NULL
     )
     SELECT p.id AS product_id, t.name AS category_name
       FROM tree t
       JOIN public.product p ON p.category_id = t.id AND p.deleted_at IS NULL AND p.economic_group_id = p_schedule.economic_group_id
      WHERE EXISTS (
        SELECT 1 FROM public.stock_balance sb
         WHERE sb.branch_id = p_schedule.branch_id AND sb.product_id = p.id AND sb.deleted_at IS NULL AND sb.quantity <> 0)
      ORDER BY pg_catalog.random()
      LIMIT (rule ->> 'quantity')::integer
   ) picked;

  -- Sem venda: tem saldo na filial e não vendeu nos últimos N dias.
  IF no_sale_days IS NOT NULL THEN
    INSERT INTO pg_temp.sample_pick
    SELECT stocked.product_id, 'no_sale',
           (SELECT pg_catalog.to_char(pg_catalog.max(s.sold_at) AT TIME ZONE 'America/Sao_Paulo', 'DD/MM/YYYY')
              FROM public.sale_item si JOIN public.sale s ON s.id = si.sale_id
             WHERE si.product_id = stocked.product_id AND s.branch_id = p_schedule.branch_id AND s.deleted_at IS NULL AND si.deleted_at IS NULL)
      FROM (
        SELECT sb.product_id FROM public.stock_balance sb
         WHERE sb.branch_id = p_schedule.branch_id AND sb.deleted_at IS NULL
         GROUP BY sb.product_id HAVING pg_catalog.sum(sb.quantity) > 0
      ) stocked
     WHERE NOT EXISTS (
       SELECT 1 FROM public.sale_item si JOIN public.sale s ON s.id = si.sale_id
        WHERE si.product_id = stocked.product_id AND s.branch_id = p_schedule.branch_id AND s.deleted_at IS NULL
          AND si.deleted_at IS NULL AND s.canceled_at IS NULL
          AND s.sold_at > pg_catalog.now() - pg_catalog.make_interval(days => no_sale_days))
     ORDER BY pg_catalog.random()
     LIMIT (rules -> 'noSale' ->> 'quantity')::integer;
  END IF;

  -- Vendas canceladas no período.
  IF (rules ->> 'canceledSales')::boolean THEN
    INSERT INTO pg_temp.sample_pick
    SELECT si.product_id, 'canceled_sale', pg_catalog.string_agg(DISTINCT s.code, ', ' ORDER BY s.code)
      FROM public.sale s JOIN public.sale_item si ON si.sale_id = s.id AND si.deleted_at IS NULL
     WHERE s.branch_id = p_schedule.branch_id AND s.deleted_at IS NULL AND s.canceled_at >= since
     GROUP BY si.product_id;
  END IF;

  -- Devoluções do período, todas.
  IF (rules ->> 'returns')::boolean THEN
    INSERT INTO pg_temp.sample_pick
    SELECT si.product_id, 'return', pg_catalog.string_agg(DISTINCT r.code, ', ' ORDER BY r.code)
      FROM public.sale_return r
      JOIN public.sale_return_item ri ON ri.sale_return_id = r.id AND ri.deleted_at IS NULL
      JOIN public.sale_item si ON si.id = ri.sale_item_id
     WHERE r.branch_id = p_schedule.branch_id AND r.deleted_at IS NULL AND r.returned_at >= since
     GROUP BY si.product_id;
  END IF;

  -- Notas de compra que precisaram do supervisor: divergência da conferência aceita ou custo liberado.
  IF (rules ->> 'releasedInvoices')::boolean THEN
    INSERT INTO pg_temp.sample_pick
    SELECT released.product_id, 'released_invoice', pg_catalog.string_agg(DISTINCT released.number::text, ', ' ORDER BY released.number::text)
      FROM (
        SELECT it.product_id, i.number
          FROM public.purchase_checkin k
          JOIN public.purchase_invoice i ON i.id = k.invoice_id
          JOIN public.purchase_invoice_item it ON it.invoice_id = i.id AND it.deleted_at IS NULL AND it.product_id IS NOT NULL
         WHERE k.branch_id = p_schedule.branch_id AND k.deleted_at IS NULL AND k.status = 'accepted' AND k.accepted_at >= since
        UNION ALL
        SELECT cr.product_id, i.number
          FROM public.purchase_invoice_item_cost_release cr
          JOIN public.purchase_invoice_item it ON it.id = cr.item_id
          JOIN public.purchase_invoice i ON i.id = it.invoice_id
         WHERE cr.branch_id = p_schedule.branch_id AND cr.deleted_at IS NULL AND cr.created_at >= since
      ) released
     GROUP BY released.product_id;
  END IF;

  IF NOT EXISTS (SELECT 1 FROM pg_temp.sample_pick) THEN
    RETURN NULL;
  END IF;
  INSERT INTO public.sample_count (economic_group_id, branch_id, schedule_id, name, assignee_id, due_on)
  VALUES (p_schedule.economic_group_id, p_schedule.branch_id, p_schedule.id, p_schedule.name, p_schedule.assignee_id, p_due_on)
  RETURNING id INTO count_id;
  INSERT INTO public.sample_count_item (economic_group_id, branch_id, count_id, product_id, reasons)
  SELECT p_schedule.economic_group_id, p_schedule.branch_id, count_id, pick.product_id,
         pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('code', pick.code, 'detail', pick.detail) ORDER BY pick.code)
    FROM pg_temp.sample_pick pick
    JOIN public.product p ON p.id = pick.product_id AND p.deleted_at IS NULL
   GROUP BY pick.product_id;
  RETURN count_id;
END;
$$;

-- Dia seguinte do agendamento depois de gerar a contagem de p_due_on.
CREATE FUNCTION app.sample_count_next_run(p_frequency text, p_due_on date) RETURNS date
LANGUAGE sql STABLE
SET search_path = ''
AS $$
  SELECT CASE p_frequency
    WHEN 'daily' THEN GREATEST(p_due_on, app.local_today()) + 1
    WHEN 'weekly' THEN p_due_on + 7 * (1 + GREATEST(app.local_today() - p_due_on, 0) / 7)
    WHEN 'monthly' THEN (
      SELECT pg_catalog.min(d)::date FROM pg_catalog.generate_series(1, 120) AS n,
             LATERAL (SELECT (p_due_on + pg_catalog.make_interval(months => n))::date AS d) AS m
       WHERE d > app.local_today())
  END
$$;

-- Gera as contagens que venceram nos agendamentos do grupo de quem chama. Chamada quando o app
-- ou a retaguarda abrem a lista, para a contagem do dia existir sem depender de rotina.
CREATE FUNCTION app.run_due_sample_counts() RETURNS integer
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  schedule public.sample_count_schedule;
  made integer := 0;
BEGIN
  FOR schedule IN
    SELECT s.* FROM public.sample_count_schedule s
     WHERE s.economic_group_id = app.current_user_group() AND s.active AND s.deleted_at IS NULL
       AND s.next_run_on <= app.local_today()
     ORDER BY s.next_run_on, s.id
     FOR UPDATE SKIP LOCKED
  LOOP
    -- Dias perdidos não acumulam: a contagem é a de hoje.
    IF app.build_sample_count(schedule, app.local_today()) IS NOT NULL THEN
      made := made + 1;
    END IF;
    UPDATE public.sample_count_schedule
       SET last_generated_at = pg_catalog.now(),
           next_run_on = app.sample_count_next_run(schedule.frequency, app.local_today()),
           active = schedule.frequency <> 'once'
     WHERE id = schedule.id;
  END LOOP;
  RETURN made;
END;
$$;

-- Gera agora a contagem de um agendamento (botão da retaguarda), sem mexer na data da próxima.
CREATE FUNCTION app.generate_sample_count(p_schedule_id uuid) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  schedule public.sample_count_schedule;
  count_id uuid;
BEGIN
  SELECT * INTO schedule FROM public.sample_count_schedule s
   WHERE s.id = p_schedule_id AND s.economic_group_id = app.current_user_group() AND s.deleted_at IS NULL
   FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.'
      USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('sample_count_schedule %s.', p_schedule_id);
  END IF;
  PERFORM app.require_branch_permission('stock.sample_schedule', schedule.branch_id);
  count_id := app.build_sample_count(schedule, app.local_today());
  IF count_id IS NULL THEN
    RAISE EXCEPTION 'Nenhum produto entrou na contagem.'
      USING ERRCODE = 'FA575', DETAIL = 'Contagem do dia já existe ou as regras não acharam produto.';
  END IF;
  UPDATE public.sample_count_schedule SET last_generated_at = pg_catalog.now() WHERE id = schedule.id;
  RETURN count_id;
END;
$$;

-- Agendamentos das filiais em que a pessoa agenda, com quem conta e as categorias pelo nome.
CREATE FUNCTION app.sample_count_schedules(p_branch_id uuid DEFAULT NULL) RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
           'id', s.id, 'branchId', s.branch_id, 'branchName', b.name, 'name', s.name, 'assigneeId', s.assignee_id,
           'assigneeName', u.name, 'frequency', s.frequency, 'nextRunOn', s.next_run_on, 'active', s.active,
           'lastGeneratedAt', s.last_generated_at,
           'rules', s.rules || pg_catalog.jsonb_build_object('subcategories', COALESCE((
             SELECT pg_catalog.jsonb_agg(rule || pg_catalog.jsonb_build_object('categoryName', c.name))
               FROM pg_catalog.jsonb_array_elements(s.rules -> 'subcategories') AS rule
               LEFT JOIN public.product_category c ON c.id = (rule ->> 'categoryId')::uuid), '[]'::jsonb)))
           ORDER BY s.active DESC, s.next_run_on NULLS LAST, s.name, s.id), '[]'::jsonb)
    FROM public.sample_count_schedule s
    JOIN public.branch b ON b.id = s.branch_id
    JOIN public.user_account u ON u.id = s.assignee_id
   WHERE s.economic_group_id = (SELECT app.current_user_group()) AND s.deleted_at IS NULL
     AND s.branch_id = ANY ((SELECT app.permitted_branch_ids('stock.sample_schedule'))::uuid[])
     AND (p_branch_id IS NULL OR s.branch_id = p_branch_id)
$$;

-- Dados para montar o agendamento: filiais, quem pode contar em cada uma e as categorias.
CREATE FUNCTION app.sample_count_options() RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT pg_catalog.jsonb_build_object(
    'branches', COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
               'id', b.id, 'name', b.name,
               'counters', COALESCE((
                 SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('id', u.id, 'name', u.name) ORDER BY u.name, u.id)
                   FROM public.user_account u
                  WHERE u.economic_group_id = (SELECT app.current_user_group()) AND u.deleted_at IS NULL
                    AND app.user_has_permission(u.id, 'stock.sample_count', b.id)), '[]'::jsonb))
             ORDER BY b.name, b.id)
        FROM public.branch b
       WHERE b.id = ANY ((SELECT app.permitted_branch_ids('stock.sample_schedule'))::uuid[]) AND b.deleted_at IS NULL
    ), '[]'::jsonb),
    'categories', COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
               'id', c.id, 'level', c.level,
               'name', pg_catalog.concat_ws(' > ', gp.name, p.name, c.name)) ORDER BY pg_catalog.concat_ws(' > ', gp.name, p.name, c.name))
        FROM public.product_category c
        LEFT JOIN public.product_category p ON p.id = c.parent_id
        LEFT JOIN public.product_category gp ON gp.id = p.parent_id
       WHERE c.economic_group_id = (SELECT app.current_user_group()) AND c.deleted_at IS NULL
    ), '[]'::jsonb))
$$;

-- Suri Equipe: as contagens abertas de quem chama, com os produtos e os códigos de barras.
-- A contagem é cega: o saldo do sistema não vai para o app.
CREATE FUNCTION app.my_sample_counts() RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  PERFORM app.run_due_sample_counts();
  RETURN pg_catalog.jsonb_build_object('counts', COALESCE((
    SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
             'id', c.id, 'name', c.name, 'branchName', b.name, 'dueOn', c.due_on,
             'items', (
               SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                        'id', i.id, 'code', p.code, 'name', p.display_name, 'countedQuantity', i.counted_quantity,
                        'barcodes', COALESCE((
                          SELECT pg_catalog.jsonb_agg(pb.code ORDER BY pb.is_primary DESC, pb.code)
                            FROM public.product_barcode pb WHERE pb.product_id = p.id AND pb.deleted_at IS NULL), '[]'::jsonb))
                      ORDER BY p.display_name, i.id)
                 FROM public.sample_count_item i JOIN public.product p ON p.id = i.product_id
                WHERE i.count_id = c.id AND i.deleted_at IS NULL))
           ORDER BY c.due_on, c.id)
      FROM public.sample_count c
      JOIN public.branch b ON b.id = c.branch_id
     WHERE c.economic_group_id = app.current_user_group() AND c.assignee_id = app.current_user_id()
       AND c.status = 'open' AND c.deleted_at IS NULL
  ), '[]'::jsonb));
END;
$$;

-- Quantidade contada de um item (pode corrigir enquanto a contagem não foi conferida). Guarda o
-- saldo da filial naquele momento. Com o último item, a contagem vai para a conferência.
CREATE FUNCTION app.set_sample_count_item(p_item_id uuid, p_quantity numeric) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  item public.sample_count_item;
  parent public.sample_count;
  pending integer;
BEGIN
  SELECT * INTO item FROM public.sample_count_item i
   WHERE i.id = p_item_id AND i.economic_group_id = app.current_user_group() AND i.deleted_at IS NULL
   FOR UPDATE;
  IF FOUND THEN
    SELECT * INTO parent FROM public.sample_count c WHERE c.id = item.count_id AND c.deleted_at IS NULL FOR UPDATE;
  END IF;
  IF parent.id IS NULL OR parent.assignee_id <> app.current_user_id() THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.'
      USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('sample_count_item %s.', p_item_id);
  END IF;
  IF parent.status = 'closed' OR item.resolution IS NOT NULL THEN
    RAISE EXCEPTION 'Esta contagem já foi conferida.'
      USING ERRCODE = 'FA576', DETAIL = pg_catalog.format('sample_count %s, situação %s.', parent.id, parent.status);
  END IF;
  IF p_quantity IS NULL OR p_quantity < 0 OR p_quantity > 9999999 OR p_quantity <> pg_catalog.round(p_quantity, 3) THEN
    RAISE EXCEPTION 'A quantidade contada é inválida.'
      USING ERRCODE = 'FA577', DETAIL = 'Quantidade vazia, negativa ou com mais de três casas.';
  END IF;
  UPDATE public.sample_count_item
     SET counted_quantity = p_quantity,
         system_quantity = COALESCE((
           SELECT pg_catalog.sum(sb.quantity) FROM public.stock_balance sb
            WHERE sb.branch_id = item.branch_id AND sb.product_id = item.product_id AND sb.deleted_at IS NULL), 0),
         counted_at = pg_catalog.now(), counted_by = app.current_user_id()
   WHERE id = item.id;
  SELECT pg_catalog.count(*) INTO pending FROM public.sample_count_item i
   WHERE i.count_id = parent.id AND i.deleted_at IS NULL AND i.counted_quantity IS NULL;
  IF pending = 0 AND parent.status = 'open' THEN
    UPDATE public.sample_count SET status = 'counted', counted_at = pg_catalog.now() WHERE id = parent.id;
  END IF;
  RETURN pg_catalog.jsonb_build_object('pending', pending, 'done', pending = 0);
END;
$$;

-- Contagens das filiais em que a pessoa agenda, com o andamento e a acuracidade de cada uma
-- (itens que bateram sobre itens contados).
CREATE FUNCTION app.sample_counts(p_branch_id uuid DEFAULT NULL) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  PERFORM app.run_due_sample_counts();
  RETURN COALESCE((
    SELECT pg_catalog.jsonb_agg(entry ORDER BY due_on DESC, id DESC)
      FROM (
        SELECT c.id, c.due_on, pg_catalog.jsonb_build_object(
                 'id', c.id, 'name', c.name, 'branchId', c.branch_id, 'branchName', b.name, 'assigneeName', u.name,
                 'dueOn', c.due_on, 'status', c.status, 'countedAt', c.counted_at, 'closedAt', c.closed_at,
                 'items', t.items, 'counted', t.counted, 'matched', t.matched, 'pendingReview', t.pending_review) AS entry
          FROM public.sample_count c
          JOIN public.branch b ON b.id = c.branch_id
          JOIN public.user_account u ON u.id = c.assignee_id
          CROSS JOIN LATERAL (
            SELECT pg_catalog.count(*) AS items,
                   pg_catalog.count(i.counted_quantity) AS counted,
                   pg_catalog.count(*) FILTER (WHERE i.counted_quantity = i.system_quantity) AS matched,
                   pg_catalog.count(*) FILTER (WHERE i.counted_quantity <> i.system_quantity AND i.resolution IS NULL) AS pending_review
              FROM public.sample_count_item i WHERE i.count_id = c.id AND i.deleted_at IS NULL
          ) t
         WHERE c.economic_group_id = app.current_user_group() AND c.deleted_at IS NULL
           AND c.branch_id = ANY (app.permitted_branch_ids('stock.sample_schedule'))
           AND (p_branch_id IS NULL OR c.branch_id = p_branch_id)
         ORDER BY c.due_on DESC, c.id DESC
         LIMIT 200
      ) listed
  ), '[]'::jsonb);
END;
$$;

-- Uma contagem com os produtos: o motivo de cada um estar na amostra, o saldo do sistema na hora
-- da contagem, o contado, a diferença e o que foi feito com ela.
CREATE FUNCTION app.sample_count_detail(p_id uuid) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  parent public.sample_count;
BEGIN
  SELECT * INTO parent FROM public.sample_count c
   WHERE c.id = p_id AND c.economic_group_id = app.current_user_group() AND c.deleted_at IS NULL;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.'
      USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('sample_count %s.', p_id);
  END IF;
  PERFORM app.require_branch_permission('stock.sample_schedule', parent.branch_id);
  RETURN pg_catalog.jsonb_build_object(
    'id', parent.id, 'name', parent.name, 'branchId', parent.branch_id,
    'branchName', (SELECT b.name FROM public.branch b WHERE b.id = parent.branch_id),
    'assigneeName', (SELECT u.name FROM public.user_account u WHERE u.id = parent.assignee_id),
    'dueOn', parent.due_on, 'status', parent.status, 'countedAt', parent.counted_at, 'closedAt', parent.closed_at,
    'closedByName', (SELECT u.name FROM public.user_account u WHERE u.id = parent.closed_by),
    'canAdjust', app.has_permission('stock.adjust', parent.branch_id),
    'items', COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
               'id', i.id, 'productId', p.id, 'code', p.code, 'name', p.display_name, 'reasons', i.reasons,
               'systemQuantity', i.system_quantity, 'countedQuantity', i.counted_quantity,
               'difference', i.counted_quantity - i.system_quantity,
               'differenceValue', pg_catalog.round((i.counted_quantity - i.system_quantity) * COALESCE(app.average_cost(p.id, parent.branch_id), 0), 2),
               'countedAt', i.counted_at, 'byBatch', app.batch_required(p.id, parent.branch_id),
               'resolution', i.resolution, 'resolvedAt', i.resolved_at,
               'resolvedByName', (SELECT u.name FROM public.user_account u WHERE u.id = i.resolved_by))
             ORDER BY (i.counted_quantity IS DISTINCT FROM i.system_quantity) DESC, p.display_name, i.id)
        FROM public.sample_count_item i JOIN public.product p ON p.id = i.product_id
       WHERE i.count_id = parent.id AND i.deleted_at IS NULL), '[]'::jsonb));
END;
$$;

-- Resolve as diferenças escolhidas: 'adjust' leva o estoque ao contado (movimentação de inventário
-- pela diferença vista na contagem, dentro do limite de valor de quem ajusta); 'keep' só registra
-- que a diferença foi vista. A API confirma a senha de quem ajusta antes de chamar.
CREATE FUNCTION app.resolve_sample_count_items(p_count_id uuid, p_item_ids uuid[], p_action text) RETURNS integer
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  parent public.sample_count;
  item public.sample_count_item;
  delta numeric;
  movement uuid;
  done integer := 0;
BEGIN
  SELECT * INTO parent FROM public.sample_count c
   WHERE c.id = p_count_id AND c.economic_group_id = app.current_user_group() AND c.deleted_at IS NULL
   FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.'
      USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('sample_count %s.', p_count_id);
  END IF;
  PERFORM app.require_branch_permission('stock.sample_schedule', parent.branch_id);
  IF p_action IS NULL OR p_action NOT IN ('adjust', 'keep') OR COALESCE(pg_catalog.cardinality(p_item_ids), 0) NOT BETWEEN 1 AND 500 THEN
    RAISE EXCEPTION 'Alguns dados informados são inválidos.' USING ERRCODE = 'FA005', DETAIL = 'Ação ou itens inválidos.';
  END IF;
  IF p_action = 'adjust' THEN
    PERFORM app.require_stock_permission('stock.adjust', parent.branch_id);
  END IF;
  IF parent.status = 'closed' THEN
    RAISE EXCEPTION 'Esta contagem já foi conferida.'
      USING ERRCODE = 'FA576', DETAIL = pg_catalog.format('sample_count %s fechada.', parent.id);
  END IF;
  FOR item IN
    SELECT * FROM public.sample_count_item i
     WHERE i.count_id = parent.id AND i.id = ANY (p_item_ids) AND i.deleted_at IS NULL
     ORDER BY i.id
     FOR UPDATE
  LOOP
    delta := item.counted_quantity - item.system_quantity;
    IF item.counted_quantity IS NULL OR delta = 0 OR item.resolution IS NOT NULL THEN
      RAISE EXCEPTION 'Este item não tem diferença para resolver.'
        USING ERRCODE = 'FA578', DETAIL = pg_catalog.format('sample_count_item %s.', item.id);
    END IF;
    movement := NULL;
    IF p_action = 'adjust' THEN
      IF app.batch_required(item.product_id, parent.branch_id) THEN
        RAISE EXCEPTION 'Este produto é controlado por lote e não pode ser ajustado por aqui.'
          USING ERRCODE = 'FA579', DETAIL = pg_catalog.format('Produto %s.', item.product_id);
      END IF;
      INSERT INTO public.stock_movement (economic_group_id, branch_id, product_id, movement_type, quantity, reason)
      VALUES (parent.economic_group_id, parent.branch_id, item.product_id, 'inventory', delta,
              pg_catalog.format('Contagem por amostra de %s', pg_catalog.to_char(parent.due_on, 'DD/MM/YYYY')))
      RETURNING id INTO movement;
      PERFORM app.require_value_release(
        'stock_loss', 'stock.count', 'stock.adjust', parent.branch_id,
        app.stock_movement_value(item.product_id, parent.branch_id, delta), NULL, movement);
    END IF;
    UPDATE public.sample_count_item
       SET resolution = CASE p_action WHEN 'adjust' THEN 'adjusted' ELSE 'kept' END, movement_id = movement,
           resolved_at = pg_catalog.now(), resolved_by = app.current_user_id()
     WHERE id = item.id;
    done := done + 1;
  END LOOP;
  IF done <> pg_catalog.cardinality(p_item_ids) THEN
    RAISE EXCEPTION 'Um dos itens informados não foi encontrado.'
      USING ERRCODE = 'FA004', DETAIL = 'Item fora desta contagem.';
  END IF;
  RETURN done;
END;
$$;

-- Encerra a conferência. Item ainda sem contar fica sem contar; diferença sem resposta impede.
CREATE FUNCTION app.close_sample_count(p_id uuid) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  parent public.sample_count;
BEGIN
  SELECT * INTO parent FROM public.sample_count c
   WHERE c.id = p_id AND c.economic_group_id = app.current_user_group() AND c.deleted_at IS NULL
   FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.'
      USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('sample_count %s.', p_id);
  END IF;
  PERFORM app.require_branch_permission('stock.sample_schedule', parent.branch_id);
  IF parent.status = 'closed' THEN
    RETURN;
  END IF;
  IF EXISTS (
    SELECT 1 FROM public.sample_count_item i
     WHERE i.count_id = parent.id AND i.deleted_at IS NULL AND i.counted_quantity <> i.system_quantity AND i.resolution IS NULL
  ) THEN
    RAISE EXCEPTION 'Ainda há diferença sem resposta nesta contagem.'
      USING ERRCODE = 'FA580', DETAIL = pg_catalog.format('sample_count %s.', parent.id);
  END IF;
  UPDATE public.sample_count SET status = 'closed', closed_at = pg_catalog.now(), closed_by = app.current_user_id() WHERE id = parent.id;
END;
$$;

-- Acuracidade no período (pelo dia da contagem): por filial e por categoria do produto.
-- Acuracidade = itens em que o contado bateu com o sistema sobre os itens contados.
CREATE FUNCTION app.sample_count_accuracy(p_from date, p_to date, p_branch_id uuid DEFAULT NULL) RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  WITH counted AS (
    SELECT c.branch_id, b.name AS branch_name, COALESCE(cat.name, 'Sem categoria') AS category_name,
           i.counted_quantity = i.system_quantity AS matched
      FROM public.sample_count c
      JOIN public.sample_count_item i ON i.count_id = c.id AND i.deleted_at IS NULL AND i.counted_quantity IS NOT NULL
      JOIN public.branch b ON b.id = c.branch_id
      JOIN public.product p ON p.id = i.product_id
      LEFT JOIN public.product_category cat ON cat.id = p.category_id
     WHERE c.economic_group_id = (SELECT app.current_user_group()) AND c.deleted_at IS NULL
       AND c.branch_id = ANY ((SELECT app.permitted_branch_ids('stock.sample_schedule'))::uuid[])
       AND (p_branch_id IS NULL OR c.branch_id = p_branch_id)
       AND c.due_on BETWEEN COALESCE(p_from, app.local_today() - 30) AND COALESCE(p_to, app.local_today())
  )
  SELECT pg_catalog.jsonb_build_object(
    'counted', (SELECT pg_catalog.count(*) FROM counted),
    'matched', (SELECT pg_catalog.count(*) FILTER (WHERE matched) FROM counted),
    'branches', COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('name', g.branch_name, 'counted', g.counted, 'matched', g.matched) ORDER BY g.branch_name)
        FROM (SELECT branch_name, pg_catalog.count(*) AS counted, pg_catalog.count(*) FILTER (WHERE matched) AS matched
                FROM counted GROUP BY branch_id, branch_name) g), '[]'::jsonb),
    'categories', COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('name', g.category_name, 'counted', g.counted, 'matched', g.matched) ORDER BY g.category_name)
        FROM (SELECT category_name, pg_catalog.count(*) AS counted, pg_catalog.count(*) FILTER (WHERE matched) AS matched
                FROM counted GROUP BY category_name) g), '[]'::jsonb))
$$;

REVOKE ALL ON ALL FUNCTIONS IN SCHEMA app FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.save_sample_count_schedule(uuid, jsonb) TO farmaerp_app;
GRANT EXECUTE ON FUNCTION app.set_sample_count_schedule_active(uuid, boolean) TO farmaerp_app;
GRANT EXECUTE ON FUNCTION app.generate_sample_count(uuid) TO farmaerp_app;
GRANT EXECUTE ON FUNCTION app.sample_count_schedules(uuid) TO farmaerp_app;
GRANT EXECUTE ON FUNCTION app.sample_count_options() TO farmaerp_app;
GRANT EXECUTE ON FUNCTION app.my_sample_counts() TO farmaerp_app;
GRANT EXECUTE ON FUNCTION app.set_sample_count_item(uuid, numeric) TO farmaerp_app;
GRANT EXECUTE ON FUNCTION app.sample_counts(uuid) TO farmaerp_app;
GRANT EXECUTE ON FUNCTION app.sample_count_detail(uuid) TO farmaerp_app;
GRANT EXECUTE ON FUNCTION app.resolve_sample_count_items(uuid, uuid[], text) TO farmaerp_app;
GRANT EXECUTE ON FUNCTION app.close_sample_count(uuid) TO farmaerp_app;
GRANT EXECUTE ON FUNCTION app.sample_count_accuracy(date, date, uuid) TO farmaerp_app;
