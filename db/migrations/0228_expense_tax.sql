-- Up Migration

-- Despesas: impostos de cada despesa, para os créditos tributários.
--   * Cada despesa pode ter PIS, COFINS, ICMS, IBS e CBS (base, alíquota, valor e se gera crédito) e
--     as retenções ISS, IRRF, INSS e CSRF (só informadas: não geram crédito nem mudam o título).
--   * Quem lança despesas informa ou corrige os impostos a qualquer momento, mesmo com a despesa
--     paga; despesa cancelada não muda. A troca guarda os anteriores (nada é apagado).
--   * Créditos tributários: total por mês de competência, filial e imposto, das despesas não
--     canceladas. O crédito é da filial que paga (a dona do documento), sem rateio.

CREATE TABLE expense_tax (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  branch_id uuid NOT NULL REFERENCES branch (id),
  expense_id uuid NOT NULL REFERENCES expense (id),
  kind text NOT NULL CONSTRAINT expense_tax_kind_check CHECK (kind IN ('pis', 'cofins', 'icms', 'ibs', 'cbs', 'iss', 'irrf', 'inss', 'csrf')),
  base numeric(15, 2) CONSTRAINT expense_tax_base_check CHECK (base >= 0),
  rate numeric(7, 4) CONSTRAINT expense_tax_rate_check CHECK (rate >= 0 AND rate <= 100),
  amount numeric(15, 2) NOT NULL CONSTRAINT expense_tax_amount_check CHECK (amount >= 0),
  creditable boolean NOT NULL DEFAULT false,
  -- De onde veio: digitado (manual) ou lido do XML da nota (xml).
  source text NOT NULL DEFAULT 'manual' CONSTRAINT expense_tax_source_check CHECK (source IN ('manual', 'xml')),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid,
  -- Retenção não gera crédito.
  CONSTRAINT expense_tax_creditable_check CHECK (NOT creditable OR kind IN ('pis', 'cofins', 'icms', 'ibs', 'cbs'))
);
CREATE UNIQUE INDEX expense_tax_kind_key ON expense_tax (expense_id, kind) WHERE deleted_at IS NULL;
CREATE INDEX expense_tax_branch_id_idx ON expense_tax (branch_id);
CREATE INDEX expense_tax_economic_group_id_idx ON expense_tax (economic_group_id);
CALL app.apply_table_standard('public.expense_tax');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON expense_tax
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns(
    'economic_group_id', 'branch_id', 'expense_id', 'kind', 'base', 'rate', 'amount', 'creditable', 'source');
CREATE POLICY expense_tax_select ON expense_tax FOR SELECT TO farmaerp_app
  USING (economic_group_id = (SELECT app.current_user_group())
         AND branch_id = ANY ((SELECT app.permitted_branch_ids('expenses.view'))::uuid[]));
CREATE VIEW v_expense_tax WITH (security_invoker = true) AS SELECT * FROM expense_tax WHERE deleted_at IS NULL;

-- Crédito de cada despesa não cancelada, por imposto (a base da tela de créditos tributários).
CREATE VIEW v_expense_tax_credit WITH (security_invoker = true) AS
  SELECT x.id, e.economic_group_id, e.branch_id, e.id AS expense_id, e.competence, e.type_id, e.supplier_id,
         x.kind, x.base, x.rate, x.amount, x.creditable, x.source
    FROM expense e
    JOIN expense_tax x ON x.expense_id = e.id AND x.deleted_at IS NULL
   WHERE e.deleted_at IS NULL AND e.status = 'active';

ALTER TABLE expense_event DROP CONSTRAINT expense_event_kind_check;
ALTER TABLE expense_event ADD CONSTRAINT expense_event_kind_check CHECK (kind IN ('created', 'cancelled', 'generated', 'adjusted', 'taxes'));

