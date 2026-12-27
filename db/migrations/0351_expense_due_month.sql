-- Up Migration

-- Despesas pelo vencimento (pedido de 27/12/2026): o custo conta no mês em que cada parcela vence, que é
-- quando o caixa paga, e não mais no mês de competência. A despesa parcelada aparece em cada mês com
-- a parte dele, também nas que já existiam: nada é gravado, a conta sai dos títulos.
-- A competência continua na despesa: é a chave das programadas e o mês dos créditos tributários. Ela
-- passa a ser opcional no lançamento (sem ela, o mês do primeiro vencimento).

-- As despesas de um mês saem do vencimento dos títulos; a cancelada tem os títulos excluídos.
CREATE INDEX purchase_payable_expense_due_idx ON purchase_payable (economic_group_id, due_date) WHERE expense_id IS NOT NULL;
CREATE INDEX purchase_payable_expense_id_idx ON purchase_payable (expense_id) WHERE expense_id IS NOT NULL;

-- Custo por parcela, filial e mês do vencimento, sem as canceladas. O rateio usa os mesmos
-- percentuais da despesa em cada parcela; a última filial fica com a sobra do arredondamento.
DROP VIEW v_expense_cost;
CREATE VIEW v_expense_cost WITH (security_invoker = true) AS
  SELECT p.id AS payable_id, e.economic_group_id, e.id AS expense_id, pg_catalog.date_trunc('month', p.due_date)::date AS month, p.due_date,
         e.type_id, e.supplier_id, e.branch_id AS payer_branch_id, a.branch_id, a.percent, a.amount
    FROM expense e
    JOIN purchase_payable p ON p.expense_id = e.id AND p.deleted_at IS NULL
   CROSS JOIN LATERAL (
     SELECT x.branch_id, x.percent,
            CASE WHEN x.ord = pg_catalog.max(x.ord) OVER ()
                 THEN p.amount - COALESCE(pg_catalog.sum(x.rounded) OVER (ORDER BY x.ord ROWS BETWEEN UNBOUNDED PRECEDING AND 1 PRECEDING), 0)
                 ELSE x.rounded END AS amount
       FROM (SELECT t.branch_id, t.percent, pg_catalog.row_number() OVER (ORDER BY t.created_at, t.id) AS ord,
                    pg_catalog.round(p.amount * t.percent / 100, 2) AS rounded
               FROM expense_allocation t WHERE t.expense_id = e.id AND t.deleted_at IS NULL) x) a
   WHERE e.deleted_at IS NULL AND e.status = 'active';
GRANT SELECT ON v_expense_cost TO farmaerp_app;

-- Mês (aaaa-mm) do primeiro vencimento da despesa: onde ela aparece na tela (uso interno).
CREATE FUNCTION app.expense_due_month(p_expense_id uuid) RETURNS text
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT pg_catalog.to_char(COALESCE(pg_catalog.min(p.due_date) FILTER (WHERE p.deleted_at IS NULL), pg_catalog.min(p.due_date)), 'YYYY-MM')
    FROM public.purchase_payable p WHERE p.expense_id = p_expense_id
$$;

