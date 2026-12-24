-- Up Migration

-- Financeiro do fornecedor (pedido de 24/12/2026): as formas de pagamento negociadas e a taxa de boleto,
-- para conferir os títulos da nota de entrada com o combinado.
--   * O combinado vale para a rede; uma filial pode ter uma exceção, que vale inteira no lugar dele.
--   * Cada mudança é um registro novo: o anterior sai com exclusão lógica e fica como histórico.
--   * Na entrada, a nota sem duplicatas ganha as parcelas da forma principal, e a taxa já vem preenchida.
--   * A confirmação guarda o combinado do dia: mudar o cadastro depois não muda os títulos lançados.
--   * A conferência só avisa, nunca trava.

-- Lista de até 10 formas: {method, days: [dias da emissão, em ordem], discount_percent, main}. Uma, e só
-- uma, é a principal.
CREATE FUNCTION app.valid_supplier_payment_options(p_options jsonb) RETURNS boolean
LANGUAGE plpgsql IMMUTABLE
SET search_path = ''
AS $$
DECLARE
  o jsonb;
  d jsonb;
  v_last integer;
  v_main integer := 0;
BEGIN
  IF pg_catalog.jsonb_typeof(p_options) IS DISTINCT FROM 'array' OR pg_catalog.jsonb_array_length(p_options) > 10 THEN
    RETURN false;
  END IF;
  FOR o IN SELECT value FROM pg_catalog.jsonb_array_elements(p_options) LOOP
    IF pg_catalog.jsonb_typeof(o) <> 'object'
       OR COALESCE(o ->> 'method', '') NOT IN ('boleto', 'pix', 'transfer', 'cash', 'card', 'check', 'debit', 'other')
       OR pg_catalog.jsonb_typeof(o -> 'main') IS DISTINCT FROM 'boolean'
       OR pg_catalog.jsonb_typeof(o -> 'discount_percent') IS DISTINCT FROM 'number'
       OR pg_catalog.jsonb_typeof(o -> 'days') IS DISTINCT FROM 'array' THEN
      RETURN false;
    END IF;
    IF pg_catalog.jsonb_array_length(o -> 'days') NOT BETWEEN 1 AND 24
       OR (o ->> 'discount_percent')::numeric < 0 OR (o ->> 'discount_percent')::numeric >= 100
       OR (o ->> 'discount_percent')::numeric <> pg_catalog.round((o ->> 'discount_percent')::numeric, 2) THEN
      RETURN false;
    END IF;
    v_last := -1;
    FOR d IN SELECT value FROM pg_catalog.jsonb_array_elements(o -> 'days') LOOP
      IF pg_catalog.jsonb_typeof(d) <> 'number' OR (d #>> '{}') !~ '^[0-9]{1,3}$' THEN
        RETURN false;
      END IF;
      IF (d #>> '{}')::integer <= v_last OR (d #>> '{}')::integer > 365 THEN
        RETURN false;
      END IF;
      v_last := (d #>> '{}')::integer;
    END LOOP;
    IF (o ->> 'main')::boolean THEN
      v_main := v_main + 1;
    END IF;
  END LOOP;
  RETURN pg_catalog.jsonb_array_length(p_options) = 0 OR v_main = 1;
END;
$$;

CREATE TABLE supplier_finance (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  supplier_id uuid NOT NULL REFERENCES supplier (id),
  -- Vazio: vale para a rede. Preenchido: exceção desta filial.
  branch_id uuid REFERENCES branch (id),
  payment_options jsonb NOT NULL CONSTRAINT supplier_finance_payment_options_check CHECK (app.valid_supplier_payment_options(payment_options)),
  -- Por boleto. Vazio: não combinado (não confere); zero: o fornecedor não cobra.
  bank_fee numeric(15, 2) CONSTRAINT supplier_finance_bank_fee_check CHECK (bank_fee BETWEEN 0 AND 9999.99),
  user_id uuid NOT NULL REFERENCES user_account (id),
  -- Quem tirou a exceção da filial (a que foi trocada por outra fica vazia).
  removed_by uuid REFERENCES user_account (id),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid,
  CONSTRAINT supplier_finance_removed_check CHECK (removed_by IS NULL OR (deleted_at IS NOT NULL AND branch_id IS NOT NULL))
);
CREATE UNIQUE INDEX supplier_finance_network_key ON supplier_finance (supplier_id) WHERE branch_id IS NULL AND deleted_at IS NULL;
CREATE UNIQUE INDEX supplier_finance_branch_key ON supplier_finance (supplier_id, branch_id) WHERE branch_id IS NOT NULL AND deleted_at IS NULL;
CREATE INDEX supplier_finance_supplier_id_idx ON supplier_finance (supplier_id, id);
CREATE INDEX supplier_finance_economic_group_id_idx ON supplier_finance (economic_group_id);
CREATE INDEX supplier_finance_branch_id_idx ON supplier_finance (branch_id);
CREATE INDEX supplier_finance_user_id_idx ON supplier_finance (user_id);
CREATE INDEX supplier_finance_removed_by_idx ON supplier_finance (removed_by) WHERE removed_by IS NOT NULL;
CALL app.apply_table_standard('public.supplier_finance');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON supplier_finance
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns(
    'economic_group_id', 'supplier_id', 'branch_id', 'payment_options', 'bank_fee', 'user_id');
CREATE POLICY supplier_finance_select ON supplier_finance FOR SELECT TO farmaerp_app
  USING (economic_group_id = (SELECT app.current_user_group())
         AND (branch_id IS NULL OR branch_id = ANY ((SELECT app.allowed_branch_ids())::uuid[]))
         AND (SELECT app.has_permission_anywhere('purchases.view') OR app.has_permission_anywhere('purchases.manage')));
CREATE VIEW v_supplier_finance WITH (security_invoker = true) AS SELECT * FROM supplier_finance WHERE deleted_at IS NULL;
GRANT SELECT ON supplier_finance, v_supplier_finance TO farmaerp_app;

-- O que vale para o fornecedor na filial: a exceção dela ou o da rede. Nenhuma linha: nada combinado.
CREATE FUNCTION app.supplier_finance_for(p_supplier_id uuid, p_branch_id uuid) RETURNS SETOF public.supplier_finance
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT * FROM public.supplier_finance f
   WHERE f.supplier_id = p_supplier_id AND f.deleted_at IS NULL AND (f.branch_id IS NULL OR f.branch_id = p_branch_id)
   ORDER BY f.branch_id NULLS LAST LIMIT 1
$$;

-- A forma que se compara com os vencimentos (em ordem): a que tem o mesmo número de parcelas e nenhum
-- prazo menor, com a principal na frente; se nenhuma serve, a principal. A tela faz a mesma escolha
-- (apps/web/src/app/fornecedores/terms.ts).
CREATE FUNCTION app.supplier_term_option(p_options jsonb, p_issued date, p_dues date[]) RETURNS jsonb
LANGUAGE sql IMMUTABLE
SET search_path = ''
AS $$
  SELECT o.value
    FROM pg_catalog.jsonb_array_elements(p_options) WITH ORDINALITY AS o(value, position)
   ORDER BY (pg_catalog.jsonb_array_length(o.value -> 'days') = pg_catalog.cardinality(p_dues)
             AND NOT EXISTS (
               SELECT 1
                 FROM pg_catalog.unnest(p_dues) WITH ORDINALITY AS t(due, position)
                 JOIN pg_catalog.jsonb_array_elements_text(o.value -> 'days') WITH ORDINALITY AS d(days, position) ON d.position = t.position
                WHERE t.due < p_issued + d.days::integer)) DESC,
            (o.value ->> 'main')::boolean DESC, o.position
   LIMIT 1
$$;

-- Grava o combinado da rede (branch vazio) ou a exceção de uma filial. p_data: branch, bankFee (vazio:
-- não combinado) e options [{method, days, discountPercent, main}]. Sem mudança, nada é gravado.
CREATE FUNCTION app.save_supplier_finance(p_supplier_id uuid, p_data jsonb) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_group uuid := app.require_purchases_manage();
  d jsonb := COALESCE(p_data, '{}'::jsonb);
  v_branch uuid;
  v_fee numeric;
  v_options jsonb;
  v_current public.supplier_finance;
  v_id uuid;
BEGIN
  -- O fornecedor é a trava: duas pessoas salvando ao mesmo tempo entram uma de cada vez.
  PERFORM 1 FROM public.supplier s WHERE s.id = p_supplier_id AND s.economic_group_id = v_group AND s.deleted_at IS NULL FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.' USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('supplier %s.', p_supplier_id);
  END IF;
  BEGIN
    v_branch := NULLIF(d ->> 'branch', '')::uuid;
    IF pg_catalog.jsonb_typeof(d -> 'bankFee') IN ('number', 'string') THEN
      v_fee := app.payable_adjustment(d -> 'bankFee');
      IF v_fee IS NULL OR v_fee > 9999.99 THEN
        RAISE EXCEPTION 'taxa';
      END IF;
    ELSIF COALESCE(pg_catalog.jsonb_typeof(d -> 'bankFee'), 'null') <> 'null' THEN
      RAISE EXCEPTION 'taxa';
    END IF;
    SELECT COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
             'method', o.value -> 'method', 'days', o.value -> 'days',
             'discount_percent', COALESCE(NULLIF(o.value -> 'discountPercent', 'null'::jsonb), '0'::jsonb),
             'main', COALESCE(o.value -> 'main', 'false'::jsonb)) ORDER BY o.position), '[]'::jsonb)
      INTO v_options
      FROM pg_catalog.jsonb_array_elements(COALESCE(d -> 'options', '[]'::jsonb)) WITH ORDINALITY AS o(value, position);
    IF NOT app.valid_supplier_payment_options(v_options) THEN
      RAISE EXCEPTION 'formas';
    END IF;
  EXCEPTION WHEN OTHERS THEN
    RAISE EXCEPTION 'As condições combinadas com o fornecedor são inválidas.' USING ERRCODE = 'FA418', DETAIL = pg_catalog.format('supplier %s.', p_supplier_id);
  END;
  IF v_branch IS NOT NULL AND NOT app.has_permission('purchases.manage', v_branch) THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.' USING ERRCODE = 'FA002', DETAIL = pg_catalog.format('purchases.manage na filial %s.', v_branch);
  END IF;
  SELECT * INTO v_current FROM public.supplier_finance f
   WHERE f.supplier_id = p_supplier_id AND f.branch_id IS NOT DISTINCT FROM v_branch AND f.deleted_at IS NULL;
  IF v_current.id IS NOT NULL AND v_current.payment_options = v_options AND v_current.bank_fee IS NOT DISTINCT FROM v_fee THEN
    RETURN v_current.id;
  END IF;
  UPDATE public.supplier_finance SET deleted_at = pg_catalog.clock_timestamp() WHERE id = v_current.id;
  INSERT INTO public.supplier_finance (economic_group_id, supplier_id, branch_id, payment_options, bank_fee, user_id)
  VALUES (v_group, p_supplier_id, v_branch, v_options, v_fee, app.current_user_id())
  RETURNING id INTO v_id;
  RETURN v_id;
