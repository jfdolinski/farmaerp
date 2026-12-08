-- Up Migration

-- Financeiro: controle de despesas (aluguel, energia, contador...), com rateio entre filiais.
--   * A despesa tem tipo, fornecedor do cadastro, mês de competência, valor e uma ou mais parcelas.
--     Cada parcela vira um título no contas a pagar da filial que paga (mesma baixa e mesmo estorno
--     dos títulos das notas de compra).
--   * O custo pode ser rateado entre as filiais do grupo por percentual (soma 100%); sem rateio, fica
--     todo na filial que paga. O resumo por filial usa o rateio.
--   * A despesa pode nascer paga (data e forma de pagamento): as parcelas já entram baixadas.
--   * Cancelar só sem parcela paga e com motivo; nada é apagado.
-- Permissões por filial: expenses.view (ver), expenses.manage (lançar e cancelar) e
-- expenses.configure (tipos de despesa). A baixa continua em payables.pay.

INSERT INTO permission (code, module, name) VALUES
  ('expenses.view', 'Financeiro', 'Ver as despesas'),
  ('expenses.manage', 'Financeiro', 'Lançar e cancelar despesas'),
  ('expenses.configure', 'Financeiro', 'Configurar os tipos de despesa');

-- Os perfis de Gerente que já existem passam a ver, lançar e configurar despesas.
INSERT INTO role_permission (role_id, permission_id)
SELECT r.id, p.id
  FROM role r
 CROSS JOIN permission p
 WHERE r.deleted_at IS NULL AND r.system_key IS NULL AND r.name = 'Gerente'
   AND p.code IN ('expenses.view', 'expenses.manage', 'expenses.configure')
   AND NOT EXISTS (
     SELECT 1 FROM role_permission own WHERE own.role_id = r.id AND own.permission_id = p.id AND own.deleted_at IS NULL
   );

-- O Gerente dos grupos novos também.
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
     'products.view', 'products.abc_manage', 'stock.view', 'stock.sample_adjust', 'stock.sample_schedule', 'stock.sample_count', 'stock.loss', 'stock.transfer', 'stock.batch_override',
     'customers.view', 'customers.manage', 'fiscal.certificate', 'purchases.view', 'purchases.manage', 'purchases.receive', 'purchases.checkin_by_invoice',
     'purchases.post', 'purchases.suggest', 'purchases.order', 'purchases.request', 'expenses.view', 'expenses.manage', 'expenses.configure', 'releases.view', 'attendance.view', 'sales.margin_release', 'sync.view', 'sync.resolve', 'sales.sell', 'sales.view', 'sales.zero_stock_release', 'controlled.view', 'sales.quote', 'sales.return',
     'users.release_login', 'users.biometrics', 'credit.view', 'credit.manage', 'health_professionals.manage',
     'pdv.quote_clear', 'pdv.sale_cancel', 'pdv.self_service_cancel', 'pdv.customer_create', 'pdv.profit_indicator', 'pdv.prescriber_create'
   );
  INSERT INTO public.role_permission (role_id, permission_id)
  SELECT r.id, p.id
    FROM public.role r
    JOIN public.permission p ON p.code IN ('sales.sell', 'sales.quote', 'pdv.quote_clear', 'pdv.customer_create', 'pdv.profit_indicator', 'pdv.prescriber_create', 'purchases.request')
   WHERE r.economic_group_id = p_group_id AND r.name = 'Operador de caixa';
  INSERT INTO public.role_permission (role_id, permission_id)
  SELECT r.id, p.id
    FROM public.role r
    JOIN public.permission p ON p.code IN ('sales.quote', 'pdv.quote_clear', 'pdv.customer_create', 'pdv.profit_indicator', 'purchases.request')
   WHERE r.economic_group_id = p_group_id AND r.name = 'Balconista';
  INSERT INTO public.role_permission (role_id, permission_id)
  SELECT r.id, p.id
    FROM public.role r
    JOIN public.permission p ON p.code IN ('sales.sell', 'sales.quote', 'controlled.dispense', 'controlled.view', 'sngpc.manage',
                                           'health_professionals.manage', 'pdv.quote_clear', 'pdv.sale_cancel',
                                           'pdv.self_service_cancel', 'pdv.customer_create', 'pdv.profit_indicator', 'pdv.prescriber_create', 'purchases.request')
   WHERE r.economic_group_id = p_group_id AND r.name = 'Farmacêutico';
  PERFORM app.seed_manager_limits(manager_id, p_group_id);
END;
$function$;

-- Tipo de despesa do grupo (aluguel, energia...). Não se apaga: desativa.
CREATE TABLE expense_type (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  name text NOT NULL CONSTRAINT expense_type_name_check CHECK (btrim(name) = name AND length(name) BETWEEN 1 AND 60),
  is_active boolean NOT NULL DEFAULT true,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid
);
CREATE UNIQUE INDEX expense_type_name_key ON expense_type (economic_group_id, lower(name)) WHERE deleted_at IS NULL;
CALL app.apply_table_standard('public.expense_type');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON expense_type
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns('economic_group_id');
CREATE POLICY expense_type_select ON expense_type FOR SELECT TO farmaerp_app
  USING (economic_group_id = (SELECT app.current_user_group()));
CREATE VIEW v_expense_type WITH (security_invoker = true) AS SELECT * FROM expense_type WHERE deleted_at IS NULL;

-- Lista inicial de tipos, que o grupo pode mudar.
CREATE FUNCTION app.create_default_expense_types(p_group_id uuid) RETURNS void
LANGUAGE sql SECURITY DEFINER
SET search_path = ''
AS $$
  INSERT INTO public.expense_type (economic_group_id, name)
  SELECT p_group_id, t.name
    FROM pg_catalog.unnest(ARRAY[
      'Aluguel', 'Energia', 'Água', 'Internet e telefone', 'Salários e encargos', 'Contador', 'Impostos e taxas',
      'Manutenção', 'Material de uso', 'Frete', 'Marketing', 'Outras']) AS t(name)
   WHERE NOT EXISTS (
     SELECT 1 FROM public.expense_type e
      WHERE e.economic_group_id = p_group_id AND pg_catalog.lower(e.name) = pg_catalog.lower(t.name) AND e.deleted_at IS NULL)
