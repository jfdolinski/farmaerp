-- Up Migration

-- Despesas: programação por tipo e geração automática mensal.
--   * Cada tipo de despesa pode ter uma ou mais programações: a filial que paga, o fornecedor, o dia
--     do vencimento, o valor, o rateio e a vigência (do mês tal até o mês tal, ou sem fim).
--   * Uma rotina diária gera a despesa do mês de cada programação, com antecedência de até 35 dias
--     do vencimento, uma vez só por mês (despesa cancelada não é gerada de novo).
--   * Valor fixo: a despesa nasce pronta. Valor variável (energia, água): nasce com o valor estimado
--     e a marca "valor a confirmar"; quem lança despesas confirma ou ajusta o valor e o vencimento.
--   * O ajuste só vale sem baixa: a despesa, o rateio e o título do contas a pagar acompanham.
-- Programações: permissão expenses.configure na filial que paga.

CREATE TABLE expense_schedule (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  type_id uuid NOT NULL REFERENCES expense_type (id),
  branch_id uuid NOT NULL REFERENCES branch (id),
  supplier_id uuid NOT NULL REFERENCES supplier (id),
  description text CONSTRAINT expense_schedule_description_check CHECK (btrim(description) <> '' AND length(description) <= 200),
  -- Dia do vencimento; em mês mais curto, vale o último dia.
  due_day smallint NOT NULL CONSTRAINT expense_schedule_due_day_check CHECK (due_day BETWEEN 1 AND 31),
  amount numeric(15, 2) NOT NULL CONSTRAINT expense_schedule_amount_check CHECK (amount > 0),
  amount_kind text NOT NULL CONSTRAINT expense_schedule_amount_kind_check CHECK (amount_kind IN ('fixed', 'variable')),
  -- Rateio: [{branch, percent}]; vazio deixa tudo na filial que paga.
  allocations jsonb NOT NULL DEFAULT '[]'::jsonb CONSTRAINT expense_schedule_allocations_check CHECK (jsonb_typeof(allocations) = 'array'),
  -- Vigência em meses de competência (primeiro dia do mês); sem fim, vale até desativar.
  starts_on date NOT NULL CONSTRAINT expense_schedule_starts_on_check CHECK (EXTRACT(day FROM starts_on) = 1),
  ends_on date CONSTRAINT expense_schedule_ends_on_check CHECK (EXTRACT(day FROM ends_on) = 1),
  is_active boolean NOT NULL DEFAULT true,
  created_by uuid REFERENCES user_account (id),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid,
  CONSTRAINT expense_schedule_period_check CHECK (ends_on IS NULL OR ends_on >= starts_on)
);
CREATE INDEX expense_schedule_type_id_idx ON expense_schedule (type_id);
CREATE INDEX expense_schedule_branch_id_idx ON expense_schedule (branch_id);
CREATE INDEX expense_schedule_supplier_id_idx ON expense_schedule (supplier_id);
CREATE INDEX expense_schedule_created_by_idx ON expense_schedule (created_by);
CREATE INDEX expense_schedule_economic_group_id_idx ON expense_schedule (economic_group_id);
CALL app.apply_table_standard('public.expense_schedule');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON expense_schedule
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns('economic_group_id', 'created_by');
CREATE POLICY expense_schedule_select ON expense_schedule FOR SELECT TO farmaerp_app
  USING (economic_group_id = (SELECT app.current_user_group())
         AND (branch_id = ANY ((SELECT app.permitted_branch_ids('expenses.configure'))::uuid[])
              OR branch_id = ANY ((SELECT app.permitted_branch_ids('expenses.view'))::uuid[])));
CREATE VIEW v_expense_schedule WITH (security_invoker = true) AS SELECT * FROM expense_schedule WHERE deleted_at IS NULL;

-- A despesa gerada guarda a programação de origem e se o valor ainda é uma estimativa.
ALTER TABLE expense
  ADD COLUMN schedule_id uuid REFERENCES expense_schedule (id),
  ADD COLUMN amount_pending boolean NOT NULL DEFAULT false;
