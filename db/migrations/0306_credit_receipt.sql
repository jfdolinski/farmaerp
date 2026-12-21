-- Up Migration

-- Novo recebimento do crediário (pedido de 21/12, parte do banco): produto por produto, amortização
-- proporcional, desconto, arredondamento e retirada de multa e juros.
--  * O PDV novo manda o recebimento inteiro (outbox credit_receipt): os produtos marcados de cada
--    parcela, o que foi abatido e as formas de pagamento. A central refaz a conta
--    (app.credit_receipt_plan, conferida pelos mesmos casos do PDV) e grava tudo de uma vez.
--  * Ordem da conta, em centavos: situação da parcela na data > parte dos produtos marcados > retirada
--    de multa e juros > desconto (primeiro multa e juros, depois o valor) > arredondamento para baixo >
--    pagamento. Pagando menos, o mesmo percentual baixa a multa, os juros e o valor de cada produto.
--  * Pagou menos numa parcela vencida (ou que vence hoje): o vencimento vai para a próxima data do
--    crediário do cliente, se o dinheiro cobrir o mínimo da filial (credit_policy.
--    amortization_min_percent, 50% de início) do que a PARCELA INTEIRA devia, com os produtos que não
--    foram marcados e já sem o que foi retirado, descontado e arredondado.
--  * Multa já cobrada por este recebimento não é cobrada de novo: o que sobrou dela fica em aberto em
--    fee_open, como os juros em interest_open, qualquer que seja o vencimento.
--  * Retirada, desconto e arredondamento são abatimentos do recebimento (credit_allocation com
--    receipt_id): baixam a dívida e não contam como dinheiro recebido.
--  * Cada abatimento guarda quanto do valor foi para cada produto (line_principal). O recebimento
--    antigo, a devolução, o cancelamento e o reparcelamento dividem pelo que cada produto ainda deve.
--  * A central nunca recusa o recebimento por limite, permissão ou saldo que mudou: o dinheiro já
--    entrou. Fica a liberação do supervisor ou o alerta do caixa.
-- O recebimento do PDV ainda não atualizado (credit_payment) continua igual.

INSERT INTO permission (code, module, name) VALUES
  ('credit.waive_charges', 'Crediário', 'Retirar multa e juros no recebimento do crediário');

-- Tetos por perfil: sem valor no perfil, zero (precisa de supervisor). O Administrador não tem teto.
INSERT INTO limit_type (code, name, unit, max_value, description) VALUES
  ('credit_discount_percent', 'Desconto no crediário (%)', 'percent', 100, 'Desconto no recebimento do crediário, em percentual do total marcado. Vale junto com o máximo em reais: o menor dos dois.'),
  ('credit_discount_amount', 'Desconto no crediário (R$)', 'money', 1000000, 'Desconto no recebimento do crediário, em reais. Vale junto com o máximo em percentual: o menor dos dois.'),
  ('credit_rounding', 'Arredondamento no crediário', 'money', 1000, 'Quanto a pessoa pode arredondar para baixo em cada recebimento do crediário.');

-- Liberação de permissão (retirar multa e juros) não tem tipo de limite.
ALTER TABLE supervisor_release ALTER COLUMN limit_type_id DROP NOT NULL;
ALTER TABLE supervisor_release ADD CONSTRAINT supervisor_release_limit_type_check
  CHECK (limit_type_id IS NOT NULL OR action = 'credit.waive_charges');

-- Mínimo que o pagamento precisa cobrir da parcela para o vencimento mudar (100: nunca muda).
ALTER TABLE credit_policy ADD COLUMN amortization_min_percent numeric(5, 2) NOT NULL DEFAULT 50
  CONSTRAINT credit_policy_amortization_check CHECK (amortization_min_percent BETWEEN 0 AND 100);
CREATE OR REPLACE VIEW v_credit_policy WITH (security_invoker = true) AS SELECT * FROM credit_policy WHERE deleted_at IS NULL;

-- Recebimento: um por atendimento no caixa, com as formas em credit_payment (mesmo receipt_id). Os
-- recebimentos do PDV antigo têm receipt_id sem linha aqui, por isso credit_payment não tem FK.
CREATE TABLE credit_receipt (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  account_id uuid NOT NULL REFERENCES credit_account (id),
  branch_id uuid NOT NULL REFERENCES branch (id),
  terminal_id uuid NOT NULL REFERENCES terminal (id),
  cash_session_id uuid NOT NULL REFERENCES cash_session (id),
  received_by uuid NOT NULL REFERENCES user_account (id),
  received_at timestamptz NOT NULL,
  -- O que os produtos marcados deviam na data, com multa e juros.
  total numeric(12, 2) NOT NULL CONSTRAINT credit_receipt_total_check CHECK (total >= 0),
  waived_fee numeric(12, 2) NOT NULL DEFAULT 0 CONSTRAINT credit_receipt_waived_fee_check CHECK (waived_fee >= 0),
  waived_interest numeric(12, 2) NOT NULL DEFAULT 0 CONSTRAINT credit_receipt_waived_interest_check CHECK (waived_interest >= 0),
  discount numeric(12, 2) NOT NULL DEFAULT 0 CONSTRAINT credit_receipt_discount_check CHECK (discount >= 0),
  rounding numeric(12, 2) NOT NULL DEFAULT 0 CONSTRAINT credit_receipt_rounding_check CHECK (rounding >= 0),
  -- Dinheiro que entrou (soma das formas) e o que passou do devido.
  paid numeric(12, 2) NOT NULL CONSTRAINT credit_receipt_paid_check CHECK (paid > 0),
  excess numeric(12, 2) NOT NULL DEFAULT 0 CONSTRAINT credit_receipt_excess_check CHECK (excess >= 0 AND excess <= paid),
  -- Quem liberou, quando passou do limite ou faltou a permissão.
  waive_released_by uuid REFERENCES user_account (id),
  discount_released_by uuid REFERENCES user_account (id),
  rounding_released_by uuid REFERENCES user_account (id),
  -- O que o PDV mandou (produtos marcados e abatimentos pedidos) e os vencimentos que mudaram.
  detail jsonb NOT NULL DEFAULT '{}'::jsonb,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid,
  CONSTRAINT credit_receipt_abatement_check CHECK (waived_fee + waived_interest + discount + rounding <= total)
);
CREATE INDEX credit_receipt_account_idx ON credit_receipt (account_id, received_at);
CREATE INDEX credit_receipt_economic_group_id_idx ON credit_receipt (economic_group_id);
CREATE INDEX credit_receipt_branch_idx ON credit_receipt (branch_id);
CREATE INDEX credit_receipt_terminal_idx ON credit_receipt (terminal_id);
CREATE INDEX credit_receipt_session_idx ON credit_receipt (cash_session_id);
CREATE INDEX credit_receipt_received_by_idx ON credit_receipt (received_by);
CREATE INDEX credit_receipt_waive_released_by_idx ON credit_receipt (waive_released_by) WHERE waive_released_by IS NOT NULL;
CREATE INDEX credit_receipt_discount_released_by_idx ON credit_receipt (discount_released_by) WHERE discount_released_by IS NOT NULL;
CREATE INDEX credit_receipt_rounding_released_by_idx ON credit_receipt (rounding_released_by) WHERE rounding_released_by IS NOT NULL;
CALL app.apply_table_standard('public.credit_receipt');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON credit_receipt
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns(
    'economic_group_id', 'account_id', 'branch_id', 'terminal_id', 'cash_session_id', 'received_by', 'received_at',
    'total', 'waived_fee', 'waived_interest', 'discount', 'rounding', 'paid', 'excess', 'waive_released_by',
    'discount_released_by', 'rounding_released_by', 'detail', 'deleted_at'
  );
-- Como as parcelas: só pelas funções do crediário.
CREATE POLICY credit_receipt_select ON credit_receipt FOR SELECT TO farmaerp_app USING (false);
CREATE VIEW v_credit_receipt WITH (security_invoker = true) AS SELECT * FROM credit_receipt WHERE deleted_at IS NULL;
GRANT SELECT ON credit_receipt, v_credit_receipt TO farmaerp_app;

ALTER TABLE cash_alert DROP CONSTRAINT cash_alert_kind_check;
ALTER TABLE cash_alert ADD CONSTRAINT cash_alert_kind_check CHECK (kind IN (
  'withdrawal_above_limit', 'closing_difference', 'return_payout', 'credit_overpayment',
  -- Abatimento acima do limite ou sem a permissão, sem liberação válida; e recebimento feito com um
  -- saldo que mudou antes de chegar à central.
  'credit_receipt_release', 'credit_receipt_balance'
));

-- Abatimento de um recebimento (retirada, desconto, arredondamento): nem dinheiro nem reparcelamento.
ALTER TABLE credit_allocation ADD COLUMN receipt_id uuid REFERENCES credit_receipt (id);
ALTER TABLE credit_allocation ADD COLUMN abatement text
  CONSTRAINT credit_allocation_abatement_check CHECK (abatement IN ('waiver', 'discount', 'rounding'));
-- Multa que ficou em aberto depois do recebimento novo; vazio: a multa segue a regra de sempre.
ALTER TABLE credit_allocation ADD COLUMN fee_open_after numeric(12, 2)
  CONSTRAINT credit_allocation_fee_open_check CHECK (fee_open_after >= 0);
-- Quanto do valor (principal) foi para cada produto: {"linha do item": valor}.
ALTER TABLE credit_allocation ADD COLUMN line_principal jsonb;
ALTER TABLE credit_allocation DROP CONSTRAINT credit_allocation_source_check;
ALTER TABLE credit_allocation ADD CONSTRAINT credit_allocation_source_check CHECK (
  pg_catalog.num_nonnulls(payment_id, operation_id, receipt_id) = 1 AND (receipt_id IS NULL) = (abatement IS NULL)
);
CREATE UNIQUE INDEX credit_allocation_receipt_key ON credit_allocation (receipt_id, abatement, installment_id)
  WHERE receipt_id IS NOT NULL AND deleted_at IS NULL;