$$;
CREATE FUNCTION app.create_default_expense_types_on_group() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  PERFORM app.create_default_expense_types(NEW.id);
  RETURN NULL;
END;
$$;
CREATE TRIGGER create_default_expense_types AFTER INSERT ON economic_group
  FOR EACH ROW EXECUTE FUNCTION app.create_default_expense_types_on_group();
SELECT app.create_default_expense_types(id) FROM economic_group WHERE deleted_at IS NULL;

-- Despesa. branch_id é a filial que paga (dona dos títulos); o custo de cada filial fica no rateio.
-- competence é o primeiro dia do mês a que a despesa pertence.
CREATE TABLE expense (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  branch_id uuid NOT NULL REFERENCES branch (id),
  type_id uuid NOT NULL REFERENCES expense_type (id),
  supplier_id uuid NOT NULL REFERENCES supplier (id),
  description text CONSTRAINT expense_description_check CHECK (btrim(description) <> '' AND length(description) <= 200),
  document_number text CONSTRAINT expense_document_number_check CHECK (btrim(document_number) <> '' AND length(document_number) <= 60),
  competence date NOT NULL CONSTRAINT expense_competence_check CHECK (EXTRACT(day FROM competence) = 1),
  amount numeric(15, 2) NOT NULL CONSTRAINT expense_amount_check CHECK (amount > 0),
  status text NOT NULL DEFAULT 'active' CONSTRAINT expense_status_check CHECK (status IN ('active', 'cancelled')),
  cancel_reason text CONSTRAINT expense_cancel_reason_check CHECK (btrim(cancel_reason) <> '' AND length(cancel_reason) <= 300),
  cancelled_at timestamptz,
  cancelled_by uuid REFERENCES user_account (id),
  created_by uuid REFERENCES user_account (id),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid,
  CONSTRAINT expense_cancel_check CHECK ((status = 'cancelled') = (cancel_reason IS NOT NULL) AND (status = 'cancelled') = (cancelled_at IS NOT NULL))
);
CREATE INDEX expense_competence_idx ON expense (economic_group_id, competence);
CREATE INDEX expense_branch_id_idx ON expense (branch_id);
CREATE INDEX expense_type_id_idx ON expense (type_id);
CREATE INDEX expense_supplier_id_idx ON expense (supplier_id);
CREATE INDEX expense_cancelled_by_idx ON expense (cancelled_by);
CREATE INDEX expense_created_by_idx ON expense (created_by);
CALL app.apply_table_standard('public.expense');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON expense
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns(
    'economic_group_id', 'branch_id', 'type_id', 'supplier_id', 'description', 'document_number', 'competence', 'amount', 'created_by', 'deleted_at');
CREATE POLICY expense_select ON expense FOR SELECT TO farmaerp_app
  USING (economic_group_id = (SELECT app.current_user_group())
         AND branch_id = ANY ((SELECT app.permitted_branch_ids('expenses.view'))::uuid[]));
CREATE VIEW v_expense WITH (security_invoker = true) AS SELECT * FROM expense WHERE deleted_at IS NULL;

-- Rateio da despesa: quanto do custo é de cada filial. Os percentuais somam 100 e os valores, o
-- total da despesa (a última filial fica com a sobra do arredondamento).
CREATE TABLE expense_allocation (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  expense_id uuid NOT NULL REFERENCES expense (id),
  branch_id uuid NOT NULL REFERENCES branch (id),
  percent numeric(5, 2) NOT NULL CONSTRAINT expense_allocation_percent_check CHECK (percent > 0 AND percent <= 100),
  amount numeric(15, 2) NOT NULL CONSTRAINT expense_allocation_amount_check CHECK (amount >= 0),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid
);
CREATE UNIQUE INDEX expense_allocation_branch_key ON expense_allocation (expense_id, branch_id) WHERE deleted_at IS NULL;
CREATE INDEX expense_allocation_branch_id_idx ON expense_allocation (branch_id);
CREATE INDEX expense_allocation_economic_group_id_idx ON expense_allocation (economic_group_id);
CALL app.apply_table_standard('public.expense_allocation');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON expense_allocation
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns(
    'economic_group_id', 'expense_id', 'branch_id', 'percent', 'amount', 'deleted_at');
CREATE POLICY expense_allocation_select ON expense_allocation FOR SELECT TO farmaerp_app
  USING (economic_group_id = (SELECT app.current_user_group())
         AND branch_id = ANY ((SELECT app.permitted_branch_ids('expenses.view'))::uuid[]));
CREATE VIEW v_expense_allocation WITH (security_invoker = true) AS SELECT * FROM expense_allocation WHERE deleted_at IS NULL;

-- Histórico da despesa. Ninguém altera. kind: created ou cancelled.
CREATE TABLE expense_event (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  branch_id uuid NOT NULL REFERENCES branch (id),
  expense_id uuid NOT NULL REFERENCES expense (id),
  kind text NOT NULL CONSTRAINT expense_event_kind_check CHECK (kind IN ('created', 'cancelled')),
  user_id uuid REFERENCES user_account (id),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid
);
CREATE INDEX expense_event_expense_idx ON expense_event (expense_id, created_at, id);
CREATE INDEX expense_event_user_id_idx ON expense_event (user_id);
CREATE INDEX expense_event_branch_id_idx ON expense_event (branch_id);
CREATE INDEX expense_event_economic_group_id_idx ON expense_event (economic_group_id);
CALL app.apply_table_standard('public.expense_event');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON expense_event
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns('economic_group_id', 'branch_id', 'expense_id', 'kind', 'user_id', 'deleted_at');
CREATE POLICY expense_event_select ON expense_event FOR SELECT TO farmaerp_app
  USING (economic_group_id = (SELECT app.current_user_group())
         AND branch_id = ANY ((SELECT app.permitted_branch_ids('expenses.view'))::uuid[]));
CREATE VIEW v_expense_event WITH (security_invoker = true) AS SELECT * FROM expense_event WHERE deleted_at IS NULL;