-- Uma despesa por programação e mês (a cancelada conta: o mês não é gerado de novo).
CREATE UNIQUE INDEX expense_schedule_competence_key ON expense (schedule_id, competence) WHERE schedule_id IS NOT NULL AND deleted_at IS NULL;
-- A view com SELECT * congela as colunas: recria para mostrar as novas.
CREATE OR REPLACE VIEW v_expense WITH (security_invoker = true) AS SELECT * FROM expense WHERE deleted_at IS NULL;
-- O valor da despesa e o do rateio mudam no ajuste da despesa programada (só pela função).
DROP TRIGGER block_immutable_columns ON expense;
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON expense
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns(
    'economic_group_id', 'branch_id', 'type_id', 'supplier_id', 'description', 'document_number', 'competence', 'created_by', 'schedule_id', 'deleted_at');
DROP TRIGGER block_immutable_columns ON expense_allocation;
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON expense_allocation
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns('economic_group_id', 'expense_id', 'branch_id', 'percent', 'deleted_at');
-- O ajuste troca o valor do rateio: a conferência do fim da transação também olha a alteração.
DROP TRIGGER check_expense_totals ON expense_allocation;
CREATE CONSTRAINT TRIGGER check_expense_totals AFTER INSERT OR UPDATE ON expense_allocation
  DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION app.check_expense_totals();
DROP TRIGGER check_expense_totals ON expense;
CREATE CONSTRAINT TRIGGER check_expense_totals AFTER INSERT OR UPDATE ON expense
  DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION app.check_expense_totals();

-- Histórico: generated (criada pela rotina) e adjusted (valor ou vencimento ajustado).
ALTER TABLE expense_event DROP CONSTRAINT expense_event_kind_check;
ALTER TABLE expense_event ADD CONSTRAINT expense_event_kind_check CHECK (kind IN ('created', 'cancelled', 'generated', 'adjusted'));

-- Confere o rateio informado: filiais do grupo, sem repetir, percentuais de até 2 casas somando 100.
-- Lista vazia vale (tudo na filial que paga).
CREATE FUNCTION app.check_expense_allocations(p_group_id uuid, p_allocations jsonb) RETURNS void
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_percent numeric;
BEGIN
  IF p_allocations IS NULL OR pg_catalog.jsonb_typeof(p_allocations) <> 'array' OR pg_catalog.jsonb_array_length(p_allocations) > 200 THEN
    RAISE EXCEPTION 'Os dados da despesa são inválidos.' USING ERRCODE = 'FA265', DETAIL = 'Lista do rateio.';
  END IF;
  IF pg_catalog.jsonb_array_length(p_allocations) = 0 THEN
    RETURN;
  END IF;
  BEGIN
    IF EXISTS (
      SELECT 1 FROM pg_catalog.jsonb_array_elements(p_allocations) a
       WHERE pg_catalog.jsonb_typeof(a) <> 'object'
          OR (a ->> 'percent') IS NULL OR (a ->> 'percent')::numeric <= 0 OR (a ->> 'percent')::numeric > 100
          OR (a ->> 'percent')::numeric <> pg_catalog.round((a ->> 'percent')::numeric, 2)
          OR NOT EXISTS (
            SELECT 1 FROM public.branch b JOIN public.company c ON c.id = b.company_id
             WHERE b.id = (a ->> 'branch')::uuid AND c.economic_group_id = p_group_id AND b.deleted_at IS NULL AND c.deleted_at IS NULL))
       OR (SELECT pg_catalog.count(DISTINCT a ->> 'branch') FROM pg_catalog.jsonb_array_elements(p_allocations) a)
          <> pg_catalog.jsonb_array_length(p_allocations)
    THEN
      RAISE EXCEPTION 'rateio';
    END IF;
    SELECT pg_catalog.sum((a ->> 'percent')::numeric) INTO v_percent FROM pg_catalog.jsonb_array_elements(p_allocations) a;
  EXCEPTION WHEN OTHERS THEN
    RAISE EXCEPTION 'Os dados da despesa são inválidos.' USING ERRCODE = 'FA265', DETAIL = 'Filial ou percentual do rateio.';
  END;
  IF v_percent <> 100 THEN
    RAISE EXCEPTION 'O rateio entre as filiais precisa fechar o total da despesa.'
      USING ERRCODE = 'FA266', DETAIL = pg_catalog.format('Rateio somando %s.', v_percent);
  END IF;
