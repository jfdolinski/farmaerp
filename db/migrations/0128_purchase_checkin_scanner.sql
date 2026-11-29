-- Up Migration

-- Conferência de entrada com leitor (pedido de 29/11): a contagem passa a ser em UNIDADES DE ESTOQUE
-- (o que entra no estoque), cada leitura do código de barras soma 1 na tela, e o fracionamento de cada
-- item aparece na conferência e pode ser mudado antes do lançamento — grava no vínculo do código do
-- fornecedor (vale também para as próximas notas).
--   * Comparação: contado (estoque) contra quantidade da nota × fracionamento.
--   * Divergência aceita: entra exatamente o contado; a falta vai para a devolução pendente na unidade
--     da nota (5 unidades de uma caixa de 10 = 0,5), com o valor na proporção.
--   * Fracionamento só muda com a conferência por terminar (sem contagem ou divergente).
--   * As contagens antigas (na unidade da nota) continuam valendo como estavam.

ALTER TABLE purchase_checkin_count
  ADD COLUMN fraction numeric(10, 3) CONSTRAINT purchase_checkin_count_fraction_check CHECK (fraction > 0),
  ADD COLUMN invoice_stock numeric(14, 3) CONSTRAINT purchase_checkin_count_invoice_stock_check CHECK (invoice_stock > 0),
  ADD COLUMN counted_stock numeric(14, 3) CONSTRAINT purchase_checkin_count_counted_stock_check CHECK (counted_stock BETWEEN 0 AND 99999999),
  ADD CONSTRAINT purchase_checkin_count_stock_check CHECK (
    (fraction IS NULL) = (invoice_stock IS NULL) AND (fraction IS NULL) = (counted_stock IS NULL));

DROP TRIGGER block_immutable_columns ON purchase_checkin_count;
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON purchase_checkin_count
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns(
    'economic_group_id', 'branch_id', 'checkin_id', 'item_id', 'attempt', 'invoice_quantity', 'counted_quantity', 'deleted_at',
    'fraction', 'invoice_stock', 'counted_stock');
CREATE OR REPLACE VIEW v_purchase_checkin_count WITH (security_invoker = true) AS
  SELECT * FROM purchase_checkin_count WHERE deleted_at IS NULL;

-- Estoque que entra do item pela conferência: o contado em unidades de estoque, se a divergência foi
-- aceita numa contagem desse jeito; senão, nada (vale a quantidade da nota × fracionamento).
CREATE FUNCTION app.purchase_item_entered_stock(p_item_id uuid) RETURNS numeric
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT c.counted_stock FROM public.purchase_invoice_item it
    JOIN public.purchase_checkin k ON k.invoice_id = it.invoice_id AND k.status = 'accepted' AND k.deleted_at IS NULL
    JOIN public.purchase_checkin_count c ON c.checkin_id = k.id AND c.item_id = it.id AND c.attempt = k.attempts AND c.deleted_at IS NULL
   WHERE it.id = p_item_id
$$;
REVOKE ALL ON FUNCTION app.purchase_item_entered_stock(uuid) FROM PUBLIC;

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
  -- Divergência aceita com a contagem em unidades de estoque: entra exatamente o contado.
  out_stock_quantity := COALESCE(app.purchase_item_entered_stock(item.id), pg_catalog.round(entered * out_fraction, 3));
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
    -- Lotes na unidade da nota; com a contagem em unidades de estoque, a soma vale dentro do arredondamento.
    WHEN pg_catalog.abs(batch_total * out_fraction - out_stock_quantity) >= out_fraction * 0.001 THEN 'mismatch'
    WHEN EXISTS (
      SELECT 1 FROM public.purchase_invoice_item_batch b
       WHERE b.item_id = item.id AND b.deleted_at IS NULL AND b.expires_on < app.local_today()
    ) THEN 'expired'
    ELSE 'ok'
  END;
END;
$$;