-- O título a pagar passa a ter duas origens: a nota de compra (com a confirmação) ou a despesa.
ALTER TABLE purchase_payable
  ALTER COLUMN invoice_id DROP NOT NULL,
  ALTER COLUMN confirmation_id DROP NOT NULL,
  ADD COLUMN expense_id uuid REFERENCES expense (id),
  ADD CONSTRAINT purchase_payable_origin_check CHECK (
    (expense_id IS NULL AND invoice_id IS NOT NULL AND confirmation_id IS NOT NULL)
    OR (expense_id IS NOT NULL AND invoice_id IS NULL AND confirmation_id IS NULL));
CREATE UNIQUE INDEX purchase_payable_expense_line_key ON purchase_payable (expense_id, line) WHERE deleted_at IS NULL AND expense_id IS NOT NULL;
DROP TRIGGER block_immutable_columns ON purchase_payable;
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON purchase_payable
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns(
    'economic_group_id', 'branch_id', 'invoice_id', 'confirmation_id', 'expense_id', 'supplier_id', 'line', 'number', 'due_date', 'amount');

-- Custo das despesas por filial e mês de competência (com o rateio; sem as canceladas): a base dos
-- resumos por tipo e por filial.
CREATE VIEW v_expense_cost WITH (security_invoker = true) AS
  SELECT a.id, e.economic_group_id, e.id AS expense_id, e.competence, e.type_id, e.supplier_id, e.branch_id AS payer_branch_id,
         a.branch_id, a.percent, a.amount
    FROM expense e
    JOIN expense_allocation a ON a.expense_id = e.id AND a.deleted_at IS NULL
   WHERE e.deleted_at IS NULL AND e.status = 'active';

-- No fim da transação, a despesa ativa fecha: o rateio soma 100% e o valor; as parcelas somam o valor.
CREATE FUNCTION app.check_expense_totals() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_id uuid;
  v_expense public.expense;
  v_percent numeric;
  v_allocated numeric;
  v_titles numeric;
BEGIN
  IF TG_TABLE_NAME = 'expense' THEN
    v_id := NEW.id;
  ELSE
    v_id := NEW.expense_id;
  END IF;
  SELECT * INTO v_expense FROM public.expense e WHERE e.id = v_id;
  IF v_expense.id IS NULL OR v_expense.status = 'cancelled' THEN
    RETURN NULL;
  END IF;
  SELECT COALESCE(pg_catalog.sum(a.percent), 0), COALESCE(pg_catalog.sum(a.amount), 0) INTO v_percent, v_allocated
    FROM public.expense_allocation a WHERE a.expense_id = v_id AND a.deleted_at IS NULL;
  IF v_percent <> 100 OR v_allocated <> v_expense.amount THEN
    RAISE EXCEPTION 'O rateio entre as filiais precisa fechar o total da despesa.'
      USING ERRCODE = 'FA266', DETAIL = pg_catalog.format('expense %s: %s%% e %s de %s.', v_id, v_percent, v_allocated, v_expense.amount);
  END IF;
  SELECT COALESCE(pg_catalog.sum(p.amount), 0) INTO v_titles
    FROM public.purchase_payable p WHERE p.expense_id = v_id AND p.deleted_at IS NULL;
  IF v_titles <> v_expense.amount THEN
    RAISE EXCEPTION 'As parcelas precisam somar o valor da despesa.'
      USING ERRCODE = 'FA267', DETAIL = pg_catalog.format('expense %s: parcelas %s de %s.', v_id, v_titles, v_expense.amount);
  END IF;
  RETURN NULL;
END;
$$;
CREATE CONSTRAINT TRIGGER check_expense_totals AFTER INSERT ON expense
  DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION app.check_expense_totals();
CREATE CONSTRAINT TRIGGER check_expense_totals AFTER INSERT ON expense_allocation
  DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION app.check_expense_totals();
CREATE CONSTRAINT TRIGGER check_expense_totals AFTER INSERT OR UPDATE ON purchase_payable
  DEFERRABLE INITIALLY DEFERRED FOR EACH ROW WHEN (NEW.expense_id IS NOT NULL) EXECUTE FUNCTION app.check_expense_totals();

-- Quem vê as despesas de uma filial: expenses.view ou expenses.manage.
CREATE FUNCTION app.expense_view_branches() RETURNS uuid[]
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT COALESCE(pg_catalog.array_agg(b), '{}'::uuid[])
    FROM pg_catalog.unnest(app.allowed_branch_ids()) AS b
   WHERE app.has_permission('expenses.view', b) OR app.has_permission('expenses.manage', b)
$$;

-- Para as telas: tipos, filiais do grupo (o rateio pode usar qualquer uma), fornecedores e o que a
-- pessoa pode fazer.
CREATE FUNCTION app.expense_options() RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_group uuid := app.current_user_group();
  v_view uuid[] := app.expense_view_branches();
  v_configure boolean := app.has_permission_anywhere('expenses.configure');
BEGIN
  IF v_group IS NULL OR (pg_catalog.cardinality(v_view) = 0 AND NOT v_configure) THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.' USING ERRCODE = 'FA002', DETAIL = 'Despesas: sem expenses.view.';
  END IF;
  RETURN pg_catalog.jsonb_build_object(
    'today', (pg_catalog.now() AT TIME ZONE 'America/Sao_Paulo')::date,
    'can_configure', v_configure,
    'types', COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('id', t.id, 'name', t.name, 'is_active', t.is_active,
               'expenses', (SELECT pg_catalog.count(*) FROM public.expense e WHERE e.type_id = t.id AND e.deleted_at IS NULL))
               ORDER BY pg_catalog.lower(t.name))
        FROM public.expense_type t WHERE t.economic_group_id = v_group AND t.deleted_at IS NULL), '[]'::jsonb),
    'branches', COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('id', b.id, 'name', b.name,
               'can_view', b.id = ANY (v_view),
               'can_manage', app.has_permission('expenses.manage', b.id),
               'can_pay', app.has_permission('payables.pay', b.id)) ORDER BY b.name)
        FROM public.branch b JOIN public.company c ON c.id = b.company_id
       WHERE c.economic_group_id = v_group AND b.deleted_at IS NULL AND c.deleted_at IS NULL), '[]'::jsonb),
    'suppliers', COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('id', s.id, 'name', s.name) ORDER BY pg_catalog.lower(s.name))
        FROM (SELECT s0.id, COALESCE(NULLIF(s0.trade_name, ''), s0.legal_name) AS name
                FROM public.supplier s0 WHERE s0.economic_group_id = v_group AND s0.deleted_at IS NULL
               ORDER BY 2 LIMIT 3000) s), '[]'::jsonb));
