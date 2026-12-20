-- Up Migration

-- Contas a pagar: mesclar e dividir boletos (pedido de 20/12/2026), com a permissão payables.edit.
--   * Mesclar: dois ou mais títulos de nota de compra, em aberto e sem baixa, do mesmo fornecedor e
--     da mesma filial, viram um boleto novo (is_merge) com a soma dos valores, descontos, acréscimos
--     e taxas. Os originais saem da lista (exclusão lógica) apontando para o novo (merged_into_id) e
--     continuam ligados cada um à sua nota de entrada. Enquanto o novo não tem baixa, a mescla pode
--     ser desfeita e os originais voltam.
--   * Dividir: um título em aberto e sem baixa vira duas ou mais partes que somam o valor dele, na
--     mesma nota ou despesa (split_from_id). O original sai por exclusão lógica; desconto, acréscimo
--     e taxa vão para a primeira parte.
--   * A nota que tem boleto mesclado não pode ter o lançamento desfeito nem os títulos refeitos
--     enquanto a mescla existir.

ALTER TABLE purchase_payable
  ADD COLUMN is_merge boolean NOT NULL DEFAULT false,
  ADD COLUMN merged_into_id uuid REFERENCES purchase_payable (id),
  ADD COLUMN split_from_id uuid REFERENCES purchase_payable (id),
  ADD CONSTRAINT purchase_payable_merged_into_check CHECK (merged_into_id IS NULL OR (deleted_at IS NOT NULL AND merged_into_id <> id)),
  DROP CONSTRAINT purchase_payable_origin_check,
  ADD CONSTRAINT purchase_payable_origin_check CHECK (
    (NOT is_merge AND expense_id IS NULL AND invoice_id IS NOT NULL AND confirmation_id IS NOT NULL)
    OR (NOT is_merge AND expense_id IS NOT NULL AND invoice_id IS NULL AND confirmation_id IS NULL)
    OR (is_merge AND expense_id IS NULL AND invoice_id IS NULL AND confirmation_id IS NULL AND supplier_id IS NOT NULL));
CREATE INDEX purchase_payable_merged_into_idx ON purchase_payable (merged_into_id) WHERE merged_into_id IS NOT NULL;
CREATE INDEX purchase_payable_split_from_idx ON purchase_payable (split_from_id) WHERE split_from_id IS NOT NULL;
CREATE OR REPLACE VIEW v_purchase_payable WITH (security_invoker = true) AS SELECT * FROM purchase_payable WHERE deleted_at IS NULL;
DROP TRIGGER block_immutable_columns ON purchase_payable;
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON purchase_payable
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns('economic_group_id', 'branch_id', 'expense_id', 'supplier_id', 'line', 'is_merge', 'split_from_id');

-- Nota com boleto mesclado: os títulos dela não são refeitos nem o lançamento desfeito.
CREATE FUNCTION app.keep_merged_confirmation() RETURNS trigger
LANGUAGE plpgsql
SET search_path = ''
AS $$
BEGIN
  IF OLD.deleted_at IS NULL AND NEW.deleted_at IS NOT NULL AND EXISTS (
       SELECT 1 FROM public.purchase_payable c
         JOIN public.purchase_payable m ON m.id = c.merged_into_id AND m.deleted_at IS NULL
        WHERE c.confirmation_id = OLD.id) THEN
    RAISE EXCEPTION 'Esta nota tem boleto mesclado com outros.' USING ERRCODE = 'FA387', DETAIL = pg_catalog.format('purchase_payable_confirmation %s.', OLD.id);
  END IF;
  RETURN NEW;
END;
$$;
CREATE TRIGGER keep_merged_confirmation BEFORE UPDATE OF deleted_at ON purchase_payable_confirmation
  FOR EACH ROW EXECUTE FUNCTION app.keep_merged_confirmation();

-- O título, travado, para mesclar ou dividir: do grupo, com payables.edit na filial, em aberto e sem baixa.
CREATE FUNCTION app.payable_for_change(p_id uuid) RETURNS public.purchase_payable
LANGUAGE plpgsql
SET search_path = ''
AS $$
DECLARE
  v_payable public.purchase_payable;
BEGIN
  SELECT * INTO v_payable FROM public.purchase_payable p
   WHERE p.id = p_id AND p.economic_group_id = app.current_user_group() AND p.deleted_at IS NULL
   FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.' USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('purchase_payable %s.', p_id);
  END IF;
  IF NOT app.has_permission('payables.edit', v_payable.branch_id) THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.'
      USING ERRCODE = 'FA002', DETAIL = pg_catalog.format('payables.edit na filial %s.', v_payable.branch_id);
  END IF;
  IF v_payable.paid_principal > 0 OR v_payable.status <> 'open' THEN
    RAISE EXCEPTION 'Só título em aberto e sem baixa pode ser mesclado ou dividido.' USING ERRCODE = 'FA383', DETAIL = pg_catalog.format('purchase_payable %s.', p_id);
  END IF;
  RETURN v_payable;