END;
$$;

-- Tira a exceção da filial: ela volta a seguir o combinado da rede.
CREATE FUNCTION app.remove_supplier_finance(p_supplier_id uuid, p_branch_id uuid) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_group uuid := app.require_purchases_manage();
BEGIN
  IF NOT app.has_permission('purchases.manage', p_branch_id) THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.' USING ERRCODE = 'FA002', DETAIL = pg_catalog.format('purchases.manage na filial %s.', p_branch_id);
  END IF;
  UPDATE public.supplier_finance SET deleted_at = pg_catalog.clock_timestamp(), removed_by = app.current_user_id()
   WHERE supplier_id = p_supplier_id AND branch_id = p_branch_id AND economic_group_id = v_group AND deleted_at IS NULL;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.' USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('Exceção do fornecedor %s na filial %s.', p_supplier_id, p_branch_id);
  END IF;
END;
$$;

-- A aba Financeiro: o da rede, as exceções das filiais da pessoa, onde ela pode criar exceção e as 50
-- últimas mudanças.
CREATE FUNCTION app.supplier_finance_detail(p_supplier_id uuid) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_manage boolean := app.has_permission_anywhere('purchases.manage');
  v_branches uuid[] := app.allowed_branch_ids();
BEGIN
  IF NOT v_manage AND NOT app.has_permission_anywhere('purchases.view') THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.' USING ERRCODE = 'FA002', DETAIL = 'Financeiro do fornecedor sem purchases.view.';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.supplier s WHERE s.id = p_supplier_id AND s.economic_group_id = app.current_user_group() AND s.deleted_at IS NULL) THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.' USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('supplier %s.', p_supplier_id);
  END IF;
  RETURN pg_catalog.jsonb_build_object(
    'can_manage', v_manage,
    'network', (SELECT pg_catalog.jsonb_build_object('options', f.payment_options, 'bank_fee', f.bank_fee)
                  FROM public.supplier_finance f WHERE f.supplier_id = p_supplier_id AND f.branch_id IS NULL AND f.deleted_at IS NULL),
    'exceptions', COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
               'branch_id', b.id, 'branch_name', b.name, 'options', f.payment_options, 'bank_fee', f.bank_fee,
               'can_manage', app.has_permission('purchases.manage', b.id)) ORDER BY b.name, b.id)
        FROM public.supplier_finance f JOIN public.branch b ON b.id = f.branch_id
       WHERE f.supplier_id = p_supplier_id AND f.deleted_at IS NULL AND f.branch_id = ANY (v_branches)), '[]'::jsonb),
    'branches', COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('id', b.id, 'name', b.name) ORDER BY b.name, b.id)
        FROM public.branch b
       WHERE b.id = ANY (app.permitted_branch_ids('purchases.manage')) AND b.deleted_at IS NULL
         AND NOT EXISTS (SELECT 1 FROM public.supplier_finance f WHERE f.supplier_id = p_supplier_id AND f.branch_id = b.id AND f.deleted_at IS NULL)), '[]'::jsonb),
    'history', COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
               'id', h.id, 'at', h.at, 'removed', h.removed, 'user_name', u.name, 'branch_name', b.name, 'options', h.payment_options, 'bank_fee', h.bank_fee)
               ORDER BY h.at DESC, h.id DESC, h.removed)
        FROM (SELECT x.* FROM (
                SELECT f.id, f.created_at AS at, false AS removed, f.user_id, f.branch_id, f.payment_options, f.bank_fee
                  FROM public.supplier_finance f WHERE f.supplier_id = p_supplier_id
                UNION ALL
                SELECT f.id, f.deleted_at, true, f.removed_by, f.branch_id, f.payment_options, f.bank_fee
                  FROM public.supplier_finance f WHERE f.supplier_id = p_supplier_id AND f.removed_by IS NOT NULL) x
               WHERE x.branch_id IS NULL OR x.branch_id = ANY (v_branches)
               ORDER BY x.at DESC, x.id DESC LIMIT 50) h
        JOIN public.user_account u ON u.id = h.user_id
        LEFT JOIN public.branch b ON b.id = h.branch_id), '[]'::jsonb));
