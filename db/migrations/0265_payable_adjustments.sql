-- Up Migration

-- Desconto, acréscimo e taxa de boleto nos títulos a pagar (das notas de entrada e das despesas).
--   * valor a pagar = valor do título − desconto + acréscimo + taxa de boleto. O valor do título
--     continua sendo o do documento: as parcelas seguem somando o total da nota ou da despesa, e o
--     rateio no custo dos itens da nota não muda (os ajustes não entram no custo).
--   * Os três vêm no lançamento (contas a pagar da nota e parcelas da despesa) e podem mudar depois
--     enquanto o título não tem baixa. Cada mudança fica no histórico: quem, quando, os valores de
--     antes e de depois e o motivo (opcional).
--   * A baixa, a situação do título, o saldo das telas e o painel passam a usar o valor a pagar.
--   * Quem ajusta depois: quem dá baixa (payables.pay) ou quem lança a origem do título
--     (purchases.post para a nota, expenses.manage para a despesa) na filial.

ALTER TABLE purchase_payable
  ADD COLUMN discount numeric(15, 2) NOT NULL DEFAULT 0
    CONSTRAINT purchase_payable_discount_check CHECK (discount BETWEEN 0 AND 9999999999.99),
  ADD COLUMN surcharge numeric(15, 2) NOT NULL DEFAULT 0
    CONSTRAINT purchase_payable_surcharge_check CHECK (surcharge BETWEEN 0 AND 9999999999.99),
  ADD COLUMN bank_fee numeric(15, 2) NOT NULL DEFAULT 0
    CONSTRAINT purchase_payable_bank_fee_check CHECK (bank_fee BETWEEN 0 AND 9999999999.99);
-- O que de fato se paga pelo título.
ALTER TABLE purchase_payable
  ADD COLUMN amount_due numeric(15, 2) GENERATED ALWAYS AS (amount - discount + surcharge + bank_fee) STORED,
  ADD CONSTRAINT purchase_payable_amount_due_check CHECK (amount - discount + surcharge + bank_fee > 0);
-- A baixa vai até o valor a pagar (e não mais até o valor do título).
ALTER TABLE purchase_payable
  DROP CONSTRAINT purchase_payable_paid_check,
  DROP CONSTRAINT purchase_payable_status_paid_check;
ALTER TABLE purchase_payable
  ADD CONSTRAINT purchase_payable_paid_check CHECK (paid_principal >= 0 AND paid_principal <= amount - discount + surcharge + bank_fee),
  ADD CONSTRAINT purchase_payable_status_paid_check CHECK (
    (status = 'open') = (paid_principal = 0) AND (status = 'paid') = (paid_principal = amount - discount + surcharge + bank_fee)
    AND (status = 'paid') = (paid_at IS NOT NULL));

-- A view foi criada com "*": as colunas novas entram no fim.
CREATE OR REPLACE VIEW v_purchase_payable WITH (security_invoker = true) AS SELECT * FROM purchase_payable WHERE deleted_at IS NULL;

-- Título com baixa não muda de desconto, acréscimo nem taxa (estorne as baixas antes).
CREATE FUNCTION app.block_paid_payable_adjustment() RETURNS trigger
LANGUAGE plpgsql
SET search_path = ''
AS $$
BEGIN
  IF OLD.paid_principal > 0 AND (NEW.discount, NEW.surcharge, NEW.bank_fee) IS DISTINCT FROM (OLD.discount, OLD.surcharge, OLD.bank_fee) THEN
    RAISE EXCEPTION 'Este título já tem baixa e não pode ser ajustado.' USING ERRCODE = 'FA344', DETAIL = pg_catalog.format('purchase_payable %s.', OLD.id);
  END IF;
  RETURN NEW;
END;
$$;
CREATE TRIGGER block_paid_payable_adjustment BEFORE UPDATE OF discount, surcharge, bank_fee ON purchase_payable
  FOR EACH ROW EXECUTE FUNCTION app.block_paid_payable_adjustment();

