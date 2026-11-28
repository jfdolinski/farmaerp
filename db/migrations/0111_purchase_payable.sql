-- Up Migration

-- Entrada de mercadoria em fluxo (EN-3): o contas a pagar da nota, confirmado antes do lançamento.
--   * Os títulos vêm das duplicatas do XML (fonte "xml"); sem duplicatas, a sugestão é um título com
--     o valor da nota vencendo na emissão (fonte "suggested"). A pessoa pode mudar valores e
--     vencimentos, acrescentar e tirar títulos.
--   * Total confirmado diferente do valor da nota: a diferença é rateada pelos itens na proporção
--     do valor de cada um na nota (valor do item com desconto, frete, seguro, outras despesas, IPI,
--     ST e FCP-ST); o último item fica com a sobra do arredondamento. O ajuste entra no custo de
--     entrada de cada item (e daí no custo médio).
--   * Confirmar grava os títulos e lança a nota de uma vez. A nota só é lançada com o contas a
--     pagar confirmado. Estornada, volta para a conferência e o contas a pagar pode ser confirmado de
--     novo (os títulos anteriores saem).
-- Baixa e pagamento dos títulos ficam para o módulo financeiro.

ALTER TABLE purchase_invoice_item
  ADD COLUMN cost_adjustment numeric(15, 2) NOT NULL DEFAULT 0
    CONSTRAINT purchase_invoice_item_cost_adjustment_check CHECK (cost_adjustment BETWEEN -9999999999999 AND 9999999999999);

CREATE TABLE purchase_payable_confirmation (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  branch_id uuid NOT NULL REFERENCES branch (id),
  invoice_id uuid NOT NULL REFERENCES purchase_invoice (id),
  -- De onde veio a sugestão: das duplicatas do XML ou do valor da nota.
  source text NOT NULL CONSTRAINT purchase_payable_confirmation_source_check CHECK (source IN ('xml', 'suggested')),
  -- Se a pessoa mudou algo da sugestão.
  edited boolean NOT NULL,
  invoice_total numeric(15, 2) NOT NULL CONSTRAINT purchase_payable_confirmation_invoice_total_check CHECK (invoice_total >= 0),
  payable_total numeric(15, 2) NOT NULL CONSTRAINT purchase_payable_confirmation_payable_total_check CHECK (payable_total > 0),
  confirmed_by uuid NOT NULL REFERENCES user_account (id),
  confirmed_at timestamptz NOT NULL DEFAULT now(),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid
);
CREATE UNIQUE INDEX purchase_payable_confirmation_invoice_key ON purchase_payable_confirmation (invoice_id) WHERE deleted_at IS NULL;
CREATE INDEX purchase_payable_confirmation_economic_group_id_idx ON purchase_payable_confirmation (economic_group_id);
CREATE INDEX purchase_payable_confirmation_branch_id_idx ON purchase_payable_confirmation (branch_id);
CREATE INDEX purchase_payable_confirmation_confirmed_by_idx ON purchase_payable_confirmation (confirmed_by);
CALL app.apply_table_standard('public.purchase_payable_confirmation');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON purchase_payable_confirmation
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns(
    'economic_group_id', 'branch_id', 'invoice_id', 'source', 'edited', 'invoice_total', 'payable_total', 'confirmed_by', 'confirmed_at');
CREATE POLICY purchase_payable_confirmation_select ON purchase_payable_confirmation FOR SELECT TO farmaerp_app
  USING (economic_group_id = (SELECT app.current_user_group()) AND branch_id = ANY (app.allowed_branch_ids()));
CREATE VIEW v_purchase_payable_confirmation WITH (security_invoker = true) AS
  SELECT * FROM purchase_payable_confirmation WHERE deleted_at IS NULL;
GRANT SELECT ON purchase_payable_confirmation, v_purchase_payable_confirmation TO farmaerp_app;