END;
$$;

-- Cria (p_id nulo) ou altera um tipo de despesa. p_data: name, isActive.
CREATE FUNCTION app.save_expense_type(p_id uuid, p_data jsonb) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_group uuid := app.current_user_group();
  v_name text := pg_catalog.btrim(pg_catalog.regexp_replace(COALESCE(p_data ->> 'name', ''), '\s+', ' ', 'g'));
  v_active boolean;
  v_id uuid;
BEGIN
  IF v_group IS NULL OR NOT app.has_permission_anywhere('expenses.configure') THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.' USING ERRCODE = 'FA002', DETAIL = 'Tipo de despesa sem expenses.configure.';
  END IF;
  IF pg_catalog.length(v_name) NOT BETWEEN 1 AND 60
     OR (p_data ? 'isActive' AND pg_catalog.jsonb_typeof(p_data -> 'isActive') <> 'boolean') THEN
    RAISE EXCEPTION 'Os dados do tipo de despesa são inválidos.' USING ERRCODE = 'FA271', DETAIL = 'Nome ou situação do tipo.';
  END IF;
  v_active := COALESCE((p_data ->> 'isActive')::boolean, true);
  IF EXISTS (SELECT 1 FROM public.expense_type t
              WHERE t.economic_group_id = v_group AND t.deleted_at IS NULL AND pg_catalog.lower(t.name) = pg_catalog.lower(v_name)
                AND t.id IS DISTINCT FROM p_id) THEN
    RAISE EXCEPTION 'Já existe um tipo de despesa com este nome.' USING ERRCODE = 'FA270', DETAIL = 'Nome repetido no grupo.';
  END IF;
  IF p_id IS NULL THEN
    INSERT INTO public.expense_type (economic_group_id, name, is_active) VALUES (v_group, v_name, v_active) RETURNING id INTO v_id;
  ELSE
    UPDATE public.expense_type t SET name = v_name, is_active = v_active
     WHERE t.id = p_id AND t.economic_group_id = v_group AND t.deleted_at IS NULL
    RETURNING t.id INTO v_id;
    IF v_id IS NULL THEN
      RAISE EXCEPTION 'O recurso solicitado não foi encontrado.' USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('expense_type %s.', p_id);
    END IF;
  END IF;
  RETURN v_id;
END;
$$;

-- Lança uma despesa. p_data: branch (filial que paga), type, supplier, description, document,
-- competence (aaaa-mm), amount, installments [{dueDate, amount, number}], allocations
-- [{branch, percent}] (sem rateio: tudo na filial que paga) e paid {paidOn, method} (nasce paga;
-- exige payables.pay).
CREATE FUNCTION app.create_expense(p_data jsonb) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  d jsonb := COALESCE(p_data, '{}'::jsonb);
  v_group uuid := app.current_user_group();
  v_today date := (pg_catalog.now() AT TIME ZONE 'America/Sao_Paulo')::date;
  v_branch uuid;
  v_type uuid;
  v_supplier uuid;
  v_competence date;
  v_amount numeric;
  v_description text := NULLIF(pg_catalog.btrim(d ->> 'description'), '');
  v_document text := NULLIF(pg_catalog.btrim(d ->> 'document'), '');
  v_installments jsonb := d -> 'installments';
  v_allocations jsonb := d -> 'allocations';
  v_paid jsonb := d -> 'paid';
  v_total numeric;
  v_percent numeric;
  v_id uuid;
  v_title record;
