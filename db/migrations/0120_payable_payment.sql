-- Up Migration

-- Baixa dos títulos a pagar das notas de entrada. Cada baixa guarda a data do pagamento, quanto do
-- título foi pago (principal), os juros, o desconto e a forma; o valor pago é principal + juros −
-- desconto. Baixa parcial deixa o título "parcial". O estorno não apaga a baixa: marca quem, quando e
-- por quê, e o título volta a ter o saldo. A situação do título (aberto, parcial, pago) e o total
-- baixado são mantidos pelo banco. Quem dá baixa e estorna: permissão payables.pay na filial.

ALTER TABLE purchase_payable DROP CONSTRAINT purchase_payable_status_check;
ALTER TABLE purchase_payable ADD CONSTRAINT purchase_payable_status_check CHECK (status IN ('open', 'partial', 'paid'));
ALTER TABLE purchase_payable
  ADD COLUMN paid_principal numeric(15, 2) NOT NULL DEFAULT 0 CONSTRAINT purchase_payable_paid_check CHECK (paid_principal >= 0 AND paid_principal <= amount),
  ADD COLUMN paid_at date,
  ADD CONSTRAINT purchase_payable_status_paid_check CHECK (
    (status = 'open') = (paid_principal = 0) AND (status = 'paid') = (paid_principal = amount) AND (status = 'paid') = (paid_at IS NOT NULL));

INSERT INTO permission (code, module, name) VALUES
  ('payables.pay', 'Financeiro', 'Dar baixa e estornar títulos a pagar');

CREATE TABLE purchase_payable_payment (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  branch_id uuid NOT NULL REFERENCES branch (id),
  payable_id uuid NOT NULL REFERENCES purchase_payable (id),
  paid_on date NOT NULL,
  principal numeric(15, 2) NOT NULL CONSTRAINT purchase_payable_payment_principal_check CHECK (principal > 0),
  interest numeric(15, 2) NOT NULL DEFAULT 0 CONSTRAINT purchase_payable_payment_interest_check CHECK (interest >= 0),
  discount numeric(15, 2) NOT NULL DEFAULT 0 CONSTRAINT purchase_payable_payment_discount_check CHECK (discount >= 0 AND discount <= principal),
  -- O que saiu do caixa ou do banco.
  paid_amount numeric(15, 2) GENERATED ALWAYS AS (principal + interest - discount) STORED,
  method text NOT NULL CONSTRAINT purchase_payable_payment_method_check CHECK (method IN (
    'boleto', 'pix', 'transfer', 'cash', 'card', 'check', 'debit', 'other')),
  note text CONSTRAINT purchase_payable_payment_note_check CHECK (btrim(note) <> '' AND length(note) <= 300),
  paid_by uuid NOT NULL REFERENCES user_account (id),
  reversed_at timestamptz,
  reversed_by uuid REFERENCES user_account (id),
  reversal_reason text CONSTRAINT purchase_payable_payment_reason_check CHECK (length(btrim(reversal_reason)) BETWEEN 5 AND 300),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid,
  CONSTRAINT purchase_payable_payment_reversal_check CHECK (
    (reversed_at IS NULL) = (reversed_by IS NULL) AND (reversed_at IS NULL) = (reversal_reason IS NULL))
);
CREATE INDEX purchase_payable_payment_payable_idx ON purchase_payable_payment (payable_id);
CREATE INDEX purchase_payable_payment_economic_group_id_idx ON purchase_payable_payment (economic_group_id, paid_on);
CREATE INDEX purchase_payable_payment_branch_id_idx ON purchase_payable_payment (branch_id);
CALL app.apply_table_standard('public.purchase_payable_payment');
-- A baixa não muda; o estorno só preenche os campos dele, uma vez.
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON purchase_payable_payment
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns(
    'economic_group_id', 'branch_id', 'payable_id', 'paid_on', 'principal', 'interest', 'discount', 'method', 'note', 'paid_by', 'deleted_at');
