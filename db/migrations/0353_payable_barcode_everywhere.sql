-- Up Migration

-- Código de barras do boleto em todos os títulos a pagar (segunda entrega do pedido de 27/12/2026): na
-- lista do Contas a pagar, nos títulos da nota de entrada, nas despesas e nas faturas por e-mail. Sempre
-- opcional. O boleto que já está em outro título ativo é recusado pelo índice único (FA444).

-- O código entra no histórico das edições do título.
ALTER TABLE purchase_payable_edit
  ADD COLUMN previous_barcode text CONSTRAINT purchase_payable_edit_previous_barcode_check CHECK (previous_barcode ~ '^[0-9]{44}$'),
  ADD COLUMN barcode text CONSTRAINT purchase_payable_edit_barcode_check CHECK (barcode ~ '^[0-9]{44}$');
DROP TRIGGER block_immutable_columns ON purchase_payable_edit;
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON purchase_payable_edit
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns(
    'economic_group_id', 'branch_id', 'payable_id', 'previous_due_date', 'due_date', 'previous_number', 'number',
    'previous_amount', 'amount', 'previous_barcode', 'barcode', 'reason', 'user_id', 'deleted_at');
CREATE OR REPLACE VIEW v_purchase_payable_edit WITH (security_invoker = true) AS
  SELECT * FROM purchase_payable_edit WHERE deleted_at IS NULL;

-- O código lido no boleto da fatura que chegou por e-mail.
ALTER TABLE expense_mail ADD COLUMN barcode text CONSTRAINT expense_mail_barcode_check CHECK (barcode ~ '^[0-9]{44}$');
DROP TRIGGER block_immutable_columns ON expense_mail;
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON expense_mail
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns(
    'economic_group_id', 'branch_id', 'mail_account_id', 'uid_validity', 'uid', 'received_at', 'sender_email', 'read_source', 'amount',
    'due_date', 'document_number', 'taxes', 'barcode', 'deleted_at');
CREATE OR REPLACE VIEW v_expense_mail WITH (security_invoker = true) AS SELECT * FROM expense_mail WHERE deleted_at IS NULL;

-- Edição na linha (0284), agora com o código de barras (barcode; nulo ou vazio tira).
CREATE OR REPLACE FUNCTION app.edit_payable(p_payable_id uuid, p_data jsonb) RETURNS jsonb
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
  v_barcode text;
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
     OR (d ? 'barcode' AND pg_catalog.jsonb_typeof(d -> 'barcode') NOT IN ('string', 'null'))
     OR (d ? 'dueDate' AND pg_catalog.jsonb_typeof(d -> 'dueDate') <> 'string') THEN
    RAISE EXCEPTION 'Os dados do título são inválidos.' USING ERRCODE = 'FA361', DETAIL = 'Formato dos dados da edição.';
  END IF;
  v_due := v_payable.due_date;
  v_number := v_payable.number;
  v_amount := v_payable.amount;
  v_discount := v_payable.discount;
  v_surcharge := v_payable.surcharge;
  v_fee := v_payable.bank_fee;
  v_barcode := v_payable.barcode;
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
  IF d ? 'barcode' THEN
    v_barcode := app.payment_barcode(d ->> 'barcode');
    IF v_barcode IS NULL AND NULLIF(pg_catalog.btrim(d ->> 'barcode'), '') IS NOT NULL THEN
      RAISE EXCEPTION 'O código de barras do boleto não confere.' USING ERRCODE = 'FA443', DETAIL = pg_catalog.format('purchase_payable %s.', v_payable.id);
    END IF;
  END IF;
  -- Com baixa, só vencimento, número e código de barras.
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

  IF (v_due, v_number, v_amount, v_barcode) IS DISTINCT FROM (v_payable.due_date, v_payable.number, v_payable.amount, v_payable.barcode) THEN
    PERFORM pg_catalog.set_config('app.payable_edit', 'on', true);
    UPDATE public.purchase_payable SET due_date = v_due, number = v_number, amount = v_amount, barcode = v_barcode WHERE id = v_payable.id;
    PERFORM pg_catalog.set_config('app.payable_edit', '', true);
    INSERT INTO public.purchase_payable_edit (
      economic_group_id, branch_id, payable_id, previous_due_date, due_date, previous_number, number, previous_amount, amount, reason, user_id,
      previous_barcode, barcode)
    VALUES (v_payable.economic_group_id, v_payable.branch_id, v_payable.id, v_payable.due_date, v_due, v_payable.number, v_number,
            v_payable.amount, v_amount, v_reason, app.current_user_id(), v_payable.barcode, v_barcode);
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
    'due_date', v_due, 'number', v_number, 'barcode', app.payment_barcode_line(v_barcode), 'amount', v_amount, 'discount', v_discount, 'surcharge', v_surcharge, 'bank_fee', v_fee,
    'amount_due', v_amount - v_discount + v_surcharge + v_fee);