BEGIN
  BEGIN
    v_branch := (d ->> 'branch')::uuid;
    v_type := (d ->> 'type')::uuid;
    v_supplier := (d ->> 'supplier')::uuid;
    v_amount := (d ->> 'amount')::numeric;
    IF COALESCE(d ->> 'competence', '') !~ '^\d{4}-(0[1-9]|1[0-2])$' THEN
      RAISE EXCEPTION 'competência';
    END IF;
    v_competence := ((d ->> 'competence') || '-01')::date;
  EXCEPTION WHEN OTHERS THEN
    RAISE EXCEPTION 'Os dados da despesa são inválidos.' USING ERRCODE = 'FA265', DETAIL = 'Filial, tipo, fornecedor, valor ou competência.';
  END;
  IF v_branch IS NULL OR v_group IS NULL OR app.branch_group(v_branch) IS DISTINCT FROM v_group
     OR NOT app.has_permission('expenses.manage', v_branch) THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.'
      USING ERRCODE = 'FA002', DETAIL = pg_catalog.format('expenses.manage na filial %s.', v_branch);
  END IF;
  IF v_amount IS NULL OR v_amount <= 0 OR v_amount <> pg_catalog.round(v_amount, 2) OR v_amount > 9999999999.99
     OR v_competence < DATE '2000-01-01' OR v_competence > v_today + 730
     OR pg_catalog.length(v_description) > 200 OR pg_catalog.length(v_document) > 60 THEN
    RAISE EXCEPTION 'Os dados da despesa são inválidos.' USING ERRCODE = 'FA265', DETAIL = 'Valor, competência, descrição ou documento.';
  END IF;
  IF v_type IS NULL OR NOT EXISTS (
       SELECT 1 FROM public.expense_type t
        WHERE t.id = v_type AND t.economic_group_id = v_group AND t.deleted_at IS NULL AND t.is_active) THEN
    RAISE EXCEPTION 'Os dados da despesa são inválidos.' USING ERRCODE = 'FA265', DETAIL = 'Tipo de despesa inexistente ou desativado.';
  END IF;
  IF v_supplier IS NULL OR NOT EXISTS (
       SELECT 1 FROM public.supplier s WHERE s.id = v_supplier AND s.economic_group_id = v_group AND s.deleted_at IS NULL) THEN
    RAISE EXCEPTION 'Os dados da despesa são inválidos.' USING ERRCODE = 'FA265', DETAIL = 'Fornecedor fora do cadastro.';
  END IF;

  -- Parcelas: de 1 a 120, cada uma com vencimento e valor positivo de até 2 casas.
  IF v_installments IS NULL OR pg_catalog.jsonb_typeof(v_installments) <> 'array'
     OR pg_catalog.jsonb_array_length(v_installments) NOT BETWEEN 1 AND 120 THEN
    RAISE EXCEPTION 'Os dados da despesa são inválidos.' USING ERRCODE = 'FA265', DETAIL = 'Lista das parcelas.';
  END IF;
  BEGIN
    IF EXISTS (
      SELECT 1 FROM pg_catalog.jsonb_array_elements(v_installments) t
       WHERE pg_catalog.jsonb_typeof(t) <> 'object'
          OR (t ->> 'amount') IS NULL OR (t ->> 'amount')::numeric <= 0 OR (t ->> 'amount')::numeric <> pg_catalog.round((t ->> 'amount')::numeric, 2)
          OR COALESCE(t ->> 'dueDate', '') !~ '^\d{4}-\d{2}-\d{2}$'
          OR (t ->> 'dueDate')::date NOT BETWEEN DATE '2000-01-01' AND v_today + 3660
          OR pg_catalog.length(pg_catalog.btrim(t ->> 'number')) > 60)
    THEN
      RAISE EXCEPTION 'parcelas';
    END IF;
    SELECT pg_catalog.sum((t ->> 'amount')::numeric) INTO v_total FROM pg_catalog.jsonb_array_elements(v_installments) t;
  EXCEPTION WHEN OTHERS THEN
    RAISE EXCEPTION 'Os dados da despesa são inválidos.' USING ERRCODE = 'FA265', DETAIL = 'Valor, vencimento ou número de uma parcela.';
  END;
  IF v_total <> v_amount THEN
    RAISE EXCEPTION 'As parcelas precisam somar o valor da despesa.'
      USING ERRCODE = 'FA267', DETAIL = pg_catalog.format('Parcelas %s de %s.', v_total, v_amount);
  END IF;

  -- Rateio: sem ele, tudo na filial que paga.
  IF v_allocations IS NULL OR pg_catalog.jsonb_typeof(v_allocations) = 'null'
     OR (pg_catalog.jsonb_typeof(v_allocations) = 'array' AND pg_catalog.jsonb_array_length(v_allocations) = 0) THEN
    v_allocations := pg_catalog.jsonb_build_array(pg_catalog.jsonb_build_object('branch', v_branch, 'percent', 100));
  END IF;
  IF pg_catalog.jsonb_typeof(v_allocations) <> 'array' OR pg_catalog.jsonb_array_length(v_allocations) > 200 THEN
    RAISE EXCEPTION 'Os dados da despesa são inválidos.' USING ERRCODE = 'FA265', DETAIL = 'Lista do rateio.';
  END IF;
  BEGIN
    IF EXISTS (
      SELECT 1 FROM pg_catalog.jsonb_array_elements(v_allocations) a
       WHERE pg_catalog.jsonb_typeof(a) <> 'object'
          OR (a ->> 'percent') IS NULL OR (a ->> 'percent')::numeric <= 0 OR (a ->> 'percent')::numeric > 100
          OR (a ->> 'percent')::numeric <> pg_catalog.round((a ->> 'percent')::numeric, 2)
          OR NOT EXISTS (
            SELECT 1 FROM public.branch b JOIN public.company c ON c.id = b.company_id
             WHERE b.id = (a ->> 'branch')::uuid AND c.economic_group_id = v_group AND b.deleted_at IS NULL AND c.deleted_at IS NULL))
       OR (SELECT pg_catalog.count(DISTINCT a ->> 'branch') FROM pg_catalog.jsonb_array_elements(v_allocations) a)
          <> pg_catalog.jsonb_array_length(v_allocations)
    THEN
      RAISE EXCEPTION 'rateio';
    END IF;
    SELECT pg_catalog.sum((a ->> 'percent')::numeric) INTO v_percent FROM pg_catalog.jsonb_array_elements(v_allocations) a;
  EXCEPTION WHEN OTHERS THEN
    RAISE EXCEPTION 'Os dados da despesa são inválidos.' USING ERRCODE = 'FA265', DETAIL = 'Filial ou percentual do rateio.';
  END;
  IF v_percent <> 100 THEN
    RAISE EXCEPTION 'O rateio entre as filiais precisa fechar o total da despesa.'
      USING ERRCODE = 'FA266', DETAIL = pg_catalog.format('Rateio somando %s%%.', v_percent);
  END IF;
  IF v_paid IS NOT NULL AND pg_catalog.jsonb_typeof(v_paid) NOT IN ('object', 'null') THEN
    RAISE EXCEPTION 'Os dados da despesa são inválidos.' USING ERRCODE = 'FA265', DETAIL = 'Pagamento da despesa.';
  END IF;

  INSERT INTO public.expense (economic_group_id, branch_id, type_id, supplier_id, description, document_number, competence, amount, created_by)
  VALUES (v_group, v_branch, v_type, v_supplier, v_description, v_document, v_competence, v_amount, app.current_user_id())
  RETURNING id INTO v_id;

  -- Valor de cada filial: o percentual arredondado; a última fica com a sobra.
  INSERT INTO public.expense_allocation (economic_group_id, expense_id, branch_id, percent, amount)
  SELECT v_group, v_id, a.branch_id, a.percent,
         CASE WHEN a.ord = pg_catalog.max(a.ord) OVER ()
              THEN v_amount - COALESCE(pg_catalog.sum(a.rounded) OVER (ORDER BY a.ord ROWS BETWEEN UNBOUNDED PRECEDING AND 1 PRECEDING), 0)
              ELSE a.rounded END
    FROM (SELECT (x.value ->> 'branch')::uuid AS branch_id, (x.value ->> 'percent')::numeric AS percent, x.ordinality AS ord,
                 pg_catalog.round(v_amount * (x.value ->> 'percent')::numeric / 100, 2) AS rounded
            FROM pg_catalog.jsonb_array_elements(v_allocations) WITH ORDINALITY AS x(value, ordinality)) a;

  INSERT INTO public.purchase_payable (economic_group_id, branch_id, expense_id, supplier_id, line, number, due_date, amount)
  SELECT v_group, v_branch, v_id, v_supplier, t.ordinality,
         COALESCE(NULLIF(pg_catalog.btrim(t.value ->> 'number'), ''), v_document), (t.value ->> 'dueDate')::date, (t.value ->> 'amount')::numeric
    FROM pg_catalog.jsonb_array_elements(v_installments) WITH ORDINALITY AS t(value, ordinality);

  INSERT INTO public.expense_event (economic_group_id, branch_id, expense_id, kind, user_id)
  VALUES (v_group, v_branch, v_id, 'created', app.current_user_id());

  -- Nasce paga: cada parcela recebe a baixa inteira (a regra e a permissão são as da baixa).
  IF pg_catalog.jsonb_typeof(v_paid) = 'object' THEN
    FOR v_title IN SELECT p.id, p.amount FROM public.purchase_payable p WHERE p.expense_id = v_id AND p.deleted_at IS NULL ORDER BY p.line LOOP
      PERFORM app.pay_payable(v_title.id, pg_catalog.jsonb_build_object(
        'paidOn', v_paid ->> 'paidOn', 'principal', v_title.amount, 'method', v_paid ->> 'method', 'note', v_paid ->> 'note'));
    END LOOP;
  END IF;
  RETURN v_id;
