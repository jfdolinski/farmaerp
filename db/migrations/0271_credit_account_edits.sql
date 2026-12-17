-- Up Migration

-- Crediário (pedido de 17/12):
--  * Bloqueio por atraso com 0 dias = desligado (o cliente em atraso continua comprando).
--  * Alterar o vencimento de uma parcela em aberto (credit.change_due). Multa e juros passam a
--    contar do vencimento novo. Fica no histórico da conta com o vencimento antigo e o motivo.
--  * Reparcelar (credit.renegotiate): junta parcelas em aberto, com a multa e os juros de hoje
--    (o valor pode ser editado), e divide em parcelas novas com vencimentos novos. As antigas não
--    são apagadas: ficam quitadas por um abatimento do reparcelamento (credit_allocation sem
--    recebimento), então saldo, limite, score, bloqueio, painel e PDV param de contá-las sem
--    mudar nenhuma conta. O cancelamento da venda reparcelada fica bloqueado como o da venda com
--    parcela paga.
--  * Débito avulso (credit.debit): dívida nova na conta, com valor, vencimento e motivo.
-- Na retaguarda (conta do cliente) e no PDV (tela de recebimento, com internet). Nenhum perfil
-- recebe as permissões novas por padrão.

INSERT INTO permission (code, module, name) VALUES
  ('credit.change_due', 'Crediário', 'Alterar o vencimento de parcelas do crediário'),
  ('credit.renegotiate', 'Crediário', 'Reparcelar o crediário do cliente'),
  ('credit.debit', 'Crediário', 'Lançar débito avulso no crediário do cliente');

-- 0 dias: o bloqueio por atraso fica desligado.
ALTER TABLE public.credit_policy DROP CONSTRAINT credit_policy_block_check;
ALTER TABLE public.credit_policy
  ADD CONSTRAINT credit_policy_block_check CHECK (block_after_days >= 0);

-- Reparcelamento ou débito avulso: a origem das parcelas que não vêm de venda.
CREATE TABLE credit_operation (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  account_id uuid NOT NULL REFERENCES credit_account (id),
  -- Onde foi feito: a filial da conta (retaguarda) ou a do terminal (PDV).
  branch_id uuid NOT NULL REFERENCES branch (id),
  terminal_id uuid REFERENCES terminal (id),
  kind text NOT NULL CONSTRAINT credit_operation_kind_check CHECK (kind IN ('renegotiation', 'debit')),
  -- Valor da dívida nova (soma das parcelas novas).
  amount numeric(12, 2) NOT NULL CONSTRAINT credit_operation_amount_check CHECK (amount > 0),
  reason text NOT NULL CONSTRAINT credit_operation_reason_check CHECK (pg_catalog.length(pg_catalog.btrim(reason)) BETWEEN 1 AND 500),
  -- Reparcelamento: as parcelas antigas com valor, multa e juros no dia, e o total calculado.
  detail jsonb NOT NULL DEFAULT '{}'::jsonb,
  created_by uuid NOT NULL REFERENCES user_account (id),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid
);
CREATE INDEX credit_operation_account_idx ON credit_operation (account_id, created_at);
CREATE INDEX credit_operation_economic_group_id_idx ON credit_operation (economic_group_id);
CREATE INDEX credit_operation_branch_idx ON credit_operation (branch_id);
CREATE INDEX credit_operation_terminal_idx ON credit_operation (terminal_id);
CREATE INDEX credit_operation_created_by_idx ON credit_operation (created_by);
CALL app.apply_table_standard('public.credit_operation');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON credit_operation
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns(
    'economic_group_id', 'account_id', 'branch_id', 'terminal_id', 'kind', 'amount', 'reason', 'detail', 'created_by', 'deleted_at'
  );
-- Como as parcelas: só pelas funções do crediário.
CREATE POLICY credit_operation_select ON credit_operation FOR SELECT TO farmaerp_app USING (false);
CREATE VIEW v_credit_operation WITH (security_invoker = true) AS
  SELECT * FROM credit_operation WHERE deleted_at IS NULL;

-- A parcela vem da venda daqui, da venda do sistema anterior ou de um reparcelamento/débito.
ALTER TABLE credit_installment ADD COLUMN operation_id uuid REFERENCES credit_operation (id);
ALTER TABLE credit_installment DROP CONSTRAINT credit_installment_source_check;
ALTER TABLE credit_installment ADD CONSTRAINT credit_installment_source_check CHECK (
  (sale_id IS NOT NULL AND sale_payment_id IS NOT NULL AND legacy_sale_id IS NULL AND operation_id IS NULL)
  OR (sale_id IS NULL AND sale_payment_id IS NULL AND legacy_sale_id IS NOT NULL AND operation_id IS NULL)
  OR (sale_id IS NULL AND sale_payment_id IS NULL AND legacy_sale_id IS NULL AND operation_id IS NOT NULL)
);
CREATE UNIQUE INDEX credit_installment_operation_key ON credit_installment (operation_id, number)
  WHERE operation_id IS NOT NULL AND deleted_at IS NULL;
-- O vencimento pode mudar (só pela função, que registra o antigo no histórico da conta).
DROP TRIGGER block_immutable_columns ON credit_installment;
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON credit_installment
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns(
    'economic_group_id', 'account_id', 'sale_id', 'sale_payment_id', 'legacy_sale_id', 'operation_id', 'branch_id',
    'dependent_id', 'number', 'amount', 'deleted_at'
  );
-- Vencimento novo: o cliente desce de novo para os terminais.
CREATE TRIGGER track_sync_change_due AFTER UPDATE OF due_date ON credit_installment
  FOR EACH ROW WHEN (NEW.due_date IS DISTINCT FROM OLD.due_date) EXECUTE FUNCTION app.track_credit_change();

