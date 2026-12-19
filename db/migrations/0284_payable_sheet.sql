-- Up Migration

-- Contas a pagar em planilha (pedido de 19/12/2026):
--   * os dados do título passam a ser editáveis na própria linha, por quem tem a permissão nova
--     payables.edit na filial: vencimento, número do documento, valor, desconto, acréscimo e taxa de
--     boleto. Título com baixa só muda vencimento e número. O valor de título de despesa vem da
--     despesa (as parcelas somam o valor dela) e muda lá. O valor de título de nota de compra pede o
--     motivo, porque deixa de bater com a nota. Toda mudança fica no histórico.
--   * baixa de vários títulos de uma vez, pelo saldo de cada um: ou baixa todos, ou nenhum.
--   * a lista ganha os filtros de vários fornecedores, origem e tipo de despesa, as somas para os
--     cards (vencido, hoje, semana, em aberto) e as listas de fornecedores e tipos para os filtros.

INSERT INTO permission (code, module, name) VALUES
  ('payables.edit', 'Financeiro', 'Alterar títulos a pagar (vencimento, número, valor, desconto, acréscimo e taxa)');

-- Vencimento, número e valor deixam de ser imutáveis, mas só mudam por app.edit_payable.
DROP TRIGGER block_immutable_columns ON purchase_payable;
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON purchase_payable
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns('economic_group_id', 'branch_id', 'expense_id', 'supplier_id', 'line');

CREATE FUNCTION app.guard_payable_edit() RETURNS trigger
LANGUAGE plpgsql
SET search_path = ''
AS $$
BEGIN
  IF (NEW.number, NEW.due_date, NEW.amount) IS NOT DISTINCT FROM (OLD.number, OLD.due_date, OLD.amount) THEN
    RETURN NEW;
  END IF;
  IF COALESCE(pg_catalog.current_setting('app.payable_edit', true), '') <> 'on' THEN
    RAISE EXCEPTION 'Este dado não pode ser alterado depois do cadastro.'
      USING ERRCODE = 'FA104', DETAIL = 'Vencimento, número ou valor de purchase_payable fora de app.edit_payable.';
  END IF;
  IF NEW.amount IS DISTINCT FROM OLD.amount THEN
    IF OLD.paid_principal > 0 THEN
      RAISE EXCEPTION 'Este título já tem baixa e não pode ser ajustado.' USING ERRCODE = 'FA344', DETAIL = pg_catalog.format('purchase_payable %s.', OLD.id);
    END IF;
    IF OLD.expense_id IS NOT NULL THEN
      RAISE EXCEPTION 'O valor deste título vem da despesa.' USING ERRCODE = 'FA360', DETAIL = pg_catalog.format('purchase_payable %s.', OLD.id);
    END IF;
  END IF;
  RETURN NEW;
END;
$$;
CREATE TRIGGER guard_payable_edit BEFORE UPDATE OF number, due_date, amount ON purchase_payable
  FOR EACH ROW EXECUTE FUNCTION app.guard_payable_edit();

-- Histórico das mudanças de vencimento, número e valor de um título.
CREATE TABLE purchase_payable_edit (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  branch_id uuid NOT NULL REFERENCES branch (id),
  payable_id uuid NOT NULL REFERENCES purchase_payable (id),
  previous_due_date date NOT NULL,
  due_date date NOT NULL,
  previous_number text,
  number text,
  previous_amount numeric(15, 2) NOT NULL,
  amount numeric(15, 2) NOT NULL,
  reason text CONSTRAINT purchase_payable_edit_reason_check CHECK (length(btrim(reason)) BETWEEN 1 AND 300),
  user_id uuid NOT NULL REFERENCES user_account (id),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid
);
CREATE INDEX purchase_payable_edit_payable_idx ON purchase_payable_edit (payable_id);
CREATE INDEX purchase_payable_edit_economic_group_id_idx ON purchase_payable_edit (economic_group_id);
CREATE INDEX purchase_payable_edit_branch_id_idx ON purchase_payable_edit (branch_id);
CREATE INDEX purchase_payable_edit_user_id_idx ON purchase_payable_edit (user_id);
CALL app.apply_table_standard('public.purchase_payable_edit');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON purchase_payable_edit
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns(
    'economic_group_id', 'branch_id', 'payable_id', 'previous_due_date', 'due_date', 'previous_number', 'number',
    'previous_amount', 'amount', 'reason', 'user_id', 'deleted_at');