END;
$$;

-- O combinado guardado no lançamento: na confirmação, a forma comparada, a taxa e quantos títulos
-- vieram; em cada título, o vencimento e a taxa que deveria ter.
ALTER TABLE purchase_payable_confirmation
  ADD COLUMN agreed_terms jsonb CONSTRAINT purchase_payable_confirmation_agreed_terms_check CHECK (pg_catalog.jsonb_typeof(agreed_terms) = 'object'),
  DROP CONSTRAINT purchase_payable_confirmation_source_check;
ALTER TABLE purchase_payable_confirmation
  -- terms: as parcelas da forma principal combinada com o fornecedor.
  ADD CONSTRAINT purchase_payable_confirmation_source_check CHECK (source IN ('xml', 'terms', 'suggested'));
DROP TRIGGER block_immutable_columns ON purchase_payable_confirmation;
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON purchase_payable_confirmation
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns(
    'economic_group_id', 'branch_id', 'invoice_id', 'source', 'edited', 'invoice_total', 'payable_total', 'confirmed_by', 'confirmed_at', 'agreed_terms');
CREATE OR REPLACE VIEW v_purchase_payable_confirmation WITH (security_invoker = true) AS
  SELECT * FROM purchase_payable_confirmation WHERE deleted_at IS NULL;