CREATE OR REPLACE FUNCTION app.validate_credit_installment() RETURNS trigger
LANGUAGE plpgsql
SET search_path = ''
AS $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM public.credit_account a WHERE a.id = NEW.account_id AND a.economic_group_id = NEW.economic_group_id)
     OR (NEW.sale_id IS NOT NULL AND NOT EXISTS (
       SELECT 1 FROM public.sale_payment p JOIN public.sale s ON s.id = p.sale_id
        WHERE p.id = NEW.sale_payment_id AND p.method = 'store_credit' AND s.id = NEW.sale_id
          AND s.economic_group_id = NEW.economic_group_id
     ))
     OR (NEW.legacy_sale_id IS NOT NULL AND NOT EXISTS (
       SELECT 1 FROM public.legacy_credit_sale l
        WHERE l.id = NEW.legacy_sale_id AND l.economic_group_id = NEW.economic_group_id AND l.branch_id = NEW.branch_id
     ))
     OR (NEW.operation_id IS NOT NULL AND NOT EXISTS (
       SELECT 1 FROM public.credit_operation o
        WHERE o.id = NEW.operation_id AND o.account_id = NEW.account_id AND o.economic_group_id = NEW.economic_group_id
     )) THEN
    RAISE EXCEPTION 'Um dos itens informados não foi encontrado.'
      USING ERRCODE = 'FA004', DETAIL = 'Parcela fora da conta ou da venda.';
  END IF;
  RETURN NEW;
END;
$$;

-- Abatimento: de um recebimento (payment_id) ou do reparcelamento que quitou a parcela (operation_id).
ALTER TABLE credit_allocation ALTER COLUMN payment_id DROP NOT NULL;
ALTER TABLE credit_allocation ADD COLUMN operation_id uuid REFERENCES credit_operation (id);
ALTER TABLE credit_allocation ADD CONSTRAINT credit_allocation_source_check
  CHECK ((payment_id IS NULL) <> (operation_id IS NULL));
CREATE UNIQUE INDEX credit_allocation_operation_key ON credit_allocation (operation_id, installment_id)
  WHERE operation_id IS NOT NULL AND deleted_at IS NULL;
DROP TRIGGER block_immutable_columns ON credit_allocation;
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON credit_allocation
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns(
    'economic_group_id', 'payment_id', 'operation_id', 'installment_id', 'received_on', 'fee', 'interest', 'principal',
    'interest_open_after', 'accrued_on', 'deleted_at'
  );
CREATE OR REPLACE VIEW v_credit_allocation WITH (security_invoker = true) AS
  SELECT * FROM credit_allocation WHERE deleted_at IS NULL;
CREATE OR REPLACE VIEW v_credit_installment WITH (security_invoker = true) AS
  SELECT * FROM credit_installment WHERE deleted_at IS NULL;

-- Histórico da conta: vencimento alterado, reparcelamento e débito avulso.
ALTER TABLE credit_account_event DROP CONSTRAINT credit_account_event_kind_check;
ALTER TABLE credit_account_event ADD CONSTRAINT credit_account_event_kind_check
  CHECK (kind IN ('opened', 'limit', 'blocked', 'unblocked', 'terms', 'due_date', 'renegotiation', 'debit'));

-- Resumo da conta: com o bloqueio em 0 dias, o atraso não bloqueia.
CREATE OR REPLACE FUNCTION app.credit_summary(p_account public.credit_account, p_at date) RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  WITH policy AS (SELECT app.credit_policy_json(p_account.home_branch_id) AS value),
  positions AS (
    SELECT (s.value ->> 'due_date')::date AS due_date, app.credit_position(s.value, p_at, policy.value) AS position
      FROM pg_catalog.jsonb_array_elements(app.credit_states(p_account.id)) s, policy
  ),
  totals AS (
    SELECT COALESCE(pg_catalog.sum((p.position ->> 'principal')::numeric), 0) AS principal,
           COALESCE(pg_catalog.sum((p.position ->> 'fee')::numeric + (p.position ->> 'interest')::numeric), 0) AS charges,
           COALESCE(pg_catalog.sum((p.position ->> 'principal')::numeric) FILTER (WHERE p.due_date < p_at), 0) AS overdue,
           pg_catalog.min(p.due_date) FILTER (WHERE p.due_date < p_at) AS oldest_due
      FROM positions p
  )
  SELECT pg_catalog.jsonb_build_object(
    'principal_open', t.principal, 'charges_open', t.charges, 'total_open', t.principal + t.charges,
    'available', GREATEST(p_account.credit_limit - t.principal, 0), 'overdue_principal', t.overdue,
    'oldest_due', t.oldest_due, 'overdue_days', COALESCE(p_at - t.oldest_due, 0),
    'blocked_by_overdue', (policy.value ->> 'block_after_days')::integer > 0
                          AND COALESCE(p_at - t.oldest_due, 0) > (policy.value ->> 'block_after_days')::integer
  )
    FROM totals t, policy
$$;

-- Parcelas em aberto: sale_id é a venda daqui, a do sistema anterior ou o reparcelamento/débito
-- (o PDV só agrupa por ele).
CREATE OR REPLACE FUNCTION app.credit_states(p_account_id uuid) RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
           'id', i.id, 'sale_id', COALESCE(i.sale_id, i.legacy_sale_id, i.operation_id), 'number', i.number,
           'due_date', i.due_date, 'amount', i.amount,
           'principal_open', i.amount - COALESCE(paid.principal, 0),
           'fee_base', i.amount - COALESCE(paid.principal_by_due, 0),
           'fee_paid', COALESCE(paid.fee, 0),
           'interest_open', COALESCE(last_accrual.interest_open_after, 0),
           'accrued_until', COALESCE(last_accrual.accrued_on, i.due_date)
         ) ORDER BY i.due_date, i.number, i.id), '[]'::jsonb)
    FROM public.credit_installment i
    LEFT JOIN LATERAL (
      SELECT pg_catalog.sum(al.principal) AS principal,
             pg_catalog.sum(al.principal) FILTER (WHERE al.received_on <= i.due_date) AS principal_by_due,
             pg_catalog.sum(al.fee) AS fee
        FROM public.credit_allocation al WHERE al.installment_id = i.id AND al.deleted_at IS NULL
    ) paid ON true
    LEFT JOIN LATERAL (
      SELECT al.accrued_on, al.interest_open_after
        FROM public.credit_allocation al
       WHERE al.installment_id = i.id AND al.accrued_on IS NOT NULL AND al.deleted_at IS NULL
       ORDER BY al.accrued_on DESC, al.created_at DESC, al.id DESC
       LIMIT 1
    ) last_accrual ON true
   WHERE i.account_id = p_account_id AND i.deleted_at IS NULL
     AND i.amount - COALESCE(paid.principal, 0) > 0
$$;