-- Divide um valor em centavos na proporção dos pesos: cada um leva a parte inteira e os centavos que
-- sobram vão um a um para os primeiros com peso, na ordem da lista.
CREATE FUNCTION app.credit_apportion(p_amount bigint, p_weights bigint[]) RETURNS bigint[]
LANGUAGE plpgsql IMMUTABLE
SET search_path = ''
AS $$
DECLARE
  total numeric := 0;
  weight bigint;
  result bigint[] := '{}';
  share bigint;
  remaining bigint := p_amount;
BEGIN
  FOREACH weight IN ARRAY p_weights LOOP
    total := total + weight;
  END LOOP;
  IF total = 0 OR p_amount = 0 THEN
    RETURN pg_catalog.array_fill(0::bigint, ARRAY[pg_catalog.cardinality(p_weights)]);
  END IF;
  FOREACH weight IN ARRAY p_weights LOOP
    share := pg_catalog.div(p_amount::numeric * weight, total)::bigint;
    remaining := remaining - share;
    result := result || share;
  END LOOP;
  FOR i IN 1..pg_catalog.cardinality(p_weights) LOOP
    EXIT WHEN remaining = 0;
    IF p_weights[i] > 0 THEN
      result[i] := result[i] + 1;
      remaining := remaining - 1;
    END IF;
  END LOOP;
  RETURN result;
END;
$$;

-- Produtos de uma parcela: quanto dela cabe a cada um (pelo peso do produto na venda, a sobra do
-- arredondamento no último, como o PDV mostra) e quanto cada um ainda deve. Vale para a venda daqui, a
-- do sistema anterior e o reparcelamento ou débito avulso (uma linha só, a 1).
CREATE FUNCTION app.credit_line_balances(p_installment_id uuid)
RETURNS TABLE (line integer, amount numeric, open numeric)
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  WITH target AS (
    SELECT i.id, i.sale_id, i.legacy_sale_id, (i.amount * 100)::bigint AS cents
      FROM public.credit_installment i WHERE i.id = p_installment_id
  ),
  found AS (
    SELECT si.line::integer AS line, (si.total * 100)::bigint AS weight
      FROM public.sale_item si JOIN target t ON t.sale_id = si.sale_id WHERE si.deleted_at IS NULL
    UNION ALL
    SELECT li.line::integer, (li.total * 100)::bigint
      FROM public.legacy_credit_sale_item li JOIN target t ON t.legacy_sale_id = li.legacy_sale_id WHERE li.deleted_at IS NULL
  ),
  items AS (
    SELECT f.line, f.weight FROM found f
    UNION ALL
    SELECT 1, 1 FROM target WHERE NOT EXISTS (SELECT 1 FROM found)
  ),
  shares AS (
    SELECT i.line, t.cents, pg_catalog.row_number() OVER (ORDER BY i.line DESC) = 1 AS last,
           COALESCE(pg_catalog.div(i.weight::numeric * t.cents, NULLIF(pg_catalog.sum(i.weight) OVER (), 0)), 0) AS share
      FROM items i, target t
  ),
  split AS (
    SELECT s.line,
           (s.share + CASE WHEN s.last THEN s.cents - pg_catalog.sum(s.share) OVER () ELSE 0 END) / 100 AS amount
      FROM shares s
  ),
  paid AS (
    SELECT e.key::integer AS line, pg_catalog.sum(e.value::numeric) AS amount
      FROM public.credit_allocation al, pg_catalog.jsonb_each_text(al.line_principal) e
     WHERE al.installment_id = p_installment_id AND al.deleted_at IS NULL
     GROUP BY e.key::integer
  )
  SELECT s.line, pg_catalog.round(s.amount, 2), pg_catalog.round(GREATEST(s.amount - COALESCE(p.amount, 0), 0), 2)
    FROM split s LEFT JOIN paid p ON p.line = s.line
   ORDER BY s.line
$$;

-- Divide um valor pago da parcela entre os produtos dela, pelo que cada um ainda deve.
CREATE FUNCTION app.credit_split_principal(p_installment_id uuid, p_principal numeric) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  lines integer[];
  opens bigint[];
  shares bigint[];
  result jsonb := '{}'::jsonb;
BEGIN
  IF p_principal = 0 THEN
    RETURN result;
  END IF;
  SELECT pg_catalog.array_agg(b.line ORDER BY b.line), pg_catalog.array_agg((b.open * 100)::bigint ORDER BY b.line)
    INTO lines, opens FROM app.credit_line_balances(p_installment_id) b;
  IF (SELECT pg_catalog.sum(o) FROM pg_catalog.unnest(opens) o) = 0 THEN
    RETURN pg_catalog.jsonb_build_object(lines[1]::text, p_principal);
  END IF;
  shares := app.credit_apportion((p_principal * 100)::bigint, opens);
  FOR i IN 1..pg_catalog.cardinality(lines) LOOP
    IF shares[i] > 0 THEN
      result := result || pg_catalog.jsonb_build_object(lines[i]::text, pg_catalog.round(shares[i]::numeric / 100, 2));
    END IF;
  END LOOP;
  RETURN result;
END;
$$;

-- Único caminho de escrita do valor por produto: quem não diz os produtos (recebimento antigo,
-- devolução, cancelamento, reparcelamento) tem o valor dividido aqui.
CREATE FUNCTION app.fill_credit_allocation_lines() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF NEW.line_principal IS NULL THEN
    NEW.line_principal := app.credit_split_principal(NEW.installment_id, NEW.principal);
  ELSIF NEW.principal <> COALESCE((SELECT pg_catalog.sum(e.value::numeric) FROM pg_catalog.jsonb_each_text(NEW.line_principal) e), 0) THEN
    RAISE EXCEPTION 'A venda enviada pelo terminal está inconsistente.'
      USING ERRCODE = 'FA962', DETAIL = pg_catalog.format('Abatimento por produto diferente do valor na parcela %s.', NEW.installment_id);
  END IF;
  RETURN NEW;
END;
$$;

-- O que já foi abatido, na ordem em que aconteceu (o id é por tempo). [backfill]
DO $$
DECLARE
  item record;
BEGIN
  FOR item IN SELECT al.id, al.installment_id, al.principal FROM public.credit_allocation al ORDER BY al.id LOOP
    UPDATE public.credit_allocation SET line_principal = app.credit_split_principal(item.installment_id, item.principal)
     WHERE id = item.id;
  END LOOP;
END;
$$;
-- [/backfill]
ALTER TABLE credit_allocation ALTER COLUMN line_principal SET NOT NULL;
CREATE TRIGGER fill_lines BEFORE INSERT ON credit_allocation
  FOR EACH ROW EXECUTE FUNCTION app.fill_credit_allocation_lines();
DROP TRIGGER block_immutable_columns ON credit_allocation;
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON credit_allocation
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns(
    'economic_group_id', 'payment_id', 'operation_id', 'receipt_id', 'abatement', 'installment_id', 'received_on', 'fee',
    'interest', 'principal', 'interest_open_after', 'fee_open_after', 'line_principal', 'accrued_on', 'deleted_at'
  );
CREATE OR REPLACE VIEW v_credit_allocation WITH (security_invoker = true) AS
  SELECT * FROM credit_allocation WHERE deleted_at IS NULL;

-- Parâmetros da filial, com o mínimo para o vencimento mudar.
CREATE OR REPLACE FUNCTION app.credit_policy_json(p_branch_id uuid) RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT pg_catalog.jsonb_build_object(
    'late_fee_percent', COALESCE(p.late_fee_percent, 2),
    'monthly_interest_percent', COALESCE(p.monthly_interest_percent, 1),
    'max_installments', COALESCE(p.max_installments, 3),
    'limit_factor', COALESCE(p.limit_factor, 1),
    'block_after_days', COALESCE(p.block_after_days, 30),
    'due_mode', COALESCE(p.due_mode, 'closing'),
    'closing_day', COALESCE(p.closing_day, 25),
    'due_day', COALESCE(p.due_day, 10),
    'interval_days', COALESCE(p.interval_days, 30),
    'amortization_min_percent', COALESCE(p.amortization_min_percent, 50)
  )
    FROM (SELECT 1) one
    LEFT JOIN public.credit_policy p ON p.branch_id = p_branch_id AND p.deleted_at IS NULL
$$;

CREATE OR REPLACE FUNCTION app.set_credit_policy(p_branch_id uuid, p_data jsonb) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  current_policy jsonb;
  merged jsonb;
BEGIN
  PERFORM app.require_branch_permission('credit.policy', p_branch_id);
  current_policy := app.credit_policy_json(p_branch_id);
  merged := current_policy || pg_catalog.jsonb_strip_nulls(COALESCE(p_data, '{}'::jsonb));
  UPDATE public.credit_policy SET
    late_fee_percent = (merged ->> 'late_fee_percent')::numeric,
    monthly_interest_percent = (merged ->> 'monthly_interest_percent')::numeric,
    max_installments = (merged ->> 'max_installments')::smallint,
    limit_factor = (merged ->> 'limit_factor')::numeric,
    block_after_days = (merged ->> 'block_after_days')::smallint,
    due_mode = merged ->> 'due_mode',
    closing_day = (merged ->> 'closing_day')::smallint,
    due_day = (merged ->> 'due_day')::smallint,
    interval_days = (merged ->> 'interval_days')::smallint,
    amortization_min_percent = (merged ->> 'amortization_min_percent')::numeric
   WHERE branch_id = p_branch_id AND deleted_at IS NULL;
  IF NOT FOUND THEN
    INSERT INTO public.credit_policy (
      economic_group_id, branch_id, late_fee_percent, monthly_interest_percent, max_installments, limit_factor,
      block_after_days, due_mode, closing_day, due_day, interval_days, amortization_min_percent
    ) VALUES (
      app.current_user_group(), p_branch_id, (merged ->> 'late_fee_percent')::numeric,
      (merged ->> 'monthly_interest_percent')::numeric, (merged ->> 'max_installments')::smallint,
      (merged ->> 'limit_factor')::numeric, (merged ->> 'block_after_days')::smallint, merged ->> 'due_mode',
      (merged ->> 'closing_day')::smallint, (merged ->> 'due_day')::smallint, (merged ->> 'interval_days')::smallint,
      (merged ->> 'amortization_min_percent')::numeric
    );
  END IF;
