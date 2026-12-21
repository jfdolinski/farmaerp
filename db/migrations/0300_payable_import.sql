-- Up Migration

-- Importação de contas a pagar em aberto de outro sistema, por arquivo. O CNPJ do fornecedor é a
-- chave: acha o fornecedor do grupo (ou cadastra com o nome do arquivo) e, com o número do
-- documento e o vencimento, identifica o boleto; importar de novo não duplica, nem o que foi
-- excluído, mesclado ou dividido depois. O título importado não tem nota de entrada nem despesa
-- (is_import): recebe baixa, ajuste, mescla, divisão e exclusão como os títulos de nota.
-- Permissão por filial: payables.import (nenhum perfil recebe por padrão).

INSERT INTO permission (code, module, name) VALUES
  ('payables.import', 'Financeiro', 'Importar contas a pagar de outro sistema');

ALTER TABLE purchase_payable
  ADD COLUMN is_import boolean NOT NULL DEFAULT false,
  ADD COLUMN import_key text CONSTRAINT purchase_payable_import_key_check CHECK (pg_catalog.length(import_key) BETWEEN 20 AND 100);
-- A chave fica só no título que veio do arquivo (as partes de uma divisão não levam) e vale para
-- sempre: o índice não olha a exclusão lógica.
CREATE UNIQUE INDEX purchase_payable_import_key ON purchase_payable (economic_group_id, import_key);
ALTER TABLE purchase_payable
  ADD CONSTRAINT purchase_payable_import_check CHECK (import_key IS NULL OR is_import),
  DROP CONSTRAINT purchase_payable_origin_check,
  ADD CONSTRAINT purchase_payable_origin_check CHECK (
    (NOT is_merge AND NOT is_import AND expense_id IS NULL AND invoice_id IS NOT NULL AND confirmation_id IS NOT NULL)
    OR (NOT is_merge AND NOT is_import AND expense_id IS NOT NULL AND invoice_id IS NULL AND confirmation_id IS NULL)
    OR (is_merge AND NOT is_import AND expense_id IS NULL AND invoice_id IS NULL AND confirmation_id IS NULL AND supplier_id IS NOT NULL)
    OR (is_import AND NOT is_merge AND expense_id IS NULL AND invoice_id IS NULL AND confirmation_id IS NULL AND supplier_id IS NOT NULL));
DROP TRIGGER block_immutable_columns ON purchase_payable;
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON purchase_payable
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns(
    'economic_group_id', 'branch_id', 'expense_id', 'supplier_id', 'line', 'is_merge', 'split_from_id', 'is_import', 'import_key');

-- Valor do arquivo: texto "1234.56" (a API já tirou o formato brasileiro) com até 2 casas; fora disso, nulo.
CREATE FUNCTION app.payable_import_amount(p_value text) RETURNS numeric
LANGUAGE sql IMMUTABLE
SET search_path = ''
AS $$
  SELECT CASE WHEN p_value ~ '^[0-9]{1,10}(\.[0-9]{1,2})?$' THEN p_value::numeric END
$$;

-- Importação. p_rows: uma linha por boleto, já lida pela API:
--   {line, cnpj, name, number, due_date, amount, discount, surcharge, bank_fee}
-- (due_date em aaaa-mm-dd e os valores com ponto; o que a API não conseguiu ler vem nulo).
-- Com p_apply = false é a prévia: só confere. Cada linha sai com a situação: new (entra), existing
-- (já importada antes) ou refused, com o motivo. A importação grava as novas e pula as outras.
CREATE FUNCTION app.import_payables(p_branch_id uuid, p_rows jsonb, p_apply boolean) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_group uuid := app.current_user_group();
  v_branch public.branch;
  v_today date := app.local_today();
  v_suppliers_new integer;