-- Vendas com parcela em aberto, com os produtos; as do sistema anterior com o código "NF 1234";
-- reparcelamento e débito avulso com o motivo no lugar do produto.
CREATE OR REPLACE FUNCTION app.credit_open_sales(p_account_id uuid) RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  WITH open_ids AS (
    SELECT DISTINCT (st ->> 'sale_id')::uuid AS id FROM pg_catalog.jsonb_array_elements(app.credit_states(p_account_id)) st
  ),
  sales AS (
    SELECT s.id, s.code, s.sold_at, b.name AS branch_name,
           (SELECT pg_catalog.count(*) FROM public.credit_installment ci
             WHERE ci.sale_id = s.id AND ci.account_id = p_account_id AND ci.deleted_at IS NULL) AS installment_count,
           COALESCE((
             SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                      'line', si.line, 'product_id', si.product_id, 'name', p.display_name,
                      'quantity', si.quantity, 'total', si.total) ORDER BY si.line)
               FROM public.sale_item si JOIN public.product p ON p.id = si.product_id
              WHERE si.sale_id = s.id AND si.deleted_at IS NULL), '[]'::jsonb) AS items
      FROM public.sale s
      JOIN public.branch b ON b.id = s.branch_id
     WHERE s.id IN (SELECT id FROM open_ids)
    UNION ALL
    SELECT l.id, 'NF ' || l.note_number, l.issued_at, b.name, 1,
           COALESCE((
             SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                      'line', li.line, 'product_id', li.product_id,
                      'name', COALESCE(p.display_name, 'Produto do sistema anterior (código ' || li.legacy_product_code || ')'),
                      'quantity', li.quantity, 'total', li.total) ORDER BY li.line)
               FROM public.legacy_credit_sale_item li LEFT JOIN public.product p ON p.id = li.product_id
              WHERE li.legacy_sale_id = l.id AND li.deleted_at IS NULL), '[]'::jsonb)
      FROM public.legacy_credit_sale l
      JOIN public.branch b ON b.id = l.branch_id
     WHERE l.id IN (SELECT id FROM open_ids)
    UNION ALL
    SELECT o.id, CASE o.kind WHEN 'renegotiation' THEN 'Reparcelamento' ELSE 'Débito avulso' END, o.created_at, b.name,
           (SELECT pg_catalog.count(*) FROM public.credit_installment ci
             WHERE ci.operation_id = o.id AND ci.deleted_at IS NULL),
           pg_catalog.jsonb_build_array(pg_catalog.jsonb_build_object(
             'line', 1, 'product_id', NULL, 'name', o.reason, 'quantity', 1, 'total', o.amount))
      FROM public.credit_operation o
      JOIN public.branch b ON b.id = o.branch_id
     WHERE o.id IN (SELECT id FROM open_ids)
  )
  SELECT COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
           'sale_id', s.id, 'code', s.code, 'sold_at', s.sold_at, 'branch_name', s.branch_name,
           'installment_count', s.installment_count, 'items', s.items
         ) ORDER BY s.sold_at, s.id), '[]'::jsonb)
    FROM sales s
$$;