END;
$$;


-- Situação das parcelas em aberto. fee_open: multa que sobrou de um recebimento novo; a partir dele a
-- multa da parcela está calculada, então fee_base e fee_paid ficam em zero (nunca uma segunda multa
-- sobre a mesma dívida). O que foi pago de multa e de juros DEPOIS desse recebimento (pelo caminho
-- antigo, inclusive antes do vencimento novo) desconta do que estava em aberto.
CREATE OR REPLACE FUNCTION app.credit_states(p_account_id uuid) RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
           'id', i.id, 'sale_id', COALESCE(i.sale_id, i.legacy_sale_id, i.operation_id), 'number', i.number,
           'due_date', i.due_date, 'amount', i.amount,
           'principal_open', i.amount - COALESCE(paid.principal, 0),
           'fee_base', CASE WHEN settled.id IS NULL THEN i.amount - COALESCE(paid.principal_by_due, 0) ELSE 0 END,
           'fee_paid', CASE WHEN settled.id IS NULL THEN COALESCE(paid.fee, 0) ELSE 0 END,
           'fee_open', GREATEST(COALESCE(settled.fee_open_after, 0) - COALESCE(settled.paid_after, 0), 0),
           'interest_open', GREATEST(COALESCE(last_accrual.interest_open_after, 0) - COALESCE(last_accrual.paid_after, 0), 0),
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
      SELECT la.accrued_on, la.interest_open_after,
             (SELECT pg_catalog.sum(n.interest) FROM public.credit_allocation n
               WHERE n.installment_id = i.id AND n.deleted_at IS NULL AND n.id > la.id) AS paid_after
        FROM (
          SELECT al.id, al.accrued_on, al.interest_open_after
            FROM public.credit_allocation al
           WHERE al.installment_id = i.id AND al.accrued_on IS NOT NULL AND al.deleted_at IS NULL
           ORDER BY al.accrued_on DESC, al.id DESC
           LIMIT 1
        ) la
    ) last_accrual ON true
    LEFT JOIN LATERAL (
      SELECT f.id, f.fee_open_after,
             (SELECT pg_catalog.sum(n.fee) FROM public.credit_allocation n
               WHERE n.installment_id = i.id AND n.deleted_at IS NULL AND n.id > f.id) AS paid_after
        FROM (
          SELECT al.id, al.fee_open_after
            FROM public.credit_allocation al
           WHERE al.installment_id = i.id AND al.fee_open_after IS NOT NULL AND al.deleted_at IS NULL
           ORDER BY al.id DESC
           LIMIT 1
        ) f
    ) settled ON true
   WHERE i.account_id = p_account_id AND i.deleted_at IS NULL
     AND i.amount - COALESCE(paid.principal, 0) > 0
$$;

-- As mesmas parcelas com os produtos: lines = [{line, amount, open}] (a parte do produto na parcela e
-- quanto dela ainda está em aberto, sem multa e juros). Desce para o PDV e alimenta o recebimento.
CREATE FUNCTION app.credit_states_by_line(p_account_id uuid) RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT COALESCE(pg_catalog.jsonb_agg(s.value || pg_catalog.jsonb_build_object('lines', (
           SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('line', b.line, 'amount', b.amount, 'open', b.open) ORDER BY b.line)
             FROM app.credit_line_balances((s.value ->> 'id')::uuid) b)) ORDER BY s.ordinality), '[]'::jsonb)
    FROM pg_catalog.jsonb_array_elements(app.credit_states(p_account_id)) WITH ORDINALITY s
$$;

-- Multa e juros na data. A multa que sobrou de um recebimento novo (fee_open) é devida sempre.
CREATE OR REPLACE FUNCTION app.credit_position(p_state jsonb, p_at date, p_policy jsonb) RETURNS jsonb
LANGUAGE plpgsql IMMUTABLE
SET search_path = ''
AS $$
DECLARE
  due date := (p_state ->> 'due_date')::date;
  principal numeric := (p_state ->> 'principal_open')::numeric;
  fee numeric := COALESCE((p_state ->> 'fee_open')::numeric, 0);
  interest numeric := COALESCE((p_state ->> 'interest_open')::numeric, 0);
  since date := GREATEST(due, COALESCE((p_state ->> 'accrued_until')::date, due));
BEGIN
  IF p_at > due THEN
    fee := fee + GREATEST(
      pg_catalog.round((p_state ->> 'fee_base')::numeric * (p_policy ->> 'late_fee_percent')::numeric / 100, 2)
        - COALESCE((p_state ->> 'fee_paid')::numeric, 0),
      0);
    interest := interest + pg_catalog.round(
      principal * (p_policy ->> 'monthly_interest_percent')::numeric * GREATEST(p_at - since, 0) / 3000, 2);
  END IF;
  RETURN pg_catalog.jsonb_build_object('fee', fee, 'interest', interest, 'principal', principal);
END;
$$;

-- Próxima data do crediário do cliente depois de um dia: o dia de vencimento da fatura ou, nos dias
-- corridos, o intervalo contado desse dia.
CREATE FUNCTION app.credit_next_due(p_terms jsonb, p_after date) RETURNS date
LANGUAGE plpgsql IMMUTABLE
SET search_path = ''
AS $$
DECLARE
  due date;
BEGIN
  IF p_terms ->> 'due_mode' = 'days' THEN
    RETURN p_after + (p_terms ->> 'interval_days')::integer;
  END IF;
  due := pg_catalog.make_date(pg_catalog.date_part('year', p_after)::integer, pg_catalog.date_part('month', p_after)::integer,
                              (p_terms ->> 'due_day')::integer);
  IF due <= p_after THEN
    due := (due + pg_catalog.make_interval(months => 1))::date;
  END IF;
  RETURN due;
END;
$$;

-- Uma etapa da conta numa parcela: {fee, interest, lines: {"linha": valor}}.
CREATE FUNCTION app.credit_receipt_part(p_values bigint[], p_owner integer[], p_line integer[], p_index integer, p_count integer)
RETURNS jsonb
LANGUAGE sql IMMUTABLE
SET search_path = ''
AS $$
  SELECT pg_catalog.jsonb_build_object(
    'fee', pg_catalog.round(p_values[p_index]::numeric / 100, 2),
    'interest', pg_catalog.round(p_values[p_count + p_index]::numeric / 100, 2),
    'lines', COALESCE((
      SELECT pg_catalog.jsonb_object_agg(p_line[i]::text, pg_catalog.round(p_values[i]::numeric / 100, 2))
        FROM pg_catalog.generate_series(2 * p_count + 1, pg_catalog.cardinality(p_values)) i
       WHERE p_owner[i] = p_index AND p_values[i] > 0), '{}'::jsonb))
$$;

-- A conta do recebimento, igual à do PDV (creditReceiptPlan; packages/credit-cases, "receipt").
--   p_states: parcelas com lines (app.credit_states_by_line).
--   p_options: {lines: [{installment_id, line}] (line vazia: a parcela toda), waive_fee, waive_interest,
--               discount, rounding}. Desconto e arredondamento param no que ainda é devido.
-- Ordem fixa das divisões (e dos centavos que sobram): a multa de cada parcela, depois os juros de cada
-- parcela, depois o valor de cada produto; parcelas por vencimento, número e id, produtos por linha. A
-- multa e os juros da parcela se dividem entre os produtos pelo que cada um deve. Uma parcela nunca
-- fecha o valor com multa ou juros em aberto: nesse caso um centavo volta do valor para eles.
CREATE FUNCTION app.credit_receipt_plan(
  p_states jsonb, p_options jsonb, p_paid numeric, p_at date, p_policy jsonb, p_terms jsonb
) RETURNS jsonb
LANGUAGE plpgsql IMMUTABLE
SET search_path = ''
AS $$
DECLARE
  -- Parcelas com produto marcado.
  states jsonb[] := '{}';
  fee_all bigint[] := '{}';
  interest_all bigint[] := '{}';
  other_open bigint[] := '{}';
  fee_part bigint[] := '{}';
  interest_part bigint[] := '{}';
  line_part bigint[] := '{}';
  line_owner integer[] := '{}';
  line_number integer[] := '{}';
  -- Partes da conta: 1..n as multas, n+1..2n os juros, depois os produtos. owner: a parcela da parte.
  owner integer[] := '{}';
  part_line integer[] := '{}';
  owed bigint[];
  waived bigint[];
  discounted bigint[];
  rounded bigint[];
  paid bigint[];
  charges bigint[];
  principals bigint[];
  cut bigint[];
  state jsonb;
  position jsonb;
  opens bigint[];
  marks boolean[];
  numbers integer[];
  fees bigint[];
  interests bigint[];
  n integer := 0;
  parts integer;
  total bigint;
  wanted bigint;
  charge_total bigint;
  discount_total bigint := 0;
  rounding_total bigint := 0;
  due_total bigint;
  received bigint := (p_paid * 100)::bigint;
  applied bigint;
  late boolean;
  fee_after bigint;
  interest_after bigint;
  principal_after bigint;
  cash bigint;
  target integer;
  new_due date;
  accrued date;
  result jsonb := '[]'::jsonb;