CREATE FUNCTION app.validate_payable_reversal() RETURNS trigger
LANGUAGE plpgsql
SET search_path = ''
AS $$
BEGIN
  IF OLD.reversed_at IS NOT NULL AND (NEW.reversed_at IS DISTINCT FROM OLD.reversed_at OR NEW.reversed_by IS DISTINCT FROM OLD.reversed_by
       OR NEW.reversal_reason IS DISTINCT FROM OLD.reversal_reason) THEN
    RAISE EXCEPTION 'Esta baixa já foi estornada.' USING ERRCODE = 'FA660', DETAIL = pg_catalog.format('purchase_payable_payment %s.', OLD.id);
  END IF;
  RETURN NEW;
END;
$$;
CREATE TRIGGER validate_payable_reversal BEFORE UPDATE ON purchase_payable_payment
  FOR EACH ROW EXECUTE FUNCTION app.validate_payable_reversal();
CREATE POLICY purchase_payable_payment_select ON purchase_payable_payment FOR SELECT TO farmaerp_app
  USING (economic_group_id = (SELECT app.current_user_group()) AND branch_id = ANY (app.allowed_branch_ids()));
CREATE VIEW v_purchase_payable_payment WITH (security_invoker = true) AS SELECT * FROM purchase_payable_payment WHERE deleted_at IS NULL;
GRANT SELECT ON purchase_payable_payment, v_purchase_payable_payment TO farmaerp_app;

-- O título acompanha as baixas que valem: total baixado, situação e o dia em que ficou pago.
CREATE FUNCTION app.sync_payable_paid() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_paid numeric;
  v_last date;
  v_amount numeric;
BEGIN
  SELECT p.amount INTO v_amount FROM public.purchase_payable p WHERE p.id = NEW.payable_id FOR UPDATE;
  SELECT COALESCE(pg_catalog.sum(x.principal), 0), pg_catalog.max(x.paid_on) INTO v_paid, v_last
    FROM public.purchase_payable_payment x
   WHERE x.payable_id = NEW.payable_id AND x.reversed_at IS NULL AND x.deleted_at IS NULL;
  IF v_paid > v_amount THEN
    RAISE EXCEPTION 'Os dados da baixa são inválidos.' USING ERRCODE = 'FA659', DETAIL = pg_catalog.format('purchase_payable %s.', NEW.payable_id);
  END IF;
  UPDATE public.purchase_payable
     SET paid_principal = v_paid,
         status = CASE WHEN v_paid = 0 THEN 'open' WHEN v_paid = v_amount THEN 'paid' ELSE 'partial' END,
         paid_at = CASE WHEN v_paid = v_amount THEN v_last END
   WHERE id = NEW.payable_id;
  RETURN NULL;
END;
$$;
REVOKE ALL ON FUNCTION app.sync_payable_paid() FROM PUBLIC;
CREATE TRIGGER sync_payable_paid AFTER INSERT OR UPDATE OF reversed_at ON purchase_payable_payment
  FOR EACH ROW EXECUTE FUNCTION app.sync_payable_paid();

-- Título com baixa não sai da nota (a nota confirmada de novo apagaria o que já foi pago).
CREATE FUNCTION app.keep_paid_payable() RETURNS trigger
LANGUAGE plpgsql
SET search_path = ''
AS $$
BEGIN
  IF OLD.deleted_at IS NULL AND NEW.deleted_at IS NOT NULL AND OLD.paid_principal > 0 THEN
    RAISE EXCEPTION 'Há títulos desta nota já baixados.' USING ERRCODE = 'FA658', DETAIL = pg_catalog.format('purchase_payable %s.', OLD.id);
  END IF;
  RETURN NEW;
END;
$$;
CREATE TRIGGER keep_paid_payable BEFORE UPDATE OF deleted_at ON purchase_payable
  FOR EACH ROW EXECUTE FUNCTION app.keep_paid_payable();

-- Dá baixa num título. p_data: paidOn (aaaa-mm-dd, até hoje), principal, interest, discount, method, note.
CREATE FUNCTION app.pay_payable(p_payable_id uuid, p_data jsonb) RETURNS uuid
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
     OR v_principal > v_payable.amount - v_payable.paid_principal THEN
    RAISE EXCEPTION 'Os dados da baixa são inválidos.' USING ERRCODE = 'FA659',
      DETAIL = pg_catalog.format('Baixa de %s no título %s (saldo %s).', v_principal, v_payable.id, v_payable.amount - v_payable.paid_principal);
  END IF;
  INSERT INTO public.purchase_payable_payment (
    economic_group_id, branch_id, payable_id, paid_on, principal, interest, discount, method, note, paid_by)
  VALUES (v_payable.economic_group_id, v_payable.branch_id, v_payable.id, v_paid_on, v_principal, v_interest, v_discount,
          p_data ->> 'method', NULLIF(pg_catalog.btrim(p_data ->> 'note'), ''), app.current_user_id())
  RETURNING id INTO v_id;
  RETURN v_id;