BEGIN
  IF pg_catalog.jsonb_typeof(p_rows) IS DISTINCT FROM 'array' OR pg_catalog.jsonb_array_length(p_rows) = 0
     OR pg_catalog.jsonb_array_length(p_rows) > 5000 THEN
    RAISE EXCEPTION 'O arquivo de contas a pagar não está no formato esperado.'
      USING ERRCODE = 'FA389', DETAIL = 'Arquivo vazio ou com mais de 5.000 linhas.';
  END IF;
  SELECT b.* INTO v_branch FROM public.branch b JOIN public.company c ON c.id = b.company_id
   WHERE b.id = p_branch_id AND b.deleted_at IS NULL AND c.economic_group_id = v_group;
  IF v_branch.id IS NULL THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.' USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('branch %s.', p_branch_id);
  END IF;
  PERFORM app.require_branch_permission('payables.import', v_branch.id);

  -- Prévia e importação podem rodar na mesma transação.
  DROP TABLE IF EXISTS pg_temp.payable_import_row, pg_temp.payable_import_result;
  CREATE TEMP TABLE payable_import_row ON COMMIT DROP AS
  SELECT x.*,
         CASE WHEN x.cnpj_ok AND x.number IS NOT NULL AND x.due_date IS NOT NULL
              THEN x.cnpj || '|' || x.due_date::text || '|' || x.number END AS import_key
    FROM (
      SELECT (r ->> 'line')::integer AS line,
             pg_catalog.regexp_replace(COALESCE(r ->> 'cnpj', ''), '[^0-9]', '', 'g') AS cnpj,
             pg_catalog.length(pg_catalog.regexp_replace(COALESCE(r ->> 'cnpj', ''), '[^0-9]', '', 'g')) = 14
               AND app.is_valid_cnpj(pg_catalog.regexp_replace(COALESCE(r ->> 'cnpj', ''), '[^0-9]', '', 'g')) AS cnpj_ok,
             NULLIF(pg_catalog.left(pg_catalog.upper(pg_catalog.btrim(COALESCE(r ->> 'name', ''))), 150), '') AS name,
             CASE WHEN pg_catalog.length(pg_catalog.btrim(COALESCE(r ->> 'number', ''))) BETWEEN 1 AND 60
                  THEN pg_catalog.upper(pg_catalog.btrim(r ->> 'number')) END AS number,
             CASE WHEN (r ->> 'due_date') ~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$' THEN (r ->> 'due_date')::date END AS due_date,
             app.payable_import_amount(r ->> 'amount') AS amount,
             CASE WHEN COALESCE(r ->> 'discount', '') = '' THEN 0 ELSE app.payable_import_amount(r ->> 'discount') END AS discount,
             CASE WHEN COALESCE(r ->> 'surcharge', '') = '' THEN 0 ELSE app.payable_import_amount(r ->> 'surcharge') END AS surcharge,
             CASE WHEN COALESCE(r ->> 'bank_fee', '') = '' THEN 0 ELSE app.payable_import_amount(r ->> 'bank_fee') END AS bank_fee
        FROM pg_catalog.jsonb_array_elements(p_rows) r) x;

  -- Situação de cada linha; o primeiro motivo que aparecer é o que a prévia mostra.
  CREATE TEMP TABLE payable_import_result ON COMMIT DROP AS
  SELECT r.*, s.id AS supplier_id, COALESCE(NULLIF(s.trade_name, ''), s.legal_name, r.name) AS supplier_name,
         CASE
           WHEN NOT r.cnpj_ok THEN 'cnpj'
           WHEN r.number IS NULL THEN 'number'
           WHEN r.due_date IS NULL OR r.due_date < DATE '2000-01-01' OR r.due_date > v_today + 7300 THEN 'due_date'
           WHEN r.amount IS NULL OR r.amount <= 0 THEN 'amount'
           WHEN r.discount IS NULL OR r.surcharge IS NULL OR r.bank_fee IS NULL
                OR r.amount - r.discount + r.surcharge + r.bank_fee <= 0 THEN 'adjustments'
           WHEN s.id IS NULL AND r.name IS NULL THEN 'name'
           WHEN r.line <> (SELECT pg_catalog.min(o.line) FROM payable_import_row o WHERE o.import_key = r.import_key) THEN 'duplicate'
         END AS reason,
         EXISTS (SELECT 1 FROM public.purchase_payable p
                  WHERE p.economic_group_id = v_group AND p.import_key = r.import_key) AS existing
    FROM payable_import_row r
    LEFT JOIN public.supplier s ON s.economic_group_id = v_group AND s.cnpj = r.cnpj AND s.deleted_at IS NULL AND r.cnpj_ok;

  SELECT pg_catalog.count(DISTINCT cnpj) INTO v_suppliers_new FROM payable_import_result
   WHERE reason IS NULL AND NOT existing AND supplier_id IS NULL;

  IF p_apply THEN
    -- Fornecedor novo: o CNPJ e o nome da primeira linha dele no arquivo.
    INSERT INTO public.supplier (economic_group_id, cnpj, legal_name)
    SELECT DISTINCT ON (r.cnpj) v_group, r.cnpj, r.name FROM payable_import_result r
     WHERE r.reason IS NULL AND NOT r.existing AND r.supplier_id IS NULL
     ORDER BY r.cnpj, r.line;
    INSERT INTO public.purchase_payable (
      economic_group_id, branch_id, supplier_id, line, number, due_date, amount, discount, surcharge, bank_fee, is_import, import_key)
    SELECT v_group, v_branch.id, s.id, 1, r.number, r.due_date, r.amount, r.discount, r.surcharge, r.bank_fee, true, r.import_key
      FROM payable_import_result r
      JOIN public.supplier s ON s.economic_group_id = v_group AND s.cnpj = r.cnpj AND s.deleted_at IS NULL
     WHERE r.reason IS NULL AND NOT r.existing
     ORDER BY r.line;
  END IF;

  RETURN pg_catalog.jsonb_build_object(
    'applied', p_apply, 'branch_id', v_branch.id, 'branch_name', v_branch.name,
    'lines', (SELECT pg_catalog.count(*) FROM payable_import_result),
    'new', (SELECT pg_catalog.count(*) FROM payable_import_result WHERE reason IS NULL AND NOT existing),
    'existing', (SELECT pg_catalog.count(*) FROM payable_import_result WHERE reason IS NULL AND existing),
    'refused', (SELECT pg_catalog.count(*) FROM payable_import_result WHERE reason IS NOT NULL),
    'amount_new', (SELECT COALESCE(pg_catalog.sum(amount - discount + surcharge + bank_fee), 0) FROM payable_import_result WHERE reason IS NULL AND NOT existing),
    'suppliers_new', v_suppliers_new,
    'rows', (SELECT COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
               'line', r.line, 'status', CASE WHEN r.reason IS NOT NULL THEN 'refused' WHEN r.existing THEN 'existing' ELSE 'new' END,
               'reason', r.reason, 'cnpj', r.cnpj, 'supplier_name', r.supplier_name,
               'supplier_new', r.cnpj_ok AND r.supplier_id IS NULL, 'number', r.number, 'due_date', r.due_date,
               'amount', r.amount, 'amount_due', r.amount - r.discount + r.surcharge + r.bank_fee) ORDER BY r.line), '[]'::jsonb)
              FROM payable_import_result r));