-- Títulos a pagar ao fornecedor (abertos; a baixa vem com o financeiro).
CREATE TABLE purchase_payable (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  branch_id uuid NOT NULL REFERENCES branch (id),
  invoice_id uuid NOT NULL REFERENCES purchase_invoice (id),
  confirmation_id uuid NOT NULL REFERENCES purchase_payable_confirmation (id),
  supplier_id uuid REFERENCES supplier (id),
  line smallint NOT NULL CONSTRAINT purchase_payable_line_check CHECK (line BETWEEN 1 AND 120),
  number text CONSTRAINT purchase_payable_number_check CHECK (length(btrim(number)) BETWEEN 1 AND 60),
  due_date date NOT NULL,
  amount numeric(15, 2) NOT NULL CONSTRAINT purchase_payable_amount_check CHECK (amount > 0),
  status text NOT NULL DEFAULT 'open' CONSTRAINT purchase_payable_status_check CHECK (status IN ('open')),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid
);
CREATE UNIQUE INDEX purchase_payable_line_key ON purchase_payable (confirmation_id, line) WHERE deleted_at IS NULL;
CREATE INDEX purchase_payable_invoice_idx ON purchase_payable (invoice_id);
CREATE INDEX purchase_payable_economic_group_id_idx ON purchase_payable (economic_group_id);
CREATE INDEX purchase_payable_branch_due_idx ON purchase_payable (branch_id, due_date) WHERE deleted_at IS NULL;
CREATE INDEX purchase_payable_supplier_id_idx ON purchase_payable (supplier_id);
CALL app.apply_table_standard('public.purchase_payable');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON purchase_payable
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns(
    'economic_group_id', 'branch_id', 'invoice_id', 'confirmation_id', 'supplier_id', 'line', 'number', 'due_date', 'amount');
CREATE POLICY purchase_payable_select ON purchase_payable FOR SELECT TO farmaerp_app
  USING (economic_group_id = (SELECT app.current_user_group()) AND branch_id = ANY (app.allowed_branch_ids()));
CREATE VIEW v_purchase_payable WITH (security_invoker = true) AS SELECT * FROM purchase_payable WHERE deleted_at IS NULL;
GRANT SELECT ON purchase_payable, v_purchase_payable TO farmaerp_app;

ALTER TABLE purchase_invoice_audit DROP CONSTRAINT purchase_invoice_audit_kind_check;
ALTER TABLE purchase_invoice_audit ADD CONSTRAINT purchase_invoice_audit_kind_check CHECK (kind IN (
  'linked', 'unlinked', 'batch_added', 'batch_removed', 'cost_released', 'discarded', 'fraction_changed', 'returned', 'arrived',
  'checkin_counted', 'checkin_accepted', 'payable_confirmed'
));

-- Valor do item na nota (a base do rateio e do custo).
CREATE FUNCTION app.purchase_item_value(p_item public.purchase_invoice_item) RETURNS numeric
LANGUAGE sql IMMUTABLE
SET search_path = ''
AS $$
  SELECT p_item.products_value - p_item.discount_value + p_item.freight_value + p_item.insurance_value + p_item.other_value
         + p_item.ipi_value + p_item.st_value + p_item.fcp_st_value
$$;

-- Sugestão dos títulos: as duplicatas do XML ou, sem elas, um título com o valor da nota na emissão.
CREATE FUNCTION app.purchase_payable_suggestion(p_invoice public.purchase_invoice)
RETURNS TABLE (source text, titles jsonb)
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  WITH xml AS (
    SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
             'number', x.number,
             'due_date', COALESCE(x.due_date, (p_invoice.issued_at AT TIME ZONE 'America/Sao_Paulo')::date),
             'amount', x.amount) ORDER BY x.line) AS titles
      FROM public.purchase_invoice_installment x
     WHERE x.invoice_id = p_invoice.id AND x.deleted_at IS NULL AND x.amount > 0
  )
  SELECT CASE WHEN xml.titles IS NULL THEN 'suggested' ELSE 'xml' END,
         COALESCE(xml.titles, pg_catalog.jsonb_build_array(pg_catalog.jsonb_build_object(
           'number', NULL, 'due_date', (p_invoice.issued_at AT TIME ZONE 'America/Sao_Paulo')::date, 'amount', p_invoice.invoice_total)))
    FROM xml