-- Grava os impostos de uma despesa já conferida (uso interno): troca o conjunto inteiro.
-- p_taxes: [{kind, base, rate, amount, creditable}]; lista vazia tira todos.
CREATE FUNCTION app.replace_expense_taxes(p_expense public.expense, p_taxes jsonb, p_source text) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF p_taxes IS NULL OR pg_catalog.jsonb_typeof(p_taxes) <> 'array' OR pg_catalog.jsonb_array_length(p_taxes) > 9 THEN
    RAISE EXCEPTION 'Os impostos da despesa são inválidos.' USING ERRCODE = 'FA274', DETAIL = 'Lista dos impostos.';
  END IF;
  BEGIN
    IF EXISTS (
      SELECT 1 FROM pg_catalog.jsonb_array_elements(p_taxes) t
       WHERE pg_catalog.jsonb_typeof(t) <> 'object'
          OR COALESCE(t ->> 'kind', '') NOT IN ('pis', 'cofins', 'icms', 'ibs', 'cbs', 'iss', 'irrf', 'inss', 'csrf')
          OR (t ->> 'amount') IS NULL OR (t ->> 'amount')::numeric < 0 OR (t ->> 'amount')::numeric <> pg_catalog.round((t ->> 'amount')::numeric, 2)
          OR (t ->> 'amount')::numeric > p_expense.amount
          OR (t ->> 'base')::numeric < 0 OR (t ->> 'base')::numeric <> pg_catalog.round((t ->> 'base')::numeric, 2)
          OR (t ->> 'base')::numeric > 9999999999.99
          OR (t ->> 'rate')::numeric < 0 OR (t ->> 'rate')::numeric > 100
          OR (t ->> 'rate')::numeric <> pg_catalog.round((t ->> 'rate')::numeric, 4)
          OR (t ? 'creditable' AND pg_catalog.jsonb_typeof(t -> 'creditable') NOT IN ('boolean', 'null'))
          OR (COALESCE((t ->> 'creditable')::boolean, false) AND (t ->> 'kind') NOT IN ('pis', 'cofins', 'icms', 'ibs', 'cbs')))
       OR (SELECT pg_catalog.count(DISTINCT t ->> 'kind') FROM pg_catalog.jsonb_array_elements(p_taxes) t) <> pg_catalog.jsonb_array_length(p_taxes)
    THEN
      RAISE EXCEPTION 'impostos';
    END IF;
  EXCEPTION WHEN OTHERS THEN
    RAISE EXCEPTION 'Os impostos da despesa são inválidos.' USING ERRCODE = 'FA274', DETAIL = 'Imposto, base, alíquota ou valor.';
  END;
  UPDATE public.expense_tax x SET deleted_at = pg_catalog.now() WHERE x.expense_id = p_expense.id AND x.deleted_at IS NULL;
  INSERT INTO public.expense_tax (economic_group_id, branch_id, expense_id, kind, base, rate, amount, creditable, source)
  SELECT p_expense.economic_group_id, p_expense.branch_id, p_expense.id, t ->> 'kind', (t ->> 'base')::numeric, (t ->> 'rate')::numeric,
         (t ->> 'amount')::numeric, COALESCE((t ->> 'creditable')::boolean, false), p_source
    FROM pg_catalog.jsonb_array_elements(p_taxes) t;
  INSERT INTO public.expense_event (economic_group_id, branch_id, expense_id, kind, user_id)
  VALUES (p_expense.economic_group_id, p_expense.branch_id, p_expense.id, 'taxes', app.current_user_id());
END;
$$;

-- Informa ou corrige os impostos da despesa (expenses.manage na filial que paga).
CREATE FUNCTION app.set_expense_taxes(p_expense_id uuid, p_taxes jsonb) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_expense public.expense;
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
  PERFORM app.replace_expense_taxes(v_expense, p_taxes, 'manual');
END;
$$;

-- Créditos tributários das despesas. p_filters: from e to (aaaa-mm; sem eles, o ano corrente até o
-- mês atual) e branch. Quem vê: expenses.view ou expenses.manage na filial que paga.
-- Devolve os totais por mês e imposto (crédito e retenção à parte) e as despesas de origem.
CREATE FUNCTION app.expense_tax_credits(p_filters jsonb) RETURNS jsonb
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
                 'id', r.id, 'expense_id', r.expense_id, 'month', pg_catalog.to_char(r.competence, 'YYYY-MM'), 'branch_name', r.branch_name,
                 'type_name', r.type_name, 'supplier_name', r.supplier_name, 'description', r.description,
                 'document_number', r.document_number, 'expense_amount', r.expense_amount, 'kind', r.kind, 'base', r.base,
                 'rate', r.rate, 'amount', r.amount, 'creditable', r.creditable, 'source', r.source)
                 ORDER BY r.competence DESC, r.supplier_name, r.expense_id, r.kind)
          FROM (SELECT * FROM base x ORDER BY x.competence DESC, x.expense_id, x.kind LIMIT 1000) r), '[]'::jsonb))
  );
END;
$$;

-- A lista das despesas mostra os impostos de cada uma.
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

GRANT SELECT ON expense_tax, v_expense_tax, v_expense_tax_credit TO farmaerp_app;
REVOKE ALL ON ALL FUNCTIONS IN SCHEMA app FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.set_expense_taxes(uuid, jsonb), app.expense_tax_credits(jsonb) TO farmaerp_app;