-- Crediário do cliente na retaguarda. A situação de hoje de cada parcela é calculada uma vez só
-- (antes, para cada parcela, a conta inteira era recalculada). Parcelas de reparcelamento e de
-- débito avulso mostram a origem; as reparceladas aparecem marcadas. Diz o que a pessoa pode fazer.
CREATE OR REPLACE FUNCTION app.credit_account_detail(p_customer_id uuid) RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT CASE WHEN a.id IS NULL THEN pg_catalog.jsonb_build_object(
           'account', NULL,
           'can_open', EXISTS (
             SELECT 1 FROM public.branch b JOIN public.company co ON co.id = b.company_id
              WHERE co.economic_group_id = c.economic_group_id AND b.deleted_at IS NULL
                AND app.has_permission('credit.manage', b.id)),
           'suggested_limits', (
             SELECT COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                      'branch_id', b.id, 'branch_name', b.name,
                      'suggested_limit', app.credit_suggested_limit(c.id, b.id)) ORDER BY b.name), '[]'::jsonb)
               FROM public.branch b JOIN public.company co ON co.id = b.company_id
              WHERE co.economic_group_id = c.economic_group_id AND b.deleted_at IS NULL
                AND app.has_permission('credit.manage', b.id))
         ) ELSE pg_catalog.jsonb_build_object(
           'account', pg_catalog.jsonb_build_object(
             'id', a.id, 'home_branch_id', a.home_branch_id, 'home_branch_name', hb.name, 'credit_limit', a.credit_limit,
             'status', a.status, 'terms', app.credit_terms(a), 'created_at', a.created_at),
           'can_manage', app.has_permission('credit.manage', a.home_branch_id),
           'can_change_due', app.has_permission('credit.change_due', a.home_branch_id),
           'can_renegotiate', app.has_permission('credit.renegotiate', a.home_branch_id),
           'can_debit', app.has_permission('credit.debit', a.home_branch_id),
           'today', app.credit_today(),
           'policy', cs.policy,
           'summary', app.credit_summary(a, app.credit_today()),
           'suggested_limit', app.credit_suggested_limit(c.id, a.home_branch_id),
           'installments', COALESCE((
             SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                      'id', i.id, 'sale_id', COALESCE(i.sale_id, i.legacy_sale_id, i.operation_id),
                      'legacy', i.legacy_sale_id IS NOT NULL,
                      'source', CASE WHEN i.sale_id IS NOT NULL THEN 'sale' WHEN i.legacy_sale_id IS NOT NULL THEN 'legacy'
                                     ELSE op.kind END,
                      'sale_code', COALESCE(s.code, 'NF ' || l.note_number,
                                            CASE op.kind WHEN 'renegotiation' THEN 'Reparcelamento' WHEN 'debit' THEN 'Débito avulso' END),
                      'sold_at', COALESCE(s.sold_at, l.issued_at, op.created_at),
                      'operation_reason', op.reason,
                      'branch_name', ib.name,
                      'dependent_name', d.name, 'number', i.number,
                      'count', CASE WHEN i.sale_payment_id IS NOT NULL THEN (
                                 SELECT pg_catalog.count(*) FROM public.credit_installment x
                                  WHERE x.sale_payment_id = i.sale_payment_id AND x.deleted_at IS NULL)
                                    WHEN i.operation_id IS NOT NULL THEN (
                                 SELECT pg_catalog.count(*) FROM public.credit_installment x
                                  WHERE x.operation_id = i.operation_id AND x.deleted_at IS NULL)
                                    ELSE 1 END,
                      'due_date', i.due_date, 'amount', i.amount,
                      'paid_principal', COALESCE(paid.principal, 0),
                      'paid_charges', COALESCE(paid.charges, 0),
                      'renegotiated', paid.renegotiated,
                      'position', cs.positions -> (i.id::text)
                    ) ORDER BY i.due_date, COALESCE(s.sold_at, l.issued_at, op.created_at), i.number)
               FROM public.credit_installment i
               LEFT JOIN public.sale s ON s.id = i.sale_id
               LEFT JOIN public.legacy_credit_sale l ON l.id = i.legacy_sale_id
               LEFT JOIN public.credit_operation op ON op.id = i.operation_id
               JOIN public.branch ib ON ib.id = i.branch_id
               LEFT JOIN public.customer_dependent d ON d.id = i.dependent_id
               LEFT JOIN LATERAL (
                 SELECT pg_catalog.sum(al.principal) FILTER (WHERE al.payment_id IS NOT NULL) AS principal,
                        pg_catalog.sum(al.fee + al.interest) AS charges,
                        pg_catalog.bool_or(al.operation_id IS NOT NULL) AS renegotiated
                   FROM public.credit_allocation al WHERE al.installment_id = i.id AND al.deleted_at IS NULL
               ) paid ON true
              WHERE i.account_id = a.id AND i.deleted_at IS NULL
           ), '[]'::jsonb),
           'payments', COALESCE((
             SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                      'id', p.id, 'received_at', p.received_at, 'branch_name', pb.name, 'received_by_name', ru.name,
                      'method', p.method, 'amount', p.amount, 'excess', p.excess,
                      'fee', COALESCE((SELECT pg_catalog.sum(al.fee) FROM public.credit_allocation al WHERE al.payment_id = p.id), 0),
                      'interest', COALESCE((SELECT pg_catalog.sum(al.interest) FROM public.credit_allocation al WHERE al.payment_id = p.id), 0),
                      'principal', COALESCE((SELECT pg_catalog.sum(al.principal) FROM public.credit_allocation al WHERE al.payment_id = p.id), 0)
                    ) ORDER BY p.received_at DESC, p.id DESC)
               FROM public.credit_payment p
               JOIN public.branch pb ON pb.id = p.branch_id
               JOIN public.user_account ru ON ru.id = p.received_by
              WHERE p.account_id = a.id AND p.deleted_at IS NULL
           ), '[]'::jsonb),
           'events', COALESCE((
             SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                      'kind', e.kind, 'old_limit', e.old_limit, 'new_limit', e.new_limit, 'suggested_limit', e.suggested_limit,
                      'detail', e.detail, 'reason', e.reason, 'changed_by_name', eu.name, 'created_at', e.created_at
                    ) ORDER BY e.created_at DESC, e.id DESC)
               FROM public.credit_account_event e JOIN public.user_account eu ON eu.id = e.changed_by
              WHERE e.account_id = a.id AND e.deleted_at IS NULL
           ), '[]'::jsonb),
           'dependents', COALESCE((
             SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                      'id', d.id, 'name', d.name, 'relationship', d.relationship, 'credit_allowed', d.credit_allowed
                    ) ORDER BY d.name, d.id)
               FROM public.customer_dependent d WHERE d.customer_id = c.id AND d.deleted_at IS NULL
           ), '[]'::jsonb)
         ) END
    FROM public.customer c
    LEFT JOIN public.credit_account a
      ON a.customer_id = c.id AND a.deleted_at IS NULL AND app.has_permission('credit.view', a.home_branch_id)
    LEFT JOIN public.branch hb ON hb.id = a.home_branch_id
    LEFT JOIN LATERAL (
      SELECT x.policy,
             (SELECT pg_catalog.jsonb_object_agg(st.value ->> 'id', app.credit_position(st.value, app.credit_today(), x.policy))
                FROM pg_catalog.jsonb_array_elements(app.credit_states(a.id)) st) AS positions
        FROM (SELECT app.credit_policy_json(a.home_branch_id) AS policy) x
       WHERE a.id IS NOT NULL
    ) cs ON true
   WHERE c.id = p_customer_id AND c.deleted_at IS NULL AND c.economic_group_id = app.current_user_group()
$$;

-- Motivo das alterações no crediário: obrigatório, até 500 caracteres.
CREATE FUNCTION app.credit_edit_reason(p_reason text) RETURNS text
LANGUAGE plpgsql IMMUTABLE
SET search_path = ''
AS $$
DECLARE
  note text := pg_catalog.btrim(COALESCE(p_reason, ''));
BEGIN
  IF note = '' OR pg_catalog.length(note) > 500 THEN
    RAISE EXCEPTION 'Informe o motivo desta ação.' USING ERRCODE = 'FA302', DETAIL = 'Motivo da alteração no crediário.';
  END IF;
  RETURN note;
END;
$$;

-- Vencimento novo (alteração, reparcelamento ou débito): de hoje até 5 anos.
CREATE FUNCTION app.credit_new_due(p_value text) RETURNS date
LANGUAGE plpgsql STABLE
SET search_path = ''
AS $$
DECLARE
  due date;
BEGIN
  IF p_value IS NULL OR p_value !~ '^\d{4}-\d{2}-\d{2}$' THEN
    RAISE EXCEPTION 'Confira o novo vencimento.' USING ERRCODE = 'FA349', DETAIL = 'Vencimento fora do formato.';
  END IF;
  BEGIN
    due := p_value::date;
  EXCEPTION WHEN datetime_field_overflow OR invalid_datetime_format THEN
    RAISE EXCEPTION 'Confira o novo vencimento.' USING ERRCODE = 'FA349', DETAIL = 'Vencimento impossível.';
  END;
  IF due < app.credit_today() OR due > app.credit_today() + 1826 THEN
    RAISE EXCEPTION 'Confira o novo vencimento.'
      USING ERRCODE = 'FA349', DETAIL = pg_catalog.format('Vencimento %s fora de hoje até 5 anos.', due);
  END IF;
  RETURN due;
END;
$$;