END;
$$;

-- Vencimento do mês: o dia pedido ou, em mês mais curto, o último dia.
CREATE FUNCTION app.expense_due_date(p_month date, p_day integer) RETURNS date
LANGUAGE sql IMMUTABLE
SET search_path = ''
AS $$
  SELECT p_month + (LEAST(p_day, EXTRACT(day FROM (p_month + INTERVAL '1 month' - INTERVAL '1 day'))::integer) - 1)
$$;

-- Cria (p_id nulo) ou altera uma programação. p_data: type, branch, supplier, description, dueDay,
-- amount, amountKind (fixed ou variable), allocations [{branch, percent}], startsOn e endsOn
-- (aaaa-mm; endsOn vazio: sem fim) e isActive. A mudança vale para as próximas despesas geradas.
CREATE FUNCTION app.save_expense_schedule(p_id uuid, p_data jsonb) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  d jsonb := COALESCE(p_data, '{}'::jsonb);
  v_group uuid := app.current_user_group();
  v_current public.expense_schedule;
  v_branch uuid;
  v_type uuid;
  v_supplier uuid;
  v_day integer;
  v_amount numeric;
  v_kind text := d ->> 'amountKind';
  v_starts date;
  v_ends date;
  v_active boolean;
  v_description text := NULLIF(pg_catalog.btrim(d ->> 'description'), '');
  v_allocations jsonb := COALESCE(NULLIF(d -> 'allocations', 'null'::jsonb), '[]'::jsonb);
  v_id uuid;