-- Os textos ficam em maiúsculas, como no resto do banco.
CREATE TRIGGER a_uppercase_text BEFORE INSERT OR UPDATE ON purchase_payable_edit
  FOR EACH ROW EXECUTE FUNCTION app.uppercase_text('previous_number', 'number', 'reason');
CREATE POLICY purchase_payable_edit_select ON purchase_payable_edit FOR SELECT TO farmaerp_app
  USING (economic_group_id = (SELECT app.current_user_group()) AND branch_id = ANY ((SELECT app.allowed_branch_ids())::uuid[]));
CREATE VIEW v_purchase_payable_edit WITH (security_invoker = true) AS
  SELECT * FROM purchase_payable_edit WHERE deleted_at IS NULL;
GRANT SELECT ON purchase_payable_edit, v_purchase_payable_edit TO farmaerp_app;

-- Edição na linha: só o que vier em p_data muda (dueDate, number, amount, discount, surcharge,
-- bankFee), com o motivo (reason). Devolve os valores do título depois da mudança.
CREATE FUNCTION app.edit_payable(p_payable_id uuid, p_data jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  d jsonb := COALESCE(p_data, '{}'::jsonb);
  v_today date := (pg_catalog.now() AT TIME ZONE 'America/Sao_Paulo')::date;
  v_payable public.purchase_payable;
  v_due date;
  v_number text;
  v_amount numeric;
  v_discount numeric;
  v_surcharge numeric;
  v_fee numeric;
  v_reason text;
BEGIN
  SELECT * INTO v_payable FROM public.purchase_payable p
   WHERE p.id = p_payable_id AND p.economic_group_id = app.current_user_group() AND p.deleted_at IS NULL
   FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.' USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('purchase_payable %s.', p_payable_id);
  END IF;
  IF NOT app.has_permission('payables.edit', v_payable.branch_id) THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.'
      USING ERRCODE = 'FA002', DETAIL = pg_catalog.format('payables.edit na filial %s.', v_payable.branch_id);
  END IF;
  IF pg_catalog.jsonb_typeof(d) <> 'object'
     OR (d ? 'reason' AND pg_catalog.jsonb_typeof(d -> 'reason') NOT IN ('string', 'null'))
     OR (d ? 'number' AND pg_catalog.jsonb_typeof(d -> 'number') NOT IN ('string', 'null'))
     OR (d ? 'dueDate' AND pg_catalog.jsonb_typeof(d -> 'dueDate') <> 'string') THEN
    RAISE EXCEPTION 'Os dados do título são inválidos.' USING ERRCODE = 'FA361', DETAIL = 'Formato dos dados da edição.';
  END IF;
  v_due := v_payable.due_date;
  v_number := v_payable.number;
  v_amount := v_payable.amount;
  v_discount := v_payable.discount;
  v_surcharge := v_payable.surcharge;
  v_fee := v_payable.bank_fee;
  v_reason := NULLIF(pg_catalog.btrim(d ->> 'reason'), '');
  IF d ? 'dueDate' THEN
    BEGIN
      v_due := (d ->> 'dueDate')::date;
    EXCEPTION WHEN OTHERS THEN
      v_due := NULL;
    END;
  END IF;
  IF d ? 'number' THEN
    -- O banco guarda os textos em maiúsculas.
    v_number := NULLIF(pg_catalog.upper(pg_catalog.btrim(d ->> 'number')), '');
  END IF;
  IF d ? 'amount' THEN
    v_amount := app.payable_adjustment(d -> 'amount');
  END IF;
  IF d ? 'discount' THEN
    v_discount := app.payable_adjustment(d -> 'discount');
  END IF;
  IF d ? 'surcharge' THEN
    v_surcharge := app.payable_adjustment(d -> 'surcharge');
  END IF;
  IF d ? 'bankFee' THEN
    v_fee := app.payable_adjustment(d -> 'bankFee');
  END IF;
  IF v_due IS NULL OR v_due < DATE '2000-01-01' OR v_due > v_today + 7300
     OR pg_catalog.length(v_number) > 60 OR pg_catalog.length(v_reason) > 300
     OR v_amount IS NULL OR v_amount <= 0 OR v_discount IS NULL OR v_surcharge IS NULL OR v_fee IS NULL
     OR v_amount - v_discount + v_surcharge + v_fee <= 0 THEN
    RAISE EXCEPTION 'Os dados do título são inválidos.' USING ERRCODE = 'FA361', DETAIL = pg_catalog.format('Edição do título %s.', v_payable.id);
  END IF;
  -- Com baixa, só vencimento e número.
  IF v_payable.paid_principal > 0
     AND (v_amount, v_discount, v_surcharge, v_fee) IS DISTINCT FROM (v_payable.amount, v_payable.discount, v_payable.surcharge, v_payable.bank_fee) THEN
    RAISE EXCEPTION 'Este título já tem baixa e não pode ser ajustado.' USING ERRCODE = 'FA344', DETAIL = pg_catalog.format('purchase_payable %s.', v_payable.id);
  END IF;
  IF v_amount <> v_payable.amount THEN
    IF v_payable.expense_id IS NOT NULL THEN
      RAISE EXCEPTION 'O valor deste título vem da despesa.' USING ERRCODE = 'FA360', DETAIL = pg_catalog.format('purchase_payable %s.', v_payable.id);
    END IF;
    IF v_reason IS NULL OR pg_catalog.length(v_reason) < 5 THEN
      RAISE EXCEPTION 'Informe o motivo para mudar o valor do título.' USING ERRCODE = 'FA362', DETAIL = pg_catalog.format('purchase_payable %s.', v_payable.id);
    END IF;
  END IF;

  IF (v_due, v_number, v_amount) IS DISTINCT FROM (v_payable.due_date, v_payable.number, v_payable.amount) THEN
    PERFORM pg_catalog.set_config('app.payable_edit', 'on', true);
    UPDATE public.purchase_payable SET due_date = v_due, number = v_number, amount = v_amount WHERE id = v_payable.id;
    PERFORM pg_catalog.set_config('app.payable_edit', '', true);
    INSERT INTO public.purchase_payable_edit (
      economic_group_id, branch_id, payable_id, previous_due_date, due_date, previous_number, number, previous_amount, amount, reason, user_id)
    VALUES (v_payable.economic_group_id, v_payable.branch_id, v_payable.id, v_payable.due_date, v_due, v_payable.number, v_number,
            v_payable.amount, v_amount, v_reason, app.current_user_id());
  END IF;
  IF (v_discount, v_surcharge, v_fee) IS DISTINCT FROM (v_payable.discount, v_payable.surcharge, v_payable.bank_fee) THEN
    UPDATE public.purchase_payable SET discount = v_discount, surcharge = v_surcharge, bank_fee = v_fee WHERE id = v_payable.id;
    INSERT INTO public.purchase_payable_adjustment (
      economic_group_id, branch_id, payable_id, previous_discount, previous_surcharge, previous_bank_fee,
      discount, surcharge, bank_fee, reason, user_id)
    VALUES (v_payable.economic_group_id, v_payable.branch_id, v_payable.id, v_payable.discount, v_payable.surcharge, v_payable.bank_fee,
            v_discount, v_surcharge, v_fee, v_reason, app.current_user_id());
  END IF;
  RETURN pg_catalog.jsonb_build_object(
    'due_date', v_due, 'number', v_number, 'amount', v_amount, 'discount', v_discount, 'surcharge', v_surcharge, 'bank_fee', v_fee,
    'amount_due', v_amount - v_discount + v_surcharge + v_fee);
END;
$$;

-- Baixa de vários títulos pelo saldo de cada um (paidOn, method, note). Ou todos, ou nenhum: com
-- algum recusado, nada é baixado e a lista diz qual e por quê.
CREATE FUNCTION app.pay_payables(p_ids uuid[], p_data jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  d jsonb := COALESCE(p_data, '{}'::jsonb);
  v_ids uuid[] := ARRAY(SELECT DISTINCT x FROM pg_catalog.unnest(COALESCE(p_ids, '{}'::uuid[])) AS x WHERE x IS NOT NULL);
  v_id uuid;
  v_balance numeric;
  v_failed jsonb := '[]'::jsonb;
  v_paid integer := 0;
  v_total numeric := 0;
BEGIN
  IF app.current_user_id() IS NULL THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.' USING ERRCODE = 'FA002', DETAIL = 'Baixa em lote sem usuário.';
  END IF;
  IF pg_catalog.cardinality(v_ids) = 0 OR pg_catalog.cardinality(v_ids) > 200 THEN
    RAISE EXCEPTION 'Os dados da baixa são inválidos.' USING ERRCODE = 'FA659', DETAIL = 'Baixa em lote: de 1 a 200 títulos.';
  END IF;
  BEGIN
    FOREACH v_id IN ARRAY v_ids LOOP
      BEGIN
        SELECT p.amount_due - p.paid_principal INTO v_balance FROM public.purchase_payable p
         WHERE p.id = v_id AND p.economic_group_id = app.current_user_group() AND p.deleted_at IS NULL;
        PERFORM app.pay_payable(v_id, d - 'interest' - 'discount' || pg_catalog.jsonb_build_object('principal', COALESCE(v_balance, 0)));
        v_paid := v_paid + 1;
        v_total := v_total + v_balance;
      EXCEPTION WHEN OTHERS THEN
        v_failed := v_failed || pg_catalog.jsonb_build_object('id', v_id, 'code', CASE WHEN SQLSTATE ~ '^FA[0-9]{3}$' THEN SQLSTATE ELSE 'FA000' END);
      END;
    END LOOP;
    IF pg_catalog.jsonb_array_length(v_failed) > 0 THEN
      -- Desfaz as baixas que entraram; as variáveis ficam.
      RAISE EXCEPTION 'Os dados da baixa são inválidos.' USING ERRCODE = 'FA659', DETAIL = 'Lote desfeito: há título recusado.';
    END IF;
  EXCEPTION WHEN SQLSTATE 'FA659' THEN
    v_paid := 0;
    v_total := 0;
  END;
  RETURN pg_catalog.jsonb_build_object('paid', v_paid, 'total', v_total, 'failed', v_failed);
END;
$$;

REVOKE ALL ON FUNCTION app.edit_payable(uuid, jsonb), app.pay_payables(uuid[], jsonb), app.guard_payable_edit() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.edit_payable(uuid, jsonb), app.pay_payables(uuid[], jsonb) TO farmaerp_app;

-- Lista: filtros novos (suppliers, expenseTypes, origin), somas para os cards, listas para os
-- filtros, quem pode editar e o histórico das edições. Até 2.000 títulos.
CREATE OR REPLACE FUNCTION app.payables(p_filters jsonb) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  f jsonb := COALESCE(p_filters, '{}'::jsonb);
  v_today date := (pg_catalog.now() AT TIME ZONE 'America/Sao_Paulo')::date;
  v_week date := pg_catalog.date_trunc('week', (pg_catalog.now() AT TIME ZONE 'America/Sao_Paulo'))::date;
  f_branch uuid;
  f_suppliers uuid[];
  f_types uuid[];
  f_from date;
  f_to date;
  f_status text := COALESCE(NULLIF(f ->> 'status', ''), 'open');
  f_origin text := COALESCE(NULLIF(f ->> 'origin', ''), 'all');
  v_result jsonb;
BEGIN
  BEGIN
    f_branch := NULLIF(f ->> 'branch', '')::uuid;
    f_from := NULLIF(f ->> 'from', '')::date;
    f_to := NULLIF(f ->> 'to', '')::date;
    IF pg_catalog.jsonb_typeof(f -> 'suppliers') = 'array' AND pg_catalog.jsonb_array_length(f -> 'suppliers') > 0 THEN
      f_suppliers := ARRAY(SELECT value::uuid FROM pg_catalog.jsonb_array_elements_text(f -> 'suppliers') AS value);
    ELSIF NULLIF(f ->> 'supplier', '') IS NOT NULL THEN
      f_suppliers := ARRAY[(f ->> 'supplier')::uuid];
    END IF;
    IF pg_catalog.jsonb_typeof(f -> 'expenseTypes') = 'array' AND pg_catalog.jsonb_array_length(f -> 'expenseTypes') > 0 THEN
      f_types := ARRAY(SELECT value::uuid FROM pg_catalog.jsonb_array_elements_text(f -> 'expenseTypes') AS value);
    END IF;
  EXCEPTION WHEN OTHERS THEN
    RAISE EXCEPTION 'Alguns dados informados são inválidos.' USING ERRCODE = 'FA005', DETAIL = 'Filtro das contas a pagar.';
  END;
  IF f_status NOT IN ('open', 'overdue', 'paid', 'all') OR f_origin NOT IN ('all', 'invoice', 'expense')
     OR pg_catalog.cardinality(f_suppliers) > 200 OR pg_catalog.cardinality(f_types) > 200 THEN
    RAISE EXCEPTION 'Alguns dados informados são inválidos.' USING ERRCODE = 'FA005', DETAIL = 'Situação ou origem das contas a pagar.';
  END IF;

  WITH visible AS (
    -- Tudo o que a pessoa vê, antes dos filtros.
    SELECT p0.*, e.type_id AS expense_type_id
      FROM public.purchase_payable p0
      LEFT JOIN public.expense e ON e.id = p0.expense_id
     WHERE p0.economic_group_id = (SELECT app.current_user_group()) AND p0.deleted_at IS NULL
       AND p0.branch_id = ANY ((SELECT app.allowed_branch_ids())::uuid[])
       AND (p0.branch_id = ANY ((SELECT app.permitted_branch_ids('purchases.view'))::uuid[]) OR p0.branch_id = ANY ((SELECT app.permitted_branch_ids('payables.pay'))::uuid[])
            OR p0.branch_id = ANY ((SELECT app.permitted_branch_ids('payables.edit'))::uuid[])
            OR (p0.expense_id IS NOT NULL AND p0.branch_id = ANY ((SELECT app.expense_view_branches())::uuid[])))
  ), scoped AS (
    -- Filtros que não são de data nem de situação: valem para a lista e para os cards.
    SELECT * FROM visible v
     WHERE (f_branch IS NULL OR v.branch_id = f_branch)
       AND (f_suppliers IS NULL OR v.supplier_id = ANY (f_suppliers))
       AND (f_types IS NULL OR v.expense_type_id = ANY (f_types))
       AND CASE f_origin WHEN 'invoice' THEN v.invoice_id IS NOT NULL WHEN 'expense' THEN v.expense_id IS NOT NULL ELSE true END
  ), page AS (
    SELECT * FROM scoped s
     WHERE (f_from IS NULL OR s.due_date >= f_from) AND (f_to IS NULL OR s.due_date <= f_to)
       AND CASE f_status WHEN 'open' THEN s.status <> 'paid'
                         WHEN 'overdue' THEN s.status <> 'paid' AND s.due_date < v_today
                         WHEN 'paid' THEN s.status = 'paid'
                         ELSE true END
     ORDER BY s.due_date, s.id LIMIT 2000
  )
  SELECT pg_catalog.jsonb_build_object(
    'today', v_today,
    'totals', (
      SELECT pg_catalog.jsonb_build_object(
               'open', pg_catalog.jsonb_build_object('count', pg_catalog.count(*), 'amount', COALESCE(pg_catalog.sum(s.amount_due - s.paid_principal), 0)),
               'overdue', pg_catalog.jsonb_build_object('count', pg_catalog.count(*) FILTER (WHERE s.due_date < v_today),
                 'amount', COALESCE(pg_catalog.sum(s.amount_due - s.paid_principal) FILTER (WHERE s.due_date < v_today), 0)),
               'today', pg_catalog.jsonb_build_object('count', pg_catalog.count(*) FILTER (WHERE s.due_date = v_today),
                 'amount', COALESCE(pg_catalog.sum(s.amount_due - s.paid_principal) FILTER (WHERE s.due_date = v_today), 0)),
               'week', pg_catalog.jsonb_build_object('count', pg_catalog.count(*) FILTER (WHERE s.due_date BETWEEN v_week AND v_week + 6),
                 'amount', COALESCE(pg_catalog.sum(s.amount_due - s.paid_principal) FILTER (WHERE s.due_date BETWEEN v_week AND v_week + 6), 0)))
        FROM scoped s WHERE s.status <> 'paid'),
    'suppliers', COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('id', x.id, 'name', x.name) ORDER BY x.name, x.id)
        FROM (SELECT DISTINCT s.id, COALESCE(NULLIF(s.trade_name, ''), s.legal_name) AS name
                FROM visible v JOIN public.supplier s ON s.id = v.supplier_id) x), '[]'::jsonb),
    'expense_types', COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('id', x.id, 'name', x.name) ORDER BY x.name, x.id)
        FROM (SELECT DISTINCT et.id, et.name FROM visible v JOIN public.expense_type et ON et.id = v.expense_type_id) x), '[]'::jsonb),
    'rows', COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
               'id', p.id, 'branch_id', p.branch_id, 'branch_name', b.name, 'invoice_id', p.invoice_id,
               'invoice_number', i.number, 'invoice_series', i.series,
               'expense_id', p.expense_id, 'expense_type_id', p.expense_type_id, 'expense_type', et.name, 'expense_description', e.description,
               'expense_competence', e.competence, 'expense_amount_pending', COALESCE(e.amount_pending, false), 'supplier_id', p.supplier_id,
               'supplier_name', COALESCE(NULLIF(s.trade_name, ''), s.legal_name, i.emitter_name), 'line', p.line, 'number', p.number,
               'due_date', p.due_date, 'amount', p.amount, 'paid', p.paid_principal, 'balance', p.amount_due - p.paid_principal,
               'discount', p.discount, 'surcharge', p.surcharge, 'bank_fee', p.bank_fee, 'amount_due', p.amount_due,
               -- Ajuste de desconto, acréscimo e taxa: só sem baixa, por quem baixa ou por quem lança a origem.
               'can_adjust', p.paid_principal = 0 AND (
                 p.branch_id = ANY ((SELECT app.permitted_branch_ids('payables.pay'))::uuid[])
                 OR (p.invoice_id IS NOT NULL AND p.branch_id = ANY ((SELECT app.permitted_branch_ids('purchases.post'))::uuid[]))
                 OR (p.expense_id IS NOT NULL AND p.branch_id = ANY ((SELECT app.permitted_branch_ids('expenses.manage'))::uuid[]))),
               -- Edição na linha (vencimento e número sempre; valores só sem baixa).
               'can_edit', p.branch_id = ANY ((SELECT app.permitted_branch_ids('payables.edit'))::uuid[]),
               'adjustments', COALESCE((
                 SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                          'id', j.id, 'created_at', j.created_at, 'user_name', ju.name, 'reason', j.reason,
                          'previous_discount', j.previous_discount, 'previous_surcharge', j.previous_surcharge, 'previous_bank_fee', j.previous_bank_fee,
                          'discount', j.discount, 'surcharge', j.surcharge, 'bank_fee', j.bank_fee)
                          ORDER BY j.created_at, j.id)
                   FROM public.purchase_payable_adjustment j
                   JOIN public.user_account ju ON ju.id = j.user_id
                  WHERE j.payable_id = p.id AND j.deleted_at IS NULL), '[]'::jsonb),
               'edits', COALESCE((
                 SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                          'id', j.id, 'created_at', j.created_at, 'user_name', ju.name, 'reason', j.reason,
                          'previous_due_date', j.previous_due_date, 'due_date', j.due_date, 'previous_number', j.previous_number, 'number', j.number,
                          'previous_amount', j.previous_amount, 'amount', j.amount)
                          ORDER BY j.created_at, j.id)
                   FROM public.purchase_payable_edit j
                   JOIN public.user_account ju ON ju.id = j.user_id
                  WHERE j.payable_id = p.id AND j.deleted_at IS NULL), '[]'::jsonb),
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
        FROM page p
        JOIN public.branch b ON b.id = p.branch_id
        LEFT JOIN public.purchase_invoice i ON i.id = p.invoice_id
        LEFT JOIN public.expense e ON e.id = p.expense_id
        LEFT JOIN public.expense_type et ON et.id = e.type_id
        LEFT JOIN public.supplier s ON s.id = p.supplier_id), '[]'::jsonb))
    INTO v_result;
  RETURN v_result;
END;
$$;