-- Histórico das mudanças de desconto, acréscimo e taxa de um título depois do lançamento.
CREATE TABLE purchase_payable_adjustment (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  branch_id uuid NOT NULL REFERENCES branch (id),
  payable_id uuid NOT NULL REFERENCES purchase_payable (id),
  previous_discount numeric(15, 2) NOT NULL,
  previous_surcharge numeric(15, 2) NOT NULL,
  previous_bank_fee numeric(15, 2) NOT NULL,
  discount numeric(15, 2) NOT NULL,
  surcharge numeric(15, 2) NOT NULL,
  bank_fee numeric(15, 2) NOT NULL,
  reason text CONSTRAINT purchase_payable_adjustment_reason_check CHECK (length(btrim(reason)) BETWEEN 1 AND 300),
  user_id uuid NOT NULL REFERENCES user_account (id),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid
);
CREATE INDEX purchase_payable_adjustment_payable_idx ON purchase_payable_adjustment (payable_id);
CREATE INDEX purchase_payable_adjustment_economic_group_id_idx ON purchase_payable_adjustment (economic_group_id);
CREATE INDEX purchase_payable_adjustment_branch_id_idx ON purchase_payable_adjustment (branch_id);
CREATE INDEX purchase_payable_adjustment_user_id_idx ON purchase_payable_adjustment (user_id);
CALL app.apply_table_standard('public.purchase_payable_adjustment');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON purchase_payable_adjustment
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns(
    'economic_group_id', 'branch_id', 'payable_id', 'previous_discount', 'previous_surcharge', 'previous_bank_fee',
    'discount', 'surcharge', 'bank_fee', 'reason', 'user_id', 'deleted_at');
CREATE POLICY purchase_payable_adjustment_select ON purchase_payable_adjustment FOR SELECT TO farmaerp_app
  USING (economic_group_id = (SELECT app.current_user_group()) AND branch_id = ANY ((SELECT app.allowed_branch_ids())::uuid[]));
CREATE VIEW v_purchase_payable_adjustment WITH (security_invoker = true) AS
  SELECT * FROM purchase_payable_adjustment WHERE deleted_at IS NULL;
GRANT SELECT ON purchase_payable_adjustment, v_purchase_payable_adjustment TO farmaerp_app;

-- Desconto, acréscimo ou taxa vindos da tela: ausente vale 0; número (ou texto com o número) de 0 a
-- 9.999.999.999,99 com até 2 casas. Inválido: null (quem chama recusa).
CREATE FUNCTION app.payable_adjustment(p_value jsonb) RETURNS numeric
LANGUAGE plpgsql IMMUTABLE
SET search_path = ''
AS $$
DECLARE
  v numeric;