END;
$$;

-- Contas a pagar (0333), com a linha digitável e o que o código traz, para avisar quando difere do título.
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
  f_terms text := COALESCE(NULLIF(f ->> 'terms', ''), 'all');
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
     OR f_terms NOT IN ('all', 'off')
     OR pg_catalog.cardinality(f_suppliers) > 200 OR pg_catalog.cardinality(f_types) > 200 THEN
    RAISE EXCEPTION 'Alguns dados informados são inválidos.' USING ERRCODE = 'FA005', DETAIL = 'Situação ou origem das contas a pagar.';
  END IF;

  WITH visible AS (
    -- Tudo o que a pessoa vê, antes dos filtros.
    SELECT p0.*, e.type_id AS expense_type_id, k.agreed_terms,
           -- O que ficou fora do combinado com o fornecedor, pelo que foi guardado no lançamento: vence
           -- antes (due), taxa maior (fee) ou outro número de parcelas (count). O boleto mesclado traz o
           -- dos títulos dele.
           CASE WHEN p0.is_merge THEN ARRAY(
                  SELECT DISTINCT x.issue
                    FROM public.purchase_payable c
                    LEFT JOIN public.purchase_payable_confirmation ck ON ck.id = c.confirmation_id
                   CROSS JOIN LATERAL (VALUES
                 (CASE WHEN c.agreed_due_date > c.due_date THEN 'due' END),
                 (CASE WHEN c.bank_fee > c.agreed_bank_fee THEN 'fee' END),
                 (CASE WHEN (ck.agreed_terms ->> 'titles')::integer <> pg_catalog.jsonb_array_length(ck.agreed_terms -> 'days') THEN 'count' END)) AS x(issue)
                   WHERE c.merged_into_id = p0.id AND x.issue IS NOT NULL ORDER BY 1)
                ELSE pg_catalog.array_remove(ARRAY[
                 (CASE WHEN p0.agreed_due_date > p0.due_date THEN 'due' END),
                 (CASE WHEN p0.bank_fee > p0.agreed_bank_fee THEN 'fee' END),
                 (CASE WHEN (k.agreed_terms ->> 'titles')::integer <> pg_catalog.jsonb_array_length(k.agreed_terms -> 'days') THEN 'count' END)], NULL) END AS terms_issues
      FROM public.purchase_payable p0
      LEFT JOIN public.expense e ON e.id = p0.expense_id
      LEFT JOIN public.purchase_payable_confirmation k ON k.id = p0.confirmation_id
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
       AND (f_terms = 'all' OR pg_catalog.cardinality(v.terms_issues) > 0)
       AND CASE f_origin WHEN 'invoice' THEN v.expense_id IS NULL WHEN 'expense' THEN v.expense_id IS NOT NULL ELSE true END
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
               'supplier_name', COALESCE(NULLIF(s.trade_name, ''), s.legal_name, i.emitter_name),
               'is_merge', p.is_merge, 'is_import', p.is_import, 'line', p.line, 'number', p.number,
               'barcode', app.payment_barcode_line(p.barcode), 'barcode_data', app.payment_barcode_data(p.barcode),
               'due_date', p.due_date, 'amount', p.amount, 'paid', p.paid_principal, 'balance', p.amount_due - p.paid_principal,
               'discount', p.discount, 'surcharge', p.surcharge, 'bank_fee', p.bank_fee, 'amount_due', p.amount_due,
               'terms_issues', pg_catalog.to_jsonb(p.terms_issues), 'agreed_due_date', p.agreed_due_date, 'agreed_bank_fee', p.agreed_bank_fee,
               'agreed_titles', pg_catalog.jsonb_array_length(p.agreed_terms -> 'days'), 'confirmed_titles', (p.agreed_terms ->> 'titles')::integer,
               -- Ajuste de desconto, acréscimo e taxa: só sem baixa, por quem baixa ou por quem lança a origem.
               'can_adjust', p.paid_principal = 0 AND (
                 p.branch_id = ANY ((SELECT app.permitted_branch_ids('payables.pay'))::uuid[])
                 OR (p.invoice_id IS NOT NULL AND p.branch_id = ANY ((SELECT app.permitted_branch_ids('purchases.post'))::uuid[]))
                 OR (p.expense_id IS NOT NULL AND p.branch_id = ANY ((SELECT app.permitted_branch_ids('expenses.manage'))::uuid[]))),
               -- Edição na linha (vencimento e número sempre; valores só sem baixa).
               'can_edit', p.branch_id = ANY ((SELECT app.permitted_branch_ids('payables.edit'))::uuid[]),
               -- Exclusão: só em aberto, sem baixa e de nota de compra (o de despesa sai cancelando a despesa).
               'can_delete', p.paid_principal = 0 AND p.status = 'open' AND p.expense_id IS NULL AND NOT p.is_merge
                 AND p.branch_id = ANY ((SELECT app.permitted_branch_ids('payables.delete'))::uuid[]),
               -- Mesclar (título de nota), dividir (menos o boleto mesclado) e desfazer a mescla: em aberto, sem baixa, com payables.edit.
               'can_merge', p.paid_principal = 0 AND p.status = 'open' AND p.expense_id IS NULL
                 AND p.branch_id = ANY ((SELECT app.permitted_branch_ids('payables.edit'))::uuid[]),
               'can_split', p.paid_principal = 0 AND p.status = 'open' AND NOT p.is_merge
                 AND p.branch_id = ANY ((SELECT app.permitted_branch_ids('payables.edit'))::uuid[]),
               'can_unmerge', p.is_merge AND p.paid_principal = 0 AND p.status = 'open'
                 AND p.branch_id = ANY ((SELECT app.permitted_branch_ids('payables.edit'))::uuid[]),
               'split_from', (SELECT pg_catalog.jsonb_build_object('line', o.line, 'number', o.number, 'amount', o.amount)
                                FROM public.purchase_payable o WHERE o.id = p.split_from_id),
               'merged_from', COALESCE((
                 SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                          'id', c.id, 'line', c.line, 'number', c.number, 'due_date', c.due_date, 'amount', c.amount,
                          'invoice_id', c.invoice_id, 'invoice_number', ci.number, 'invoice_series', ci.series)
                          ORDER BY c.due_date, c.id)
                   FROM public.purchase_payable c
                   LEFT JOIN public.purchase_invoice ci ON ci.id = c.invoice_id
                  WHERE c.merged_into_id = p.id), '[]'::jsonb),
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
                          'previous_amount', j.previous_amount, 'amount', j.amount,
                          'previous_barcode', app.payment_barcode_line(j.previous_barcode), 'barcode', app.payment_barcode_line(j.barcode))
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