ALTER TABLE purchase_payable
  ADD COLUMN agreed_due_date date,
  ADD COLUMN agreed_bank_fee numeric(15, 2) CONSTRAINT purchase_payable_agreed_bank_fee_check CHECK (agreed_bank_fee >= 0);
CREATE OR REPLACE VIEW v_purchase_payable WITH (security_invoker = true) AS SELECT * FROM purchase_payable WHERE deleted_at IS NULL;
DROP TRIGGER block_immutable_columns ON purchase_payable;
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON purchase_payable
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns(
    'economic_group_id', 'branch_id', 'expense_id', 'supplier_id', 'line', 'is_merge', 'split_from_id', 'is_import', 'import_key',
    'agreed_due_date', 'agreed_bank_fee');

-- As partes de um título dividido seguem o combinado do título de onde saíram.
CREATE FUNCTION app.inherit_agreed_terms() RETURNS trigger
LANGUAGE plpgsql
SET search_path = ''
AS $$
BEGIN
  SELECT o.agreed_due_date, o.agreed_bank_fee INTO NEW.agreed_due_date, NEW.agreed_bank_fee
    FROM public.purchase_payable o WHERE o.id = NEW.split_from_id;
  RETURN NEW;
END;
$$;
CREATE TRIGGER inherit_agreed_terms BEFORE INSERT ON purchase_payable
  FOR EACH ROW WHEN (NEW.split_from_id IS NOT NULL) EXECUTE FUNCTION app.inherit_agreed_terms();