END;
$$;

-- Dividir: as partes de um título importado continuam importadas (sem a chave, que fica no original).
CREATE OR REPLACE FUNCTION app.split_payable(p_payable_id uuid, p_parts jsonb) RETURNS uuid[]
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_today date := (pg_catalog.now() AT TIME ZONE 'America/Sao_Paulo')::date;
  v_payable public.purchase_payable;
  v_line integer;
  v_total numeric := 0;
  v_part jsonb;
  v_amount numeric;
  v_due date;
  v_number text;
  v_index integer := 0;
  v_id uuid;
  v_ids uuid[] := '{}';
BEGIN
  v_payable := app.payable_for_change(p_payable_id);
  IF v_payable.is_merge THEN
    RAISE EXCEPTION 'Este boleto é uma mescla.' USING ERRCODE = 'FA386', DETAIL = pg_catalog.format('purchase_payable %s.', p_payable_id);
  END IF;
  IF pg_catalog.jsonb_typeof(p_parts) IS DISTINCT FROM 'array' OR pg_catalog.jsonb_array_length(p_parts) NOT BETWEEN 2 AND 24 THEN
    RAISE EXCEPTION 'Os dados do título são inválidos.' USING ERRCODE = 'FA361', DETAIL = 'Divisão: de 2 a 24 partes.';
  END IF;
  -- A linha das partes vem depois de todas as que a origem já teve, mesmo as excluídas.
  SELECT COALESCE(pg_catalog.max(p.line), 0) INTO v_line FROM public.purchase_payable p
   WHERE (v_payable.confirmation_id IS NOT NULL AND p.confirmation_id = v_payable.confirmation_id)
      OR (v_payable.expense_id IS NOT NULL AND p.expense_id = v_payable.expense_id);
  IF v_line + pg_catalog.jsonb_array_length(p_parts) > 120 THEN
    RAISE EXCEPTION 'Os dados do título são inválidos.' USING ERRCODE = 'FA361', DETAIL = 'Divisão: passa de 120 títulos na origem.';
  END IF;
  UPDATE public.purchase_payable
     SET deleted_at = pg_catalog.now(), removal_reason = 'DIVIDIDO EM PARTES', removed_by = app.current_user_id()
   WHERE id = v_payable.id;
  FOR v_part IN SELECT value FROM pg_catalog.jsonb_array_elements(p_parts) LOOP
    v_index := v_index + 1;
    BEGIN
      IF pg_catalog.jsonb_typeof(v_part) <> 'object' OR (v_part ? 'number' AND pg_catalog.jsonb_typeof(v_part -> 'number') NOT IN ('string', 'null')) THEN
        RAISE EXCEPTION 'parte';
      END IF;
      v_amount := app.payable_adjustment(v_part -> 'amount');
      v_due := (v_part ->> 'dueDate')::date;
      v_number := NULLIF(pg_catalog.upper(pg_catalog.btrim(v_part ->> 'number')), '');
    EXCEPTION WHEN OTHERS THEN
      v_amount := NULL;
    END;
    IF v_amount IS NULL OR v_amount <= 0 OR v_due IS NULL OR v_due < DATE '2000-01-01' OR v_due > v_today + 7300 OR pg_catalog.length(v_number) > 60 THEN
      RAISE EXCEPTION 'Os dados do título são inválidos.' USING ERRCODE = 'FA361', DETAIL = pg_catalog.format('Parte %s da divisão.', v_index);
    END IF;
    v_total := v_total + v_amount;
    INSERT INTO public.purchase_payable (
      economic_group_id, branch_id, invoice_id, confirmation_id, expense_id, supplier_id, line, number, due_date, amount,
      discount, surcharge, bank_fee, split_from_id, is_import)
    VALUES (v_payable.economic_group_id, v_payable.branch_id, v_payable.invoice_id, v_payable.confirmation_id, v_payable.expense_id,
            v_payable.supplier_id, v_line + v_index, COALESCE(v_number, v_payable.number), v_due, v_amount,
            CASE WHEN v_index = 1 THEN v_payable.discount ELSE 0 END, CASE WHEN v_index = 1 THEN v_payable.surcharge ELSE 0 END,
            CASE WHEN v_index = 1 THEN v_payable.bank_fee ELSE 0 END, v_payable.id, v_payable.is_import)
    RETURNING id INTO v_id;
    v_ids := v_ids || v_id;
  END LOOP;
  IF v_total <> v_payable.amount THEN
    RAISE EXCEPTION 'As partes precisam somar o valor do título.' USING ERRCODE = 'FA388', DETAIL = pg_catalog.format('purchase_payable %s: partes %s de %s.', v_payable.id, v_total, v_payable.amount);
  END IF;
  RETURN v_ids;
END;
$$;

-- Lista: o título importado vem marcado (is_import) e conta como de nota de compra nos filtros.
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
GRANT EXECUTE ON FUNCTION app.import_payables(uuid, jsonb, boolean) TO farmaerp_app;