-- Títulos da nota (0333), com o código de cada um.
CREATE OR REPLACE FUNCTION app.purchase_payable(p_invoice_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $$
DECLARE
  v_invoice public.purchase_invoice;
  v_confirmation public.purchase_payable_confirmation;
  v_suggestion record;
BEGIN
  SELECT * INTO v_invoice FROM public.purchase_invoice i
   WHERE i.id = p_invoice_id AND i.deleted_at IS NULL AND i.economic_group_id = app.current_user_group();
  IF v_invoice.id IS NULL OR NOT (app.has_permission('purchases.view', v_invoice.branch_id)
                                  OR app.has_permission('purchases.manage', v_invoice.branch_id)) THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.' USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('purchase_invoice %s.', p_invoice_id);
  END IF;
  SELECT * INTO v_confirmation FROM public.purchase_payable_confirmation c WHERE c.invoice_id = v_invoice.id AND c.deleted_at IS NULL;
  SELECT * INTO v_suggestion FROM app.purchase_payable_suggestion(v_invoice);
  RETURN pg_catalog.jsonb_build_object(
    -- invoice_total é o que a nota gera de financeiro (a base dos títulos); note_total é o total da nota.
    'invoice_total', app.purchase_payable_base(v_invoice),
    'note_total', v_invoice.invoice_total,
    'excluded_total', v_invoice.invoice_total - app.purchase_payable_base(v_invoice),
    'no_finance', app.purchase_payable_base(v_invoice) = 0 AND pg_catalog.jsonb_array_length(v_suggestion.titles) = 0,
    'source', COALESCE(v_confirmation.source, v_suggestion.source),
    -- O XML ainda não foi lido (as duplicatas podem chegar daqui a pouco).
    'content_pending', v_invoice.content_read_at IS NULL AND v_invoice.content_error IS NULL,
    'suggestion', v_suggestion.titles,
    -- O combinado com o fornecedor, para conferir enquanto se digita (nota ainda sem confirmação).
    'agreement', CASE WHEN v_confirmation.id IS NULL AND NOT EXISTS (SELECT 1 FROM app.recovered_payables(v_invoice.id)) THEN (
      SELECT pg_catalog.jsonb_build_object(
               'options', f.payment_options, 'bank_fee', f.bank_fee, 'branch_exception', f.branch_id IS NOT NULL,
               'issued_on', (v_invoice.issued_at AT TIME ZONE 'America/Sao_Paulo')::date)
        FROM app.supplier_finance_for(v_invoice.supplier_id, v_invoice.branch_id) f
       WHERE f.bank_fee IS NOT NULL OR pg_catalog.jsonb_array_length(f.payment_options) > 0) END,
    'recovered', COALESCE((SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                   'line', r.line, 'number', r.number, 'due_date', r.due_date, 'amount', r.amount, 'amount_due', r.amount_due,
                   'paid', r.paid_principal, 'status', r.status) ORDER BY r.line)
                  FROM app.recovered_payables(v_invoice.id) r), '[]'::jsonb),
    'recovered_total', (SELECT COALESCE(pg_catalog.sum(r.amount), 0) FROM app.recovered_payables(v_invoice.id) r),
    -- Valor de cada item na nota: a base do rateio que a tela mostra antes de confirmar.
    'items', COALESCE((SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
               'item_number', it.item_number, 'description', it.description, 'value', app.purchase_item_value(it)) ORDER BY it.item_number)
              FROM public.purchase_invoice_item it WHERE it.invoice_id = v_invoice.id AND it.deleted_at IS NULL
               AND (SELECT f.generates_finance FROM app.purchase_item_flags(it) f)), '[]'::jsonb),
    'can_confirm', app.has_permission('purchases.post', v_invoice.branch_id)
                   AND v_invoice.status = 'review'
                   AND EXISTS (SELECT 1 FROM public.purchase_checkin k
                                WHERE k.invoice_id = v_invoice.id AND k.status IN ('done', 'accepted') AND k.deleted_at IS NULL),
    'confirmed', CASE WHEN v_confirmation.id IS NULL THEN NULL ELSE pg_catalog.jsonb_build_object(
      'confirmed_at', v_confirmation.confirmed_at, 'confirmed_by', (SELECT u.name FROM public.user_account u WHERE u.id = v_confirmation.confirmed_by),
      'edited', v_confirmation.edited, 'payable_total', v_confirmation.payable_total, 'invoice_total', v_confirmation.invoice_total,
      'difference', v_confirmation.payable_total - v_confirmation.invoice_total,
      'agreed_terms', v_confirmation.agreed_terms,
      'titles', COALESCE((SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                   'line', p.line, 'number', p.number, 'due_date', p.due_date, 'amount', p.amount, 'status', COALESCE(m.status, p.status),
                   'discount', p.discount, 'surcharge', p.surcharge, 'bank_fee', p.bank_fee, 'amount_due', p.amount_due,
                   'agreed_due_date', p.agreed_due_date, 'agreed_bank_fee', p.agreed_bank_fee,
                   'barcode', app.payment_barcode_line(p.barcode),
                   'recovered', p.recovered_from_invoice_id IS NOT NULL,
                   -- Título mesclado com outros: continua da nota, e a situação é a do boleto mesclado.
                   'merged_into', CASE WHEN m.id IS NULL THEN NULL ELSE pg_catalog.jsonb_build_object(
                     'number', m.number, 'due_date', m.due_date, 'amount_due', m.amount_due, 'status', m.status) END) ORDER BY p.line)
                  FROM public.purchase_payable p
                  LEFT JOIN public.purchase_payable m ON m.id = p.merged_into_id AND m.deleted_at IS NULL
                 WHERE p.confirmation_id = v_confirmation.id AND (p.deleted_at IS NULL OR m.id IS NOT NULL)), '[]'::jsonb),
      'apportionment', COALESCE((SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                   'item_number', it.item_number, 'description', it.description, 'value', app.purchase_item_value(it),
                   'adjustment', it.cost_adjustment) ORDER BY it.item_number)
                  FROM public.purchase_invoice_item it WHERE it.invoice_id = v_invoice.id AND it.deleted_at IS NULL), '[]'::jsonb))
    END);