BEGIN
  FOR state IN
    SELECT s.value FROM pg_catalog.jsonb_array_elements(p_states) s
     ORDER BY (s.value ->> 'due_date')::date, (s.value ->> 'number')::integer NULLS LAST, s.value ->> 'id'
  LOOP
    SELECT pg_catalog.array_agg((l.value ->> 'line')::integer ORDER BY (l.value ->> 'line')::integer),
           pg_catalog.array_agg(((l.value ->> 'open')::numeric * 100)::bigint ORDER BY (l.value ->> 'line')::integer),
           pg_catalog.array_agg((l.value ->> 'open')::numeric > 0 AND EXISTS (
             SELECT 1 FROM pg_catalog.jsonb_array_elements(p_options -> 'lines') o
              WHERE o.value ->> 'installment_id' = state ->> 'id'
                AND (o.value ->> 'line' IS NULL OR (o.value ->> 'line')::integer = (l.value ->> 'line')::integer))
             ORDER BY (l.value ->> 'line')::integer)
      INTO numbers, opens, marks
      FROM pg_catalog.jsonb_array_elements(state -> 'lines') l;
    CONTINUE WHEN NOT COALESCE(true = ANY (marks), false);
    n := n + 1;
    position := app.credit_position(state, p_at, p_policy);
    states[n] := state;
    fee_all[n] := ((position ->> 'fee')::numeric * 100)::bigint;
    interest_all[n] := ((position ->> 'interest')::numeric * 100)::bigint;
    fees := app.credit_apportion(fee_all[n], opens);
    interests := app.credit_apportion(interest_all[n], opens);
    fee_part[n] := 0;
    interest_part[n] := 0;
    other_open[n] := 0;
    FOR i IN 1..pg_catalog.cardinality(numbers) LOOP
      IF marks[i] THEN
        fee_part[n] := fee_part[n] + fees[i];
        interest_part[n] := interest_part[n] + interests[i];
        line_part := pg_catalog.array_append(line_part, opens[i]);
        line_owner := pg_catalog.array_append(line_owner, n);
        line_number := pg_catalog.array_append(line_number, numbers[i]);
      ELSE
        other_open[n] := other_open[n] + opens[i];
      END IF;
    END LOOP;
  END LOOP;

  IF n = 0 THEN
    RETURN pg_catalog.jsonb_build_object(
      'total', 0, 'waived_fee', 0, 'waived_interest', 0, 'discount', 0, 'rounding', 0, 'due', 0,
      'applied', 0, 'excess', p_paid, 'installments', '[]'::jsonb);
  END IF;

  owed := fee_part || interest_part || line_part;
  parts := pg_catalog.cardinality(owed);
  FOR i IN 1..2 * n LOOP
    owner[i] := (i - 1) % n + 1;
    part_line[i] := 0;
  END LOOP;
  owner := owner || line_owner;
  part_line := part_line || line_number;
  SELECT pg_catalog.sum(o) INTO total FROM pg_catalog.unnest(owed) o;

  -- Retirada de multa e juros.
  waived := pg_catalog.array_fill(0::bigint, ARRAY[parts]);
  FOR i IN 1..2 * n LOOP
    IF COALESCE((p_options ->> (CASE WHEN i <= n THEN 'waive_fee' ELSE 'waive_interest' END))::boolean, false) THEN
      waived[i] := owed[i];
      owed[i] := 0;
    END IF;
  END LOOP;

  -- Desconto e, depois, arredondamento: primeiro multa e juros, o resto no valor dos produtos.
  FOR step IN 1..2 LOOP
    charges := owed[1:2 * n];
    principals := owed[2 * n + 1:parts];
    SELECT pg_catalog.sum(c) INTO charge_total FROM pg_catalog.unnest(charges) c;
    SELECT LEAST((COALESCE((p_options ->> (CASE step WHEN 1 THEN 'discount' ELSE 'rounding' END))::numeric, 0) * 100)::bigint,
                 pg_catalog.sum(o)) INTO wanted FROM pg_catalog.unnest(owed) o;
    IF wanted <= charge_total THEN
      cut := app.credit_apportion(wanted, charges) || pg_catalog.array_fill(0::bigint, ARRAY[parts - 2 * n]);
    ELSE
      cut := charges || app.credit_apportion(wanted - charge_total, principals);
    END IF;
    FOR i IN 1..parts LOOP
      owed[i] := owed[i] - cut[i];
    END LOOP;
    IF step = 1 THEN
      discounted := cut;
      discount_total := wanted;
    ELSE
      rounded := cut;
      rounding_total := wanted;
    END IF;
  END LOOP;

  -- Pagamento: o mesmo percentual em tudo.
  SELECT pg_catalog.sum(o) INTO due_total FROM pg_catalog.unnest(owed) o;
  applied := LEAST(received, due_total);
  paid := app.credit_apportion(applied, owed);

  FOR k IN 1..n LOOP
    fee_after := fee_all[k] - waived[k] - discounted[k] - rounded[k] - paid[k];
    interest_after := interest_all[k] - waived[n + k] - discounted[n + k] - rounded[n + k] - paid[n + k];
    principal_after := other_open[k];
    target := NULL;
    FOR i IN 2 * n + 1..parts LOOP
      IF owner[i] = k THEN
        principal_after := principal_after + owed[i] - paid[i];
        IF paid[i] > 0 THEN
          target := i;
        END IF;
      END IF;
    END LOOP;
    IF principal_after = 0 AND fee_after + interest_after > 0 AND target IS NOT NULL THEN
      paid[target] := paid[target] - 1;
      principal_after := 1;
      IF fee_after > 0 THEN
        paid[k] := paid[k] + 1;
        fee_after := fee_after - 1;
      ELSE
        paid[n + k] := paid[n + k] + 1;
        interest_after := interest_after - 1;
      END IF;
    END IF;
    SELECT pg_catalog.sum(paid[g.i]) INTO cash FROM pg_catalog.generate_series(1, parts) g(i) WHERE owner[g.i] = k;

    state := states[k];
    late := p_at > (state ->> 'due_date')::date;
    accrued := COALESCE((state ->> 'accrued_until')::date, (state ->> 'due_date')::date);
    -- O mínimo é sobre o que a parcela inteira devia depois dos abatimentos: o que foi pago nela mais
    -- o que ficou em aberto.
    new_due := CASE WHEN p_at >= (state ->> 'due_date')::date AND principal_after > 0 AND cash > 0
                     AND cash * 100 >= (cash + fee_after + interest_after + principal_after)
                                       * (p_policy ->> 'amortization_min_percent')::numeric
                    THEN app.credit_next_due(p_terms, p_at) END;
    result := result || pg_catalog.jsonb_build_array(pg_catalog.jsonb_build_object(
      'id', state -> 'id', 'number', state -> 'number', 'due_date', state -> 'due_date', 'new_due_date', new_due,
      'waiver', app.credit_receipt_part(waived, owner, part_line, k, n),
      'discount', app.credit_receipt_part(discounted, owner, part_line, k, n),
      'rounding', app.credit_receipt_part(rounded, owner, part_line, k, n),
      'payment', app.credit_receipt_part(paid, owner, part_line, k, n),
      -- A multa está calculada quando a parcela já venceu ou quando já estava (fee_base em zero).
      'fee_open_after', CASE WHEN late OR (state ->> 'fee_base')::numeric = 0 THEN pg_catalog.round(fee_after::numeric / 100, 2) END,
      'interest_open_after', pg_catalog.round(interest_after::numeric / 100, 2),
      'principal_open_after', pg_catalog.round(principal_after::numeric / 100, 2),
      'accrued_on', CASE WHEN late THEN GREATEST(p_at, accrued)
                         WHEN COALESCE((state ->> 'interest_open')::numeric, 0) > 0 THEN accrued END
    ));
  END LOOP;

  RETURN pg_catalog.jsonb_build_object(
    'total', pg_catalog.round(total::numeric / 100, 2),
    'waived_fee', (SELECT pg_catalog.round(pg_catalog.sum(waived[g.i])::numeric / 100, 2) FROM pg_catalog.generate_series(1, n) g(i)),
    'waived_interest', (SELECT pg_catalog.round(pg_catalog.sum(waived[g.i])::numeric / 100, 2) FROM pg_catalog.generate_series(n + 1, 2 * n) g(i)),
    'discount', pg_catalog.round(discount_total::numeric / 100, 2),
    'rounding', pg_catalog.round(rounding_total::numeric / 100, 2),
    'due', pg_catalog.round(due_total::numeric / 100, 2),
    'applied', pg_catalog.round(applied::numeric / 100, 2),
    'excess', pg_catalog.round((received - applied)::numeric / 100, 2),
    'installments', result);
END;
$$;

-- Abatimento acima do limite (ou sem a permissão) de quem recebeu: vale a liberação de outra pessoa do
-- grupo que tenha o limite (ou a permissão) na filial; sem ela, fica o alerta do caixa. Devolve quem
-- liberou. p_checks: [{code, value}] dos limites; vazio: a permissão credit.waive_charges.
CREATE FUNCTION app.credit_receipt_release(
  p_group_id uuid, p_branch_id uuid, p_session_id uuid, p_receipt_id uuid, p_receiver uuid,
  p_action text, p_value numeric, p_checks jsonb, p_release jsonb, p_reason text
) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  releaser uuid;
  covered boolean;
  exceeded jsonb;
  note text := COALESCE(NULLIF(pg_catalog.left(pg_catalog.btrim(COALESCE(p_release ->> 'reason', '')), 500), ''), p_reason);
