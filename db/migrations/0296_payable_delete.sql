-- Up Migration

-- Contas a pagar: excluir boleto (pedido de 20/12/2026).
--   * exclusão lógica de títulos em aberto e sem baixa, por quem tem a permissão nova payables.delete
--     na filial, com o motivo. O título excluído sai da lista e das somas, mas continua ligado à
--     nota de entrada (invoice_id não muda), com quem excluiu e por quê.
--   * título de despesa não sai por aqui: as parcelas precisam somar o valor da despesa, então o
--     caminho é cancelar a despesa.
--   * vários de uma vez: ou todos, ou nenhum.

INSERT INTO permission (code, module, name) VALUES
  ('payables.delete', 'Financeiro', 'Excluir títulos a pagar em aberto');

ALTER TABLE purchase_payable
  ADD COLUMN removal_reason text CONSTRAINT purchase_payable_removal_reason_check CHECK (length(btrim(removal_reason)) BETWEEN 5 AND 300),
  ADD COLUMN removed_by uuid REFERENCES user_account (id),
  ADD CONSTRAINT purchase_payable_removal_check CHECK ((removal_reason IS NULL) = (removed_by IS NULL) AND (removed_by IS NULL OR deleted_at IS NOT NULL));
CREATE INDEX purchase_payable_removed_by_idx ON purchase_payable (removed_by) WHERE removed_by IS NOT NULL;
CREATE OR REPLACE VIEW v_purchase_payable WITH (security_invoker = true) AS SELECT * FROM purchase_payable WHERE deleted_at IS NULL;

-- Exclui os títulos (p_ids) com o motivo. Ou todos, ou nenhum: com algum recusado, nada é excluído
-- e a lista diz qual e por quê.
CREATE FUNCTION app.delete_payables(p_ids uuid[], p_reason text) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_ids uuid[] := ARRAY(SELECT DISTINCT x FROM pg_catalog.unnest(COALESCE(p_ids, '{}'::uuid[])) AS x WHERE x IS NOT NULL);
  v_reason text := pg_catalog.upper(pg_catalog.btrim(COALESCE(p_reason, '')));
  v_id uuid;
  v_payable public.purchase_payable;
  v_failed jsonb := '[]'::jsonb;
  v_deleted integer := 0;
  v_total numeric := 0;
BEGIN
  IF app.current_user_id() IS NULL THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.' USING ERRCODE = 'FA002', DETAIL = 'Exclusão de títulos sem usuário.';
  END IF;
  IF pg_catalog.cardinality(v_ids) = 0 OR pg_catalog.cardinality(v_ids) > 200 THEN
    RAISE EXCEPTION 'Os dados do título são inválidos.' USING ERRCODE = 'FA361', DETAIL = 'Exclusão: de 1 a 200 títulos.';
  END IF;
  IF pg_catalog.length(v_reason) NOT BETWEEN 5 AND 300 THEN
    RAISE EXCEPTION 'Informe o motivo da exclusão do título.' USING ERRCODE = 'FA382', DETAIL = 'Motivo da exclusão: de 5 a 300 letras.';
  END IF;
  BEGIN
    FOREACH v_id IN ARRAY v_ids LOOP
      BEGIN
        SELECT * INTO v_payable FROM public.purchase_payable p
         WHERE p.id = v_id AND p.economic_group_id = app.current_user_group() AND p.deleted_at IS NULL
         FOR UPDATE;
        IF NOT FOUND THEN
          RAISE EXCEPTION 'O recurso solicitado não foi encontrado.' USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('purchase_payable %s.', v_id);
        END IF;
        IF NOT app.has_permission('payables.delete', v_payable.branch_id) THEN
          RAISE EXCEPTION 'Você não tem permissão para esta operação.'
            USING ERRCODE = 'FA002', DETAIL = pg_catalog.format('payables.delete na filial %s.', v_payable.branch_id);
        END IF;
        IF v_payable.paid_principal > 0 OR v_payable.status <> 'open' THEN
          RAISE EXCEPTION 'Este título já tem baixa e não pode ser excluído.' USING ERRCODE = 'FA380', DETAIL = pg_catalog.format('purchase_payable %s.', v_id);
        END IF;
        IF v_payable.expense_id IS NOT NULL THEN
          RAISE EXCEPTION 'Título de despesa não é excluído pelo contas a pagar.' USING ERRCODE = 'FA381', DETAIL = pg_catalog.format('purchase_payable %s.', v_id);
        END IF;
        UPDATE public.purchase_payable
           SET deleted_at = pg_catalog.now(), removal_reason = v_reason, removed_by = app.current_user_id()
         WHERE id = v_id;
        v_deleted := v_deleted + 1;
        v_total := v_total + v_payable.amount_due;
      EXCEPTION WHEN OTHERS THEN
        v_failed := v_failed || pg_catalog.jsonb_build_object('id', v_id, 'code', CASE WHEN SQLSTATE ~ '^FA[0-9]{3}$' THEN SQLSTATE ELSE 'FA000' END);
      END;
    END LOOP;
    IF pg_catalog.jsonb_array_length(v_failed) > 0 THEN
      -- Desfaz as exclusões que entraram; as variáveis ficam.
      RAISE EXCEPTION 'Os dados do título são inválidos.' USING ERRCODE = 'FA361', DETAIL = 'Lote desfeito: há título recusado.';
    END IF;
  EXCEPTION WHEN SQLSTATE 'FA361' THEN
    v_deleted := 0;
    v_total := 0;
  END;
  RETURN pg_catalog.jsonb_build_object('deleted', v_deleted, 'total', v_total, 'failed', v_failed);
END;
$$;

-- Lista: quem pode excluir cada título (can_delete).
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
            OR p0.branch_id = ANY ((SELECT app.permitted_branch_ids('payables.delete'))::uuid[])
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
               -- Exclusão: só em aberto, sem baixa e de nota de compra (o de despesa sai cancelando a despesa).
               'can_delete', p.paid_principal = 0 AND p.status = 'open' AND p.expense_id IS NULL
                 AND p.branch_id = ANY ((SELECT app.permitted_branch_ids('payables.delete'))::uuid[]),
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

REVOKE ALL ON ALL FUNCTIONS IN SCHEMA app FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.delete_payables(uuid[], text) TO farmaerp_app;