BEGIN
  IF p_value IS NULL OR pg_catalog.jsonb_typeof(p_value) = 'null' THEN
    RETURN 0;
  END IF;
  IF pg_catalog.jsonb_typeof(p_value) NOT IN ('number', 'string') THEN
    RETURN NULL;
  END IF;
  BEGIN
    v := (p_value #>> '{}')::numeric;
  EXCEPTION WHEN OTHERS THEN
    RETURN NULL;
  END;
  -- NaN e infinito ficam acima do limite.
  IF v < 0 OR v > 9999999999.99 OR v <> pg_catalog.round(v, 2) THEN
    RETURN NULL;
  END IF;
  RETURN v;
END;
$$;

-- O título acompanha as baixas que valem: total baixado, situação e o dia em que ficou pago, pelo
-- valor a pagar.
CREATE OR REPLACE FUNCTION app.sync_payable_paid() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_paid numeric;
  v_last date;
  v_due numeric;
BEGIN
  SELECT p.amount_due INTO v_due FROM public.purchase_payable p WHERE p.id = NEW.payable_id FOR UPDATE;
  SELECT COALESCE(pg_catalog.sum(x.principal), 0), pg_catalog.max(x.paid_on) INTO v_paid, v_last
    FROM public.purchase_payable_payment x
   WHERE x.payable_id = NEW.payable_id AND x.reversed_at IS NULL AND x.deleted_at IS NULL;
  IF v_paid > v_due THEN
    RAISE EXCEPTION 'Os dados da baixa são inválidos.' USING ERRCODE = 'FA659', DETAIL = pg_catalog.format('purchase_payable %s.', NEW.payable_id);
  END IF;
  UPDATE public.purchase_payable
     SET paid_principal = v_paid,
         status = CASE WHEN v_paid = 0 THEN 'open' WHEN v_paid = v_due THEN 'paid' ELSE 'partial' END,
         paid_at = CASE WHEN v_paid = v_due THEN v_last END
   WHERE id = NEW.payable_id;
  RETURN NULL;
END;
$$;

-- Baixa: o limite é o saldo do valor a pagar.

CREATE OR REPLACE FUNCTION app.pay_payable(p_payable_id uuid, p_data jsonb) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_payable public.purchase_payable;
  v_paid_on date;
  v_principal numeric;
  v_interest numeric;
  v_discount numeric;
  v_id uuid;
BEGIN
  SELECT * INTO v_payable FROM public.purchase_payable p
   WHERE p.id = p_payable_id AND p.economic_group_id = app.current_user_group() AND p.deleted_at IS NULL
   FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.' USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('purchase_payable %s.', p_payable_id);
  END IF;
  IF NOT app.has_permission('payables.pay', v_payable.branch_id) THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.'
      USING ERRCODE = 'FA002', DETAIL = pg_catalog.format('payables.pay na filial %s.', v_payable.branch_id);
  END IF;
  BEGIN
    v_paid_on := (p_data ->> 'paidOn')::date;
    v_principal := (p_data ->> 'principal')::numeric;
    v_interest := COALESCE((p_data ->> 'interest')::numeric, 0);
    v_discount := COALESCE((p_data ->> 'discount')::numeric, 0);
  EXCEPTION WHEN OTHERS THEN
    RAISE EXCEPTION 'Os dados da baixa são inválidos.' USING ERRCODE = 'FA659', DETAIL = 'Data ou valores da baixa.';
  END;
  IF v_paid_on IS NULL OR v_paid_on > (pg_catalog.now() AT TIME ZONE 'America/Sao_Paulo')::date
     OR v_paid_on < (pg_catalog.now() AT TIME ZONE 'America/Sao_Paulo')::date - 400
     OR v_principal IS NULL OR v_principal <= 0 OR v_principal <> pg_catalog.round(v_principal, 2)
     OR v_interest < 0 OR v_interest <> pg_catalog.round(v_interest, 2)
     OR v_discount < 0 OR v_discount <> pg_catalog.round(v_discount, 2) OR v_discount > v_principal
     OR v_principal > v_payable.amount_due - v_payable.paid_principal THEN
    RAISE EXCEPTION 'Os dados da baixa são inválidos.' USING ERRCODE = 'FA659',
      DETAIL = pg_catalog.format('Baixa de %s no título %s (saldo %s).', v_principal, v_payable.id, v_payable.amount_due - v_payable.paid_principal);
  END IF;
  INSERT INTO public.purchase_payable_payment (
    economic_group_id, branch_id, payable_id, paid_on, principal, interest, discount, method, note, paid_by)
  VALUES (v_payable.economic_group_id, v_payable.branch_id, v_payable.id, v_paid_on, v_principal, v_interest, v_discount,
          p_data ->> 'method', NULLIF(pg_catalog.btrim(p_data ->> 'note'), ''), app.current_user_id())
  RETURNING id INTO v_id;
  RETURN v_id;
END;
$$;

-- Contas a pagar: saldo pelo valor a pagar; desconto, acréscimo, taxa, histórico dos ajustes e quem pode ajustar.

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
               'due_date', p.due_date, 'amount', p.amount, 'paid', p.paid_principal, 'balance', p.amount_due - p.paid_principal,
               'discount', p.discount, 'surcharge', p.surcharge, 'bank_fee', p.bank_fee, 'amount_due', p.amount_due,
               -- Ajuste de desconto, acréscimo e taxa: só sem baixa, por quem baixa ou por quem lança a origem.
               'can_adjust', p.paid_principal = 0 AND (
                 p.branch_id = ANY ((SELECT app.permitted_branch_ids('payables.pay'))::uuid[])
                 OR (p.invoice_id IS NOT NULL AND p.branch_id = ANY ((SELECT app.permitted_branch_ids('purchases.post'))::uuid[]))
                 OR (p.expense_id IS NOT NULL AND p.branch_id = ANY ((SELECT app.permitted_branch_ids('expenses.manage'))::uuid[]))),
               'adjustments', COALESCE((
                 SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                          'id', j.id, 'created_at', j.created_at, 'user_name', ju.name, 'reason', j.reason,
                          'previous_discount', j.previous_discount, 'previous_surcharge', j.previous_surcharge, 'previous_bank_fee', j.previous_bank_fee,
                          'discount', j.discount, 'surcharge', j.surcharge, 'bank_fee', j.bank_fee)
                          ORDER BY j.created_at, j.id)
                   FROM public.purchase_payable_adjustment j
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

-- Painel: em aberto, vencido e a vencer pelo valor a pagar.

CREATE OR REPLACE FUNCTION app.dashboard_finance(p_from date, p_to date, p_filters jsonb) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_group uuid := app.current_user_group();
  v_today date := (pg_catalog.now() AT TIME ZONE 'America/Sao_Paulo')::date;
  v_days integer;
  v_prev_from date;
  v_prev_to date;
  f jsonb := COALESCE(p_filters, '{}'::jsonb);
  f_branch uuid;
  f_supplier uuid;
  v_pay uuid[];
  v_credit uuid[];
  v_names boolean := app.has_permission_anywhere('customers.view');
  v_payables jsonb;
  v_credit_json jsonb;
  v_cashback jsonb;
BEGIN
  BEGIN
    f_branch := NULLIF(f ->> 'branch', '')::uuid;
    f_supplier := NULLIF(f ->> 'supplier', '')::uuid;
  EXCEPTION WHEN invalid_text_representation THEN
    RAISE EXCEPTION 'Alguns dados informados são inválidos.' USING ERRCODE = 'FA005', DETAIL = 'Filtro do painel.';
  END;
  IF p_from IS NULL OR p_to IS NULL OR p_to < p_from OR p_to - p_from > 366 THEN
    RAISE EXCEPTION 'O período do painel é inválido.' USING ERRCODE = 'FA620', DETAIL = pg_catalog.format('%s a %s.', p_from, p_to);
  END IF;
  v_days := p_to - p_from + 1;
  v_prev_to := p_from - 1;
  v_prev_from := p_from - v_days;

  SELECT COALESCE(pg_catalog.array_agg(b) FILTER (WHERE app.has_permission('purchases.view', b) OR app.has_permission('payables.pay', b)), '{}'),
         COALESCE(pg_catalog.array_agg(b) FILTER (WHERE app.has_permission('credit.view', b)), '{}')
    INTO v_pay, v_credit
    FROM pg_catalog.unnest(app.allowed_branch_ids()) AS b
   WHERE f_branch IS NULL OR b = f_branch;
  IF pg_catalog.cardinality(v_pay) = 0 AND pg_catalog.cardinality(v_credit) = 0 THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.' USING ERRCODE = 'FA002', DETAIL = 'Painel: sem financeiro.';
  END IF;

  IF pg_catalog.cardinality(v_pay) > 0 THEN
    WITH t AS (
      SELECT p.*, p.amount_due - p.paid_principal AS balance FROM public.purchase_payable p
       WHERE p.economic_group_id = v_group AND p.deleted_at IS NULL AND p.branch_id = ANY (v_pay)
         AND (f_supplier IS NULL OR p.supplier_id = f_supplier)
    ),
    paid AS (
      SELECT x.*, x.paid_on >= p_from AS cur FROM public.purchase_payable_payment x
        JOIN t ON t.id = x.payable_id
       WHERE x.deleted_at IS NULL AND x.reversed_at IS NULL AND x.paid_on BETWEEN v_prev_from AND p_to
    )
    SELECT pg_catalog.jsonb_build_object(
      'open', (SELECT COALESCE(pg_catalog.sum(t.balance), 0) FROM t WHERE t.status <> 'paid'),
      'open_count', (SELECT pg_catalog.count(*) FROM t WHERE t.status <> 'paid'),
      'overdue', (SELECT COALESCE(pg_catalog.sum(t.balance), 0) FROM t WHERE t.status <> 'paid' AND t.due_date < v_today),
      'overdue_count', (SELECT pg_catalog.count(*) FROM t WHERE t.status <> 'paid' AND t.due_date < v_today),
      'due', pg_catalog.jsonb_build_object(
        'current', (SELECT COALESCE(pg_catalog.sum(t.amount_due), 0) FROM t WHERE t.due_date BETWEEN p_from AND p_to),
        'previous', (SELECT COALESCE(pg_catalog.sum(t.amount_due), 0) FROM t WHERE t.due_date BETWEEN v_prev_from AND v_prev_to)),
      'paid', pg_catalog.jsonb_build_object(
        'current', (SELECT COALESCE(pg_catalog.sum(paid.paid_amount), 0) FROM paid WHERE paid.cur),
        'previous', (SELECT COALESCE(pg_catalog.sum(paid.paid_amount), 0) FROM paid WHERE NOT paid.cur),
        'interest', (SELECT COALESCE(pg_catalog.sum(paid.interest), 0) FROM paid WHERE paid.cur),
        'discount', (SELECT COALESCE(pg_catalog.sum(paid.discount), 0) FROM paid WHERE paid.cur)),
      -- Saldo a vencer nas próximas 8 semanas (a semana 0 começa hoje; o vencido fica à parte).
      'weeks', (
        SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                 'from', v_today + w * 7, 'to', v_today + w * 7 + 6,
                 'amount', (SELECT COALESCE(pg_catalog.sum(t.balance), 0) FROM t
                             WHERE t.status <> 'paid' AND t.due_date BETWEEN v_today + w * 7 AND v_today + w * 7 + 6))
                 ORDER BY w)
          FROM pg_catalog.generate_series(0, 7) AS w),
      'suppliers', COALESCE((
        SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                 'key', g.supplier_id, 'label', g.name, 'open', g.open, 'overdue', g.overdue, 'next_due', g.next_due, 'titles', g.titles)
                 ORDER BY g.open DESC, g.name)
          FROM (SELECT t.supplier_id, COALESCE(s.trade_name, s.legal_name, 'Sem fornecedor') AS name,
                       pg_catalog.sum(t.balance) AS open,
                       COALESCE(pg_catalog.sum(t.balance) FILTER (WHERE t.due_date < v_today), 0) AS overdue,
                       pg_catalog.min(t.due_date) FILTER (WHERE t.due_date >= v_today) AS next_due,
                       pg_catalog.count(*) AS titles
                  FROM t LEFT JOIN public.supplier s ON s.id = t.supplier_id
                 WHERE t.status <> 'paid'
                 GROUP BY t.supplier_id, s.trade_name, s.legal_name
                 ORDER BY pg_catalog.sum(t.balance) DESC LIMIT 20) g), '[]'::jsonb)
    ) INTO v_payables;
  END IF;

  IF pg_catalog.cardinality(v_credit) > 0 THEN
    WITH inst AS (
      SELECT i.*, a.customer_id,
             i.amount - COALESCE((SELECT pg_catalog.sum(al.principal) FROM public.credit_allocation al
                                   WHERE al.installment_id = i.id AND al.deleted_at IS NULL), 0) AS balance
        FROM public.credit_installment i
        JOIN public.credit_account a ON a.id = i.account_id
       WHERE i.economic_group_id = v_group AND i.deleted_at IS NULL AND i.branch_id = ANY (v_credit)
    ),
    got AS (
      SELECT al.*, al.received_on >= p_from AS cur FROM public.credit_allocation al
        JOIN public.credit_payment cp ON cp.id = al.payment_id AND cp.deleted_at IS NULL AND cp.method NOT IN ('return', 'cancel')
        JOIN public.credit_installment i ON i.id = al.installment_id
       WHERE al.economic_group_id = v_group AND al.deleted_at IS NULL AND i.branch_id = ANY (v_credit)
         AND al.received_on BETWEEN v_prev_from AND p_to
    ),
    cb AS (
      SELECT e.*, (e.created_at AT TIME ZONE 'America/Sao_Paulo')::date AS day FROM public.cashback_entry e
       WHERE e.economic_group_id = v_group AND e.deleted_at IS NULL AND e.branch_id = ANY (v_credit)
         AND e.created_at >= (v_prev_from::timestamp AT TIME ZONE 'America/Sao_Paulo')
         AND e.created_at < ((p_to + 1)::timestamp AT TIME ZONE 'America/Sao_Paulo')
    )
    SELECT pg_catalog.jsonb_build_object(
      'open', (SELECT COALESCE(pg_catalog.sum(inst.balance), 0) FROM inst WHERE inst.balance > 0),
      'overdue', (SELECT COALESCE(pg_catalog.sum(inst.balance), 0) FROM inst WHERE inst.balance > 0 AND inst.due_date < v_today),
      'overdue_customers', (SELECT pg_catalog.count(DISTINCT inst.customer_id) FROM inst WHERE inst.balance > 0 AND inst.due_date < v_today),
      'default_pct', (SELECT CASE WHEN COALESCE(pg_catalog.sum(inst.balance), 0) > 0
                                  THEN pg_catalog.round(100 * COALESCE(pg_catalog.sum(inst.balance) FILTER (WHERE inst.due_date < v_today), 0)
                                                        / pg_catalog.sum(inst.balance), 2) END
                        FROM inst WHERE inst.balance > 0),
      'received', pg_catalog.jsonb_build_object(
        'current', (SELECT COALESCE(pg_catalog.sum(got.principal + got.interest + got.fee), 0) FROM got WHERE got.cur),
        'previous', (SELECT COALESCE(pg_catalog.sum(got.principal + got.interest + got.fee), 0) FROM got WHERE NOT got.cur),
        'interest', (SELECT COALESCE(pg_catalog.sum(got.interest + got.fee), 0) FROM got WHERE got.cur)),
      'due', pg_catalog.jsonb_build_object(
        'current', (SELECT COALESCE(pg_catalog.sum(inst.amount), 0) FROM inst WHERE inst.due_date BETWEEN p_from AND p_to),
        'previous', (SELECT COALESCE(pg_catalog.sum(inst.amount), 0) FROM inst WHERE inst.due_date BETWEEN v_prev_from AND v_prev_to)),
      'weeks', (
        SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                 'from', v_today + w * 7, 'to', v_today + w * 7 + 6,
                 'amount', (SELECT COALESCE(pg_catalog.sum(inst.balance), 0) FROM inst
                             WHERE inst.balance > 0 AND inst.due_date BETWEEN v_today + w * 7 AND v_today + w * 7 + 6))
                 ORDER BY w)
          FROM pg_catalog.generate_series(0, 7) AS w),
      -- Clientes com parcela vencida, dos que devem mais primeiro.
      'late', COALESCE((
        SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                 'customer_id', g.customer_id,
                 'name', CASE WHEN v_names THEN c.name ELSE pg_catalog.left(c.name, 1) || '***' END,
                 'document', app.mask_document(c.document), 'overdue', g.overdue, 'installments', g.installments,
                 'oldest_due', g.oldest_due, 'days', v_today - g.oldest_due)
                 ORDER BY g.overdue DESC, g.oldest_due)
          FROM (SELECT inst.customer_id, pg_catalog.sum(inst.balance) AS overdue, pg_catalog.count(*) AS installments,
                       pg_catalog.min(inst.due_date) AS oldest_due
                  FROM inst WHERE inst.balance > 0 AND inst.due_date < v_today
                 GROUP BY inst.customer_id
                 ORDER BY pg_catalog.sum(inst.balance) DESC LIMIT 20) g
          JOIN public.customer c ON c.id = g.customer_id), '[]'::jsonb),
      'cashback', pg_catalog.jsonb_build_object(
        'earned', pg_catalog.jsonb_build_object(
          'current', (SELECT COALESCE(pg_catalog.sum(cb.amount), 0) FROM cb WHERE cb.kind = 'earn' AND cb.day >= p_from),
          'previous', (SELECT COALESCE(pg_catalog.sum(cb.amount), 0) FROM cb WHERE cb.kind = 'earn' AND cb.day < p_from)),
        'used', pg_catalog.jsonb_build_object(
          'current', (SELECT COALESCE(pg_catalog.sum(cb.amount), 0) FROM cb WHERE cb.kind = 'use' AND cb.status = 'confirmed' AND cb.day >= p_from),
          'previous', (SELECT COALESCE(pg_catalog.sum(cb.amount), 0) FROM cb WHERE cb.kind = 'use' AND cb.status = 'confirmed' AND cb.day < p_from)),
        'expired', pg_catalog.jsonb_build_object(
          'current', (SELECT COALESCE(pg_catalog.sum(cb.amount), 0) FROM cb WHERE cb.kind = 'expire' AND cb.day >= p_from),
          'previous', (SELECT COALESCE(pg_catalog.sum(cb.amount), 0) FROM cb WHERE cb.kind = 'expire' AND cb.day < p_from)),
        -- Saldo dos clientes que ganharam nas filiais mostradas (o saldo vale na rede toda).
        'balance', (
          SELECT COALESCE(pg_catalog.sum((app.cashback_balance(x.customer_id) ->> 'available')::numeric
                                          + (app.cashback_balance(x.customer_id) ->> 'waiting')::numeric), 0)
            FROM (SELECT DISTINCT e.customer_id FROM public.cashback_entry e
                   WHERE e.economic_group_id = v_group AND e.deleted_at IS NULL AND e.kind = 'earn' AND e.branch_id = ANY (v_credit)) x))
    ) INTO v_credit_json;
  END IF;

  RETURN pg_catalog.jsonb_build_object(
    'period', pg_catalog.jsonb_build_object('from', p_from, 'to', p_to),
    'previous', pg_catalog.jsonb_build_object('from', v_prev_from, 'to', v_prev_to),
    'today', v_today,
    'payables', v_payables,
    'credit', v_credit_json);