END;
$$;

-- Mescla os títulos (p_ids) num boleto novo. p_data: dueDate (padrão: o menor vencimento) e number.
CREATE FUNCTION app.merge_payables(p_ids uuid[], p_data jsonb) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  d jsonb := COALESCE(p_data, '{}'::jsonb);
  v_today date := (pg_catalog.now() AT TIME ZONE 'America/Sao_Paulo')::date;
  v_ids uuid[] := ARRAY(SELECT DISTINCT x FROM pg_catalog.unnest(COALESCE(p_ids, '{}'::uuid[])) AS x WHERE x IS NOT NULL ORDER BY x);
  v_id uuid;
  v_payable public.purchase_payable;
  v_first public.purchase_payable;
  v_key text;
  v_first_key text;
  v_supplier uuid;
  v_due date;
  v_min_due date;
  v_number text;
  v_amount numeric := 0;
  v_discount numeric := 0;
  v_surcharge numeric := 0;
  v_fee numeric := 0;
  v_new uuid;
BEGIN
  IF app.current_user_id() IS NULL THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.' USING ERRCODE = 'FA002', DETAIL = 'Mescla de títulos sem usuário.';
  END IF;
  IF pg_catalog.cardinality(v_ids) < 2 OR pg_catalog.cardinality(v_ids) > 50 OR pg_catalog.jsonb_typeof(d) <> 'object'
     OR (d ? 'number' AND pg_catalog.jsonb_typeof(d -> 'number') NOT IN ('string', 'null'))
     OR (d ? 'dueDate' AND pg_catalog.jsonb_typeof(d -> 'dueDate') NOT IN ('string', 'null')) THEN
    RAISE EXCEPTION 'Os dados do título são inválidos.' USING ERRCODE = 'FA361', DETAIL = 'Mescla: de 2 a 50 títulos, com vencimento e número.';
  END IF;
  FOREACH v_id IN ARRAY v_ids LOOP
    v_payable := app.payable_for_change(v_id);
    IF v_payable.expense_id IS NOT NULL THEN
      RAISE EXCEPTION 'Título de despesa não entra em mescla.' USING ERRCODE = 'FA384', DETAIL = pg_catalog.format('purchase_payable %s.', v_id);
    END IF;
    -- O fornecedor é o do cadastro; sem cadastro, o CNPJ do emitente da nota.
    v_key := COALESCE(v_payable.supplier_id::text, (SELECT i.emitter_cnpj FROM public.purchase_invoice i WHERE i.id = v_payable.invoice_id));
    IF v_first.id IS NULL THEN
      v_first := v_payable;
      v_first_key := v_key;
    ELSIF v_payable.branch_id <> v_first.branch_id OR v_key IS DISTINCT FROM v_first_key THEN
      RAISE EXCEPTION 'Os títulos precisam ser do mesmo fornecedor e da mesma filial.' USING ERRCODE = 'FA385', DETAIL = pg_catalog.format('purchase_payable %s e %s.', v_first.id, v_id);
    END IF;
    v_supplier := COALESCE(v_supplier, v_payable.supplier_id);
    v_amount := v_amount + v_payable.amount;
    v_discount := v_discount + v_payable.discount;
    v_surcharge := v_surcharge + v_payable.surcharge;
    v_fee := v_fee + v_payable.bank_fee;
    v_min_due := LEAST(v_min_due, v_payable.due_date);
  END LOOP;
  IF v_supplier IS NULL THEN
    -- Sem fornecedor cadastrado não há a quem ligar o boleto novo.
    RAISE EXCEPTION 'Os títulos precisam ser do mesmo fornecedor e da mesma filial.' USING ERRCODE = 'FA385', DETAIL = 'Títulos sem fornecedor cadastrado.';
  END IF;
  BEGIN
    v_due := COALESCE(NULLIF(d ->> 'dueDate', '')::date, v_min_due);
  EXCEPTION WHEN OTHERS THEN
    v_due := NULL;
  END;
  v_number := NULLIF(pg_catalog.upper(pg_catalog.btrim(d ->> 'number')), '');
  IF v_due IS NULL OR v_due < DATE '2000-01-01' OR v_due > v_today + 7300 OR pg_catalog.length(v_number) > 60 THEN
    RAISE EXCEPTION 'Os dados do título são inválidos.' USING ERRCODE = 'FA361', DETAIL = 'Vencimento ou número do boleto mesclado.';
  END IF;
  INSERT INTO public.purchase_payable (
    economic_group_id, branch_id, supplier_id, line, number, due_date, amount, discount, surcharge, bank_fee, is_merge)
  VALUES (v_first.economic_group_id, v_first.branch_id, v_supplier, 1, v_number, v_due, v_amount, v_discount, v_surcharge, v_fee, true)
  RETURNING id INTO v_new;
  UPDATE public.purchase_payable
     SET deleted_at = pg_catalog.now(), merged_into_id = v_new, removal_reason = 'MESCLADO EM OUTRO BOLETO', removed_by = app.current_user_id()
   WHERE id = ANY (v_ids);
  RETURN v_new;