BEGIN
  BEGIN
    v_branch := (d ->> 'branch')::uuid;
    v_type := (d ->> 'type')::uuid;
    v_supplier := (d ->> 'supplier')::uuid;
    v_day := (d ->> 'dueDay')::integer;
    v_amount := (d ->> 'amount')::numeric;
    v_active := COALESCE((d ->> 'isActive')::boolean, true);
    IF COALESCE(d ->> 'startsOn', '') !~ '^\d{4}-(0[1-9]|1[0-2])$'
       OR (COALESCE(d ->> 'endsOn', '') <> '' AND (d ->> 'endsOn') !~ '^\d{4}-(0[1-9]|1[0-2])$') THEN
      RAISE EXCEPTION 'vigência';
    END IF;
    v_starts := ((d ->> 'startsOn') || '-01')::date;
    v_ends := (NULLIF(d ->> 'endsOn', '') || '-01')::date;
  EXCEPTION WHEN OTHERS THEN
    RAISE EXCEPTION 'Os dados da programação são inválidos.' USING ERRCODE = 'FA272', DETAIL = 'Filial, tipo, fornecedor, dia, valor ou vigência.';
  END;
  IF p_id IS NOT NULL THEN
    SELECT * INTO v_current FROM public.expense_schedule s
     WHERE s.id = p_id AND s.economic_group_id = v_group AND s.deleted_at IS NULL FOR UPDATE;
    IF NOT FOUND THEN
      RAISE EXCEPTION 'O recurso solicitado não foi encontrado.' USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('expense_schedule %s.', p_id);
    END IF;
    IF NOT app.has_permission('expenses.configure', v_current.branch_id) THEN
      RAISE EXCEPTION 'Você não tem permissão para esta operação.'
        USING ERRCODE = 'FA002', DETAIL = pg_catalog.format('expenses.configure na filial %s.', v_current.branch_id);
    END IF;
  END IF;
  IF v_branch IS NULL OR v_group IS NULL OR app.branch_group(v_branch) IS DISTINCT FROM v_group
     OR NOT app.has_permission('expenses.configure', v_branch) THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.'
      USING ERRCODE = 'FA002', DETAIL = pg_catalog.format('expenses.configure na filial %s.', v_branch);
  END IF;
  IF v_day IS NULL OR v_day NOT BETWEEN 1 AND 31
     OR v_amount IS NULL OR v_amount <= 0 OR v_amount <> pg_catalog.round(v_amount, 2) OR v_amount > 9999999999.99
     OR v_kind IS NULL OR v_kind NOT IN ('fixed', 'variable')
     OR v_starts < DATE '2000-01-01' OR v_starts > DATE '2100-01-01' OR v_ends < v_starts OR v_ends > DATE '2100-01-01'
     OR pg_catalog.length(v_description) > 200
     OR v_type IS NULL OR NOT EXISTS (
          SELECT 1 FROM public.expense_type t
           WHERE t.id = v_type AND t.economic_group_id = v_group AND t.deleted_at IS NULL
             AND (t.is_active OR t.id = v_current.type_id))
     OR v_supplier IS NULL OR NOT EXISTS (
          SELECT 1 FROM public.supplier s WHERE s.id = v_supplier AND s.economic_group_id = v_group AND s.deleted_at IS NULL) THEN
    RAISE EXCEPTION 'Os dados da programação são inválidos.' USING ERRCODE = 'FA272', DETAIL = 'Dia, valor, vigência, tipo ou fornecedor.';
  END IF;
  PERFORM app.check_expense_allocations(v_group, v_allocations);
  -- Guarda só o que interessa do rateio, com o percentual como número.
  v_allocations := COALESCE((
    SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('branch', a.value ->> 'branch', 'percent', (a.value ->> 'percent')::numeric) ORDER BY a.ordinality)
      FROM pg_catalog.jsonb_array_elements(v_allocations) WITH ORDINALITY AS a(value, ordinality)), '[]'::jsonb);

  IF p_id IS NULL THEN
    INSERT INTO public.expense_schedule (economic_group_id, type_id, branch_id, supplier_id, description, due_day, amount, amount_kind,
                                         allocations, starts_on, ends_on, is_active, created_by)
    VALUES (v_group, v_type, v_branch, v_supplier, v_description, v_day, v_amount, v_kind, v_allocations, v_starts, v_ends, v_active, app.current_user_id())
    RETURNING id INTO v_id;
  ELSE
    UPDATE public.expense_schedule
       SET type_id = v_type, branch_id = v_branch, supplier_id = v_supplier, description = v_description, due_day = v_day, amount = v_amount,
           amount_kind = v_kind, allocations = v_allocations, starts_on = v_starts, ends_on = v_ends, is_active = v_active
     WHERE id = p_id
    RETURNING id INTO v_id;
  END IF;
  RETURN v_id;
END;
$$;

-- Programações para a tela, nas filiais em que a pessoa configura despesas.
CREATE FUNCTION app.expense_schedules() RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_group uuid := app.current_user_group();
  v_branches uuid[] := app.permitted_branch_ids('expenses.configure');
BEGIN
  IF v_group IS NULL OR pg_catalog.cardinality(v_branches) = 0 THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.' USING ERRCODE = 'FA002', DETAIL = 'Programações sem expenses.configure.';
  END IF;
  RETURN COALESCE((
    SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
             'id', s.id, 'type_id', s.type_id, 'type_name', t.name, 'branch_id', s.branch_id, 'branch_name', b.name,
             'supplier_id', s.supplier_id, 'supplier_name', COALESCE(NULLIF(p.trade_name, ''), p.legal_name),
             'description', s.description, 'due_day', s.due_day, 'amount', s.amount, 'amount_kind', s.amount_kind,
             'allocations', COALESCE((
               SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                        'branch_id', a.value ->> 'branch', 'branch_name', ab.name, 'percent', (a.value ->> 'percent')::numeric) ORDER BY a.ordinality)
                 FROM pg_catalog.jsonb_array_elements(s.allocations) WITH ORDINALITY AS a(value, ordinality)
                 JOIN public.branch ab ON ab.id = (a.value ->> 'branch')::uuid), '[]'::jsonb),
             'starts_on', pg_catalog.to_char(s.starts_on, 'YYYY-MM'), 'ends_on', pg_catalog.to_char(s.ends_on, 'YYYY-MM'),
             'is_active', s.is_active,
             'last_competence', (SELECT pg_catalog.to_char(pg_catalog.max(e.competence), 'YYYY-MM')
                                   FROM public.expense e WHERE e.schedule_id = s.id AND e.deleted_at IS NULL))
             ORDER BY pg_catalog.lower(t.name), b.name, s.created_at, s.id)
      FROM public.expense_schedule s
      JOIN public.expense_type t ON t.id = s.type_id
      JOIN public.branch b ON b.id = s.branch_id
      JOIN public.supplier p ON p.id = s.supplier_id
     WHERE s.economic_group_id = v_group AND s.deleted_at IS NULL AND s.branch_id = ANY (v_branches)), '[]'::jsonb);