$$;
REVOKE ALL ON FUNCTION app.purchase_payable_suggestion(public.purchase_invoice) FROM PUBLIC;

-- Rateio da diferença pelos itens: [{item_id, value, share, adjustment}]; o último item fica com a sobra.
CREATE FUNCTION app.purchase_payable_apportionment(p_invoice_id uuid, p_difference numeric) RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  WITH items AS (
    SELECT it.id, it.item_number, it.description, app.purchase_item_value(it) AS value
      FROM public.purchase_invoice_item it
     WHERE it.invoice_id = p_invoice_id AND it.deleted_at IS NULL
  ), base AS (
    SELECT pg_catalog.sum(i.value) AS total FROM items i
  ), shared AS (
    SELECT i.*, CASE WHEN b.total > 0 THEN i.value / b.total ELSE 0 END AS share,
           CASE WHEN b.total > 0 THEN pg_catalog.round(p_difference * i.value / b.total, 2) ELSE 0 END AS rounded,
           pg_catalog.row_number() OVER (ORDER BY i.item_number DESC) AS from_last
      FROM items i CROSS JOIN base b
  )
  SELECT COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
           'item_id', s.id, 'item_number', s.item_number, 'description', s.description, 'value', s.value,
           'share', pg_catalog.round(s.share * 100, 4),
           'adjustment', CASE WHEN s.from_last = 1
                              THEN p_difference - COALESCE((SELECT pg_catalog.sum(o.rounded) FROM shared o WHERE o.from_last > 1), 0)
                              ELSE s.rounded END)
         ORDER BY s.item_number), '[]'::jsonb)
    FROM shared s
$$;
REVOKE ALL ON FUNCTION app.purchase_payable_apportionment(uuid, numeric) FROM PUBLIC;

-- Para a tela: a sugestão (ou o que foi confirmado), a fonte e o rateio.
CREATE FUNCTION app.purchase_payable(p_invoice_id uuid) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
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
    'invoice_total', v_invoice.invoice_total,
    'source', COALESCE(v_confirmation.source, v_suggestion.source),
    -- O XML ainda não foi lido (as duplicatas podem chegar daqui a pouco).
    'content_pending', v_invoice.content_read_at IS NULL AND v_invoice.content_error IS NULL,
    'suggestion', v_suggestion.titles,
    -- Valor de cada item na nota: a base do rateio que a tela mostra antes de confirmar.
    'items', COALESCE((SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
               'item_number', it.item_number, 'description', it.description, 'value', app.purchase_item_value(it)) ORDER BY it.item_number)
              FROM public.purchase_invoice_item it WHERE it.invoice_id = v_invoice.id AND it.deleted_at IS NULL), '[]'::jsonb),
    'can_confirm', app.has_permission('purchases.post', v_invoice.branch_id)
                   AND v_invoice.status = 'review'
                   AND EXISTS (SELECT 1 FROM public.purchase_checkin k
                                WHERE k.invoice_id = v_invoice.id AND k.status IN ('done', 'accepted') AND k.deleted_at IS NULL),
    'confirmed', CASE WHEN v_confirmation.id IS NULL THEN NULL ELSE pg_catalog.jsonb_build_object(
      'confirmed_at', v_confirmation.confirmed_at, 'confirmed_by', (SELECT u.name FROM public.user_account u WHERE u.id = v_confirmation.confirmed_by),
      'edited', v_confirmation.edited, 'payable_total', v_confirmation.payable_total, 'invoice_total', v_confirmation.invoice_total,
      'difference', v_confirmation.payable_total - v_confirmation.invoice_total,
      'titles', COALESCE((SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                   'line', p.line, 'number', p.number, 'due_date', p.due_date, 'amount', p.amount, 'status', p.status) ORDER BY p.line)
                  FROM public.purchase_payable p WHERE p.confirmation_id = v_confirmation.id AND p.deleted_at IS NULL), '[]'::jsonb),
      'apportionment', COALESCE((SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                   'item_number', it.item_number, 'description', it.description, 'value', app.purchase_item_value(it),
                   'adjustment', it.cost_adjustment) ORDER BY it.item_number)
                  FROM public.purchase_invoice_item it WHERE it.invoice_id = v_invoice.id AND it.deleted_at IS NULL), '[]'::jsonb))
    END);