-- Lista e resumos (0265): o mês é o do vencimento das parcelas.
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
                WHEN k.paid = k.due THEN 'paid'
                WHEN k.paid > 0 THEN 'partial'
                ELSE 'open' END AS situation,
           -- Só o que vence no mês pedido: a despesa parcelada aparece em cada mês com a parte dele.
           m.amount AS month_amount, m.due AS month_due, m.paid AS month_paid, m.first_due AS month_first_due,
           CASE WHEN e.status = 'cancelled' THEN 'cancelled'
                WHEN m.paid = m.due THEN 'paid'
                WHEN m.paid > 0 THEN 'partial'
                ELSE 'open' END AS month_situation,
           COALESCE(k.paid, 0) AS paid, COALESCE(k.due, e.amount) AS amount_due, k.next_due, COALESCE(k.overdue, false) AS overdue
      FROM public.expense e
      JOIN public.expense_type t ON t.id = e.type_id
      JOIN public.supplier s ON s.id = e.supplier_id
      JOIN public.branch b ON b.id = e.branch_id
      LEFT JOIN public.user_account u ON u.id = e.created_by
      LEFT JOIN public.user_account cu ON cu.id = e.cancelled_by
      LEFT JOIN LATERAL (
        SELECT pg_catalog.sum(p.paid_principal) AS paid, pg_catalog.sum(p.amount_due) AS due,
               pg_catalog.min(p.due_date) FILTER (WHERE p.status <> 'paid') AS next_due,
               pg_catalog.bool_or(p.status <> 'paid' AND p.due_date < v_today) AS overdue
          FROM public.purchase_payable p WHERE p.expense_id = e.id AND p.deleted_at IS NULL) k ON true
     CROSS JOIN LATERAL (
        SELECT pg_catalog.sum(p.amount) AS amount, pg_catalog.sum(p.amount_due) AS due, pg_catalog.sum(p.paid_principal) AS paid,
               pg_catalog.min(p.due_date) AS first_due
          FROM public.purchase_payable p
         WHERE p.expense_id = e.id AND p.due_date >= f_month AND p.due_date < (f_month + interval '1 month')::date
           -- A cancelada mostra os títulos que saíram no cancelamento (os trocados antes dele não).
           AND (p.deleted_at IS NULL
                OR (e.status = 'cancelled' AND p.deleted_at = (SELECT pg_catalog.max(z.deleted_at) FROM public.purchase_payable z WHERE z.expense_id = e.id)))) m
     WHERE e.economic_group_id = v_group AND e.deleted_at IS NULL AND m.amount IS NOT NULL
       -- Primeiro as despesas com título no mês, pelo índice do vencimento.
       AND e.id IN (SELECT p.expense_id FROM public.purchase_payable p
                     WHERE p.economic_group_id = v_group AND p.expense_id IS NOT NULL
                       AND p.due_date >= f_month AND p.due_date < (f_month + interval '1 month')::date)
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
                         WHEN 'open' THEN x.month_situation IN ('open', 'partial')
                         WHEN 'paid' THEN x.month_situation = 'paid'
                         WHEN 'cancelled' THEN x.situation = 'cancelled'
                         ELSE true END
  ), cost AS (
    SELECT x.type_id, x.type_name, a.branch_id, a.amount
      FROM shown x
      JOIN public.v_expense_cost a ON a.expense_id = x.id AND a.month = f_month
     WHERE x.situation <> 'cancelled' AND a.branch_id = ANY (v_view) AND (f_branch IS NULL OR a.branch_id = f_branch)
  )
  SELECT
    COALESCE((SELECT pg_catalog.jsonb_agg(r.j ORDER BY r.first_due NULLS LAST, r.created_at, r.id) FROM (
      SELECT x.id, x.created_at,
             x.month_first_due AS first_due,
             pg_catalog.jsonb_build_object(
               'id', x.id, 'branch_id', x.branch_id, 'branch_name', x.branch_name, 'type_id', x.type_id, 'type_name', x.type_name,
               'supplier_id', x.supplier_id, 'supplier_name', x.supplier_name, 'description', x.description,
               'document_number', x.document_number, 'competence', x.competence, 'amount', x.amount, 'paid', x.paid,
               'month_amount', x.month_amount, 'month_amount_due', x.month_due, 'month_paid', x.month_paid, 'month_due_date', x.month_first_due,
               'month_balance', CASE WHEN x.situation = 'cancelled' THEN 0 ELSE x.month_due - x.month_paid END, 'month_status', x.month_situation,
               'amount_due', x.amount_due, 'balance', CASE WHEN x.situation = 'cancelled' THEN 0 ELSE x.amount_due - x.paid END,
               'status', x.situation, 'amount_pending', x.amount_pending AND x.situation <> 'cancelled', 'scheduled', x.schedule_id IS NOT NULL,
               'can_adjust', x.situation = 'open' AND (x.schedule_id IS NOT NULL OR x.amount_pending), 'next_due', x.next_due, 'overdue', x.overdue AND x.situation <> 'cancelled',
               'cancel_reason', x.cancel_reason, 'cancelled_at', x.cancelled_at, 'cancelled_by_name', x.cancelled_by_name,
               'created_at', x.created_at, 'created_by_name', x.created_by_name,
               'can_manage', app.has_permission('expenses.manage', x.branch_id),
               'titles', COALESCE((
                 SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                          'id', p.id, 'line', p.line, 'number', p.number, 'due_date', p.due_date, 'amount', p.amount,
                          'discount', p.discount, 'surcharge', p.surcharge, 'bank_fee', p.bank_fee, 'amount_due', p.amount_due,
                          'paid', p.paid_principal, 'status', p.status, 'paid_at', p.paid_at,
                          'overdue', p.status <> 'paid' AND p.due_date < v_today AND p.deleted_at IS NULL) ORDER BY p.line, p.id)
                   FROM public.purchase_payable p
                  WHERE p.expense_id = x.id AND (p.deleted_at IS NULL OR x.situation = 'cancelled')), '[]'::jsonb),
               'mails', COALESCE((
                 SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                          'id', m.id, 'received_at', m.received_at, 'read_source', m.read_source, 'amount', m.amount, 'due_date', m.due_date,
                          'document_number', m.document_number, 'outcome', m.outcome, 'previous_amount', m.previous_amount,
                          'previous_due_date', m.previous_due_date, 'resolved', m.resolved_at IS NOT NULL,
                          'files', app.expense_mail_files(m.id)) ORDER BY m.received_at DESC, m.id DESC)
                   FROM public.expense_mail m WHERE m.expense_id = x.id AND m.deleted_at IS NULL), '[]'::jsonb),
               'taxes', COALESCE((
                 SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                          'kind', tx.kind, 'base', tx.base, 'rate', tx.rate, 'amount', tx.amount, 'creditable', tx.creditable,
                          'source', tx.source) ORDER BY tx.kind)
                   FROM public.expense_tax tx WHERE tx.expense_id = x.id AND tx.deleted_at IS NULL), '[]'::jsonb),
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