END;
$$;

-- Desfaz a mescla enquanto o boleto novo não tem baixa: os originais voltam como eram. Devolve quantos.
CREATE FUNCTION app.unmerge_payable(p_payable_id uuid) RETURNS integer
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_payable public.purchase_payable;
  v_count integer;
BEGIN
  v_payable := app.payable_for_change(p_payable_id);
  IF NOT v_payable.is_merge THEN
    RAISE EXCEPTION 'Os dados do título são inválidos.' USING ERRCODE = 'FA361', DETAIL = pg_catalog.format('purchase_payable %s não é mescla.', p_payable_id);
  END IF;
  UPDATE public.purchase_payable
     SET deleted_at = pg_catalog.now(), removal_reason = 'MESCLA DESFEITA', removed_by = app.current_user_id()
   WHERE id = v_payable.id;
  UPDATE public.purchase_payable
     SET deleted_at = NULL, merged_into_id = NULL, removal_reason = NULL, removed_by = NULL
   WHERE merged_into_id = v_payable.id;
  GET DIAGNOSTICS v_count = ROW_COUNT;
  RETURN v_count;
END;
$$;

-- Divide o título nas partes dadas (amount, dueDate, number), que somam o valor dele. Devolve os ids.
CREATE FUNCTION app.split_payable(p_payable_id uuid, p_parts jsonb) RETURNS uuid[]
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
      discount, surcharge, bank_fee, split_from_id)
    VALUES (v_payable.economic_group_id, v_payable.branch_id, v_payable.invoice_id, v_payable.confirmation_id, v_payable.expense_id,
            v_payable.supplier_id, v_line + v_index, COALESCE(v_number, v_payable.number), v_due, v_amount,
            CASE WHEN v_index = 1 THEN v_payable.discount ELSE 0 END, CASE WHEN v_index = 1 THEN v_payable.surcharge ELSE 0 END,
            CASE WHEN v_index = 1 THEN v_payable.bank_fee ELSE 0 END, v_payable.id)
    RETURNING id INTO v_id;
    v_ids := v_ids || v_id;
  END LOOP;
  IF v_total <> v_payable.amount THEN
    RAISE EXCEPTION 'As partes precisam somar o valor do título.' USING ERRCODE = 'FA388', DETAIL = pg_catalog.format('purchase_payable %s: partes %s de %s.', v_payable.id, v_total, v_payable.amount);
  END IF;
  RETURN v_ids;
END;
$$;

-- Boleto mesclado não é excluído nem muda de valor (é a soma dos originais): desfaz-se a mescla.
CREATE FUNCTION app.keep_merge_payable() RETURNS trigger
LANGUAGE plpgsql
SET search_path = ''
AS $$
BEGIN
  -- Sai só desfazendo a mescla ou entrando em outra mescla.
  IF OLD.is_merge AND OLD.deleted_at IS NULL AND NEW.deleted_at IS NOT NULL AND NEW.merged_into_id IS NULL
     AND NEW.removal_reason IS DISTINCT FROM 'MESCLA DESFEITA' THEN
    RAISE EXCEPTION 'Este boleto é uma mescla.' USING ERRCODE = 'FA386', DETAIL = pg_catalog.format('purchase_payable %s.', OLD.id);
  END IF;
  IF OLD.is_merge AND NEW.amount <> OLD.amount THEN
    RAISE EXCEPTION 'Este boleto é uma mescla.' USING ERRCODE = 'FA386', DETAIL = pg_catalog.format('Valor de purchase_payable %s.', OLD.id);
  END IF;
  RETURN NEW;
END;
$$;
CREATE TRIGGER keep_merge_payable BEFORE UPDATE OF deleted_at, amount ON purchase_payable
  FOR EACH ROW EXECUTE FUNCTION app.keep_merge_payable();

-- Lista: o boleto mesclado conta como de nota de compra, traz os originais com as notas deles
-- (merged_from) e o que dá para fazer com cada título (can_merge, can_split, can_unmerge).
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
               'is_merge', p.is_merge, 'line', p.line, 'number', p.number,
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

-- Títulos da nota: o título mesclado continua aparecendo na nota dele, com o boleto em que entrou.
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
      'titles', COALESCE((SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                   'line', p.line, 'number', p.number, 'due_date', p.due_date, 'amount', p.amount, 'status', COALESCE(m.status, p.status),
                   'discount', p.discount, 'surcharge', p.surcharge, 'bank_fee', p.bank_fee, 'amount_due', p.amount_due,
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

REVOKE ALL ON ALL FUNCTIONS IN SCHEMA app FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.merge_payables(uuid[], jsonb), app.unmerge_payable(uuid), app.split_payable(uuid, jsonb) TO farmaerp_app;