END;
$$;

-- Estorna uma baixa (o título volta a ter o saldo). O motivo fica guardado.
CREATE FUNCTION app.reverse_payable_payment(p_payment_id uuid, p_reason text) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_payment public.purchase_payable_payment;
BEGIN
  SELECT * INTO v_payment FROM public.purchase_payable_payment x
   WHERE x.id = p_payment_id AND x.economic_group_id = app.current_user_group() AND x.deleted_at IS NULL
   FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.' USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('purchase_payable_payment %s.', p_payment_id);
  END IF;
  IF NOT app.has_permission('payables.pay', v_payment.branch_id) THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.'
      USING ERRCODE = 'FA002', DETAIL = pg_catalog.format('payables.pay na filial %s.', v_payment.branch_id);
  END IF;
  IF p_reason IS NULL OR pg_catalog.length(pg_catalog.btrim(p_reason)) NOT BETWEEN 5 AND 300 THEN
    RAISE EXCEPTION 'Informe o motivo desta ação.' USING ERRCODE = 'FA302', DETAIL = 'Estorno da baixa sem motivo.';
  END IF;
  UPDATE public.purchase_payable_payment
     SET reversed_at = pg_catalog.clock_timestamp(), reversed_by = app.current_user_id(), reversal_reason = pg_catalog.btrim(p_reason)
   WHERE id = v_payment.id;
END;
$$;

-- Títulos para a tela de contas a pagar: filtro por filial, fornecedor, situação e vencimento.
-- p_filters: branch, supplier, status (open: em aberto ou parcial; overdue: vencido com saldo; paid;
-- all), from, to (vencimento). Quem vê: purchases.view ou payables.pay na filial.
CREATE FUNCTION app.payables(p_filters jsonb) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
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
               'invoice_number', i.number, 'invoice_series', i.series, 'supplier_id', p.supplier_id,
               'supplier_name', COALESCE(s.trade_name, s.legal_name, i.emitter_name), 'line', p.line, 'number', p.number,
               'due_date', p.due_date, 'amount', p.amount, 'paid', p.paid_principal, 'balance', p.amount - p.paid_principal,
               'status', p.status, 'paid_at', p.paid_at, 'overdue', p.status <> 'paid' AND p.due_date < v_today,
               'can_pay', app.has_permission('payables.pay', p.branch_id),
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
               WHERE p0.economic_group_id = app.current_user_group() AND p0.deleted_at IS NULL
                 AND p0.branch_id = ANY (app.allowed_branch_ids())
                 AND (app.has_permission('purchases.view', p0.branch_id) OR app.has_permission('payables.pay', p0.branch_id))
                 AND (f_branch IS NULL OR p0.branch_id = f_branch)
                 AND (f_supplier IS NULL OR p0.supplier_id = f_supplier)
                 AND (f_from IS NULL OR p0.due_date >= f_from) AND (f_to IS NULL OR p0.due_date <= f_to)
                 AND CASE f_status WHEN 'open' THEN p0.status <> 'paid'
                                   WHEN 'overdue' THEN p0.status <> 'paid' AND p0.due_date < v_today
                                   WHEN 'paid' THEN p0.status = 'paid'
                                   ELSE true END
               ORDER BY p0.due_date, p0.id LIMIT 500) p
        JOIN public.branch b ON b.id = p.branch_id
        JOIN public.purchase_invoice i ON i.id = p.invoice_id
        LEFT JOIN public.supplier s ON s.id = p.supplier_id), '[]'::jsonb));
END;
$$;

REVOKE ALL ON FUNCTION app.pay_payable(uuid, jsonb), app.reverse_payable_payment(uuid, text), app.payables(jsonb) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.pay_payable(uuid, jsonb), app.reverse_payable_payment(uuid, text), app.payables(jsonb) TO farmaerp_app;