-- Lançamento (0265): competência opcional e vencimentos de até 20 anos.
CREATE OR REPLACE FUNCTION app.create_expense(p_data jsonb) RETURNS uuid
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
    -- Sem competência, vale o mês do primeiro vencimento.
    IF NULLIF(d ->> 'competence', '') IS NOT NULL THEN
      IF (d ->> 'competence') !~ '^\d{4}-(0[1-9]|1[0-2])$' THEN
        RAISE EXCEPTION 'competência';
      END IF;
      v_competence := ((d ->> 'competence') || '-01')::date;
    END IF;
  EXCEPTION WHEN OTHERS THEN
    RAISE EXCEPTION 'Os dados da despesa são inválidos.' USING ERRCODE = 'FA265', DETAIL = 'Filial, tipo, fornecedor, valor ou competência.';
  END;
  IF v_branch IS NULL OR v_group IS NULL OR app.branch_group(v_branch) IS DISTINCT FROM v_group
     OR NOT app.has_permission('expenses.manage', v_branch) THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.'
      USING ERRCODE = 'FA002', DETAIL = pg_catalog.format('expenses.manage na filial %s.', v_branch);
  END IF;
  IF v_amount IS NULL OR v_amount <= 0 OR v_amount <> pg_catalog.round(v_amount, 2) OR v_amount > 9999999999.99
     OR v_competence < DATE '2000-01-01' OR v_competence > v_today + 7300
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
          OR (t ->> 'dueDate')::date NOT BETWEEN DATE '2000-01-01' AND v_today + 7300
          OR pg_catalog.length(pg_catalog.btrim(t ->> 'number')) > 60)
    THEN
      RAISE EXCEPTION 'parcelas';
    END IF;
    v_competence := COALESCE(v_competence, (SELECT pg_catalog.date_trunc('month', pg_catalog.min((t ->> 'dueDate')::date))::date
                                              FROM pg_catalog.jsonb_array_elements(v_installments) t));
    SELECT pg_catalog.sum((t ->> 'amount')::numeric) INTO v_total FROM pg_catalog.jsonb_array_elements(v_installments) t;
  EXCEPTION WHEN OTHERS THEN
    RAISE EXCEPTION 'Os dados da despesa são inválidos.' USING ERRCODE = 'FA265', DETAIL = 'Valor, vencimento ou número de uma parcela.';
  END;
  -- Desconto, acréscimo e taxa de boleto de cada parcela (opcionais): o valor a pagar fica positivo.
  IF EXISTS (
    SELECT 1 FROM pg_catalog.jsonb_array_elements(v_installments) t
     WHERE app.payable_adjustment(t -> 'discount') IS NULL OR app.payable_adjustment(t -> 'surcharge') IS NULL
        OR app.payable_adjustment(t -> 'bankFee') IS NULL
        OR (t ->> 'amount')::numeric - app.payable_adjustment(t -> 'discount') + app.payable_adjustment(t -> 'surcharge')
           + app.payable_adjustment(t -> 'bankFee') <= 0)
  THEN
    RAISE EXCEPTION 'Os valores de desconto, acréscimo ou taxa de boleto do título são inválidos.' USING ERRCODE = 'FA343', DETAIL = 'Parcela da despesa.';
  END IF;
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

  INSERT INTO public.purchase_payable (economic_group_id, branch_id, expense_id, supplier_id, line, number, due_date, amount, discount, surcharge, bank_fee)
  SELECT v_group, v_branch, v_id, v_supplier, t.ordinality,
         COALESCE(NULLIF(pg_catalog.btrim(t.value ->> 'number'), ''), v_document), (t.value ->> 'dueDate')::date, (t.value ->> 'amount')::numeric,
         app.payable_adjustment(t.value -> 'discount'), app.payable_adjustment(t.value -> 'surcharge'), app.payable_adjustment(t.value -> 'bankFee')
    FROM pg_catalog.jsonb_array_elements(v_installments) WITH ORDINALITY AS t(value, ordinality);

  INSERT INTO public.expense_event (economic_group_id, branch_id, expense_id, kind, user_id)
  VALUES (v_group, v_branch, v_id, 'created', app.current_user_id());

  -- Nasce paga: cada parcela recebe a baixa inteira (a regra e a permissão são as da baixa).
  IF pg_catalog.jsonb_typeof(v_paid) = 'object' THEN
    FOR v_title IN SELECT p.id, p.amount_due FROM public.purchase_payable p WHERE p.expense_id = v_id AND p.deleted_at IS NULL ORDER BY p.line LOOP
      PERFORM app.pay_payable(v_title.id, pg_catalog.jsonb_build_object(
        'paidOn', v_paid ->> 'paidOn', 'principal', v_title.amount_due, 'method', v_paid ->> 'method', 'note', v_paid ->> 'note'));
    END LOOP;
  END IF;
  RETURN v_id;