END;
$$;

-- Despesas: a despesa fica paga quando as baixas cobrem o valor a pagar das parcelas.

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

-- Lançamento da despesa: cada parcela pode ter desconto, acréscimo e taxa de boleto (bankFee).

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

-- Valor ajustado da despesa (programada ou pela fatura recebida): o título novo leva os ajustes.
CREATE OR REPLACE FUNCTION app.apply_expense_amount(p_expense public.expense, p_title public.purchase_payable, p_amount numeric, p_due date) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  UPDATE public.expense SET amount = p_amount, amount_pending = false WHERE id = p_expense.id;
  IF p_amount = p_expense.amount AND p_due = p_title.due_date THEN
    RETURN;
  END IF;
  -- Rateio: os mesmos percentuais sobre o valor novo; a última filial fica com a sobra.
  UPDATE public.expense_allocation t SET amount = n.amount
    FROM (SELECT a.id,
                 CASE WHEN a.ord = pg_catalog.max(a.ord) OVER ()
                      THEN p_amount - COALESCE(pg_catalog.sum(a.rounded) OVER (ORDER BY a.ord ROWS BETWEEN UNBOUNDED PRECEDING AND 1 PRECEDING), 0)
                      ELSE a.rounded END AS amount
            FROM (SELECT x.id, pg_catalog.row_number() OVER (ORDER BY x.created_at, x.id) AS ord,
                         pg_catalog.round(p_amount * x.percent / 100, 2) AS rounded
                    FROM public.expense_allocation x WHERE x.expense_id = p_expense.id AND x.deleted_at IS NULL) a) n
   WHERE t.id = n.id AND t.amount IS DISTINCT FROM n.amount;
  -- O título não muda de valor nem de vencimento: o antigo sai e entra o novo.
  UPDATE public.purchase_payable SET deleted_at = pg_catalog.now() WHERE id = p_title.id;
  -- Desconto, acréscimo e taxa do título continuam; o desconto que zeraria o valor novo não passa.
  INSERT INTO public.purchase_payable (economic_group_id, branch_id, expense_id, supplier_id, line, number, due_date, amount, discount, surcharge, bank_fee)
  VALUES (p_title.economic_group_id, p_title.branch_id, p_expense.id, p_title.supplier_id, p_title.line, p_title.number, p_due, p_amount,
          CASE WHEN p_amount - p_title.discount + p_title.surcharge + p_title.bank_fee > 0 THEN p_title.discount ELSE 0 END,
          p_title.surcharge, p_title.bank_fee);