BEGIN
  IF p_checks IS NULL THEN
    IF app.user_has_permission(p_receiver, 'credit.waive_charges', p_branch_id) THEN
      RETURN NULL;
    END IF;
  ELSE
    SELECT pg_catalog.jsonb_agg(c.value || pg_catalog.jsonb_build_object('limit', app.user_limit(p_receiver, p_branch_id, c.value ->> 'code')))
      INTO exceeded
      FROM pg_catalog.jsonb_array_elements(p_checks) c
     WHERE (c.value ->> 'value')::numeric > app.user_limit(p_receiver, p_branch_id, c.value ->> 'code');
    IF exceeded IS NULL THEN
      RETURN NULL;
    END IF;
  END IF;
  SELECT u.id INTO releaser FROM public.user_account u
   WHERE u.id::text = p_release ->> 'supervisor_id' AND u.economic_group_id = p_group_id AND u.id <> p_receiver;
  covered := releaser IS NOT NULL AND CASE
    WHEN p_checks IS NULL THEN app.user_has_permission(releaser, 'credit.waive_charges', p_branch_id)
    ELSE NOT EXISTS (
      SELECT 1 FROM pg_catalog.jsonb_array_elements(p_checks) c
       WHERE (c.value ->> 'value')::numeric > app.user_limit(releaser, p_branch_id, c.value ->> 'code')) END;
  IF NOT covered THEN
    INSERT INTO public.cash_alert (economic_group_id, branch_id, cash_session_id, kind, detail)
    VALUES (p_group_id, p_branch_id, p_session_id, 'credit_receipt_release', pg_catalog.jsonb_build_object(
      'credit_receipt_id', p_receipt_id, 'action', p_action, 'amount', p_value, 'limits', COALESCE(exceeded, '[]'::jsonb),
      'supervisor_id', releaser));
    RETURN NULL;
  END IF;
  IF p_checks IS NULL THEN
    INSERT INTO public.supervisor_release (
      economic_group_id, branch_id, action, requested_by, released_by, value, requester_limit, reason, reference_id
    ) VALUES (p_group_id, p_branch_id, p_action, p_receiver, releaser, p_value, 0, note, p_receipt_id);
  ELSE
    INSERT INTO public.supervisor_release (
      economic_group_id, branch_id, action, limit_type_id, requested_by, released_by, value, requester_limit,
      releaser_limit, reason, reference_id
    )
    SELECT p_group_id, p_branch_id, p_action, t.id, p_receiver, releaser, (e.value ->> 'value')::numeric, (e.value ->> 'limit')::numeric,
           app.user_limit(releaser, p_branch_id, t.code), note, p_receipt_id
      FROM pg_catalog.jsonb_array_elements(exceeded) e
      JOIN public.limit_type t ON t.code = e.value ->> 'code' AND t.deleted_at IS NULL;
  END IF;
  RETURN releaser;
END;
$$;

-- Recebimento novo vindo do PDV (outbox credit_receipt). Recusa só o que está fora do formato ou não é
-- da rede. O mesmo id de novo, do mesmo terminal, não faz nada.
CREATE FUNCTION app.sync_apply_credit_receipt(p_terminal public.terminal, p_group_id uuid, p_payload jsonb)
RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  uuid_any constant text := '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$';
  uuid_v7 constant text := '^[0-9a-f]{8}-[0-9a-f]{4}-7[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$';
  money constant text := '^\d{1,9}(\.\d{1,2})?$';
  v_receipt uuid;
  existing public.credit_receipt;
  session_row public.cash_session;
  account public.credit_account;
  receiver uuid;
  received timestamptz;
  v_day date;
  v_paid numeric;
  options jsonb;
  selected uuid[];
  plan jsonb;
  after_waiver numeric;
  v_discount numeric;
  waive_releaser uuid;
  discount_releaser uuid;
  rounding_releaser uuid;
  changes jsonb;
  item jsonb;
  piece jsonb;
  step text;
  pay jsonb;
  -- O que foi pago e ainda não tem forma de pagamento, na ordem da conta.
  due_parts jsonb[];
  left_cents bigint[];
  cursor_at integer := 1;
  payment_left bigint;
  taken bigint;
  shares jsonb;