END;
$$;

-- Faturas por e-mail (0230): o mês mostrado e o do link são os do vencimento.
CREATE OR REPLACE FUNCTION app.expense_mails(p_filters jsonb) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  f jsonb := COALESCE(p_filters, '{}'::jsonb);
  v_group uuid := app.current_user_group();
  v_today date := (pg_catalog.now() AT TIME ZONE 'America/Sao_Paulo')::date;
  v_view uuid[] := app.permitted_branch_ids('expenses.view');
  v_manage uuid[] := app.permitted_branch_ids('expenses.manage');
  f_status text := COALESCE(NULLIF(f ->> 'status', ''), 'pending');
  f_branch uuid;
BEGIN
  IF v_group IS NULL OR pg_catalog.cardinality(v_view) = 0 THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.' USING ERRCODE = 'FA002', DETAIL = 'Faturas por e-mail: sem expenses.view.';
  END IF;
  BEGIN
    f_branch := NULLIF(f ->> 'branch', '')::uuid;
  EXCEPTION WHEN OTHERS THEN
    RAISE EXCEPTION 'Alguns dados informados são inválidos.' USING ERRCODE = 'FA005', DETAIL = 'Filtro das faturas por e-mail.';
  END;
  IF f_status NOT IN ('pending', 'all') THEN
    RAISE EXCEPTION 'Alguns dados informados são inválidos.' USING ERRCODE = 'FA005', DETAIL = 'Situação das faturas por e-mail.';
  END IF;
  RETURN pg_catalog.jsonb_build_object(
    'pending', (SELECT pg_catalog.count(*) FROM public.expense_mail m
                 WHERE m.economic_group_id = v_group AND m.deleted_at IS NULL AND m.branch_id = ANY (v_view) AND m.resolved_at IS NULL),
    'rows', COALESCE((
      SELECT pg_catalog.jsonb_agg(r.j ORDER BY r.received_at DESC, r.id DESC) FROM (
        SELECT m.id, m.received_at, pg_catalog.jsonb_build_object(
                 'id', m.id, 'branch_id', m.branch_id, 'branch_name', b.name, 'received_at', m.received_at, 'sender_email', m.sender_email,
                 'read_source', m.read_source, 'amount', m.amount, 'due_date', m.due_date, 'document_number', m.document_number,
                 'outcome', m.outcome, 'previous_amount', m.previous_amount, 'previous_due_date', m.previous_due_date,
                 'resolved', m.resolved_at IS NOT NULL, 'resolved_at', m.resolved_at, 'resolved_by_name', u.name,
                 'can_manage', m.branch_id = ANY (v_manage),
                 'expense', CASE WHEN e.id IS NOT NULL THEN pg_catalog.jsonb_build_object(
                   'id', e.id, 'month', app.expense_due_month(e.id), 'amount', e.amount, 'type_name', t.name,
                   'supplier_name', COALESCE(NULLIF(s.trade_name, ''), s.legal_name)) END,
                 'files', app.expense_mail_files(m.id)) AS j
          FROM public.expense_mail m
          JOIN public.branch b ON b.id = m.branch_id
          LEFT JOIN public.user_account u ON u.id = m.resolved_by
          LEFT JOIN public.expense e ON e.id = m.expense_id
          LEFT JOIN public.expense_type t ON t.id = e.type_id
          LEFT JOIN public.supplier s ON s.id = e.supplier_id
         WHERE m.economic_group_id = v_group AND m.deleted_at IS NULL AND m.branch_id = ANY (v_view)
           AND (f_branch IS NULL OR m.branch_id = f_branch)
           AND (f_status = 'all' OR m.resolved_at IS NULL)
         ORDER BY m.received_at DESC, m.id DESC LIMIT 200) r), '[]'::jsonb),
    'expenses', COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
               'id', e.id, 'branch_id', e.branch_id, 'month', app.expense_due_month(e.id), 'amount', e.amount,
               'type_name', t.name, 'supplier_name', COALESCE(NULLIF(s.trade_name, ''), s.legal_name), 'description', e.description)
               ORDER BY e.competence DESC, pg_catalog.lower(t.name), e.id)
        FROM public.expense e
        JOIN public.expense_type t ON t.id = e.type_id
        JOIN public.supplier s ON s.id = e.supplier_id
       WHERE e.economic_group_id = v_group AND e.deleted_at IS NULL AND e.status = 'active' AND e.branch_id = ANY (v_manage)
         AND e.competence >= (pg_catalog.date_trunc('month', v_today) - interval '3 months')::date), '[]'::jsonb));