END;
$$;

-- Prévia do rateio para a tela, antes de confirmar.
CREATE FUNCTION app.purchase_payable_preview(p_invoice_id uuid, p_total numeric) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_invoice public.purchase_invoice;
BEGIN
  SELECT * INTO v_invoice FROM public.purchase_invoice i
   WHERE i.id = p_invoice_id AND i.deleted_at IS NULL AND i.economic_group_id = app.current_user_group();
  IF v_invoice.id IS NULL OR NOT (app.has_permission('purchases.view', v_invoice.branch_id)
                                  OR app.has_permission('purchases.manage', v_invoice.branch_id)) THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.' USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('purchase_invoice %s.', p_invoice_id);
  END IF;
  IF p_total IS NULL OR p_total <= 0 OR p_total <> pg_catalog.round(p_total, 2) THEN
    RAISE EXCEPTION 'Os títulos a pagar são inválidos.' USING ERRCODE = 'FA633', DETAIL = 'Total da prévia.';
  END IF;
  RETURN pg_catalog.jsonb_build_object(
    'invoice_total', v_invoice.invoice_total, 'payable_total', p_total, 'difference', p_total - v_invoice.invoice_total,
    'percent', CASE WHEN v_invoice.invoice_total > 0 THEN pg_catalog.round((p_total - v_invoice.invoice_total) * 100 / v_invoice.invoice_total, 4) END,
    'apportionment', app.purchase_payable_apportionment(v_invoice.id, p_total - v_invoice.invoice_total));
END;
$$;