END;
$$;

-- Só a rotina da API gera as despesas programadas.
CREATE FUNCTION app.require_expense_worker() RETURNS void
LANGUAGE plpgsql STABLE
SET search_path = ''
AS $$
BEGIN
  IF app.current_user_id() IS NOT NULL OR COALESCE(pg_catalog.current_setting('app.worker', true), '') <> 'expenses' THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.'
      USING ERRCODE = 'FA002', DETAIL = 'Geração de despesas fora da rotina.';
  END IF;
END;
$$;

-- Rotina diária: gera a despesa do mês corrente e a do mês seguinte de cada programação ativa e
-- vigente, quando o vencimento está a até 35 dias, uma vez só por programação e mês. Devolve
-- quantas gerou.
CREATE FUNCTION app.generate_scheduled_expenses(p_today date) RETURNS integer
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  s public.expense_schedule;
  v_month date;
  v_due date;
  v_allocations jsonb;
  v_id uuid;
  v_count integer := 0;
BEGIN
  PERFORM app.require_expense_worker();
  FOR s IN
    SELECT x.* FROM public.expense_schedule x
      JOIN public.expense_type t ON t.id = x.type_id AND t.deleted_at IS NULL AND t.is_active
      JOIN public.supplier p ON p.id = x.supplier_id AND p.deleted_at IS NULL
      JOIN public.branch b ON b.id = x.branch_id AND b.deleted_at IS NULL
     WHERE x.deleted_at IS NULL AND x.is_active
     ORDER BY x.id
     FOR UPDATE OF x
  LOOP
    FOR i IN 0..1 LOOP
      v_month := (pg_catalog.date_trunc('month', p_today) + pg_catalog.make_interval(months => i))::date;
      v_due := app.expense_due_date(v_month, s.due_day);
      CONTINUE WHEN v_month < s.starts_on OR (s.ends_on IS NOT NULL AND v_month > s.ends_on) OR v_due > p_today + 35;
      CONTINUE WHEN EXISTS (SELECT 1 FROM public.expense e WHERE e.schedule_id = s.id AND e.competence = v_month AND e.deleted_at IS NULL);
      -- Filial do rateio que saiu do grupo: o custo fica todo na filial que paga.
      v_allocations := s.allocations;
      IF pg_catalog.jsonb_array_length(v_allocations) = 0 OR EXISTS (
           SELECT 1 FROM pg_catalog.jsonb_array_elements(v_allocations) a
            WHERE NOT EXISTS (SELECT 1 FROM public.branch b WHERE b.id = (a ->> 'branch')::uuid AND b.deleted_at IS NULL)) THEN
        v_allocations := pg_catalog.jsonb_build_array(pg_catalog.jsonb_build_object('branch', s.branch_id, 'percent', 100));
      END IF;
      INSERT INTO public.expense (economic_group_id, branch_id, type_id, supplier_id, description, competence, amount, schedule_id, amount_pending)
      VALUES (s.economic_group_id, s.branch_id, s.type_id, s.supplier_id, s.description, v_month, s.amount, s.id, s.amount_kind = 'variable')
      RETURNING id INTO v_id;
      INSERT INTO public.expense_allocation (economic_group_id, expense_id, branch_id, percent, amount)
      SELECT s.economic_group_id, v_id, a.branch_id, a.percent,
             CASE WHEN a.ord = pg_catalog.max(a.ord) OVER ()
                  THEN s.amount - COALESCE(pg_catalog.sum(a.rounded) OVER (ORDER BY a.ord ROWS BETWEEN UNBOUNDED PRECEDING AND 1 PRECEDING), 0)
                  ELSE a.rounded END
        FROM (SELECT (x.value ->> 'branch')::uuid AS branch_id, (x.value ->> 'percent')::numeric AS percent, x.ordinality AS ord,
                     pg_catalog.round(s.amount * (x.value ->> 'percent')::numeric / 100, 2) AS rounded
                FROM pg_catalog.jsonb_array_elements(v_allocations) WITH ORDINALITY AS x(value, ordinality)) a;
      INSERT INTO public.purchase_payable (economic_group_id, branch_id, expense_id, supplier_id, line, due_date, amount)
      VALUES (s.economic_group_id, s.branch_id, v_id, s.supplier_id, 1, v_due, s.amount);
      INSERT INTO public.expense_event (economic_group_id, branch_id, expense_id, kind)
      VALUES (s.economic_group_id, s.branch_id, v_id, 'generated');
      v_count := v_count + 1;
    END LOOP;
  END LOOP;
  RETURN v_count;