BEGIN
  IF pg_catalog.jsonb_typeof(p_payload) IS DISTINCT FROM 'object'
     OR COALESCE(p_payload ->> 'id', '') !~ uuid_v7
     OR COALESCE(p_payload ->> 'cash_session_id', '') !~ uuid_any
     OR COALESCE(p_payload ->> 'customer_id', '') !~ uuid_any
     OR COALESCE(p_payload ->> 'received_by', '') !~ uuid_any
     OR COALESCE(p_payload ->> 'received_at', '') !~ '^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(\.\d+)?Z$'
     OR pg_catalog.jsonb_typeof(p_payload -> 'lines') IS DISTINCT FROM 'array'
     OR pg_catalog.jsonb_typeof(p_payload -> 'payments') IS DISTINCT FROM 'array'
     OR pg_catalog.jsonb_typeof(COALESCE(p_payload -> 'waive_fee', 'false'::jsonb)) <> 'boolean'
     OR pg_catalog.jsonb_typeof(COALESCE(p_payload -> 'waive_interest', 'false'::jsonb)) <> 'boolean'
     OR pg_catalog.jsonb_typeof(COALESCE(p_payload -> 'discount', '0'::jsonb)) <> 'number'
     OR COALESCE(p_payload ->> 'discount', '0') !~ money
     OR pg_catalog.jsonb_typeof(COALESCE(p_payload -> 'rounding', '0'::jsonb)) <> 'number'
     OR COALESCE(p_payload ->> 'rounding', '0') !~ money
     OR pg_catalog.jsonb_typeof(p_payload -> 'expected_total') IS DISTINCT FROM 'number'
     OR (p_payload ->> 'expected_total') !~ money
     OR pg_catalog.jsonb_typeof(COALESCE(p_payload -> 'releases', '{}'::jsonb)) NOT IN ('object', 'null') THEN
    RAISE EXCEPTION 'A venda enviada pelo terminal está inconsistente.'
      USING ERRCODE = 'FA962', DETAIL = 'Recebimento do crediário fora do formato.';
  END IF;
  IF pg_catalog.jsonb_array_length(p_payload -> 'lines') NOT BETWEEN 1 AND 2000
     OR EXISTS (SELECT 1 FROM pg_catalog.jsonb_array_elements(p_payload -> 'lines') l
                 WHERE pg_catalog.jsonb_typeof(l.value) <> 'object'
                    OR COALESCE(l.value ->> 'installment_id', '') !~ uuid_any
                    OR COALESCE(l.value ->> 'line', '1') !~ '^\d{1,4}$')
     OR pg_catalog.jsonb_array_length(p_payload -> 'payments') NOT BETWEEN 1 AND 20
     OR EXISTS (SELECT 1 FROM pg_catalog.jsonb_array_elements(p_payload -> 'payments') p
                 WHERE pg_catalog.jsonb_typeof(p.value) <> 'object'
                    OR COALESCE(p.value ->> 'id', '') !~ uuid_v7
                    OR COALESCE(p.value ->> 'method', '') NOT IN ('cash', 'credit_card', 'debit_card', 'pix')
                    OR pg_catalog.jsonb_typeof(p.value -> 'amount') IS DISTINCT FROM 'number'
                    OR (p.value ->> 'amount') !~ money OR (p.value ->> 'amount') ~ '^[0.]+$'
                    OR pg_catalog.length(p.value ->> 'card_brand') > 30
                    OR pg_catalog.length(p.value ->> 'authorization_code') > 30)
     OR (SELECT pg_catalog.count(DISTINCT p.value ->> 'id') FROM pg_catalog.jsonb_array_elements(p_payload -> 'payments') p)
        <> pg_catalog.jsonb_array_length(p_payload -> 'payments') THEN
    RAISE EXCEPTION 'A venda enviada pelo terminal está inconsistente.'
      USING ERRCODE = 'FA962', DETAIL = 'Produtos ou formas do recebimento do crediário fora do formato.';
  END IF;
  v_receipt := (p_payload ->> 'id')::uuid;
  SELECT r.* INTO existing FROM public.credit_receipt r WHERE r.id = v_receipt;
  IF FOUND AND existing.terminal_id = p_terminal.id THEN
    RETURN;
  END IF;
  IF existing.id IS NOT NULL OR EXISTS (
    SELECT 1 FROM public.credit_payment p
     WHERE p.receipt_id = v_receipt
        OR p.id IN (SELECT (e.value ->> 'id')::uuid FROM pg_catalog.jsonb_array_elements(p_payload -> 'payments') e)) THEN
    RAISE EXCEPTION 'Esta venda ou turno já foi recebido com outro registro.'
      USING ERRCODE = 'FA963', DETAIL = pg_catalog.format('credit_receipt %s.', v_receipt);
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
  v_day := (received AT TIME ZONE 'America/Sao_Paulo')::date;
  SELECT pg_catalog.sum((p.value ->> 'amount')::numeric) INTO v_paid FROM pg_catalog.jsonb_array_elements(p_payload -> 'payments') p;
  SELECT pg_catalog.array_agg(DISTINCT (l.value ->> 'installment_id')::uuid) INTO selected
    FROM pg_catalog.jsonb_array_elements(p_payload -> 'lines') l;

  -- Produto de parcela que foi reparcelada enquanto o caixa estava sem internet: valem as parcelas
  -- novas inteiras (e as de um reparcelamento delas).
  WITH RECURSIVE chain(id) AS (
    SELECT pg_catalog.unnest(selected)
    UNION
    SELECT i.id FROM chain c
      JOIN public.credit_allocation al ON al.installment_id = c.id AND al.operation_id IS NOT NULL AND al.deleted_at IS NULL
      JOIN public.credit_installment i ON i.operation_id = al.operation_id AND i.deleted_at IS NULL
  )
  SELECT pg_catalog.jsonb_build_object(
           'lines', (p_payload -> 'lines') || COALESCE((
             SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('installment_id', c.id))
               FROM chain c WHERE c.id <> ALL (selected)), '[]'::jsonb),
           'waive_fee', COALESCE(p_payload -> 'waive_fee', 'false'::jsonb),
           'waive_interest', COALESCE(p_payload -> 'waive_interest', 'false'::jsonb),
           'discount', COALESCE(p_payload -> 'discount', '0'::jsonb),
           'rounding', COALESCE(p_payload -> 'rounding', '0'::jsonb))
    INTO options;
  plan := app.credit_receipt_plan(app.credit_states_by_line(account.id), options, v_paid, v_day,
                                  app.credit_policy_json(account.home_branch_id), app.credit_terms(account));

  -- Limites e permissão de quem recebeu, na filial do caixa.
  IF (plan ->> 'waived_fee')::numeric + (plan ->> 'waived_interest')::numeric > 0 THEN
    waive_releaser := app.credit_receipt_release(p_group_id, session_row.branch_id, session_row.id, v_receipt, receiver,
      'credit.waive_charges', (plan ->> 'waived_fee')::numeric + (plan ->> 'waived_interest')::numeric, NULL,
      p_payload -> 'releases' -> 'waiver', 'Multa e juros retirados no recebimento do crediário');
  END IF;
  v_discount := (plan ->> 'discount')::numeric;
  IF v_discount > 0 THEN
    after_waiver := (plan ->> 'total')::numeric - (plan ->> 'waived_fee')::numeric - (plan ->> 'waived_interest')::numeric;
    discount_releaser := app.credit_receipt_release(p_group_id, session_row.branch_id, session_row.id, v_receipt, receiver,
      'credit.discount', v_discount, pg_catalog.jsonb_build_array(
        pg_catalog.jsonb_build_object('code', 'credit_discount_percent', 'value', pg_catalog.round(v_discount * 100 / after_waiver, 2)),
        pg_catalog.jsonb_build_object('code', 'credit_discount_amount', 'value', v_discount)),
      p_payload -> 'releases' -> 'discount', 'Desconto no recebimento do crediário');
  END IF;
  IF (plan ->> 'rounding')::numeric > 0 THEN
    rounding_releaser := app.credit_receipt_release(p_group_id, session_row.branch_id, session_row.id, v_receipt, receiver,
      'credit.rounding', (plan ->> 'rounding')::numeric, pg_catalog.jsonb_build_array(
        pg_catalog.jsonb_build_object('code', 'credit_rounding', 'value', (plan ->> 'rounding')::numeric)),
      p_payload -> 'releases' -> 'rounding', 'Arredondamento no recebimento do crediário');
  END IF;

  SELECT COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
           'installment_id', i.value -> 'id', 'number', i.value -> 'number',
           'old_due_date', i.value -> 'due_date', 'new_due_date', i.value -> 'new_due_date')), '[]'::jsonb)
    INTO changes
    FROM pg_catalog.jsonb_array_elements(plan -> 'installments') i WHERE i.value ->> 'new_due_date' IS NOT NULL;

  INSERT INTO public.credit_receipt (
    id, economic_group_id, account_id, branch_id, terminal_id, cash_session_id, received_by, received_at, total,
    waived_fee, waived_interest, discount, rounding, paid, excess, waive_released_by, discount_released_by,
    rounding_released_by, detail
  ) VALUES (
    v_receipt, p_group_id, account.id, session_row.branch_id, p_terminal.id, session_row.id, receiver, received,
    (plan ->> 'total')::numeric, (plan ->> 'waived_fee')::numeric, (plan ->> 'waived_interest')::numeric, v_discount,
    (plan ->> 'rounding')::numeric, v_paid, (plan ->> 'excess')::numeric, waive_releaser, discount_releaser, rounding_releaser,
    pg_catalog.jsonb_build_object(
      'lines', p_payload -> 'lines', 'waive_fee', options -> 'waive_fee', 'waive_interest', options -> 'waive_interest',
      'discount', options -> 'discount', 'rounding', options -> 'rounding', 'expected_total', p_payload -> 'expected_total',
      'due', plan -> 'due', 'due_dates', changes)
  );

  -- Retirada, desconto e arredondamento, uma linha por parcela. O que ficou em aberto (multa e juros)
  -- é o do fim do recebimento em todas as linhas dele.
  FOREACH step IN ARRAY ARRAY['waiver', 'discount', 'rounding'] LOOP
    FOR item IN SELECT value FROM pg_catalog.jsonb_array_elements(plan -> 'installments') LOOP
      piece := item -> step;
      CONTINUE WHEN (piece ->> 'fee')::numeric + (piece ->> 'interest')::numeric = 0 AND piece -> 'lines' = '{}'::jsonb;
      INSERT INTO public.credit_allocation (
        economic_group_id, receipt_id, abatement, installment_id, received_on, fee, interest, principal,
        interest_open_after, fee_open_after, accrued_on, line_principal
      ) VALUES (
        p_group_id, v_receipt, step, (item ->> 'id')::uuid, v_day, (piece ->> 'fee')::numeric, (piece ->> 'interest')::numeric,
        COALESCE((SELECT pg_catalog.sum(l.value::numeric) FROM pg_catalog.jsonb_each_text(piece -> 'lines') l), 0),
        (item ->> 'interest_open_after')::numeric, (item ->> 'fee_open_after')::numeric, (item ->> 'accrued_on')::date, piece -> 'lines'
      );
    END LOOP;
  END LOOP;

  -- As formas preenchem a conta na ordem em que vieram: multas, juros e valores, parcela por parcela.
  -- Várias formas baixam exatamente o que uma só baixaria; o que passar do devido fica nas últimas.
  SELECT pg_catalog.array_agg(q.piece ORDER BY q.kind, q.place, q.line), pg_catalog.array_agg(q.cents ORDER BY q.kind, q.place, q.line)
    INTO due_parts, left_cents
    FROM (
      SELECT pg_catalog.jsonb_build_object('id', i.value -> 'id', 'kind', 'fee') AS piece,
             ((i.value -> 'payment' ->> 'fee')::numeric * 100)::bigint AS cents, 1 AS kind, i.ordinality AS place, 0 AS line
        FROM pg_catalog.jsonb_array_elements(plan -> 'installments') WITH ORDINALITY i
      UNION ALL
      SELECT pg_catalog.jsonb_build_object('id', i.value -> 'id', 'kind', 'interest'),
             ((i.value -> 'payment' ->> 'interest')::numeric * 100)::bigint, 2, i.ordinality, 0
        FROM pg_catalog.jsonb_array_elements(plan -> 'installments') WITH ORDINALITY i
      UNION ALL
      SELECT pg_catalog.jsonb_build_object('id', i.value -> 'id', 'kind', l.key),
             (l.value::numeric * 100)::bigint, 3, i.ordinality, l.key::integer
        FROM pg_catalog.jsonb_array_elements(plan -> 'installments') WITH ORDINALITY i,
             pg_catalog.jsonb_each_text(i.value -> 'payment' -> 'lines') l
    ) q;
  FOR pay IN SELECT e.value FROM pg_catalog.jsonb_array_elements(p_payload -> 'payments') WITH ORDINALITY e ORDER BY e.ordinality LOOP
    payment_left := ((pay ->> 'amount')::numeric * 100)::bigint;
    shares := '[]'::jsonb;
    WHILE payment_left > 0 AND cursor_at <= COALESCE(pg_catalog.cardinality(due_parts), 0) LOOP
      taken := LEAST(payment_left, left_cents[cursor_at]);
      IF taken > 0 THEN
        shares := shares || pg_catalog.jsonb_build_array(due_parts[cursor_at] || pg_catalog.jsonb_build_object('cents', taken));
        left_cents[cursor_at] := left_cents[cursor_at] - taken;
        payment_left := payment_left - taken;
      END IF;
      IF left_cents[cursor_at] = 0 THEN
        cursor_at := cursor_at + 1;
      END IF;
    END LOOP;
    INSERT INTO public.credit_payment (
      id, economic_group_id, account_id, branch_id, terminal_id, cash_session_id, received_by, received_at, method, amount,
      excess, card_brand, authorization_code, receipt_id, installment_ids
    ) VALUES (
      (pay ->> 'id')::uuid, p_group_id, account.id, session_row.branch_id, p_terminal.id, session_row.id, receiver, received,
      pay ->> 'method', (pay ->> 'amount')::numeric, pg_catalog.round(payment_left::numeric / 100, 2),
      NULLIF(pg_catalog.btrim(pay ->> 'card_brand'), ''), NULLIF(pg_catalog.btrim(pay ->> 'authorization_code'), ''),
      v_receipt, CASE WHEN pg_catalog.cardinality(selected) <= 500 THEN selected END
    );
    INSERT INTO public.credit_allocation (
      economic_group_id, payment_id, installment_id, received_on, fee, interest, principal, interest_open_after,
      fee_open_after, accrued_on, line_principal
    )
    SELECT p_group_id, (pay ->> 'id')::uuid, g.id, v_day, g.fee, g.interest, g.principal,
           (i.value ->> 'interest_open_after')::numeric, (i.value ->> 'fee_open_after')::numeric, (i.value ->> 'accrued_on')::date, g.lines
      FROM (
        SELECT (s.value ->> 'id')::uuid AS id,
               COALESCE(pg_catalog.sum((s.value ->> 'cents')::numeric) FILTER (WHERE s.value ->> 'kind' = 'fee'), 0) / 100 AS fee,
               COALESCE(pg_catalog.sum((s.value ->> 'cents')::numeric) FILTER (WHERE s.value ->> 'kind' = 'interest'), 0) / 100 AS interest,
               COALESCE(pg_catalog.sum((s.value ->> 'cents')::numeric) FILTER (WHERE s.value ->> 'kind' NOT IN ('fee', 'interest')), 0) / 100 AS principal,
               COALESCE(pg_catalog.jsonb_object_agg(s.value ->> 'kind', pg_catalog.round((s.value ->> 'cents')::numeric / 100, 2))
                          FILTER (WHERE s.value ->> 'kind' NOT IN ('fee', 'interest')), '{}'::jsonb) AS lines
          FROM pg_catalog.jsonb_array_elements(shares) s
         GROUP BY s.value ->> 'id'
      ) g
      JOIN pg_catalog.jsonb_array_elements(plan -> 'installments') i ON (i.value ->> 'id')::uuid = g.id;
  END LOOP;

  -- Só depois dos abatimentos (contados no vencimento antigo): o vencimento novo.
  FOR item IN SELECT value FROM pg_catalog.jsonb_array_elements(changes) LOOP
    UPDATE public.credit_installment SET due_date = (item ->> 'new_due_date')::date WHERE id = (item ->> 'installment_id')::uuid;
    INSERT INTO public.credit_account_event (economic_group_id, account_id, kind, detail, reason, changed_by)
    SELECT p_group_id, account.id, 'due_date', item || pg_catalog.jsonb_build_object(
             'sale_id', COALESCE(i.sale_id, i.legacy_sale_id, i.operation_id), 'receipt_id', v_receipt),
           'Pagamento parcial no caixa', receiver
      FROM public.credit_installment i WHERE i.id = (item ->> 'installment_id')::uuid;
  END LOOP;

  IF (plan ->> 'excess')::numeric > 0 THEN
    INSERT INTO public.cash_alert (economic_group_id, branch_id, cash_session_id, kind, detail)
    VALUES (p_group_id, session_row.branch_id, session_row.id, 'credit_overpayment', pg_catalog.jsonb_build_object(
      'credit_receipt_id', v_receipt, 'amount', v_paid, 'excess', (plan ->> 'excess')::numeric));
  ELSIF (plan ->> 'due')::numeric <> (p_payload ->> 'expected_total')::numeric THEN
    -- Outro caixa ou a retaguarda mexeu na conta antes: o que o cliente ouviu no balcão não é o que valeu.
    INSERT INTO public.cash_alert (economic_group_id, branch_id, cash_session_id, kind, detail)
    VALUES (p_group_id, session_row.branch_id, session_row.id, 'credit_receipt_balance', pg_catalog.jsonb_build_object(
      'credit_receipt_id', v_receipt, 'amount', v_paid, 'expected', (p_payload ->> 'expected_total')::numeric, 'due', (plan ->> 'due')::numeric));
  END IF;