END;
$$;

-- Cancela a despesa: só sem parcela paga (estorne a baixa antes) e com motivo. Os títulos saem do
-- contas a pagar; a despesa fica guardada como cancelada.
CREATE FUNCTION app.cancel_expense(p_expense_id uuid, p_reason text) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_expense public.expense;
  v_reason text;
BEGIN
  SELECT * INTO v_expense FROM public.expense e
   WHERE e.id = p_expense_id AND e.economic_group_id = app.current_user_group() AND e.deleted_at IS NULL
   FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.' USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('expense %s.', p_expense_id);
  END IF;
  IF NOT app.has_permission('expenses.manage', v_expense.branch_id) THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.'
      USING ERRCODE = 'FA002', DETAIL = pg_catalog.format('expenses.manage na filial %s.', v_expense.branch_id);
  END IF;
  IF v_expense.status = 'cancelled' THEN
    RAISE EXCEPTION 'Esta despesa já foi cancelada.' USING ERRCODE = 'FA269', DETAIL = pg_catalog.format('expense %s.', v_expense.id);
  END IF;
  IF EXISTS (SELECT 1 FROM public.purchase_payable p
              WHERE p.expense_id = v_expense.id AND p.deleted_at IS NULL AND p.paid_principal > 0 FOR UPDATE) THEN
    RAISE EXCEPTION 'Esta despesa tem parcela paga e não pode ser cancelada.'
      USING ERRCODE = 'FA268', DETAIL = pg_catalog.format('expense %s.', v_expense.id);
  END IF;
  v_reason := app.require_reason(p_reason);
  UPDATE public.expense
     SET status = 'cancelled', cancel_reason = v_reason, cancelled_at = pg_catalog.clock_timestamp(), cancelled_by = app.current_user_id()
   WHERE id = v_expense.id;
  UPDATE public.purchase_payable p SET deleted_at = pg_catalog.now() WHERE p.expense_id = v_expense.id AND p.deleted_at IS NULL;
  INSERT INTO public.expense_event (economic_group_id, branch_id, expense_id, kind, user_id)
  VALUES (v_expense.economic_group_id, v_expense.branch_id, v_expense.id, 'cancelled', app.current_user_id());
END;
$$;

-- Despesas do mês de competência, com as parcelas, o rateio e os totais por tipo e por filial.
-- p_filters: month (aaaa-mm; sem ele, o mês atual), branch (a filial paga ou entra no rateio), type,
-- supplier e status (active: as não canceladas, o padrão; open: com saldo; paid; cancelled; all).
-- Quem vê: expenses.view ou expenses.manage na filial que paga ou em alguma do rateio. Os totais
-- usam o rateio, só das filiais que a pessoa vê, e não contam as canceladas.
CREATE FUNCTION app.expenses(p_filters jsonb) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  f jsonb := COALESCE(p_filters, '{}'::jsonb);
  v_group uuid := app.current_user_group();
  v_today date := (pg_catalog.now() AT TIME ZONE 'America/Sao_Paulo')::date;
  v_view uuid[] := app.expense_view_branches();
  f_month date;
  f_branch uuid;
  f_type uuid;
  f_supplier uuid;
  f_status text := COALESCE(NULLIF(f ->> 'status', ''), 'active');
  v_rows jsonb;
  v_by_type jsonb;
  v_by_branch jsonb;
  v_total numeric;