END;
$$;

-- Confirma ou ajusta o valor e o vencimento de uma despesa programada (ou com valor a confirmar).
-- p_data: amount e dueDate (aaaa-mm-dd; sem ele, o vencimento fica). Só despesa ativa, de uma
-- parcela e sem baixa. A despesa, o rateio e o título do contas a pagar acompanham.
CREATE FUNCTION app.confirm_expense_amount(p_expense_id uuid, p_data jsonb) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_today date := (pg_catalog.now() AT TIME ZONE 'America/Sao_Paulo')::date;
  v_expense public.expense;
  v_title public.purchase_payable;
  v_titles integer;
  v_amount numeric;
  v_due date;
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
  SELECT pg_catalog.count(*) INTO v_titles FROM public.purchase_payable p WHERE p.expense_id = v_expense.id AND p.deleted_at IS NULL;
  SELECT * INTO v_title FROM public.purchase_payable p WHERE p.expense_id = v_expense.id AND p.deleted_at IS NULL ORDER BY p.line LIMIT 1 FOR UPDATE;
  IF v_expense.status <> 'active' OR (v_expense.schedule_id IS NULL AND NOT v_expense.amount_pending)
     OR v_titles <> 1 OR v_title.paid_principal > 0 THEN
    RAISE EXCEPTION 'Esta despesa não pode ter o valor ajustado.'
      USING ERRCODE = 'FA273', DETAIL = pg_catalog.format('expense %s em %s, %s título(s).', v_expense.id, v_expense.status, v_titles);
  END IF;
  BEGIN
    v_amount := (p_data ->> 'amount')::numeric;
    IF COALESCE(p_data ->> 'dueDate', '') <> '' AND (p_data ->> 'dueDate') !~ '^\d{4}-\d{2}-\d{2}$' THEN
      RAISE EXCEPTION 'vencimento';
    END IF;
    v_due := COALESCE(NULLIF(p_data ->> 'dueDate', '')::date, v_title.due_date);
  EXCEPTION WHEN OTHERS THEN
    RAISE EXCEPTION 'Os dados da despesa são inválidos.' USING ERRCODE = 'FA265', DETAIL = 'Valor ou vencimento do ajuste.';
  END;
  IF v_amount IS NULL OR v_amount <= 0 OR v_amount <> pg_catalog.round(v_amount, 2) OR v_amount > 9999999999.99
     OR v_due NOT BETWEEN DATE '2000-01-01' AND v_today + 3660 THEN
    RAISE EXCEPTION 'Os dados da despesa são inválidos.' USING ERRCODE = 'FA265', DETAIL = 'Valor ou vencimento do ajuste.';
  END IF;

  UPDATE public.expense SET amount = v_amount, amount_pending = false WHERE id = v_expense.id;
  IF v_amount = v_expense.amount AND v_due = v_title.due_date THEN
    RETURN;
  END IF;
  -- Rateio: os mesmos percentuais sobre o valor novo; a última filial fica com a sobra.
  UPDATE public.expense_allocation t SET amount = n.amount
    FROM (SELECT a.id,
                 CASE WHEN a.ord = pg_catalog.max(a.ord) OVER ()
                      THEN v_amount - COALESCE(pg_catalog.sum(a.rounded) OVER (ORDER BY a.ord ROWS BETWEEN UNBOUNDED PRECEDING AND 1 PRECEDING), 0)
                      ELSE a.rounded END AS amount
            FROM (SELECT x.id, pg_catalog.row_number() OVER (ORDER BY x.created_at, x.id) AS ord,
                         pg_catalog.round(v_amount * x.percent / 100, 2) AS rounded
                    FROM public.expense_allocation x WHERE x.expense_id = v_expense.id AND x.deleted_at IS NULL) a) n
   WHERE t.id = n.id AND t.amount IS DISTINCT FROM n.amount;
  -- O título não muda de valor nem de vencimento: o antigo sai e entra o novo.
  UPDATE public.purchase_payable SET deleted_at = pg_catalog.now() WHERE id = v_title.id;
  INSERT INTO public.purchase_payable (economic_group_id, branch_id, expense_id, supplier_id, line, number, due_date, amount)
  VALUES (v_title.economic_group_id, v_title.branch_id, v_expense.id, v_title.supplier_id, v_title.line, v_title.number, v_due, v_amount);
  INSERT INTO public.expense_event (economic_group_id, branch_id, expense_id, kind, user_id)
  VALUES (v_expense.economic_group_id, v_expense.branch_id, v_expense.id, 'adjusted', app.current_user_id());