END;
$$;

-- O caixa sobe o recebimento novo como um item próprio.
CREATE OR REPLACE FUNCTION app.pdv_apply_item(
  p_terminal public.terminal, p_group_id uuid, p_kind text, p_item_id uuid, p_payload jsonb
) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  CASE p_kind
    WHEN 'log' THEN
      PERFORM app.sync_apply_log(p_terminal, p_group_id, p_item_id, p_payload);
    WHEN 'cash_session_open' THEN
      PERFORM app.sync_apply_cash_open(p_terminal, p_group_id, p_payload);
    WHEN 'sale' THEN
      PERFORM app.sync_apply_sale(p_terminal, p_group_id, p_payload);
      PERFORM app.sync_apply_sale_discount_mode(p_payload);
    WHEN 'sale_return' THEN
      PERFORM app.sync_apply_return(p_terminal, p_group_id, p_payload);
    WHEN 'quote' THEN
      PERFORM app.sync_apply_quote(p_terminal, p_group_id, p_payload);
    WHEN 'cash_movement' THEN
      PERFORM app.sync_apply_cash_movement(p_terminal, p_group_id, p_payload);
    WHEN 'cash_session_close' THEN
      PERFORM app.sync_apply_cash_close(p_terminal, p_group_id, p_payload);
    WHEN 'auth_event' THEN
      PERFORM app.sync_apply_auth_event(p_terminal, p_group_id, p_payload);
    WHEN 'face_enrollment' THEN
      PERFORM app.sync_apply_face_enrollment(p_terminal, p_group_id, p_payload);
    WHEN 'credit_payment' THEN
      PERFORM app.sync_apply_credit_payment(p_terminal, p_group_id, p_payload);
    WHEN 'credit_receipt' THEN
      PERFORM app.sync_apply_credit_receipt(p_terminal, p_group_id, p_payload);
    WHEN 'health_professional' THEN
      PERFORM app.sync_apply_pdv_prescriber(p_terminal, p_group_id, p_payload);
    WHEN 'nfce' THEN
      PERFORM app.sync_apply_nfce(p_terminal, p_group_id, p_payload);
    WHEN 'cart_discard' THEN
      PERFORM app.sync_apply_cart_discard(p_terminal, p_group_id, p_payload);
    WHEN 'sale_delivery' THEN
      PERFORM app.sync_apply_sale_delivery(p_terminal, p_group_id, p_payload);
    WHEN 'quote_delivery' THEN
      PERFORM app.sync_apply_quote_delivery(p_terminal, p_group_id, p_payload);
    WHEN 'delivery_settlement' THEN
      PERFORM app.sync_apply_delivery_settlement(p_terminal, p_group_id, p_payload);
    WHEN 'nfce_pending' THEN
      PERFORM app.sync_apply_nfce_pending(p_terminal, p_group_id, p_payload);
    WHEN 'nfce_resend_result' THEN
      PERFORM app.sync_apply_nfce_resend_result(p_terminal, p_group_id, p_payload);
    WHEN 'sale_checkout' THEN
      PERFORM app.sync_apply_sale_checkout(p_terminal, p_group_id, p_payload);
    WHEN 'sale_invoice_document' THEN
      PERFORM app.sync_apply_sale_invoice_document(p_terminal, p_group_id, p_payload);
    WHEN 'table_layout' THEN
      PERFORM app.sync_apply_table_layout(p_terminal, p_group_id, p_payload);
    WHEN 'purchase_request' THEN
      PERFORM app.sync_apply_purchase_request(p_terminal, p_group_id, p_payload);
    ELSE
      RAISE EXCEPTION 'O terminal enviou um tipo de registro desconhecido.'
        USING ERRCODE = 'FA959', DETAIL = pg_catalog.format('Tipo %s.', p_kind);
  END CASE;
END;
$$;

-- As parcelas descem com os produtos e o que cada um ainda deve.
CREATE OR REPLACE FUNCTION app.pdv_customer_data(p_terminal_id uuid, p_ids uuid[])
RETURNS TABLE (id uuid, data jsonb)
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT ids.id,
         CASE WHEN c.id IS NOT NULL THEN pg_catalog.jsonb_build_object(
           'code', c.code, 'person_type', c.person_type, 'name', c.name, 'trade_name', c.trade_name,
           'document', c.document, 'birth_date', c.birth_date, 'phone', c.phone, 'email', c.email,
           'postal_code', c.postal_code, 'street', c.street, 'street_number', c.street_number,
           'complement', c.complement, 'district', c.district, 'city', c.city, 'city_code', c.city_code,
           'state', c.state,
           'state_registration', c.state_registration,
           'ie_indicator', app.customer_ie_indicator(c.ie_indicator, c.state_registration),
           'customer_group_id', c.customer_group_id,
           -- Endereços e telefones (o principal primeiro), para a entrega escolher sem internet.
           'addresses', COALESCE((
             SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                      'id', a.id, 'label', a.label, 'postal_code', a.postal_code, 'street', a.street, 'street_number', a.street_number,
                      'complement', a.complement, 'district', a.district, 'city', a.city, 'city_code', a.city_code, 'state', a.state,
                      'reference', a.reference, 'is_primary', a.is_primary) ORDER BY a.is_primary DESC, a.created_at, a.id)
               FROM public.customer_address a WHERE a.customer_id = c.id AND a.deleted_at IS NULL), '[]'::jsonb),
           'phones', COALESCE((
             SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                      'id', p.id, 'label', p.label, 'number', p.number, 'whatsapp', p.whatsapp, 'is_primary', p.is_primary)
                      ORDER BY p.is_primary DESC, p.created_at, p.id)
               FROM public.customer_phone p WHERE p.customer_id = c.id AND p.deleted_at IS NULL), '[]'::jsonb),
           -- Compra por e-mail: só o endereço mascarado, e só quando a nota vai mesmo (cliente
           -- autorizou e a filial do terminal envia). É o aviso ao concluir a venda.
           'purchase_email_to', CASE WHEN app.purchase_email_consent(c.id) AND EXISTS (
               SELECT 1 FROM public.terminal t
                 JOIN public.branch_mail_account m ON m.branch_id = t.branch_id AND m.deleted_at IS NULL AND m.send_purchases
                WHERE t.id = p_terminal_id)
             THEN app.mask_email(c.email) END,
           -- Nota por WhatsApp: só o final do telefone, e só de quem a central pode avisar (o resto da
           -- condição é da filial e desce em sale_whatsapp, nos dados dela).
           'whatsapp_phone_end', app.customer_whatsapp_phone_end(c.id),
           'abc_curve', (
             SELECT a.curve FROM public.customer_abc a
              WHERE a.customer_id = c.id AND a.deleted_at IS NULL
                AND a.branch_id = (SELECT t.branch_id FROM public.terminal t WHERE t.id = p_terminal_id)
           ),
           'agreements', COALESCE((
             SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                      'agreement_id', a.id, 'name', a.name, 'registration', ca.registration,
                      'credit_limit', ca.credit_limit, 'used', app.agreement_used(c.id, a.id)) ORDER BY a.name)
               FROM public.customer_agreement ca
               JOIN public.agreement a ON a.id = ca.agreement_id AND a.deleted_at IS NULL
              WHERE ca.customer_id = c.id AND ca.deleted_at IS NULL
           ), '[]'::jsonb),
           -- Prescritores das receitas do cliente (o mais recente primeiro), sugeridos na próxima receita.
           'prescribers', COALESCE((
             SELECT pg_catalog.jsonb_agg(cp.health_professional_id ORDER BY cp.last_prescribed_at DESC, cp.health_professional_id)
               FROM public.customer_professional cp
               JOIN public.health_professional hp ON hp.id = cp.health_professional_id AND hp.deleted_at IS NULL AND hp.active
              WHERE cp.customer_id = c.id AND cp.deleted_at IS NULL
           ), '[]'::jsonb),
           -- Crediário: limite, parâmetros e parcelas em aberto, para vender e receber sem internet;
           -- as vendas das parcelas (com os produtos) e os números do cliente, para a tela de recebimento.
           'credit', (
             SELECT pg_catalog.jsonb_build_object(
                      'account_id', a.id, 'status', a.status, 'credit_limit', a.credit_limit,
                      'terms', app.credit_terms(a), 'policy', app.credit_policy_json(a.home_branch_id),
                      'installments', app.credit_states_by_line(a.id),
                      'sales', app.credit_open_sales(a.id),
                      'stats', app.credit_customer_stats(c.id),
                      'dependents', COALESCE((
                        SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                                 'id', d.id, 'name', d.name, 'relationship', d.relationship) ORDER BY d.name, d.id)
                          FROM public.customer_dependent d
                         WHERE d.customer_id = c.id AND d.credit_allowed AND d.deleted_at IS NULL
                      ), '[]'::jsonb))
               FROM public.credit_account a WHERE a.customer_id = c.id AND a.deleted_at IS NULL
           )
         ) END
    FROM pg_catalog.unnest(p_ids) AS ids(id)
    LEFT JOIN public.pdv_customer_cache cc
      ON cc.customer_id = ids.id AND cc.terminal_id = p_terminal_id AND cc.deleted_at IS NULL
    LEFT JOIN public.customer c ON c.id = ids.id AND c.deleted_at IS NULL
     AND c.economic_group_id = (
       SELECT co.economic_group_id FROM public.terminal t
         JOIN public.branch b ON b.id = t.branch_id JOIN public.company co ON co.id = b.company_id
        WHERE t.id = p_terminal_id)
     AND (cc.id IS NOT NULL OR app.credit_has_debt(ids.id))
