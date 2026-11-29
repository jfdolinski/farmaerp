-- Up Migration

-- Conferência com cores (pedido de 29/11): a linha fica verde quando o contado confere com a nota e
-- vermelha quando passa; os lotes só abrem (e mostram as quantidades) quando confere.
--   * A tela pergunta a cada leitura: app.purchase_checkin_compare devolve só 'under', 'match' ou
--     'over' — nunca a quantidade da nota, que continua fora da página (conferência cega).
--   * Os lotes do XML trazem a quantidade de cada lote, o que revelaria a quantidade da nota: a
--     app.purchase_checkin deixa de mandá-las enquanto a conferência não termina; a comparação as
--     devolve quando o item confere.

-- Compara o contado (unidades de estoque) de um item com a nota × fracionamento de agora, do mesmo
-- jeito que o envio da contagem. Só para quem confere, com a conferência por terminar.
CREATE FUNCTION app.purchase_checkin_compare(p_item_id uuid, p_stock_quantity numeric) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  item public.purchase_invoice_item := app.find_purchase_item(p_item_id);
  v_invoice public.purchase_invoice;
  v_blocker text;
  v_checkin_status text;
  expected numeric;
BEGIN
  SELECT * INTO v_invoice FROM public.purchase_invoice i WHERE i.id = item.invoice_id AND i.deleted_at IS NULL;
  IF v_invoice.id IS NULL THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.' USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('purchase_invoice_item %s.', p_item_id);
  END IF;
  PERFORM app.require_purchase_permission('purchases.checkin', v_invoice.branch_id);
  v_blocker := app.purchase_checkin_blocker(v_invoice);
  IF v_blocker IS NOT NULL THEN
    RAISE EXCEPTION 'Esta nota ainda não está pronta para a conferência.' USING ERRCODE = 'FA628', DETAIL = v_blocker;
  END IF;
  SELECT k.status INTO v_checkin_status FROM public.purchase_checkin k WHERE k.invoice_id = v_invoice.id AND k.deleted_at IS NULL;
  IF v_checkin_status IN ('done', 'accepted') THEN
    RAISE EXCEPTION 'A conferência desta nota não pode ser alterada.' USING ERRCODE = 'FA630', DETAIL = v_checkin_status;
  END IF;
  IF p_stock_quantity IS NULL OR p_stock_quantity < 0 OR p_stock_quantity > 99999999
     OR p_stock_quantity <> pg_catalog.round(p_stock_quantity, 3) THEN
    RAISE EXCEPTION 'A contagem está incompleta ou inválida.' USING ERRCODE = 'FA629', DETAIL = 'Quantidade da comparação.';
  END IF;
  expected := pg_catalog.round(item.quantity * app.effective_fraction(item.product_id, item.barcode_id, item.product_supplier_id), 3);
  IF p_stock_quantity < expected THEN
    RETURN pg_catalog.jsonb_build_object('status', 'under');
  ELSIF p_stock_quantity > expected THEN
    RETURN pg_catalog.jsonb_build_object('status', 'over');
  END IF;
  RETURN pg_catalog.jsonb_build_object(
    'status', 'match',
    'batches', COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
               'number', b.batch_number, 'quantity', b.quantity, 'expires_on', b.expires_on, 'manufactured_on', b.manufactured_on)
             ORDER BY b.expires_on, b.batch_number)
        FROM public.purchase_invoice_item_batch b WHERE b.item_id = item.id AND b.deleted_at IS NULL
    ), '[]'::jsonb));
END;
$$;
REVOKE ALL ON FUNCTION app.purchase_checkin_compare(uuid, numeric) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.purchase_checkin_compare(uuid, numeric) TO farmaerp_app;

-- Para a tela: a situação e os itens a contar, SEM a quantidade da nota (cega). Cada item traz o
-- fracionamento de agora, os códigos de barras do produto (para o leitor), se controla lote e os lotes
-- informados — sem as quantidades dos lotes enquanto a conferência não termina. Depois de terminada,
-- as quantidades da nota e do contado, também em estoque.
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
                                    'number', b.batch_number, 'quantity', CASE WHEN v_open THEN b.quantity END, 'expires_on', b.expires_on,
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