-- Confirma os títulos (null: a sugestão como está), rateia a diferença no custo dos itens e lança
-- a nota. Erros do lançamento (lote, custo, conferência...) voltam como no lançamento.
CREATE FUNCTION app.confirm_purchase_payable(p_invoice_id uuid, p_titles jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_invoice public.purchase_invoice := app.lock_purchase_invoice(p_invoice_id);
  v_suggestion record;
  v_titles jsonb;
  v_total numeric;
  v_confirmation_id uuid;
  v_apportionment jsonb;
BEGIN
  PERFORM app.require_purchase_permission('purchases.post', v_invoice.branch_id);
  IF v_invoice.status <> 'review' THEN
    RAISE EXCEPTION 'Esta nota não pode ser lançada.'
      USING ERRCODE = 'FA938', DETAIL = pg_catalog.format('purchase_invoice %s em %s.', v_invoice.id, v_invoice.status);
  END IF;
  SELECT * INTO v_suggestion FROM app.purchase_payable_suggestion(v_invoice);
  v_titles := COALESCE(p_titles, v_suggestion.titles);
  -- Títulos: lista de 1 a 120, cada um com vencimento (data) e valor positivo de até 2 casas.
  IF pg_catalog.jsonb_typeof(v_titles) <> 'array' OR pg_catalog.jsonb_array_length(v_titles) NOT BETWEEN 1 AND 120 THEN
    RAISE EXCEPTION 'Os títulos a pagar são inválidos.' USING ERRCODE = 'FA633', DETAIL = 'Lista dos títulos.';
  END IF;
  BEGIN
    SELECT pg_catalog.sum((t ->> 'amount')::numeric) INTO v_total FROM pg_catalog.jsonb_array_elements(v_titles) t;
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

  -- Confirmação anterior (nota estornada): sai com os títulos dela.
  UPDATE public.purchase_payable p SET deleted_at = pg_catalog.now()
   WHERE p.invoice_id = v_invoice.id AND p.deleted_at IS NULL;
  UPDATE public.purchase_payable_confirmation c SET deleted_at = pg_catalog.now()
   WHERE c.invoice_id = v_invoice.id AND c.deleted_at IS NULL;

  INSERT INTO public.purchase_payable_confirmation (
    economic_group_id, branch_id, invoice_id, source, edited, invoice_total, payable_total, confirmed_by
  ) VALUES (
    v_invoice.economic_group_id, v_invoice.branch_id, v_invoice.id, v_suggestion.source,
    p_titles IS NOT NULL AND p_titles <> v_suggestion.titles, v_invoice.invoice_total, v_total, app.current_user_id()
  ) RETURNING id INTO v_confirmation_id;
  INSERT INTO public.purchase_payable (economic_group_id, branch_id, invoice_id, confirmation_id, supplier_id, line, number, due_date, amount)
  SELECT v_invoice.economic_group_id, v_invoice.branch_id, v_invoice.id, v_confirmation_id, v_invoice.supplier_id,
         t.ordinality, NULLIF(pg_catalog.btrim(t.value ->> 'number'), ''), (t.value ->> 'due_date')::date, (t.value ->> 'amount')::numeric
    FROM pg_catalog.jsonb_array_elements(v_titles) WITH ORDINALITY AS t(value, ordinality);

  -- Rateio da diferença no custo de entrada de cada item.
  v_apportionment := app.purchase_payable_apportionment(v_invoice.id, v_total - v_invoice.invoice_total);
  UPDATE public.purchase_invoice_item it SET cost_adjustment = (a ->> 'adjustment')::numeric
    FROM pg_catalog.jsonb_array_elements(v_apportionment) a
   WHERE it.id = (a ->> 'item_id')::uuid AND it.cost_adjustment IS DISTINCT FROM (a ->> 'adjustment')::numeric;

  INSERT INTO public.purchase_invoice_audit (economic_group_id, branch_id, invoice_id, kind, detail, user_id)
  VALUES (v_invoice.economic_group_id, v_invoice.branch_id, v_invoice.id, 'payable_confirmed',
          pg_catalog.jsonb_build_object('source', v_suggestion.source, 'edited', p_titles IS NOT NULL AND p_titles <> v_suggestion.titles,
                                        'titles', pg_catalog.jsonb_array_length(v_titles), 'payable_total', v_total,
                                        'invoice_total', v_invoice.invoice_total, 'difference', v_total - v_invoice.invoice_total),
          app.current_user_id());

  PERFORM app.post_purchase_invoice(v_invoice.id);
  RETURN pg_catalog.jsonb_build_object('payable_total', v_total, 'difference', v_total - v_invoice.invoice_total, 'status', 'posted');
END;
$$;

-- A nota só é lançada com o contas a pagar confirmado (depois da confirmação da Sefaz e do check-in).
CREATE FUNCTION app.require_purchase_payable() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM public.purchase_payable_confirmation c WHERE c.invoice_id = NEW.id AND c.deleted_at IS NULL) THEN
    RAISE EXCEPTION 'Confirme o contas a pagar da nota antes de lançar.' USING ERRCODE = 'FA634', DETAIL = pg_catalog.format('purchase_invoice %s.', NEW.id);
  END IF;
  RETURN NEW;
END;
$$;
-- O nome vem depois de validate_purchase_checkin: a conferência é cobrada primeiro.
CREATE TRIGGER validate_purchase_payable BEFORE UPDATE OF status ON purchase_invoice
  FOR EACH ROW WHEN (NEW.status = 'posted' AND OLD.status = 'review')
  EXECUTE FUNCTION app.require_purchase_payable();

REVOKE ALL ON FUNCTION
  app.purchase_payable(uuid), app.purchase_payable_preview(uuid, numeric), app.confirm_purchase_payable(uuid, jsonb),
  app.require_purchase_payable(), app.purchase_item_value(public.purchase_invoice_item)
FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.purchase_payable(uuid), app.purchase_payable_preview(uuid, numeric), app.confirm_purchase_payable(uuid, jsonb)
TO farmaerp_app;

-- Custo do item: soma o ajuste do rateio do contas a pagar.
CREATE OR REPLACE FUNCTION app.purchase_item_check(
  p_item_id uuid,
  OUT out_fraction numeric, OUT out_stock_quantity numeric, OUT out_unit_cost numeric, OUT out_average_cost numeric,
  OUT out_tolerance numeric, OUT out_cost_status text, OUT out_batch_status text, OUT out_batch_required boolean
)
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  item public.purchase_invoice_item;
  batch_count integer;
  batch_total numeric;
  -- Quantidade que entra (na unidade da nota): a contada quando a divergência da conferência foi aceita.
  entered numeric;
BEGIN
  SELECT * INTO item FROM public.purchase_invoice_item it WHERE it.id = p_item_id;
  IF item.product_id IS NULL THEN
    out_cost_status := 'no_product';
    out_batch_status := 'no_product';
    RETURN;
  END IF;
  out_fraction := app.effective_fraction(item.product_id, item.barcode_id, item.product_supplier_id);
  entered := app.purchase_item_entered_quantity(item.id);
  out_stock_quantity := pg_catalog.round(entered * out_fraction, 3);
  -- O custo por unidade é o da nota (valor ÷ quantidade faturada): a falta não encarece o produto.
  IF item.quantity > 0 AND out_fraction > 0 THEN
    -- Com o ajuste do rateio do contas a pagar (a diferença entre os títulos e a nota).
    out_unit_cost := pg_catalog.round(
      (item.products_value - item.discount_value + item.freight_value + item.insurance_value + item.other_value
       + item.ipi_value + item.st_value + item.fcp_st_value + item.cost_adjustment) / pg_catalog.round(item.quantity * out_fraction, 3), 6);
    -- Desconto maior que os valores não vira custo negativo.
    out_unit_cost := GREATEST(out_unit_cost, 0.000000);
  END IF;
  out_average_cost := app.average_cost(item.product_id, item.branch_id);
  SELECT r.value INTO out_tolerance FROM app.resolve_product_rule('cost_tolerance', item.product_id, item.branch_id) AS r;

  out_cost_status := CASE
    WHEN out_unit_cost IS NULL THEN 'invalid'
    WHEN out_average_cost IS NULL THEN 'first_entry'
    WHEN out_tolerance IS NULL THEN 'no_rule'
    WHEN out_unit_cost <= out_average_cost * (1 + out_tolerance / 100) THEN 'ok'
    WHEN EXISTS (
      SELECT 1 FROM public.purchase_invoice_item_cost_release cr
       WHERE cr.item_id = item.id AND cr.product_id = item.product_id AND cr.entry_cost = out_unit_cost
         AND cr.deleted_at IS NULL
    ) THEN 'released'
    ELSE 'locked'
  END;

  out_batch_required := app.batch_required(item.product_id, item.branch_id);
  -- Nada entrou (contado zero): sem lote a informar.
  IF NOT out_batch_required OR entered = 0 THEN
    out_batch_status := 'not_required';
    RETURN;
  END IF;
  SELECT pg_catalog.count(*), pg_catalog.sum(b.quantity) INTO batch_count, batch_total
    FROM public.purchase_invoice_item_batch b
   WHERE b.item_id = item.id AND b.deleted_at IS NULL;
  out_batch_status := CASE
    WHEN batch_count = 0 THEN 'missing'
    WHEN batch_total <> entered THEN 'mismatch'
    WHEN EXISTS (
      SELECT 1 FROM public.purchase_invoice_item_batch b
       WHERE b.item_id = item.id AND b.deleted_at IS NULL AND b.expires_on < app.local_today()
    ) THEN 'expired'
    ELSE 'ok'
  END;
END;
$$;