-- A contagem: todos os itens, uma vez cada, em UNIDADES DE ESTOQUE ([{item_id, stock_quantity}]).
-- Devolve a situação e os itens que não bateram (sem as quantidades).
CREATE OR REPLACE FUNCTION app.submit_purchase_checkin(p_invoice_id uuid, p_counts jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_invoice public.purchase_invoice := app.lock_purchase_invoice(p_invoice_id);
  v_checkin public.purchase_checkin;
  v_blocker text;
  v_divergent uuid[];
  v_attempt smallint;
  v_status text;
  v_items integer;
BEGIN
  PERFORM app.require_purchase_permission('purchases.checkin', v_invoice.branch_id);
  v_blocker := app.purchase_checkin_blocker(v_invoice);
  IF v_blocker IS NOT NULL THEN
    RAISE EXCEPTION 'Esta nota ainda não está pronta para a conferência.' USING ERRCODE = 'FA628', DETAIL = v_blocker;
  END IF;
  SELECT * INTO v_checkin FROM public.purchase_checkin k WHERE k.invoice_id = v_invoice.id AND k.deleted_at IS NULL FOR UPDATE;
  IF v_checkin.status IN ('done', 'accepted') THEN
    RAISE EXCEPTION 'A conferência desta nota não pode ser alterada.' USING ERRCODE = 'FA630', DETAIL = v_checkin.status;
  END IF;
  IF p_counts IS NULL OR pg_catalog.jsonb_typeof(p_counts) <> 'array' THEN
    RAISE EXCEPTION 'A contagem está incompleta ou inválida.' USING ERRCODE = 'FA629', DETAIL = 'Lista da contagem.';
  END IF;
  SELECT pg_catalog.count(*) INTO v_items FROM public.purchase_invoice_item it WHERE it.invoice_id = v_invoice.id AND it.deleted_at IS NULL;
  IF pg_catalog.jsonb_array_length(p_counts) <> v_items
     OR (SELECT pg_catalog.count(DISTINCT e ->> 'item_id') FROM pg_catalog.jsonb_array_elements(p_counts) e) <> v_items
     OR EXISTS (
       SELECT 1 FROM pg_catalog.jsonb_array_elements(p_counts) e
        WHERE NOT EXISTS (SELECT 1 FROM public.purchase_invoice_item it
                           WHERE it.invoice_id = v_invoice.id AND it.deleted_at IS NULL AND it.id::text = e ->> 'item_id')
           OR pg_catalog.jsonb_typeof(e -> 'stock_quantity') IS DISTINCT FROM 'number'
           OR (e ->> 'stock_quantity')::numeric < 0 OR (e ->> 'stock_quantity')::numeric > 99999999
           OR (e ->> 'stock_quantity')::numeric <> pg_catalog.round((e ->> 'stock_quantity')::numeric, 3))
  THEN
    RAISE EXCEPTION 'A contagem está incompleta ou inválida.' USING ERRCODE = 'FA629', DETAIL = 'Itens ou quantidades da contagem.';
  END IF;

  IF v_checkin.id IS NULL THEN
    INSERT INTO public.purchase_checkin (economic_group_id, branch_id, invoice_id, status, attempts, counted_by)
    VALUES (v_invoice.economic_group_id, v_invoice.branch_id, v_invoice.id, 'divergent', 1, app.current_user_id())
    RETURNING * INTO v_checkin;
  ELSE
    UPDATE public.purchase_checkin k SET attempts = k.attempts + 1, counted_by = app.current_user_id(), counted_at = pg_catalog.now()
     WHERE k.id = v_checkin.id RETURNING * INTO v_checkin;
  END IF;
  v_attempt := v_checkin.attempts;
  -- Fracionamento de agora (vínculo do fornecedor, código de barras ou produto); a quantidade na
  -- unidade da nota fica junto, para a falta e para os lotes.
  INSERT INTO public.purchase_checkin_count (
    economic_group_id, branch_id, checkin_id, item_id, attempt, invoice_quantity, counted_quantity, fraction, invoice_stock, counted_stock
  )
  SELECT v_invoice.economic_group_id, v_invoice.branch_id, v_checkin.id, x.id, v_attempt, x.quantity,
         pg_catalog.round(x.counted / x.fraction, 4), x.fraction, pg_catalog.round(x.quantity * x.fraction, 3), x.counted
    FROM (
      SELECT it.id, it.quantity, (e ->> 'stock_quantity')::numeric AS counted,
             app.effective_fraction(it.product_id, it.barcode_id, it.product_supplier_id) AS fraction
        FROM pg_catalog.jsonb_array_elements(p_counts) e
        JOIN public.purchase_invoice_item it ON it.id::text = e ->> 'item_id'
    ) x;
  SELECT pg_catalog.array_agg(c.item_id ORDER BY c.item_id) INTO v_divergent FROM public.purchase_checkin_count c
   WHERE c.checkin_id = v_checkin.id AND c.attempt = v_attempt AND c.counted_stock <> c.invoice_stock;
  v_status := CASE WHEN v_divergent IS NULL THEN 'done' ELSE 'divergent' END;
  UPDATE public.purchase_checkin k SET status = v_status WHERE k.id = v_checkin.id;
  INSERT INTO public.purchase_invoice_audit (economic_group_id, branch_id, invoice_id, kind, detail, user_id)
  VALUES (v_invoice.economic_group_id, v_invoice.branch_id, v_invoice.id, 'checkin_counted',
          pg_catalog.jsonb_build_object('attempt', v_attempt, 'status', v_status,
                                        'divergent_items', COALESCE(pg_catalog.cardinality(v_divergent), 0)),
          app.current_user_id());
  RETURN pg_catalog.jsonb_build_object('status', v_status, 'attempt', v_attempt, 'divergent', COALESCE(pg_catalog.to_jsonb(v_divergent), '[]'::jsonb));
END;
$$;

-- Aceita a divergência: a falta de cada item (em unidades de estoque, quando a contagem foi assim)
-- vira devolução pendente na unidade da nota, com o valor na proporção.
CREATE OR REPLACE FUNCTION app.accept_purchase_checkin(p_invoice_id uuid, p_reason text) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_invoice public.purchase_invoice := app.lock_purchase_invoice(p_invoice_id);
  v_checkin public.purchase_checkin;
  v_shortages integer;
BEGIN
  PERFORM app.require_purchase_permission('purchases.checkin_accept', v_invoice.branch_id);
  SELECT * INTO v_checkin FROM public.purchase_checkin k WHERE k.invoice_id = v_invoice.id AND k.deleted_at IS NULL FOR UPDATE;
  IF v_checkin.status IS DISTINCT FROM 'divergent' OR v_invoice.status <> 'review' THEN
    RAISE EXCEPTION 'A conferência desta nota não pode ser alterada.' USING ERRCODE = 'FA630', DETAIL = COALESCE(v_checkin.status, 'sem conferência');
  END IF;
  IF p_reason IS NULL OR pg_catalog.btrim(p_reason) = '' THEN
    RAISE EXCEPTION 'Informe o motivo para aceitar a divergência.' USING ERRCODE = 'FA632', DETAIL = 'Motivo da divergência aceita.';
  END IF;
  UPDATE public.purchase_checkin k
     SET status = 'accepted', accepted_by = app.current_user_id(), accepted_at = pg_catalog.now(), accept_reason = pg_catalog.btrim(p_reason)
   WHERE k.id = v_checkin.id;
  INSERT INTO public.purchase_shortage (economic_group_id, branch_id, invoice_id, item_id, quantity, value)
  SELECT v_invoice.economic_group_id, v_invoice.branch_id, v_invoice.id, x.item_id, x.missing,
         pg_catalog.round(x.total * x.share, 2)
    FROM (
      SELECT it.id AS item_id,
             it.products_value - it.discount_value + it.freight_value + it.insurance_value + it.other_value
               + it.ipi_value + it.st_value + it.fcp_st_value AS total,
             CASE WHEN c.counted_stock IS NULL THEN c.invoice_quantity - c.counted_quantity
                  ELSE pg_catalog.round((c.invoice_stock - c.counted_stock) / c.fraction, 4) END AS missing,
             CASE WHEN c.counted_stock IS NULL THEN (c.invoice_quantity - c.counted_quantity) / c.invoice_quantity
                  ELSE (c.invoice_stock - c.counted_stock) / c.invoice_stock END AS share
        FROM public.purchase_checkin_count c JOIN public.purchase_invoice_item it ON it.id = c.item_id
       WHERE c.checkin_id = v_checkin.id AND c.attempt = v_checkin.attempts AND c.deleted_at IS NULL
         AND CASE WHEN c.counted_stock IS NULL THEN c.counted_quantity < c.invoice_quantity ELSE c.counted_stock < c.invoice_stock END
    ) x
   WHERE x.missing > 0;
  GET DIAGNOSTICS v_shortages = ROW_COUNT;
  INSERT INTO public.purchase_invoice_audit (economic_group_id, branch_id, invoice_id, kind, detail, user_id)
  VALUES (v_invoice.economic_group_id, v_invoice.branch_id, v_invoice.id, 'checkin_accepted',
          pg_catalog.jsonb_build_object('reason', pg_catalog.btrim(p_reason), 'shortages', v_shortages), app.current_user_id());
END;
$$;

-- Para a tela: a situação e os itens a contar, SEM a quantidade da nota (cega). Cada item traz o
-- fracionamento de agora, os códigos de barras do produto (para o leitor), se controla lote e os lotes
-- informados. Depois de terminada, as quantidades da nota e do contado, também em estoque.
CREATE OR REPLACE FUNCTION app.purchase_checkin(p_invoice_id uuid) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_invoice public.purchase_invoice;
  v_checkin public.purchase_checkin;
  v_open boolean;
BEGIN
  SELECT * INTO v_invoice FROM public.purchase_invoice i
   WHERE i.id = p_invoice_id AND i.deleted_at IS NULL AND i.economic_group_id = app.current_user_group();
  IF v_invoice.id IS NULL OR NOT (app.has_permission('purchases.view', v_invoice.branch_id)
                                  OR app.has_permission('purchases.manage', v_invoice.branch_id)) THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.' USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('purchase_invoice %s.', p_invoice_id);
  END IF;
  SELECT * INTO v_checkin FROM public.purchase_checkin k WHERE k.invoice_id = v_invoice.id AND k.deleted_at IS NULL;
  v_open := v_checkin.status IN ('done', 'accepted');
  RETURN pg_catalog.jsonb_build_object(
    'status', v_checkin.status, 'attempts', v_checkin.attempts, 'blocker', app.purchase_checkin_blocker(v_invoice),
    'counted_by', (SELECT u.name FROM public.user_account u WHERE u.id = v_checkin.counted_by), 'counted_at', v_checkin.counted_at,
    'accepted_by', (SELECT u.name FROM public.user_account u WHERE u.id = v_checkin.accepted_by), 'accepted_at', v_checkin.accepted_at,
    'accept_reason', v_checkin.accept_reason,
    'can_count', app.has_permission('purchases.checkin', v_invoice.branch_id),
    'can_accept', app.has_permission('purchases.checkin_accept', v_invoice.branch_id),
    -- O fracionamento muda pelo vínculo do fornecedor, com a conferência por terminar.
    'can_edit_fraction', v_invoice.status = 'review' AND v_checkin.status IS DISTINCT FROM 'done'
                         AND v_checkin.status IS DISTINCT FROM 'accepted' AND app.has_permission('purchases.manage', v_invoice.branch_id),
    'items', COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_strip_nulls(pg_catalog.jsonb_build_object(
               'item_id', it.id, 'item_number', it.item_number, 'description', it.description, 'supplier_code', it.supplier_code,
               'barcode', it.barcode, 'unit', it.unit, 'product_name', p.display_name,
               'fraction', app.effective_fraction(it.product_id, it.barcode_id, it.product_supplier_id),
               'fraction_editable', it.product_supplier_id IS NOT NULL,
               'barcodes', (SELECT pg_catalog.jsonb_agg(pb.code ORDER BY pb.is_primary DESC, pb.code) FROM public.product_barcode pb
                             WHERE pb.product_id = it.product_id AND pb.deleted_at IS NULL),
               'batch_required', CASE WHEN it.product_id IS NOT NULL THEN app.batch_required(it.product_id, it.branch_id) END,
               'batches', (SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                                    'number', b.batch_number, 'quantity', b.quantity, 'expires_on', b.expires_on,
                                    'manufactured_on', b.manufactured_on) ORDER BY b.expires_on, b.batch_number)
                             FROM public.purchase_invoice_item_batch b WHERE b.item_id = it.id AND b.deleted_at IS NULL),
               'divergent', CASE WHEN v_checkin.id IS NOT NULL THEN
                              CASE WHEN c.counted_stock IS NOT NULL THEN c.counted_stock IS DISTINCT FROM c.invoice_stock
                                   ELSE c.counted_quantity IS DISTINCT FROM it.quantity END END,
               'invoice_quantity', CASE WHEN v_open THEN it.quantity END,
               'counted_quantity', CASE WHEN v_open THEN c.counted_quantity END,
               'invoice_stock', CASE WHEN v_open THEN c.invoice_stock END,
               'counted_stock', CASE WHEN v_open THEN c.counted_stock END))
             ORDER BY it.item_number)
        FROM public.purchase_invoice_item it
        LEFT JOIN public.product p ON p.id = it.product_id
        LEFT JOIN public.purchase_checkin_count c
               ON c.checkin_id = v_checkin.id AND c.item_id = it.id AND c.attempt = v_checkin.attempts AND c.deleted_at IS NULL
       WHERE it.invoice_id = v_invoice.id AND it.deleted_at IS NULL
    ), '[]'::jsonb),
    'shortages', COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
               'item_number', it.item_number, 'description', it.description, 'quantity', s.quantity, 'value', s.value, 'status', s.status)
             ORDER BY it.item_number)
        FROM public.purchase_shortage s JOIN public.purchase_invoice_item it ON it.id = s.item_id
       WHERE s.invoice_id = v_invoice.id AND s.deleted_at IS NULL
    ), '[]'::jsonb));