-- Altera o vencimento de uma parcela em aberto da conta. Multa e juros passam a contar do novo.
CREATE FUNCTION app.credit_change_due_apply(
  p_account public.credit_account, p_installment_id uuid, p_due_date text, p_reason text, p_user uuid
) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  note text := app.credit_edit_reason(p_reason);
  due date := app.credit_new_due(p_due_date);
  target public.credit_installment;
BEGIN
  SELECT i.* INTO target FROM public.credit_installment i
   WHERE i.id = p_installment_id AND i.account_id = p_account.id AND i.deleted_at IS NULL
   FOR UPDATE;
  IF NOT FOUND OR NOT EXISTS (
    SELECT 1 FROM pg_catalog.jsonb_array_elements(app.credit_states(p_account.id)) st WHERE (st.value ->> 'id')::uuid = target.id
  ) THEN
    RAISE EXCEPTION 'Esta parcela do crediário não está mais em aberto.'
      USING ERRCODE = 'FA348', DETAIL = pg_catalog.format('credit_installment %s.', p_installment_id);
  END IF;
  IF due = target.due_date THEN
    RAISE EXCEPTION 'Confira o novo vencimento.' USING ERRCODE = 'FA349', DETAIL = 'Vencimento igual ao atual.';
  END IF;
  UPDATE public.credit_installment SET due_date = due WHERE id = target.id;
  INSERT INTO public.credit_account_event (economic_group_id, account_id, kind, detail, reason, changed_by)
  VALUES (p_account.economic_group_id, p_account.id, 'due_date', pg_catalog.jsonb_build_object(
            'installment_id', target.id, 'number', target.number,
            'sale_id', COALESCE(target.sale_id, target.legacy_sale_id, target.operation_id),
            'old_due_date', target.due_date, 'new_due_date', due),
          note, p_user);
END;
$$;

-- Reparcela: junta as parcelas em aberto escolhidas (installment_ids), com a multa e os juros de
-- hoje, e divide em parcelas novas (installments: [{due_date, amount}], vencimentos crescentes).
-- expected_total: o total que a tela mostrou; se as parcelas mudaram desde então (outro caixa
-- recebeu, por exemplo), recusa. As antigas ficam quitadas pelo reparcelamento (não são apagadas).
CREATE FUNCTION app.credit_renegotiate_apply(
  p_account public.credit_account, p_data jsonb, p_user uuid, p_branch_id uuid, p_terminal_id uuid
) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  uuid_any constant text := '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$';
  note text := app.credit_edit_reason(p_data ->> 'reason');
  today date := app.credit_today();
  policy jsonb := app.credit_policy_json(p_account.home_branch_id);
  selected uuid[];
  chosen jsonb;
  original jsonb;
  item jsonb;
  due date;
  previous date;
  amount numeric;
  total numeric := 0;
  operation_id uuid;
  n integer := 0;