$$;

-- Parcela quitada com desconto ou retirada também conta como paga (antes, só a soma dos recebimentos).
CREATE OR REPLACE FUNCTION app.credit_customer_stats(p_customer_id uuid) RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  WITH since AS (SELECT app.credit_today() - 365 AS day),
  paid AS (
    SELECT i.due_date, pg_catalog.max(al.received_on) AS paid_on
      FROM public.credit_installment i
      JOIN public.credit_account a ON a.id = i.account_id AND a.deleted_at IS NULL AND a.customer_id = p_customer_id
      JOIN public.credit_allocation al ON al.installment_id = i.id AND al.deleted_at IS NULL AND al.operation_id IS NULL
      LEFT JOIN public.credit_payment cp ON cp.id = al.payment_id AND cp.deleted_at IS NULL
     WHERE i.deleted_at IS NULL
     GROUP BY i.id, i.due_date, i.amount
    HAVING pg_catalog.sum(al.principal) >= i.amount
       AND pg_catalog.bool_and(cp.id IS NULL OR cp.method NOT IN ('return', 'cancel'))
  ),
  recent AS (SELECT p.* FROM paid p, since WHERE p.paid_on > since.day),
  sales AS (
    SELECT s.total FROM public.sale s, since
     WHERE s.customer_id = p_customer_id AND s.deleted_at IS NULL AND s.canceled_at IS NULL
       AND (s.sold_at AT TIME ZONE 'America/Sao_Paulo')::date > since.day
    UNION ALL
    SELECT s.total FROM public.imported_sale s, since
     WHERE s.customer_id = p_customer_id AND s.deleted_at IS NULL AND s.canceled_at IS NULL
       AND (s.emitted_at AT TIME ZONE 'America/Sao_Paulo')::date > since.day
  )
  SELECT pg_catalog.jsonb_build_object(
    'avg_payment_days', (SELECT pg_catalog.round(pg_catalog.avg(r.paid_on - r.due_date), 1) FROM recent r),
    'paid_installments', (SELECT pg_catalog.count(*) FROM recent),
    'on_time_installments', (SELECT pg_catalog.count(*) FROM recent r WHERE r.paid_on <= r.due_date),
    'avg_ticket', (SELECT pg_catalog.round(pg_catalog.avg(s.total), 2) FROM sales s),
    'sales_count', (SELECT pg_catalog.count(*) FROM sales),
    'customer_group_name', (SELECT g.name FROM public.customer c
                              JOIN public.customer_group g ON g.id = c.customer_group_id AND g.deleted_at IS NULL
                             WHERE c.id = p_customer_id)
  )
$$;

-- Conta do cliente: o que foi abatido sem dinheiro e os recebimentos novos, com quem liberou.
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
                      'abated', COALESCE(paid.abated, 0),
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
                        pg_catalog.sum(al.fee + al.interest) FILTER (WHERE al.payment_id IS NOT NULL) AS charges,
                        pg_catalog.sum(al.fee + al.interest + al.principal) FILTER (WHERE al.receipt_id IS NOT NULL) AS abated,
                        pg_catalog.bool_or(al.operation_id IS NOT NULL) AS renegotiated
                   FROM public.credit_allocation al WHERE al.installment_id = i.id AND al.deleted_at IS NULL
               ) paid ON true
              WHERE i.account_id = a.id AND i.deleted_at IS NULL
           ), '[]'::jsonb),
           'payments', COALESCE((
             SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                      'id', p.id, 'received_at', p.received_at, 'branch_name', pb.name, 'received_by_name', ru.name,
                      'method', p.method, 'amount', p.amount, 'excess', p.excess, 'receipt_id', p.receipt_id,
                      'fee', COALESCE((SELECT pg_catalog.sum(al.fee) FROM public.credit_allocation al WHERE al.payment_id = p.id), 0),
                      'interest', COALESCE((SELECT pg_catalog.sum(al.interest) FROM public.credit_allocation al WHERE al.payment_id = p.id), 0),
                      'principal', COALESCE((SELECT pg_catalog.sum(al.principal) FROM public.credit_allocation al WHERE al.payment_id = p.id), 0)
                    ) ORDER BY p.received_at DESC, p.id DESC)
               FROM public.credit_payment p
               JOIN public.branch pb ON pb.id = p.branch_id
               JOIN public.user_account ru ON ru.id = p.received_by
              WHERE p.account_id = a.id AND p.deleted_at IS NULL
           ), '[]'::jsonb),
           -- Recebimentos do PDV novo com abatimento ou vencimento mudado: o que foi abatido e quem liberou.
           'receipts', COALESCE((
             SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                      'id', r.id, 'received_at', r.received_at, 'branch_name', rb.name, 'received_by_name', ru.name,
                      'total', r.total, 'waived_fee', r.waived_fee, 'waived_interest', r.waived_interest,
                      'discount', r.discount, 'rounding', r.rounding, 'paid', r.paid, 'excess', r.excess,
                      'waive_released_by_name', wu.name, 'discount_released_by_name', du.name,
                      'rounding_released_by_name', nu.name, 'due_dates', r.detail -> 'due_dates'
                    ) ORDER BY r.received_at DESC, r.id DESC)
               FROM public.credit_receipt r
               JOIN public.branch rb ON rb.id = r.branch_id
               JOIN public.user_account ru ON ru.id = r.received_by
               LEFT JOIN public.user_account wu ON wu.id = r.waive_released_by
               LEFT JOIN public.user_account du ON du.id = r.discount_released_by
               LEFT JOIN public.user_account nu ON nu.id = r.rounding_released_by
              WHERE r.account_id = a.id AND r.deleted_at IS NULL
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

-- Liberações: a de permissão (retirar multa e juros) não tem tipo de limite.
CREATE OR REPLACE FUNCTION app.list_supervisor_releases(p_branch_id uuid DEFAULT NULL::uuid, p_from date DEFAULT NULL::date, p_to date DEFAULT NULL::date, p_action text DEFAULT NULL::text)
 RETURNS TABLE(id uuid, created_at timestamp with time zone, branch_id uuid, branch_name text, action text, limit_name text, unit text, value numeric, requester_limit numeric, releaser_limit numeric, requested_by_name text, released_by_name text, reason text, reference_id uuid)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  SELECT * FROM (
    SELECT sr.id, sr.created_at, sr.branch_id, b.name, sr.action, COALESCE(t.name, 'Permissão'), COALESCE(t.unit, 'money'), sr.value, sr.requester_limit,
           sr.releaser_limit, req.name, rel.name, sr.reason, sr.reference_id
      FROM public.supervisor_release sr
      JOIN public.branch b ON b.id = sr.branch_id
      LEFT JOIN public.limit_type t ON t.id = sr.limit_type_id
      JOIN public.user_account req ON req.id = sr.requested_by
      JOIN public.user_account rel ON rel.id = sr.released_by
     WHERE sr.economic_group_id = (SELECT app.current_user_group()) AND sr.deleted_at IS NULL
    UNION ALL
    SELECT cr.id, cr.created_at, cr.branch_id, b.name, 'purchases.cost', 'Custo da nota de compra', 'money',
           cr.entry_cost, cr.average_cost, NULL, NULL, rel.name, cr.reason, it.invoice_id
      FROM public.purchase_invoice_item_cost_release cr
      JOIN public.purchase_invoice_item it ON it.id = cr.item_id
      JOIN public.branch b ON b.id = cr.branch_id
      JOIN public.user_account rel ON rel.id = cr.released_by
     WHERE cr.economic_group_id = (SELECT app.current_user_group())
  ) AS releases (id, created_at, branch_id, branch_name, action, limit_name, unit, value, requester_limit,
                 releaser_limit, requested_by_name, released_by_name, reason, reference_id)
   WHERE releases.branch_id = ANY ((SELECT app.permitted_branch_ids('releases.view'))::uuid[])
     AND (p_branch_id IS NULL OR releases.branch_id = p_branch_id)
     AND (p_from IS NULL OR releases.created_at >= p_from::timestamp AT TIME ZONE 'America/Sao_Paulo')
     AND (p_to IS NULL OR releases.created_at < (p_to + 1)::timestamp AT TIME ZONE 'America/Sao_Paulo')
     AND (p_action IS NULL OR releases.action = p_action)
   ORDER BY releases.created_at DESC, releases.id DESC
   LIMIT 500
$function$;

REVOKE ALL ON ALL FUNCTIONS IN SCHEMA app FROM PUBLIC;