END;
$$;

-- A lista das despesas mostra a programada, o valor a confirmar e se dá para ajustar.
CREATE OR REPLACE FUNCTION app.expenses(p_filters jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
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
               'status', x.situation, 'amount_pending', x.amount_pending AND x.situation <> 'cancelled', 'scheduled', x.schedule_id IS NOT NULL,
               'can_adjust', x.situation = 'open' AND (x.schedule_id IS NOT NULL OR x.amount_pending), 'next_due', x.next_due, 'overdue', x.overdue AND x.situation <> 'cancelled',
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
$function$;

-- O contas a pagar avisa quando o título é de uma despesa com valor ainda estimado.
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
               'expense_competence', e.competence, 'expense_amount_pending', COALESCE(e.amount_pending, false), 'supplier_id', p.supplier_id,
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

-- As opções das telas dizem em que filiais a pessoa configura as programações.
CREATE OR REPLACE FUNCTION app.expense_options()
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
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
               'can_configure', app.has_permission('expenses.configure', b.id),
               'can_pay', app.has_permission('payables.pay', b.id)) ORDER BY b.name)
        FROM public.branch b JOIN public.company c ON c.id = b.company_id
       WHERE c.economic_group_id = v_group AND b.deleted_at IS NULL AND c.deleted_at IS NULL), '[]'::jsonb),
    'suppliers', COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('id', s.id, 'name', s.name) ORDER BY pg_catalog.lower(s.name))
        FROM (SELECT s0.id, COALESCE(NULLIF(s0.trade_name, ''), s0.legal_name) AS name
                FROM public.supplier s0 WHERE s0.economic_group_id = v_group AND s0.deleted_at IS NULL
               ORDER BY 2 LIMIT 3000) s), '[]'::jsonb));
END;
$function$;

GRANT SELECT ON expense_schedule, v_expense_schedule TO farmaerp_app;
REVOKE ALL ON ALL FUNCTIONS IN SCHEMA app FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.save_expense_schedule(uuid, jsonb), app.expense_schedules(), app.generate_scheduled_expenses(date),
  app.confirm_expense_amount(uuid, jsonb) TO farmaerp_app;