END;
$$;

-- Contas a pagar da nota: cada título pode ter desconto, acréscimo e taxa de boleto (bank_fee).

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
BEGIN
  PERFORM app.require_purchase_permission('purchases.post', v_invoice.branch_id);
  IF v_invoice.status <> 'review' THEN
    RAISE EXCEPTION 'Esta nota não pode ser lançada.'
      USING ERRCODE = 'FA938', DETAIL = pg_catalog.format('purchase_invoice %s em %s.', v_invoice.id, v_invoice.status);
  END IF;
  -- O que a nota gera de financeiro: o total menos os itens de operação sem financeiro.
  v_base := app.purchase_payable_base(v_invoice);
  SELECT * INTO v_suggestion FROM app.purchase_payable_suggestion(v_invoice);
  v_titles := COALESCE(p_titles, v_suggestion.titles);
  -- Títulos: lista de 1 a 120, cada um com vencimento (data) e valor positivo de até 2 casas.
  -- Só a nota que não gera financeiro é confirmada sem título.
  IF pg_catalog.jsonb_typeof(v_titles) <> 'array' OR pg_catalog.jsonb_array_length(v_titles) > 120
     OR (pg_catalog.jsonb_array_length(v_titles) = 0 AND v_base > 0) THEN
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

  -- Confirmação anterior (nota estornada): sai com os títulos dela.
  UPDATE public.purchase_payable p SET deleted_at = pg_catalog.now()
   WHERE p.invoice_id = v_invoice.id AND p.deleted_at IS NULL;
  UPDATE public.purchase_payable_confirmation c SET deleted_at = pg_catalog.now()
   WHERE c.invoice_id = v_invoice.id AND c.deleted_at IS NULL;

  INSERT INTO public.purchase_payable_confirmation (
    economic_group_id, branch_id, invoice_id, source, edited, invoice_total, payable_total, confirmed_by
  ) VALUES (
    v_invoice.economic_group_id, v_invoice.branch_id, v_invoice.id, v_suggestion.source,
    p_titles IS NOT NULL AND p_titles <> v_suggestion.titles, v_base, v_total, app.current_user_id()
  ) RETURNING id INTO v_confirmation_id;
  INSERT INTO public.purchase_payable (
    economic_group_id, branch_id, invoice_id, confirmation_id, supplier_id, line, number, due_date, amount, discount, surcharge, bank_fee)
  SELECT v_invoice.economic_group_id, v_invoice.branch_id, v_invoice.id, v_confirmation_id, v_invoice.supplier_id,
         t.ordinality, NULLIF(pg_catalog.btrim(t.value ->> 'number'), ''), (t.value ->> 'due_date')::date, (t.value ->> 'amount')::numeric,
         app.payable_adjustment(t.value -> 'discount'), app.payable_adjustment(t.value -> 'surcharge'), app.payable_adjustment(t.value -> 'bank_fee')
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
          pg_catalog.jsonb_build_object('source', v_suggestion.source, 'edited', p_titles IS NOT NULL AND p_titles <> v_suggestion.titles,
                                        'titles', pg_catalog.jsonb_array_length(v_titles), 'payable_total', v_total,
                                        'invoice_total', v_base, 'difference', v_total - v_base),
          app.current_user_id());

  PERFORM app.post_purchase_invoice(v_invoice.id);
  RETURN pg_catalog.jsonb_build_object('payable_total', v_total, 'difference', v_total - v_base, 'status', 'posted');