END;
$$;

-- Créditos tributários (0228): seguem a competência; o link leva ao mês do vencimento.
CREATE OR REPLACE FUNCTION app.expense_tax_credits(p_filters jsonb) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  f jsonb := COALESCE(p_filters, '{}'::jsonb);
  v_group uuid := app.current_user_group();
  v_today date := (pg_catalog.now() AT TIME ZONE 'America/Sao_Paulo')::date;
  v_view uuid[] := app.expense_view_branches();
  f_from date;
  f_to date;
  f_branch uuid;
BEGIN
  IF v_group IS NULL OR pg_catalog.cardinality(v_view) = 0 THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.' USING ERRCODE = 'FA002', DETAIL = 'Créditos tributários: sem expenses.view.';
  END IF;
  BEGIN
    IF (COALESCE(f ->> 'from', '') <> '' AND (f ->> 'from') !~ '^\d{4}-(0[1-9]|1[0-2])$')
       OR (COALESCE(f ->> 'to', '') <> '' AND (f ->> 'to') !~ '^\d{4}-(0[1-9]|1[0-2])$') THEN
      RAISE EXCEPTION 'mês';
    END IF;
    f_to := COALESCE((NULLIF(f ->> 'to', '') || '-01')::date, pg_catalog.date_trunc('month', v_today)::date);
    f_from := COALESCE((NULLIF(f ->> 'from', '') || '-01')::date, pg_catalog.date_trunc('year', f_to)::date);
    f_branch := NULLIF(f ->> 'branch', '')::uuid;
  EXCEPTION WHEN OTHERS THEN
    RAISE EXCEPTION 'Alguns dados informados são inválidos.' USING ERRCODE = 'FA005', DETAIL = 'Filtro dos créditos tributários.';
  END;
  IF f_from > f_to OR f_to > f_from + 1830 THEN
    RAISE EXCEPTION 'Alguns dados informados são inválidos.' USING ERRCODE = 'FA005', DETAIL = 'Período dos créditos tributários.';
  END IF;
  RETURN (
    WITH base AS (
      SELECT c.*, t.name AS type_name, COALESCE(NULLIF(s.trade_name, ''), s.legal_name) AS supplier_name, b.name AS branch_name,
             e.description, e.document_number, e.amount AS expense_amount
        FROM public.v_expense_tax_credit c
        JOIN public.expense e ON e.id = c.expense_id
        JOIN public.expense_type t ON t.id = c.type_id
        JOIN public.supplier s ON s.id = c.supplier_id
        JOIN public.branch b ON b.id = c.branch_id
       WHERE c.economic_group_id = v_group AND c.branch_id = ANY (v_view)
         AND c.competence BETWEEN f_from AND f_to
         AND (f_branch IS NULL OR c.branch_id = f_branch)
    )
    SELECT pg_catalog.jsonb_build_object(
      'from', pg_catalog.to_char(f_from, 'YYYY-MM'), 'to', pg_catalog.to_char(f_to, 'YYYY-MM'),
      'totals', COALESCE((
        SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('kind', g.kind, 'credit', g.credit, 'other', g.other) ORDER BY g.kind)
          FROM (SELECT x.kind, COALESCE(pg_catalog.sum(x.amount) FILTER (WHERE x.creditable), 0) AS credit,
                       COALESCE(pg_catalog.sum(x.amount) FILTER (WHERE NOT x.creditable), 0) AS other
                  FROM base x GROUP BY x.kind) g), '[]'::jsonb),
      'months', COALESCE((
        SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                 'month', pg_catalog.to_char(g.competence, 'YYYY-MM'), 'branch_id', g.branch_id, 'branch_name', g.branch_name,
                 'kind', g.kind, 'credit', g.credit, 'other', g.other) ORDER BY g.competence DESC, g.branch_name, g.kind)
          FROM (SELECT x.competence, x.branch_id, x.branch_name, x.kind,
                       COALESCE(pg_catalog.sum(x.amount) FILTER (WHERE x.creditable), 0) AS credit,
                       COALESCE(pg_catalog.sum(x.amount) FILTER (WHERE NOT x.creditable), 0) AS other
                  FROM base x GROUP BY x.competence, x.branch_id, x.branch_name, x.kind) g), '[]'::jsonb),
      'rows', COALESCE((
        SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                 'id', r.id, 'expense_id', r.expense_id, 'month', pg_catalog.to_char(r.competence, 'YYYY-MM'), 'due_month', app.expense_due_month(r.expense_id), 'branch_name', r.branch_name,
                 'type_name', r.type_name, 'supplier_name', r.supplier_name, 'description', r.description,
                 'document_number', r.document_number, 'expense_amount', r.expense_amount, 'kind', r.kind, 'base', r.base,
                 'rate', r.rate, 'amount', r.amount, 'creditable', r.creditable, 'source', r.source)
                 ORDER BY r.competence DESC, r.supplier_name, r.expense_id, r.kind)
          FROM (SELECT * FROM base x ORDER BY x.competence DESC, x.expense_id, x.kind LIMIT 1000) r), '[]'::jsonb))
  );
END;
$$;

REVOKE ALL ON ALL FUNCTIONS IN SCHEMA app FROM PUBLIC;