-- Sugestão dos títulos (0269), agora com as parcelas e a taxa combinadas com o fornecedor.
CREATE OR REPLACE FUNCTION app.purchase_payable_suggestion(p_invoice public.purchase_invoice)
RETURNS TABLE (source text, titles jsonb)
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  WITH recovered AS (
    SELECT r.number, r.due_date, r.amount FROM app.recovered_payables(p_invoice.id) r
  ), finance AS (
    -- O combinado com o fornecedor. Com títulos recuperados de uma entrada excluída, não se aplica: o
    -- que falta é só uma parte do que foi combinado.
    SELECT f.payment_options, f.bank_fee
      FROM app.supplier_finance_for(p_invoice.supplier_id, p_invoice.branch_id) f
     WHERE NOT EXISTS (SELECT 1 FROM recovered)
  ), main_option AS (
    SELECT o.value FROM finance f CROSS JOIN pg_catalog.jsonb_array_elements(f.payment_options) AS o(value)
     WHERE (o.value ->> 'main')::boolean
  ), fee AS (
    -- A taxa de boleto já vem no título quando se paga por boleto.
    SELECT CASE WHEN f.bank_fee > 0 AND COALESCE((SELECT m.value ->> 'method' FROM main_option m), 'boleto') = 'boleto'
                THEN pg_catalog.jsonb_build_object('bank_fee', f.bank_fee) ELSE '{}'::jsonb END AS value
      FROM (SELECT (SELECT x.bank_fee FROM finance x) AS bank_fee) f
  ), marked AS (
    SELECT x.*, EXISTS (
             SELECT 1 FROM recovered r
              WHERE (r.number IS NOT NULL AND x.number IS NOT NULL AND pg_catalog.lower(pg_catalog.btrim(r.number)) = pg_catalog.lower(pg_catalog.btrim(x.number)))
                 OR (r.due_date = COALESCE(x.due_date, (p_invoice.issued_at AT TIME ZONE 'America/Sao_Paulo')::date) AND r.amount = x.amount)) AS covered
      FROM public.purchase_invoice_installment x
     WHERE x.invoice_id = p_invoice.id AND x.deleted_at IS NULL AND x.amount > 0
  ), xml AS (
    SELECT pg_catalog.count(*) AS total_count,
           COALESCE(pg_catalog.sum(x.amount) FILTER (WHERE NOT x.covered), 0) AS rest_total,
           pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
             'number', x.number,
             'due_date', COALESCE(x.due_date, (p_invoice.issued_at AT TIME ZONE 'America/Sao_Paulo')::date),
             'amount', x.amount) || (SELECT fee.value FROM fee) ORDER BY x.line) FILTER (WHERE NOT x.covered) AS titles
      FROM marked x
  ), rest AS (
    SELECT app.purchase_payable_base(p_invoice) - COALESCE((SELECT pg_catalog.sum(r.amount) FROM recovered r), 0) AS amount,
           EXISTS (SELECT 1 FROM recovered) AS has_recovered
  ), choice AS (
    -- As duplicatas valem sem recuperados (como sempre) ou quando, com eles, fecham o valor.
    SELECT xml.*, rest.amount AS rest_amount, xml.total_count > 0 AND (NOT rest.has_recovered OR xml.rest_total = rest.amount) AS use_xml
      FROM xml CROSS JOIN rest
  ), terms AS (
    -- Uma parcela por prazo combinado, contado da emissão; os centavos que sobram vão na última.
    SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
             'number', NULL,
             'due_date', (p_invoice.issued_at AT TIME ZONE 'America/Sao_Paulo')::date + d.days::integer,
             'amount', CASE WHEN d.position < n.total THEN pg_catalog.trunc(c.rest_amount / n.total, 2)
                            ELSE c.rest_amount - pg_catalog.trunc(c.rest_amount / n.total, 2) * (n.total - 1) END)
             || (SELECT fee.value FROM fee) ORDER BY d.position) AS titles
      FROM main_option m
     CROSS JOIN choice c
     CROSS JOIN LATERAL (SELECT pg_catalog.jsonb_array_length(m.value -> 'days') AS total) n
     CROSS JOIN LATERAL pg_catalog.jsonb_array_elements_text(m.value -> 'days') WITH ORDINALITY AS d(days, position)
     WHERE c.rest_amount >= n.total * 0.01
  )
  SELECT CASE WHEN c.use_xml THEN 'xml' WHEN (SELECT t.titles FROM terms t) IS NOT NULL THEN 'terms' ELSE 'suggested' END,
         CASE WHEN c.use_xml THEN COALESCE(c.titles, '[]'::jsonb)
              -- Sem duplicatas no XML: pelo combinado com o fornecedor.
              WHEN (SELECT t.titles FROM terms t) IS NOT NULL THEN (SELECT t.titles FROM terms t)
              -- Sem combinado: um título com o que falta; nada a pagar, lista vazia.
              WHEN c.rest_amount > 0 THEN pg_catalog.jsonb_build_array(pg_catalog.jsonb_build_object(
                'number', NULL, 'due_date', (p_invoice.issued_at AT TIME ZONE 'America/Sao_Paulo')::date, 'amount', c.rest_amount)
                || (SELECT fee.value FROM fee))
              ELSE '[]'::jsonb END
    FROM choice c