END;
$$;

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
                   'line', p.line, 'number', p.number, 'due_date', p.due_date, 'amount', p.amount, 'status', p.status,
                   'discount', p.discount, 'surcharge', p.surcharge, 'bank_fee', p.bank_fee, 'amount_due', p.amount_due) ORDER BY p.line)
                  FROM public.purchase_payable p WHERE p.confirmation_id = v_confirmation.id AND p.deleted_at IS NULL), '[]'::jsonb),
      'apportionment', COALESCE((SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                   'item_number', it.item_number, 'description', it.description, 'value', app.purchase_item_value(it),
                   'adjustment', it.cost_adjustment) ORDER BY it.item_number)
                  FROM public.purchase_invoice_item it WHERE it.invoice_id = v_invoice.id AND it.deleted_at IS NULL), '[]'::jsonb))
    END);
END;
$$;

-- Muda o desconto, o acréscimo e a taxa de boleto de um título sem baixa. p_data: discount,
-- surcharge, bankFee (ausente vale 0) e reason (opcional). Quem: payables.pay, ou purchases.post
-- (título de nota) ou expenses.manage (título de despesa) na filial. Devolve os valores gravados.
CREATE FUNCTION app.set_payable_adjustments(p_payable_id uuid, p_data jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  d jsonb := COALESCE(p_data, '{}'::jsonb);
  v_payable public.purchase_payable;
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
  IF NOT (app.has_permission('payables.pay', v_payable.branch_id)
          OR (v_payable.invoice_id IS NOT NULL AND app.has_permission('purchases.post', v_payable.branch_id))
          OR (v_payable.expense_id IS NOT NULL AND app.has_permission('expenses.manage', v_payable.branch_id))) THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.'
      USING ERRCODE = 'FA002', DETAIL = pg_catalog.format('Ajuste do título %s na filial %s.', v_payable.id, v_payable.branch_id);
  END IF;
  IF v_payable.paid_principal > 0 THEN
    RAISE EXCEPTION 'Este título já tem baixa e não pode ser ajustado.' USING ERRCODE = 'FA344', DETAIL = pg_catalog.format('purchase_payable %s.', v_payable.id);
  END IF;
  IF pg_catalog.jsonb_typeof(d) <> 'object' OR (d ? 'reason' AND pg_catalog.jsonb_typeof(d -> 'reason') NOT IN ('string', 'null')) THEN
    RAISE EXCEPTION 'Os valores de desconto, acréscimo ou taxa de boleto do título são inválidos.' USING ERRCODE = 'FA343', DETAIL = 'Dados do ajuste.';
  END IF;
  v_discount := app.payable_adjustment(d -> 'discount');
  v_surcharge := app.payable_adjustment(d -> 'surcharge');
  v_fee := app.payable_adjustment(d -> 'bankFee');
  v_reason := NULLIF(pg_catalog.btrim(d ->> 'reason'), '');
  IF v_discount IS NULL OR v_surcharge IS NULL OR v_fee IS NULL OR v_payable.amount - v_discount + v_surcharge + v_fee <= 0
     OR pg_catalog.length(v_reason) > 300 THEN
    RAISE EXCEPTION 'Os valores de desconto, acréscimo ou taxa de boleto do título são inválidos.'
      USING ERRCODE = 'FA343', DETAIL = pg_catalog.format('Ajuste do título %s.', v_payable.id);
  END IF;

  -- Sem mudança, nada a registrar.
  IF (v_discount, v_surcharge, v_fee) IS DISTINCT FROM (v_payable.discount, v_payable.surcharge, v_payable.bank_fee) THEN
    UPDATE public.purchase_payable SET discount = v_discount, surcharge = v_surcharge, bank_fee = v_fee WHERE id = v_payable.id;
    INSERT INTO public.purchase_payable_adjustment (
      economic_group_id, branch_id, payable_id, previous_discount, previous_surcharge, previous_bank_fee,
      discount, surcharge, bank_fee, reason, user_id)
    VALUES (v_payable.economic_group_id, v_payable.branch_id, v_payable.id, v_payable.discount, v_payable.surcharge, v_payable.bank_fee,
            v_discount, v_surcharge, v_fee, v_reason, app.current_user_id());
  END IF;
  RETURN pg_catalog.jsonb_build_object(
    'discount', v_discount, 'surcharge', v_surcharge, 'bank_fee', v_fee, 'amount_due', v_payable.amount - v_discount + v_surcharge + v_fee);
END;
$$;

REVOKE ALL ON FUNCTION
  app.block_paid_payable_adjustment(), app.payable_adjustment(jsonb), app.set_payable_adjustments(uuid, jsonb)
FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.set_payable_adjustments(uuid, jsonb) TO farmaerp_app;