BEGIN
  IF v_group IS NULL OR pg_catalog.cardinality(v_view) = 0 THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.' USING ERRCODE = 'FA002', DETAIL = 'Despesas: sem expenses.view.';
  END IF;
  BEGIN
    IF COALESCE(f ->> 'month', '') <> '' AND (f ->> 'month') !~ '^\d{4}-(0[1-9]|1[0-2])$' THEN
      RAISE EXCEPTION 'mês';
    END IF;
    f_month := COALESCE((NULLIF(f ->> 'month', '') || '-01')::date, pg_catalog.date_trunc('month', v_today)::date);
    f_branch := NULLIF(f ->> 'branch', '')::uuid;
    f_type := NULLIF(f ->> 'type', '')::uuid;
    f_supplier := NULLIF(f ->> 'supplier', '')::uuid;
  EXCEPTION WHEN OTHERS THEN
    RAISE EXCEPTION 'Alguns dados informados são inválidos.' USING ERRCODE = 'FA005', DETAIL = 'Filtro das despesas.';
  END;
  IF f_status NOT IN ('active', 'open', 'paid', 'cancelled', 'all') THEN
    RAISE EXCEPTION 'Alguns dados informados são inválidos.' USING ERRCODE = 'FA005', DETAIL = 'Situação das despesas.';
  END IF;

  WITH base AS (
    SELECT e.*, t.name AS type_name, COALESCE(NULLIF(s.trade_name, ''), s.legal_name) AS supplier_name, b.name AS branch_name,
           u.name AS created_by_name, cu.name AS cancelled_by_name,
           CASE WHEN e.status = 'cancelled' THEN 'cancelled'
                WHEN k.paid = e.amount THEN 'paid'
                WHEN k.paid > 0 THEN 'partial'
                ELSE 'open' END AS situation,
           COALESCE(k.paid, 0) AS paid, k.next_due, COALESCE(k.overdue, false) AS overdue
      FROM public.expense e
      JOIN public.expense_type t ON t.id = e.type_id
      JOIN public.supplier s ON s.id = e.supplier_id
      JOIN public.branch b ON b.id = e.branch_id
      LEFT JOIN public.user_account u ON u.id = e.created_by
      LEFT JOIN public.user_account cu ON cu.id = e.cancelled_by
      LEFT JOIN LATERAL (
        SELECT pg_catalog.sum(p.paid_principal) AS paid,
               pg_catalog.min(p.due_date) FILTER (WHERE p.status <> 'paid') AS next_due,
               pg_catalog.bool_or(p.status <> 'paid' AND p.due_date < v_today) AS overdue
          FROM public.purchase_payable p WHERE p.expense_id = e.id AND p.deleted_at IS NULL) k ON true
     WHERE e.economic_group_id = v_group AND e.deleted_at IS NULL AND e.competence = f_month
       AND (e.branch_id = ANY (v_view)
            OR EXISTS (SELECT 1 FROM public.expense_allocation a
                        WHERE a.expense_id = e.id AND a.deleted_at IS NULL AND a.branch_id = ANY (v_view)))
       AND (f_branch IS NULL OR e.branch_id = f_branch
            OR EXISTS (SELECT 1 FROM public.expense_allocation a
                        WHERE a.expense_id = e.id AND a.deleted_at IS NULL AND a.branch_id = f_branch))
       AND (f_type IS NULL OR e.type_id = f_type)
       AND (f_supplier IS NULL OR e.supplier_id = f_supplier)
  ), shown AS (
    SELECT * FROM base x
     WHERE CASE f_status WHEN 'active' THEN x.situation <> 'cancelled'
                         WHEN 'open' THEN x.situation IN ('open', 'partial')
                         WHEN 'paid' THEN x.situation = 'paid'
                         WHEN 'cancelled' THEN x.situation = 'cancelled'
                         ELSE true END
  ), cost AS (
    SELECT x.type_id, x.type_name, a.branch_id, a.amount
      FROM shown x
      JOIN public.expense_allocation a ON a.expense_id = x.id AND a.deleted_at IS NULL
     WHERE x.situation <> 'cancelled' AND a.branch_id = ANY (v_view) AND (f_branch IS NULL OR a.branch_id = f_branch)
  )
  SELECT
    COALESCE((SELECT pg_catalog.jsonb_agg(r.j ORDER BY r.first_due NULLS LAST, r.created_at, r.id) FROM (
      SELECT x.id, x.created_at,
             (SELECT pg_catalog.min(p.due_date) FROM public.purchase_payable p WHERE p.expense_id = x.id) AS first_due,
             pg_catalog.jsonb_build_object(
               'id', x.id, 'branch_id', x.branch_id, 'branch_name', x.branch_name, 'type_id', x.type_id, 'type_name', x.type_name,
               'supplier_id', x.supplier_id, 'supplier_name', x.supplier_name, 'description', x.description,
               'document_number', x.document_number, 'competence', x.competence, 'amount', x.amount, 'paid', x.paid,
               'balance', CASE WHEN x.situation = 'cancelled' THEN 0 ELSE x.amount - x.paid END,
               'status', x.situation, 'next_due', x.next_due, 'overdue', x.overdue AND x.situation <> 'cancelled',
               'cancel_reason', x.cancel_reason, 'cancelled_at', x.cancelled_at, 'cancelled_by_name', x.cancelled_by_name,
               'created_at', x.created_at, 'created_by_name', x.created_by_name,
               'can_manage', app.has_permission('expenses.manage', x.branch_id),
               'titles', COALESCE((
                 SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                          'id', p.id, 'line', p.line, 'number', p.number, 'due_date', p.due_date, 'amount', p.amount,
                          'paid', p.paid_principal, 'status', p.status, 'paid_at', p.paid_at,
                          'overdue', p.status <> 'paid' AND p.due_date < v_today AND p.deleted_at IS NULL) ORDER BY p.line, p.id)
                   FROM public.purchase_payable p
                  WHERE p.expense_id = x.id AND (p.deleted_at IS NULL OR x.situation = 'cancelled')), '[]'::jsonb),
               'allocations', COALESCE((
                 SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                          'branch_id', a.branch_id, 'branch_name', ab.name, 'percent', a.percent, 'amount', a.amount) ORDER BY ab.name)
                   FROM public.expense_allocation a JOIN public.branch ab ON ab.id = a.branch_id
                  WHERE a.expense_id = x.id AND a.deleted_at IS NULL), '[]'::jsonb)) AS j
        FROM shown x
       ORDER BY x.created_at DESC, x.id DESC LIMIT 500) r), '[]'::jsonb),
    COALESCE((SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('type_id', g.type_id, 'name', g.type_name, 'amount', g.amount)
                     ORDER BY g.amount DESC, g.type_name)
                FROM (SELECT c.type_id, c.type_name, pg_catalog.sum(c.amount) AS amount FROM cost c GROUP BY c.type_id, c.type_name) g), '[]'::jsonb),
    COALESCE((SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('branch_id', g.branch_id, 'name', g.name, 'amount', g.amount)
                     ORDER BY g.name)
                FROM (SELECT c.branch_id, b.name, pg_catalog.sum(c.amount) AS amount
                        FROM cost c JOIN public.branch b ON b.id = c.branch_id GROUP BY c.branch_id, b.name) g), '[]'::jsonb),
    COALESCE((SELECT pg_catalog.sum(c.amount) FROM cost c), 0)
  INTO v_rows, v_by_type, v_by_branch, v_total;

  RETURN pg_catalog.jsonb_build_object(
    'today', v_today, 'month', pg_catalog.to_char(f_month, 'YYYY-MM'),
    'rows', v_rows, 'by_type', v_by_type, 'by_branch', v_by_branch, 'total', v_total);