$$;

-- Confirmação (0269), agora guardando o combinado.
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
    p_titles IS NOT NULL AND p_titles <> v_suggestion.titles, v_base, v_total, app.current_user_id(), v_agreed
  ) RETURNING id INTO v_confirmation_id;
  -- Os recuperados entram nesta confirmação com o número de linha deles; os novos vêm depois.
  UPDATE public.purchase_payable p SET confirmation_id = v_confirmation_id, kept_access_key = NULL
   WHERE p.invoice_id = v_invoice.id AND p.deleted_at IS NULL AND p.kept_access_key IS NOT NULL;
  INSERT INTO public.purchase_payable (
    economic_group_id, branch_id, invoice_id, confirmation_id, supplier_id, line, number, due_date, amount, discount, surcharge, bank_fee,
    agreed_due_date, agreed_bank_fee)
  SELECT v_invoice.economic_group_id, v_invoice.branch_id, v_invoice.id, v_confirmation_id, v_invoice.supplier_id,
         v_first_line + t.ordinality, NULLIF(pg_catalog.btrim(t.value ->> 'number'), ''), (t.value ->> 'due_date')::date, (t.value ->> 'amount')::numeric,
         app.payable_adjustment(t.value -> 'discount'), app.payable_adjustment(t.value -> 'surcharge'), app.payable_adjustment(t.value -> 'bank_fee'),
         -- A primeira parcela a vencer com o primeiro prazo, e assim por diante; as que passam ficam sem prazo.
         v_issued + (v_option -> 'days' ->> (pg_catalog.row_number() OVER (ORDER BY (t.value ->> 'due_date')::date, t.ordinality) - 1)::integer)::integer,
         CASE WHEN v_agreed IS NOT NULL THEN v_finance.bank_fee END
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
                                        'titles', pg_catalog.jsonb_array_length(v_titles) + v_recovered_count, 'payable_total', v_total,
                                        'invoice_total', v_base, 'difference', v_total - v_base)
          || CASE WHEN v_recovered_count > 0 THEN pg_catalog.jsonb_build_object('recovered', v_recovered_count) ELSE '{}'::jsonb END,
          app.current_user_id());

  PERFORM app.post_purchase_invoice(v_invoice.id);
  RETURN pg_catalog.jsonb_build_object('payable_total', v_total, 'difference', v_total - v_base, 'status', 'posted');
END;
$$;

-- Tela do contas a pagar da nota (0297), agora com o combinado.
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

-- Contas a pagar (0300), agora com o que está fora do combinado e o filtro terms = off.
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
GRANT EXECUTE ON FUNCTION app.save_supplier_finance(uuid, jsonb), app.remove_supplier_finance(uuid, uuid),
  app.supplier_finance_detail(uuid) TO farmaerp_app;
