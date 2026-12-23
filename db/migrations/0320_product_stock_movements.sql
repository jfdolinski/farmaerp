-- Up Migration

-- Todas as movimentações de um produto, da mais recente para a mais antiga (Produtos > Movimentações).
-- Roda com as permissões de quem pergunta (RLS): entram as filiais em que a pessoa vê o estoque, e o
-- documento de origem só aparece para quem pode vê-lo. O saldo de cada linha é o da filial logo depois
-- da movimentação, na ordem em que elas aconteceram: a última de cada filial traz o saldo de agora.
CREATE FUNCTION app.product_stock_movements(
  p_product_id uuid, p_branch_id uuid DEFAULT NULL, p_type text DEFAULT NULL, p_offset integer DEFAULT 0, p_limit integer DEFAULT 200
) RETURNS jsonb
LANGUAGE sql STABLE
SET search_path = ''
AS $$
  WITH moved AS MATERIALIZED (
    SELECT m.id, m.branch_id, m.batch_id, m.movement_type, m.quantity, m.reason, m.reversal_of, m.fefo_override, m.occurred_at,
           m.updated_by, m.transfer_group, m.sale_item_id, m.canceled_sale_id, m.sale_return_item_id, m.purchase_invoice_item_id,
           m.purchase_return_item_id, m.imported_sale_item_id, m.imported_stock_item_id, m.stock_count_id,
           pg_catalog.sum(m.quantity) OVER (PARTITION BY m.branch_id ORDER BY m.occurred_at, m.id) AS balance
      FROM public.stock_movement m
     WHERE m.product_id = p_product_id AND m.deleted_at IS NULL AND (p_branch_id IS NULL OR m.branch_id = p_branch_id)
  ), found AS (
    SELECT * FROM moved WHERE p_type IS NULL OR movement_type = p_type
  ), page AS (
    SELECT * FROM found ORDER BY occurred_at DESC, id DESC
    OFFSET GREATEST(COALESCE(p_offset, 0), 0) LIMIT LEAST(GREATEST(COALESCE(p_limit, 200), 1), 500)
  )
  SELECT pg_catalog.jsonb_build_object(
    'total', (SELECT pg_catalog.count(*) FROM found),
    'items', COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
               'id', m.id, 'branch_name', b.name, 'batch_number', pb.batch_number, 'movement_type', m.movement_type,
               'quantity', m.quantity, 'balance', m.balance, 'reason', m.reason, 'fefo_override', m.fefo_override,
               'reversal', m.reversal_of IS NOT NULL,
               'reversed', EXISTS (SELECT 1 FROM public.stock_movement r WHERE r.reversal_of = m.id AND r.deleted_at IS NULL),
               'occurred_at', m.occurred_at, 'author', u.name,
               'document', CASE
                 WHEN m.canceled_sale_id IS NOT NULL THEN (
                   SELECT pg_catalog.jsonb_build_object('kind', 'sale_cancel', 'id', s.id, 'label', s.code)
                     FROM public.sale s WHERE s.id = m.canceled_sale_id)
                 WHEN m.sale_item_id IS NOT NULL THEN (
                   SELECT pg_catalog.jsonb_build_object('kind', 'sale', 'id', s.id, 'label', s.code)
                     FROM public.sale_item si JOIN public.sale s ON s.id = si.sale_id WHERE si.id = m.sale_item_id)
                 WHEN m.sale_return_item_id IS NOT NULL THEN (
                   SELECT pg_catalog.jsonb_build_object('kind', 'sale_return', 'id', r.id, 'label', r.code)
                     FROM public.sale_return_item ri JOIN public.sale_return r ON r.id = ri.sale_return_id WHERE ri.id = m.sale_return_item_id)
                 -- A devolução ao fornecedor fica na tela da nota de compra.
                 WHEN m.purchase_return_item_id IS NOT NULL THEN (
                   SELECT pg_catalog.jsonb_build_object('kind', 'purchase_invoice', 'id', i.id, 'label', i.number::text)
                     FROM public.purchase_return_item ri
                     JOIN public.purchase_return r ON r.id = ri.return_id
                     JOIN public.purchase_invoice i ON i.id = r.invoice_id WHERE ri.id = m.purchase_return_item_id)
                 WHEN m.purchase_invoice_item_id IS NOT NULL THEN (
                   SELECT pg_catalog.jsonb_build_object('kind', 'purchase_invoice', 'id', i.id, 'label', i.number::text)
                     FROM public.purchase_invoice_item it JOIN public.purchase_invoice i ON i.id = it.invoice_id WHERE it.id = m.purchase_invoice_item_id)
                 WHEN m.imported_sale_item_id IS NOT NULL THEN (
                   SELECT pg_catalog.jsonb_build_object('kind', 'imported_sale', 'id', s.id, 'label', s.number::text)
                     FROM public.imported_sale_item si JOIN public.imported_sale s ON s.id = si.imported_sale_id WHERE si.id = m.imported_sale_item_id)
                 WHEN m.imported_stock_item_id IS NOT NULL THEN (
                   SELECT pg_catalog.jsonb_build_object('kind', 'imported_note', 'id', n.id, 'label', n.number::text)
                     FROM public.imported_stock_note_item ni JOIN public.imported_stock_note n ON n.id = ni.note_id WHERE ni.id = m.imported_stock_item_id)
                 WHEN m.stock_count_id IS NOT NULL THEN pg_catalog.jsonb_build_object('kind', 'stock_count', 'id', m.stock_count_id, 'label', NULL)
                 WHEN m.transfer_group IS NOT NULL THEN (
                   SELECT pg_catalog.jsonb_build_object('kind', 'transfer', 'id', NULL, 'label', ob.name)
                     FROM public.stock_movement o JOIN public.branch ob ON ob.id = o.branch_id
                    WHERE o.transfer_group = m.transfer_group AND o.branch_id <> m.branch_id LIMIT 1)
               END
             ) ORDER BY m.occurred_at DESC, m.id DESC)
        FROM page m
        JOIN public.branch b ON b.id = m.branch_id
        LEFT JOIN public.product_batch pb ON pb.id = m.batch_id
        LEFT JOIN public.user_account u ON u.id = m.updated_by), '[]'::jsonb))
$$;

REVOKE ALL ON ALL FUNCTIONS IN SCHEMA app FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.product_stock_movements(uuid, uuid, text, integer, integer) TO farmaerp_app;