END;
$$;

-- Confirmação dos títulos da nota (0333): cada um pode vir com o código de barras (barcode). Informar só
-- o código não conta como título ajustado à mão.
CREATE OR REPLACE FUNCTION app.confirm_purchase_payable(p_invoice_id uuid, p_titles jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $$
DECLARE
  v_invoice public.purchase_invoice := app.lock_purchase_invoice(p_invoice_id);
  v_suggestion record;
  v_titles jsonb;
  v_total numeric;
  v_confirmation_id uuid;
  v_apportionment jsonb;
  v_base numeric;
  v_recovered_total numeric;
  v_recovered_count integer;
  v_first_line integer;
  v_finance public.supplier_finance;
  v_issued date := (v_invoice.issued_at AT TIME ZONE 'America/Sao_Paulo')::date;
  v_option jsonb;
  v_agreed jsonb;
  v_edited boolean;
BEGIN
  PERFORM app.require_purchase_permission('purchases.post', v_invoice.branch_id);
  IF v_invoice.status <> 'review' THEN
    RAISE EXCEPTION 'Esta nota não pode ser lançada.'
      USING ERRCODE = 'FA938', DETAIL = pg_catalog.format('purchase_invoice %s em %s.', v_invoice.id, v_invoice.status);
  END IF;
  -- O que a nota gera de financeiro: o total menos os itens de operação sem financeiro.
  v_base := app.purchase_payable_base(v_invoice);
  SELECT COALESCE(pg_catalog.sum(r.amount), 0), pg_catalog.count(*), COALESCE(pg_catalog.max(r.line), 0)
    INTO v_recovered_total, v_recovered_count, v_first_line
    FROM app.recovered_payables(v_invoice.id) r;
  SELECT * INTO v_suggestion FROM app.purchase_payable_suggestion(v_invoice);
  v_titles := COALESCE(p_titles, v_suggestion.titles);
  -- Títulos: lista de até 120 (com os recuperados), cada um com vencimento (data) e valor positivo de
  -- até 2 casas. Só a nota que não gera financeiro, ou já coberta pelos recuperados, vai sem título.
  IF pg_catalog.jsonb_typeof(v_titles) <> 'array' OR v_first_line + pg_catalog.jsonb_array_length(v_titles) > 120
     OR (pg_catalog.jsonb_array_length(v_titles) = 0 AND v_base > 0 AND v_recovered_count = 0) THEN
    RAISE EXCEPTION 'Os títulos a pagar são inválidos.' USING ERRCODE = 'FA633', DETAIL = 'Lista dos títulos.';
  END IF;
  BEGIN
    SELECT COALESCE(pg_catalog.sum((t ->> 'amount')::numeric), 0) INTO v_total FROM pg_catalog.jsonb_array_elements(v_titles) t;
    IF EXISTS (
      SELECT 1 FROM pg_catalog.jsonb_array_elements(v_titles) t
       WHERE pg_catalog.jsonb_typeof(t) <> 'object' OR pg_catalog.jsonb_typeof(t -> 'amount') <> 'number'
          OR (t ->> 'amount')::numeric <= 0 OR (t ->> 'amount')::numeric <> pg_catalog.round((t ->> 'amount')::numeric, 2)
          OR (t ->> 'due_date') IS NULL OR (t ->> 'due_date') !~ '^\d{4}-\d{2}-\d{2}$' OR (t ->> 'due_date')::date IS NULL
          OR (t ->> 'number' IS NOT NULL AND pg_catalog.length(pg_catalog.btrim(t ->> 'number')) NOT BETWEEN 1 AND 60))
    THEN
      RAISE EXCEPTION 'títulos';
    END IF;
  EXCEPTION WHEN OTHERS THEN
    RAISE EXCEPTION 'Os títulos a pagar são inválidos.' USING ERRCODE = 'FA633', DETAIL = 'Valor, vencimento ou número de um título.';
  END;
  v_total := v_total + v_recovered_total;
  -- Desconto, acréscimo e taxa de boleto de cada título (opcionais): o valor a pagar fica positivo.
  -- Não entram no custo dos itens: o rateio continua pelo valor dos títulos.
  IF EXISTS (
    SELECT 1 FROM pg_catalog.jsonb_array_elements(v_titles) t
     WHERE app.payable_adjustment(t -> 'discount') IS NULL OR app.payable_adjustment(t -> 'surcharge') IS NULL
        OR app.payable_adjustment(t -> 'bank_fee') IS NULL
        OR (t ->> 'amount')::numeric - app.payable_adjustment(t -> 'discount') + app.payable_adjustment(t -> 'surcharge')
           + app.payable_adjustment(t -> 'bank_fee') <= 0)
  THEN
    RAISE EXCEPTION 'Os valores de desconto, acréscimo ou taxa de boleto do título são inválidos.' USING ERRCODE = 'FA343', DETAIL = 'Título da nota.';
  END IF;

  IF EXISTS (SELECT 1 FROM pg_catalog.jsonb_array_elements(v_titles) t
              WHERE NULLIF(pg_catalog.btrim(t ->> 'barcode'), '') IS NOT NULL AND app.payment_barcode(t ->> 'barcode') IS NULL) THEN
    RAISE EXCEPTION 'O código de barras do boleto não confere.' USING ERRCODE = 'FA443', DETAIL = 'Título da nota.';
  END IF;
  v_edited := p_titles IS NOT NULL AND v_suggestion.titles IS DISTINCT FROM COALESCE((
    SELECT pg_catalog.jsonb_agg(t.value - 'barcode' ORDER BY t.ordinality)
      FROM pg_catalog.jsonb_array_elements(p_titles) WITH ORDINALITY AS t(value, ordinality)), '[]'::jsonb);

  -- O combinado de hoje fica guardado na confirmação e nos títulos: mudar o cadastro do fornecedor
  -- depois não muda a conferência dos que já foram lançados.
  IF v_recovered_count = 0 AND pg_catalog.jsonb_array_length(v_titles) > 0 THEN
    SELECT * INTO v_finance FROM app.supplier_finance_for(v_invoice.supplier_id, v_invoice.branch_id);
    IF v_finance.id IS NOT NULL AND (v_finance.bank_fee IS NOT NULL OR pg_catalog.jsonb_array_length(v_finance.payment_options) > 0) THEN
      v_option := app.supplier_term_option(v_finance.payment_options, v_issued,
        ARRAY(SELECT (t ->> 'due_date')::date FROM pg_catalog.jsonb_array_elements(v_titles) t ORDER BY 1));
      v_agreed := pg_catalog.jsonb_strip_nulls(pg_catalog.jsonb_build_object(
        'finance_id', v_finance.id, 'branch_exception', v_finance.branch_id IS NOT NULL, 'issued_on', v_issued,
        'method', v_option -> 'method', 'days', v_option -> 'days', 'discount_percent', v_option -> 'discount_percent',
        'bank_fee', v_finance.bank_fee, 'titles', pg_catalog.jsonb_array_length(v_titles)));
    END IF;
  END IF;

  -- Confirmação anterior (nota estornada): sai com os títulos dela. Os recuperados ficam.
  UPDATE public.purchase_payable p SET deleted_at = pg_catalog.now()
   WHERE p.invoice_id = v_invoice.id AND p.deleted_at IS NULL AND p.kept_access_key IS NULL;
  UPDATE public.purchase_payable_confirmation c SET deleted_at = pg_catalog.now()
   WHERE c.invoice_id = v_invoice.id AND c.deleted_at IS NULL;

  INSERT INTO public.purchase_payable_confirmation (
    economic_group_id, branch_id, invoice_id, source, edited, invoice_total, payable_total, confirmed_by, agreed_terms
  ) VALUES (
    v_invoice.economic_group_id, v_invoice.branch_id, v_invoice.id, v_suggestion.source,
    v_edited, v_base, v_total, app.current_user_id(), v_agreed
  ) RETURNING id INTO v_confirmation_id;
  -- Os recuperados entram nesta confirmação com o número de linha deles; os novos vêm depois.
  UPDATE public.purchase_payable p SET confirmation_id = v_confirmation_id, kept_access_key = NULL
   WHERE p.invoice_id = v_invoice.id AND p.deleted_at IS NULL AND p.kept_access_key IS NOT NULL;
  INSERT INTO public.purchase_payable (
    economic_group_id, branch_id, invoice_id, confirmation_id, supplier_id, line, number, due_date, amount, discount, surcharge, bank_fee,
    agreed_due_date, agreed_bank_fee, barcode)
  SELECT v_invoice.economic_group_id, v_invoice.branch_id, v_invoice.id, v_confirmation_id, v_invoice.supplier_id,
         v_first_line + t.ordinality, NULLIF(pg_catalog.btrim(t.value ->> 'number'), ''), (t.value ->> 'due_date')::date, (t.value ->> 'amount')::numeric,
         app.payable_adjustment(t.value -> 'discount'), app.payable_adjustment(t.value -> 'surcharge'), app.payable_adjustment(t.value -> 'bank_fee'),
         -- A primeira parcela a vencer com o primeiro prazo, e assim por diante; as que passam ficam sem prazo.
         v_issued + (v_option -> 'days' ->> (pg_catalog.row_number() OVER (ORDER BY (t.value ->> 'due_date')::date, t.ordinality) - 1)::integer)::integer,
         CASE WHEN v_agreed IS NOT NULL THEN v_finance.bank_fee END, app.payment_barcode(t.value ->> 'barcode')
    FROM pg_catalog.jsonb_array_elements(v_titles) WITH ORDINALITY AS t(value, ordinality);

  -- Rateio da diferença no custo de entrada de cada item.
  v_apportionment := app.purchase_payable_apportionment(v_invoice.id, v_total - v_base);
  UPDATE public.purchase_invoice_item it SET cost_adjustment = (a ->> 'adjustment')::numeric
    FROM pg_catalog.jsonb_array_elements(v_apportionment) a
   WHERE it.id = (a ->> 'item_id')::uuid AND it.cost_adjustment IS DISTINCT FROM (a ->> 'adjustment')::numeric;
  -- Item fora do rateio não carrega ajuste de uma confirmação anterior.
  UPDATE public.purchase_invoice_item it SET cost_adjustment = 0
   WHERE it.invoice_id = v_invoice.id AND it.deleted_at IS NULL AND it.cost_adjustment <> 0
     AND NOT EXISTS (SELECT 1 FROM pg_catalog.jsonb_array_elements(v_apportionment) a WHERE (a ->> 'item_id')::uuid = it.id);

  INSERT INTO public.purchase_invoice_audit (economic_group_id, branch_id, invoice_id, kind, detail, user_id)
  VALUES (v_invoice.economic_group_id, v_invoice.branch_id, v_invoice.id, 'payable_confirmed',
          pg_catalog.jsonb_build_object('source', v_suggestion.source, 'edited', v_edited,
                                        'titles', pg_catalog.jsonb_array_length(v_titles) + v_recovered_count, 'payable_total', v_total,
                                        'invoice_total', v_base, 'difference', v_total - v_base)
          || CASE WHEN v_recovered_count > 0 THEN pg_catalog.jsonb_build_object('recovered', v_recovered_count) ELSE '{}'::jsonb END,
          app.current_user_id());

  PERFORM app.post_purchase_invoice(v_invoice.id);
  RETURN pg_catalog.jsonb_build_object('payable_total', v_total, 'difference', v_total - v_base, 'status', 'posted');
END;
$$;

-- Despesas (0351), com o código de cada título.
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
                          'barcode', app.payment_barcode_line(p.barcode),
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

-- Fatura por e-mail (0230): o código do boleto vai para o título quando a fatura vale para ele.
CREATE OR REPLACE FUNCTION app.apply_expense_mail(p_mail_id uuid, p_expense_id uuid) RETURNS text
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_today date := (pg_catalog.now() AT TIME ZONE 'America/Sao_Paulo')::date;
  v_mail public.expense_mail;
  v_expense public.expense;
  v_title public.purchase_payable;
  v_titles integer;
  v_due date;
  v_outcome text;
  v_taxes jsonb;
BEGIN
  SELECT * INTO v_mail FROM public.expense_mail m WHERE m.id = p_mail_id FOR UPDATE;
  SELECT * INTO v_expense FROM public.expense e WHERE e.id = p_expense_id FOR UPDATE;
  SELECT pg_catalog.count(*) INTO v_titles FROM public.purchase_payable p WHERE p.expense_id = v_expense.id AND p.deleted_at IS NULL;
  SELECT * INTO v_title FROM public.purchase_payable p WHERE p.expense_id = v_expense.id AND p.deleted_at IS NULL ORDER BY p.line LIMIT 1 FOR UPDATE;
  -- Vencimento fora do razoável não vale: fica o da despesa.
  v_due := CASE WHEN v_mail.due_date BETWEEN v_today - 60 AND v_today + 400 THEN v_mail.due_date ELSE v_title.due_date END;

  IF v_mail.amount IS NULL THEN
    v_outcome := 'unread';
  ELSIF v_expense.status = 'active' AND v_titles = 1 AND v_title.paid_principal = 0 THEN
    v_outcome := CASE WHEN v_mail.amount = v_expense.amount AND v_due = v_title.due_date THEN 'unchanged' ELSE 'updated' END;
    PERFORM app.apply_expense_amount(v_expense, v_title, v_mail.amount, v_due);
  ELSE
    v_outcome := CASE WHEN v_mail.amount = v_expense.amount THEN 'unchanged' ELSE 'diverged' END;
  END IF;

  -- O boleto que já está em outro título não entra de novo: a fatura vale, sem o código.
  IF v_outcome IN ('updated', 'unchanged') AND v_mail.barcode IS NOT NULL AND v_expense.status = 'active'
     AND v_titles = 1 AND v_title.paid_principal = 0 THEN
    UPDATE public.purchase_payable p SET barcode = v_mail.barcode
     WHERE p.id = v_title.id AND p.barcode IS DISTINCT FROM v_mail.barcode
       AND NOT EXISTS (SELECT 1 FROM public.purchase_payable o
                        WHERE o.economic_group_id = p.economic_group_id AND o.barcode = v_mail.barcode AND o.deleted_at IS NULL AND o.id <> p.id);
  END IF;

  UPDATE public.expense_mail
     SET expense_id = v_expense.id, outcome = v_outcome,
         previous_amount = CASE WHEN v_outcome = 'updated' THEN v_expense.amount END,
         previous_due_date = CASE WHEN v_outcome = 'updated' THEN v_title.due_date END
   WHERE id = v_mail.id;
  INSERT INTO public.expense_event (economic_group_id, branch_id, expense_id, kind, user_id)
  VALUES (v_expense.economic_group_id, v_expense.branch_id, v_expense.id, 'mail', app.current_user_id());

  -- Impostos do XML: entram quando a despesa não mudou de valor por fora da fatura (atualizada ou
  -- igual) e não está cancelada. O "gera crédito" já marcado em cada imposto continua.
  IF v_outcome IN ('updated', 'unchanged') AND v_expense.status = 'active' AND pg_catalog.jsonb_array_length(v_mail.taxes) > 0 THEN
    SELECT pg_catalog.jsonb_agg(t.value || pg_catalog.jsonb_build_object('creditable', COALESCE(x.creditable, false)))
      INTO v_taxes
      FROM pg_catalog.jsonb_array_elements(v_mail.taxes) t
      LEFT JOIN public.expense_tax x ON x.expense_id = v_expense.id AND x.deleted_at IS NULL AND x.kind = t.value ->> 'kind';
    SELECT * INTO v_expense FROM public.expense e WHERE e.id = p_expense_id;
    BEGIN
      PERFORM app.replace_expense_taxes(v_expense, v_taxes, 'xml');
    EXCEPTION WHEN SQLSTATE 'FA274' THEN
      -- Imposto que não fecha com a despesa fica só na fatura recebida.
      NULL;
    END;
  END IF;
  RETURN v_outcome;
END;
$$;

-- p_invoice ganha barcode (linha digitável ou os 44 números); o que não confere fica de fora.
CREATE OR REPLACE FUNCTION app.mail_expense_invoice(
  p_account_id uuid, p_uid_validity text, p_uid bigint, p_received_at timestamptz, p_sender text, p_invoice jsonb
) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  d jsonb := COALESCE(p_invoice, '{}'::jsonb);
  v_account public.branch_mail_account;
  v_sender text := pg_catalog.lower(pg_catalog.btrim(COALESCE(p_sender, '')));
  v_received timestamptz := COALESCE(p_received_at, pg_catalog.now());
  v_source text := COALESCE(d ->> 'source', 'none');
  v_amount numeric;
  v_due date;
  v_number text := NULLIF(pg_catalog.left(pg_catalog.btrim(COALESCE(d ->> 'number', '')), 60), '');
  v_taxes jsonb := COALESCE(NULLIF(d -> 'taxes', 'null'::jsonb), '[]'::jsonb);
  v_id uuid;
  v_expense uuid;
  v_outcome text := 'unlinked';
BEGIN
  PERFORM app.require_mail_worker();
  SELECT * INTO v_account FROM public.branch_mail_account a WHERE a.id = p_account_id AND a.deleted_at IS NULL;
  IF NOT FOUND OR p_uid_validity IS NULL OR p_uid_validity !~ '^[0-9]{1,20}$' OR p_uid IS NULL OR p_uid < 0
     OR v_source NOT IN ('xml', 'boleto', 'utility', 'none') OR pg_catalog.jsonb_typeof(v_taxes) <> 'array'
     OR NOT EXISTS (SELECT 1 FROM public.expense_schedule s
                     WHERE s.branch_id = v_account.branch_id AND s.deleted_at IS NULL AND s.sender_email = v_sender) THEN
    RAISE EXCEPTION 'Os dados da fatura recebida por e-mail são inválidos.' USING ERRCODE = 'FA276', DETAIL = 'Caixa, mensagem, origem ou remetente.';
  END IF;
  SELECT m.id INTO v_id FROM public.expense_mail m
   WHERE m.mail_account_id = v_account.id AND m.uid_validity = p_uid_validity AND m.uid = p_uid AND m.deleted_at IS NULL;
  IF FOUND THEN
    RETURN pg_catalog.jsonb_build_object('id', v_id, 'duplicate', true);
  END IF;
  BEGIN
    v_amount := pg_catalog.round((d ->> 'amount')::numeric, 2);
    v_due := (d ->> 'dueDate')::date;
  EXCEPTION WHEN OTHERS THEN
    RAISE EXCEPTION 'Os dados da fatura recebida por e-mail são inválidos.' USING ERRCODE = 'FA276', DETAIL = 'Valor ou vencimento lido.';
  END;
  -- Valor que não serve é como nada lido: a fatura fica guardada para conferir.
  IF v_amount IS NULL OR v_amount <= 0 OR v_amount > 9999999999.99 OR v_source = 'none' THEN
    v_amount := NULL;
    v_due := NULL;
    v_source := 'none';
    v_taxes := '[]'::jsonb;
  END IF;

  INSERT INTO public.expense_mail (economic_group_id, branch_id, mail_account_id, uid_validity, uid, received_at, sender_email,
                                   read_source, amount, due_date, document_number, taxes, barcode)
  VALUES (v_account.economic_group_id, v_account.branch_id, v_account.id, p_uid_validity, p_uid, v_received, v_sender,
          v_source, v_amount, v_due, v_number, v_taxes, CASE WHEN v_amount IS NOT NULL THEN app.payment_barcode(d ->> 'barcode') END)
  RETURNING id INTO v_id;
  v_expense := app.expense_mail_target(v_account.branch_id, v_sender, v_due, (v_received AT TIME ZONE 'America/Sao_Paulo')::date);
  IF v_expense IS NOT NULL THEN
    v_outcome := app.apply_expense_mail(v_id, v_expense);
  END IF;
  -- O que mudou sozinho ou conferiu não pede conferência de ninguém.
  UPDATE public.expense_mail SET resolved_at = pg_catalog.now() WHERE id = v_id AND v_outcome IN ('updated', 'unchanged');
  RETURN pg_catalog.jsonb_build_object('id', v_id, 'duplicate', false, 'outcome', v_outcome, 'expense_id', v_expense);
END;
$$;

REVOKE ALL ON ALL FUNCTIONS IN SCHEMA app FROM PUBLIC;