END;
$$;

-- Fracionamento do item na conferência: grava no vínculo do código do fornecedor com o produto (vale
-- para esta nota e para as próximas). Só com a nota em conferência e a conferência por terminar.
CREATE FUNCTION app.set_purchase_item_fraction(p_item_id uuid, p_fraction numeric) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  item public.purchase_invoice_item := app.find_purchase_item(p_item_id);
  target public.purchase_invoice := app.lock_purchase_invoice(item.invoice_id);
  v_checkin_status text;
  old_fraction numeric;
BEGIN
  PERFORM app.require_purchase_permission('purchases.manage', target.branch_id);
  IF p_fraction IS NULL OR p_fraction <= 0 OR p_fraction > 9999999 OR p_fraction <> pg_catalog.round(p_fraction, 3) THEN
    RAISE EXCEPTION 'O fracionamento é inválido.' USING ERRCODE = 'FA668', DETAIL = 'Fracionamento da conferência.';
  END IF;
  SELECT k.status INTO v_checkin_status FROM public.purchase_checkin k WHERE k.invoice_id = target.id AND k.deleted_at IS NULL;
  IF target.status <> 'review' OR v_checkin_status IN ('done', 'accepted') THEN
    RAISE EXCEPTION 'A conferência desta nota não pode ser alterada.'
      USING ERRCODE = 'FA630', DETAIL = COALESCE(v_checkin_status, target.status);
  END IF;
  IF item.product_supplier_id IS NULL THEN
    RAISE EXCEPTION 'Esta nota ainda não está pronta para a conferência.' USING ERRCODE = 'FA628', DETAIL = 'unlinked';
  END IF;
  old_fraction := app.effective_fraction(item.product_id, item.barcode_id, item.product_supplier_id);
  IF old_fraction = p_fraction THEN
    RETURN;
  END IF;
  UPDATE public.product_supplier ps SET fraction_quantity = p_fraction
   WHERE ps.id = item.product_supplier_id AND ps.deleted_at IS NULL;
  PERFORM app.record_purchase_audit(target.id, 'fraction_changed', pg_catalog.jsonb_build_object(
    'item_number', item.item_number, 'description', item.description, 'from', old_fraction, 'to', p_fraction,
    'before_posting', true));
END;
$$;

REVOKE ALL ON FUNCTION app.set_purchase_item_fraction(uuid, numeric) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.set_purchase_item_fraction(uuid, numeric) TO farmaerp_app;