BEGIN
  IF pg_catalog.jsonb_typeof(p_data -> 'installment_ids') IS DISTINCT FROM 'array'
     OR pg_catalog.jsonb_array_length(p_data -> 'installment_ids') NOT BETWEEN 1 AND 500
     OR EXISTS (SELECT 1 FROM pg_catalog.jsonb_array_elements(p_data -> 'installment_ids') e
                 WHERE pg_catalog.jsonb_typeof(e.value) <> 'string' OR (e.value #>> '{}') !~ uuid_any) THEN
    RAISE EXCEPTION 'Esta parcela do crediário não está mais em aberto.'
      USING ERRCODE = 'FA348', DETAIL = 'Lista de parcelas do reparcelamento fora do formato.';
  END IF;
  SELECT pg_catalog.array_agg(DISTINCT (e.value #>> '{}')::uuid) INTO selected
    FROM pg_catalog.jsonb_array_elements(p_data -> 'installment_ids') e;
  -- Só as parcelas em aberto da conta, com a situação de hoje.
  SELECT COALESCE(pg_catalog.jsonb_agg(st.value || pg_catalog.jsonb_build_object('position', app.credit_position(st.value, today, policy))
                    ORDER BY (st.value ->> 'due_date'), st.value ->> 'id'), '[]'::jsonb)
    INTO chosen
    FROM pg_catalog.jsonb_array_elements(app.credit_states(p_account.id)) st
   WHERE (st.value ->> 'id')::uuid = ANY (selected);
  IF pg_catalog.jsonb_array_length(chosen) <> pg_catalog.cardinality(selected) THEN
    RAISE EXCEPTION 'Esta parcela do crediário não está mais em aberto.'
      USING ERRCODE = 'FA348', DETAIL = 'Parcela do reparcelamento fora da conta ou já quitada.';
  END IF;
  SELECT pg_catalog.jsonb_build_object(
           'principal', pg_catalog.sum((c.value -> 'position' ->> 'principal')::numeric),
           'fee', pg_catalog.sum((c.value -> 'position' ->> 'fee')::numeric),
           'interest', pg_catalog.sum((c.value -> 'position' ->> 'interest')::numeric))
    INTO original
    FROM pg_catalog.jsonb_array_elements(chosen) c;
  original := original || pg_catalog.jsonb_build_object('total',
    (original ->> 'principal')::numeric + (original ->> 'fee')::numeric + (original ->> 'interest')::numeric);
  IF pg_catalog.jsonb_typeof(p_data -> 'expected_total') IS DISTINCT FROM 'number'
     OR (p_data ->> 'expected_total')::numeric <> (original ->> 'total')::numeric THEN
    RAISE EXCEPTION 'Esta parcela do crediário não está mais em aberto.'
      USING ERRCODE = 'FA348', DETAIL = pg_catalog.format('Total mudou: tela %s, agora %s.', p_data ->> 'expected_total', original ->> 'total');
  END IF;

  -- Parcelas novas: de 1 a 24, valor com centavos, vencimentos de hoje em diante e crescentes.
  IF pg_catalog.jsonb_typeof(p_data -> 'installments') IS DISTINCT FROM 'array'
     OR pg_catalog.jsonb_array_length(p_data -> 'installments') NOT BETWEEN 1 AND 24 THEN
    RAISE EXCEPTION 'Confira as parcelas novas do reparcelamento.'
      USING ERRCODE = 'FA350', DETAIL = 'Quantidade de parcelas novas.';
  END IF;
  FOR item IN SELECT value FROM pg_catalog.jsonb_array_elements(p_data -> 'installments') LOOP
    IF pg_catalog.jsonb_typeof(item) <> 'object' OR pg_catalog.jsonb_typeof(item -> 'amount') IS DISTINCT FROM 'number'
       OR (item ->> 'amount')::numeric NOT BETWEEN 0.01 AND 9999999.99
       OR (item ->> 'amount')::numeric <> pg_catalog.round((item ->> 'amount')::numeric, 2) THEN
      RAISE EXCEPTION 'Confira as parcelas novas do reparcelamento.'
        USING ERRCODE = 'FA350', DETAIL = 'Valor de parcela nova.';
    END IF;
    due := app.credit_new_due(item ->> 'due_date');
    IF previous IS NOT NULL AND due <= previous THEN
      RAISE EXCEPTION 'Confira as parcelas novas do reparcelamento.'
        USING ERRCODE = 'FA350', DETAIL = 'Vencimentos das parcelas novas fora de ordem.';
    END IF;
    previous := due;
    total := total + (item ->> 'amount')::numeric;
  END LOOP;
  IF total > 9999999.99 THEN
    RAISE EXCEPTION 'Confira as parcelas novas do reparcelamento.' USING ERRCODE = 'FA350', DETAIL = 'Total acima do permitido.';
  END IF;

  INSERT INTO public.credit_operation (economic_group_id, account_id, branch_id, terminal_id, kind, amount, reason, detail, created_by)
  VALUES (p_account.economic_group_id, p_account.id, p_branch_id, p_terminal_id, 'renegotiation', total, note,
          pg_catalog.jsonb_build_object(
            'original', original,
            'installments', (SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                                      'id', c.value -> 'id', 'sale_id', c.value -> 'sale_id', 'number', c.value -> 'number',
                                      'due_date', c.value -> 'due_date', 'principal', c.value -> 'position' -> 'principal',
                                      'fee', c.value -> 'position' -> 'fee', 'interest', c.value -> 'position' -> 'interest'))
                               FROM pg_catalog.jsonb_array_elements(chosen) c)),
          p_user)
  RETURNING id INTO operation_id;

  -- As antigas: quitadas pelo reparcelamento (o valor em aberto; multa e juros ficam na dívida nova).
  INSERT INTO public.credit_allocation (
    economic_group_id, operation_id, installment_id, received_on, fee, interest, principal, interest_open_after, accrued_on
  )
  SELECT p_account.economic_group_id, operation_id, (c.value ->> 'id')::uuid, today, 0, 0,
         (c.value -> 'position' ->> 'principal')::numeric, 0, NULL
    FROM pg_catalog.jsonb_array_elements(chosen) c;

  FOR item IN SELECT value FROM pg_catalog.jsonb_array_elements(p_data -> 'installments') LOOP
    n := n + 1;
    amount := (item ->> 'amount')::numeric;
    INSERT INTO public.credit_installment (economic_group_id, account_id, operation_id, branch_id, number, due_date, amount)
    VALUES (p_account.economic_group_id, p_account.id, operation_id, p_branch_id, n, (item ->> 'due_date')::date, amount);
  END LOOP;

  INSERT INTO public.credit_account_event (economic_group_id, account_id, kind, detail, reason, changed_by)
  VALUES (p_account.economic_group_id, p_account.id, 'renegotiation', pg_catalog.jsonb_build_object(
            'operation_id', operation_id, 'old_count', pg_catalog.jsonb_array_length(chosen), 'new_count', n,
            'original_total', original -> 'total', 'total', total),
          note, p_user);
  RETURN operation_id;
END;
$$;

-- Débito avulso: dívida nova de uma parcela, com o vencimento e o motivo.
CREATE FUNCTION app.credit_debit_apply(
  p_account public.credit_account, p_amount numeric, p_due_date text, p_reason text, p_user uuid, p_branch_id uuid, p_terminal_id uuid
) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  note text := app.credit_edit_reason(p_reason);
  due date;
  operation_id uuid;
BEGIN
  IF p_amount IS NULL OR p_amount NOT BETWEEN 0.01 AND 9999999.99 OR p_amount <> pg_catalog.round(p_amount, 2) THEN
    RAISE EXCEPTION 'Confira o valor do débito.' USING ERRCODE = 'FA351', DETAIL = 'Valor do débito avulso.';
  END IF;
  due := app.credit_new_due(p_due_date);
  INSERT INTO public.credit_operation (economic_group_id, account_id, branch_id, terminal_id, kind, amount, reason, detail, created_by)
  VALUES (p_account.economic_group_id, p_account.id, p_branch_id, p_terminal_id, 'debit', p_amount, note,
          pg_catalog.jsonb_build_object('due_date', due), p_user)
  RETURNING id INTO operation_id;
  INSERT INTO public.credit_installment (economic_group_id, account_id, operation_id, branch_id, number, due_date, amount)
  VALUES (p_account.economic_group_id, p_account.id, operation_id, p_branch_id, 1, due, p_amount);
  INSERT INTO public.credit_account_event (economic_group_id, account_id, kind, detail, reason, changed_by)
  VALUES (p_account.economic_group_id, p_account.id, 'debit', pg_catalog.jsonb_build_object(
            'operation_id', operation_id, 'amount', p_amount, 'due_date', due),
          note, p_user);
  RETURN operation_id;
END;
$$;

-- Retaguarda: as três ações na conta do cliente, com a permissão na filial da conta.
CREATE FUNCTION app.change_credit_due_date(p_installment_id uuid, p_due_date text, p_reason text) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  account_id uuid;
BEGIN
  SELECT i.account_id INTO account_id FROM public.credit_installment i
   WHERE i.id = p_installment_id AND i.deleted_at IS NULL AND i.economic_group_id = app.current_user_group();
  IF account_id IS NULL THEN
    RAISE EXCEPTION 'Esta parcela do crediário não está mais em aberto.'
      USING ERRCODE = 'FA348', DETAIL = pg_catalog.format('credit_installment %s.', p_installment_id);
  END IF;
  PERFORM app.credit_change_due_apply(
    app.credit_account_for(account_id, 'credit.change_due'), p_installment_id, p_due_date, p_reason, app.current_user_id());
END;
$$;

CREATE FUNCTION app.renegotiate_credit(p_account_id uuid, p_data jsonb) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  target public.credit_account := app.credit_account_for(p_account_id, 'credit.renegotiate');
BEGIN
  RETURN app.credit_renegotiate_apply(target, COALESCE(p_data, '{}'::jsonb), app.current_user_id(), target.home_branch_id, NULL);
END;
$$;

CREATE FUNCTION app.add_credit_debit(p_account_id uuid, p_amount numeric, p_due_date text, p_reason text) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  target public.credit_account := app.credit_account_for(p_account_id, 'credit.debit');
BEGIN
  RETURN app.credit_debit_apply(target, p_amount, p_due_date, p_reason, app.current_user_id(), target.home_branch_id, NULL);
END;
$$;

-- PDV (com internet): as mesmas ações pelo operador (ou por quem liberou), com a permissão na filial
-- do terminal. kind: due_date ({installment_id, due_date, reason}), renegotiate (como
-- app.credit_renegotiate_apply) ou debit ({amount, due_date, reason}). Devolve o cliente atualizado.
CREATE FUNCTION app.pdv_credit_action(p_operator_id uuid, p_customer_id uuid, p_kind text, p_data jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  terminal_row public.terminal := app.require_active_terminal();
  group_id uuid;
  permission_code text := CASE p_kind WHEN 'due_date' THEN 'credit.change_due' WHEN 'renegotiate' THEN 'credit.renegotiate'
                                      WHEN 'debit' THEN 'credit.debit' END;
  account public.credit_account;
  input jsonb := COALESCE(p_data, '{}'::jsonb);
BEGIN
  IF permission_code IS NULL OR pg_catalog.jsonb_typeof(input) <> 'object' THEN
    RAISE EXCEPTION 'Alguns dados informados são inválidos.' USING ERRCODE = 'FA005', DETAIL = 'Ação do crediário no PDV.';
  END IF;
  SELECT c.economic_group_id INTO group_id
    FROM public.branch b JOIN public.company c ON c.id = b.company_id WHERE b.id = terminal_row.branch_id;
  IF p_operator_id IS NULL OR NOT EXISTS (
       SELECT 1 FROM public.user_account u
        WHERE u.id = p_operator_id AND u.economic_group_id = group_id AND u.deleted_at IS NULL AND u.is_active
     ) OR NOT app.user_has_permission(p_operator_id, permission_code, terminal_row.branch_id) THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.'
      USING ERRCODE = 'FA002', DETAIL = pg_catalog.format('Crediário no PDV sem %s.', permission_code);
  END IF;
  SELECT a.* INTO account FROM public.credit_account a
   WHERE a.customer_id = p_customer_id AND a.economic_group_id = group_id AND a.deleted_at IS NULL
   FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Este cliente não tem crediário.' USING ERRCODE = 'FA834', DETAIL = 'Ação do crediário no PDV.';
  END IF;
  IF p_kind = 'due_date' THEN
    IF (input ->> 'installment_id') IS NULL
       OR (input ->> 'installment_id') !~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' THEN
      RAISE EXCEPTION 'Esta parcela do crediário não está mais em aberto.'
        USING ERRCODE = 'FA348', DETAIL = 'Parcela fora do formato.';
    END IF;
    PERFORM app.credit_change_due_apply(account, (input ->> 'installment_id')::uuid, input ->> 'due_date', input ->> 'reason', p_operator_id);
  ELSIF p_kind = 'renegotiate' THEN
    PERFORM app.credit_renegotiate_apply(account, input, p_operator_id, terminal_row.branch_id, terminal_row.id);
  ELSE
    IF pg_catalog.jsonb_typeof(input -> 'amount') IS DISTINCT FROM 'number' THEN
      RAISE EXCEPTION 'Confira o valor do débito.' USING ERRCODE = 'FA351', DETAIL = 'Valor do débito fora do formato.';
    END IF;
    PERFORM app.credit_debit_apply(
      account, (input ->> 'amount')::numeric, input ->> 'due_date', input ->> 'reason', p_operator_id, terminal_row.branch_id, terminal_row.id);
  END IF;
  -- O caixa passa a receber o cliente nas próximas sincronizações.
  INSERT INTO public.pdv_customer_cache (economic_group_id, terminal_id, customer_id)
  VALUES (group_id, terminal_row.id, p_customer_id)
  ON CONFLICT DO NOTHING;
  RETURN (SELECT d.data FROM app.pdv_customer_data(terminal_row.id, ARRAY[p_customer_id]) d);
END;
$$;

-- Recebimento vindo do PDV. Igual ao da 0240, mais: parcela marcada que foi reparcelada depois
-- (o PDV ainda não sabia) leva o recebimento para as parcelas novas do reparcelamento, em vez de
-- virar excesso.
CREATE OR REPLACE FUNCTION app.sync_apply_credit_payment(p_terminal public.terminal, p_group_id uuid, p_payload jsonb)
RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  uuid_any constant text := '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$';
  payment_id uuid;
  session_row public.cash_session;
  account public.credit_account;
  receiver uuid;
  amount numeric;
  received timestamptz;
  received_on date;
  selected uuid[];
  targets uuid[];
  states jsonb;
  allocation jsonb;
  entry jsonb;
  due date;
BEGIN
  IF (p_payload ->> 'id') !~ '^[0-9a-f]{8}-[0-9a-f]{4}-7[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$'
     OR (p_payload ->> 'cash_session_id') !~ uuid_any
     OR (p_payload ->> 'customer_id') !~ uuid_any
     OR (p_payload ->> 'received_by') !~ uuid_any
     OR (p_payload ->> 'received_at') !~ '^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(\.\d+)?Z$'
     OR (p_payload ->> 'method') IS NULL OR (p_payload ->> 'method') NOT IN ('cash', 'credit_card', 'debit_card', 'pix')
     OR pg_catalog.jsonb_typeof(p_payload -> 'amount') IS DISTINCT FROM 'number'
     OR (p_payload ->> 'amount')::numeric NOT BETWEEN 0.01 AND 9999999999.99
     OR (p_payload ->> 'amount')::numeric <> round((p_payload ->> 'amount')::numeric, 2)
     OR pg_catalog.length(p_payload ->> 'card_brand') > 30 OR pg_catalog.length(p_payload ->> 'authorization_code') > 30
     OR ((p_payload ->> 'receipt_id') IS NOT NULL AND (p_payload ->> 'receipt_id') !~ uuid_any)
     OR (pg_catalog.jsonb_typeof(p_payload -> 'installment_ids') IS NOT NULL
         AND pg_catalog.jsonb_typeof(p_payload -> 'installment_ids') <> 'null'
         AND (pg_catalog.jsonb_typeof(p_payload -> 'installment_ids') <> 'array'
              OR pg_catalog.jsonb_array_length(p_payload -> 'installment_ids') NOT BETWEEN 1 AND 500
              OR EXISTS (SELECT 1 FROM pg_catalog.jsonb_array_elements(p_payload -> 'installment_ids') e
                          WHERE pg_catalog.jsonb_typeof(e.value) <> 'string' OR (e.value #>> '{}') !~ uuid_any))) THEN
    RAISE EXCEPTION 'A venda enviada pelo terminal está inconsistente.'
      USING ERRCODE = 'FA962', DETAIL = 'Recebimento do crediário fora do formato.';
  END IF;
  payment_id := (p_payload ->> 'id')::uuid;
  IF EXISTS (SELECT 1 FROM public.credit_payment p WHERE p.id = payment_id) THEN
    RAISE EXCEPTION 'Esta venda ou turno já foi recebido com outro registro.'
      USING ERRCODE = 'FA963', DETAIL = pg_catalog.format('credit_payment %s.', payment_id);
  END IF;
  session_row := app.terminal_open_session(p_terminal, (p_payload ->> 'cash_session_id')::uuid);
  receiver := (p_payload ->> 'received_by')::uuid;
  IF NOT EXISTS (SELECT 1 FROM public.user_account u WHERE u.id = receiver AND u.economic_group_id = p_group_id) THEN
    RAISE EXCEPTION 'Um dos itens informados não foi encontrado.'
      USING ERRCODE = 'FA004', DETAIL = 'Quem recebeu fora do grupo.';
  END IF;
  SELECT a.* INTO account FROM public.credit_account a
   WHERE a.customer_id = (p_payload ->> 'customer_id')::uuid AND a.economic_group_id = p_group_id AND a.deleted_at IS NULL
   FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Este cliente não tem crediário.'
      USING ERRCODE = 'FA834', DETAIL = 'Recebimento de cliente sem conta.';
  END IF;
  BEGIN
    received := (p_payload ->> 'received_at')::timestamptz;
  EXCEPTION WHEN datetime_field_overflow OR invalid_datetime_format THEN
    RAISE EXCEPTION 'A venda enviada pelo terminal está inconsistente.'
      USING ERRCODE = 'FA962', DETAIL = 'Data do recebimento impossível.';
  END;
  received_on := (received AT TIME ZONE 'America/Sao_Paulo')::date;
  amount := (p_payload ->> 'amount')::numeric;
  IF pg_catalog.jsonb_typeof(p_payload -> 'installment_ids') = 'array' THEN
    SELECT pg_catalog.array_agg(DISTINCT (e.value #>> '{}')::uuid) INTO selected
      FROM pg_catalog.jsonb_array_elements(p_payload -> 'installment_ids') e;
    -- Parcela marcada que foi reparcelada: valem as parcelas novas (e as de um reparcelamento delas).
    WITH RECURSIVE chain(id) AS (
      SELECT pg_catalog.unnest(selected)
      UNION
      SELECT n.id FROM chain c
        JOIN public.credit_allocation al ON al.installment_id = c.id AND al.operation_id IS NOT NULL AND al.deleted_at IS NULL
        JOIN public.credit_installment n ON n.operation_id = al.operation_id AND n.deleted_at IS NULL
    )
    SELECT pg_catalog.array_agg(chain.id) INTO targets FROM chain;
  END IF;
  -- Parcelas marcadas que não são da conta ou já foram quitadas ficam de fora: o que sobrar vira excesso.
  SELECT COALESCE(pg_catalog.jsonb_agg(s.value), '[]'::jsonb) INTO states
    FROM pg_catalog.jsonb_array_elements(app.credit_states(account.id)) s
   WHERE targets IS NULL OR (s.value ->> 'id')::uuid = ANY (targets);
  allocation := app.credit_allocate(states, amount, received_on, app.credit_policy_json(account.home_branch_id));

  INSERT INTO public.credit_payment (
    id, economic_group_id, account_id, branch_id, terminal_id, cash_session_id, received_by, received_at, method, amount,
    excess, card_brand, authorization_code, receipt_id, installment_ids
  ) VALUES (
    payment_id, p_group_id, account.id, session_row.branch_id, p_terminal.id, session_row.id, receiver, received,
    p_payload ->> 'method', amount, (allocation ->> 'excess')::numeric,
    NULLIF(pg_catalog.btrim(p_payload ->> 'card_brand'), ''), NULLIF(pg_catalog.btrim(p_payload ->> 'authorization_code'), ''),
    (p_payload ->> 'receipt_id')::uuid, selected
  );
  FOR entry IN SELECT value FROM pg_catalog.jsonb_array_elements(allocation -> 'allocations') LOOP
    SELECT i.due_date INTO due FROM public.credit_installment i WHERE i.id = (entry ->> 'id')::uuid;
    INSERT INTO public.credit_allocation (
      economic_group_id, payment_id, installment_id, received_on, fee, interest, principal, interest_open_after, accrued_on
    ) VALUES (
      p_group_id, payment_id, (entry ->> 'id')::uuid, received_on, (entry ->> 'fee')::numeric, (entry ->> 'interest')::numeric,
      (entry ->> 'principal')::numeric, (entry ->> 'interest_open_after')::numeric,
      CASE WHEN received_on > due THEN received_on END
    );
  END LOOP;
  IF (allocation ->> 'excess')::numeric > 0 THEN
    INSERT INTO public.cash_alert (economic_group_id, branch_id, cash_session_id, kind, detail)
    VALUES (p_group_id, session_row.branch_id, session_row.id, 'credit_overpayment', pg_catalog.jsonb_build_object(
      'credit_payment_id', payment_id, 'amount', amount, 'excess', (allocation ->> 'excess')::numeric));
  END IF;
END;
$$;

REVOKE ALL ON ALL FUNCTIONS IN SCHEMA app FROM PUBLIC;
GRANT SELECT ON credit_operation, v_credit_operation TO farmaerp_app;
GRANT EXECUTE ON FUNCTION
  app.change_credit_due_date(uuid, text, text),
  app.renegotiate_credit(uuid, jsonb),
  app.add_credit_debit(uuid, numeric, text, text),
  app.pdv_credit_action(uuid, uuid, text, jsonb)
TO farmaerp_app;