END;
$$;

-- Contas a pagar: os títulos das despesas entram na mesma lista (origem: nota ou despesa). Quem vê
-- as despesas da filial também vê os títulos delas.
CREATE OR REPLACE FUNCTION app.payables(p_filters jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  f jsonb := COALESCE(p_filters, '{}'::jsonb);
  v_today date := (pg_catalog.now() AT TIME ZONE 'America/Sao_Paulo')::date;
  f_branch uuid;
  f_supplier uuid;
  f_from date;
  f_to date;
  f_status text := COALESCE(NULLIF(f ->> 'status', ''), 'open');
BEGIN
  BEGIN
    f_branch := NULLIF(f ->> 'branch', '')::uuid;
    f_supplier := NULLIF(f ->> 'supplier', '')::uuid;
    f_from := NULLIF(f ->> 'from', '')::date;
    f_to := NULLIF(f ->> 'to', '')::date;
  EXCEPTION WHEN OTHERS THEN
    RAISE EXCEPTION 'Alguns dados informados são inválidos.' USING ERRCODE = 'FA005', DETAIL = 'Filtro das contas a pagar.';
  END;
  IF f_status NOT IN ('open', 'overdue', 'paid', 'all') THEN
    RAISE EXCEPTION 'Alguns dados informados são inválidos.' USING ERRCODE = 'FA005', DETAIL = 'Situação das contas a pagar.';
  END IF;
  RETURN pg_catalog.jsonb_build_object(
    'today', v_today,
    'rows', COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
               'id', p.id, 'branch_id', p.branch_id, 'branch_name', b.name, 'invoice_id', p.invoice_id,
               'invoice_number', i.number, 'invoice_series', i.series,
               'expense_id', p.expense_id, 'expense_type', et.name, 'expense_description', e.description,
               'expense_competence', e.competence, 'supplier_id', p.supplier_id,
               'supplier_name', COALESCE(NULLIF(s.trade_name, ''), s.legal_name, i.emitter_name), 'line', p.line, 'number', p.number,
               'due_date', p.due_date, 'amount', p.amount, 'paid', p.paid_principal, 'balance', p.amount - p.paid_principal,
               'status', p.status, 'paid_at', p.paid_at, 'overdue', p.status <> 'paid' AND p.due_date < v_today,
               'can_pay', p.branch_id = ANY ((SELECT app.permitted_branch_ids('payables.pay'))::uuid[]),
               'payments', COALESCE((
                 SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                          'id', x.id, 'paid_on', x.paid_on, 'principal', x.principal, 'interest', x.interest, 'discount', x.discount,
                          'paid_amount', x.paid_amount, 'method', x.method, 'note', x.note, 'paid_by_name', u.name,
                          'reversed_at', x.reversed_at, 'reversed_by_name', ru.name, 'reversal_reason', x.reversal_reason)
                          ORDER BY x.created_at, x.id)
                   FROM public.purchase_payable_payment x
                   JOIN public.user_account u ON u.id = x.paid_by
                   LEFT JOIN public.user_account ru ON ru.id = x.reversed_by
                  WHERE x.payable_id = p.id AND x.deleted_at IS NULL), '[]'::jsonb))
               ORDER BY p.due_date, p.id)
        FROM (SELECT * FROM public.purchase_payable p0
               WHERE p0.economic_group_id = (SELECT app.current_user_group()) AND p0.deleted_at IS NULL
                 AND p0.branch_id = ANY ((SELECT app.allowed_branch_ids())::uuid[])
                 AND (p0.branch_id = ANY ((SELECT app.permitted_branch_ids('purchases.view'))::uuid[]) OR p0.branch_id = ANY ((SELECT app.permitted_branch_ids('payables.pay'))::uuid[])
                      OR (p0.expense_id IS NOT NULL AND p0.branch_id = ANY ((SELECT app.expense_view_branches())::uuid[])))
                 AND (f_branch IS NULL OR p0.branch_id = f_branch)
                 AND (f_supplier IS NULL OR p0.supplier_id = f_supplier)
                 AND (f_from IS NULL OR p0.due_date >= f_from) AND (f_to IS NULL OR p0.due_date <= f_to)
                 AND CASE f_status WHEN 'open' THEN p0.status <> 'paid'
                                   WHEN 'overdue' THEN p0.status <> 'paid' AND p0.due_date < v_today
                                   WHEN 'paid' THEN p0.status = 'paid'
                                   ELSE true END
               ORDER BY p0.due_date, p0.id LIMIT 500) p
        JOIN public.branch b ON b.id = p.branch_id
        LEFT JOIN public.purchase_invoice i ON i.id = p.invoice_id
        LEFT JOIN public.expense e ON e.id = p.expense_id
        LEFT JOIN public.expense_type et ON et.id = e.type_id
        LEFT JOIN public.supplier s ON s.id = p.supplier_id), '[]'::jsonb));
END;
$function$;

GRANT SELECT ON expense_type, v_expense_type, expense, v_expense, expense_allocation, v_expense_allocation,
  expense_event, v_expense_event, v_expense_cost TO farmaerp_app;
REVOKE ALL ON ALL FUNCTIONS IN SCHEMA app FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.expense_options(), app.save_expense_type(uuid, jsonb), app.create_expense(jsonb),
  app.cancel_expense(uuid, text), app.expenses(jsonb) TO farmaerp_app;
