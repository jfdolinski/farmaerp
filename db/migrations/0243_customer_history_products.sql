-- Up Migration

-- Extrato do cliente (PDV e retaguarda): cada compra dos últimos 30 dias traz os produtos dela
-- (nome, quantidade, preço, desconto e total), para o PDV mostrar ao clicar na compra.

CREATE OR REPLACE FUNCTION app.customer_history_data(p_customer_id uuid, p_branch_ids uuid[]) RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  WITH sales AS (
    SELECT s.id, s.code, s.sold_at, s.total, s.branch_id, false AS imported
      FROM public.sale s
     WHERE s.customer_id = p_customer_id AND s.deleted_at IS NULL AND s.branch_id = ANY (p_branch_ids)
       AND s.sold_at >= pg_catalog.now() - interval '12 months'
    UNION ALL
    SELECT s.id,
           CASE s.model WHEN '65' THEN 'NFC-e ' ELSE 'NF-e ' END || s.series || '/' || s.number,
           s.emitted_at, s.total, s.branch_id, true
      FROM public.imported_sale s
     WHERE s.customer_id = p_customer_id AND s.deleted_at IS NULL AND s.canceled_at IS NULL
       AND s.branch_id = ANY (p_branch_ids)
       AND s.emitted_at >= pg_catalog.now() - interval '12 months'
  ),
  lines AS (
    SELECT i.sale_id, i.line, i.product_id, i.quantity, i.unit_price, i.discount, i.total
      FROM public.sale_item i
     WHERE i.deleted_at IS NULL AND i.sale_id IN (SELECT s.id FROM sales s WHERE NOT s.imported)
    UNION ALL
    SELECT i.imported_sale_id, i.line, i.product_id, i.quantity, i.unit_price, i.discount, i.total
      FROM public.imported_sale_item i
     WHERE i.deleted_at IS NULL AND i.imported_sale_id IN (SELECT s.id FROM sales s WHERE s.imported)
  ),
  recent AS (
    SELECT s.id, s.code, s.sold_at, s.total, s.imported, b.name AS branch_name,
           (SELECT pg_catalog.count(*)::integer FROM lines l WHERE l.sale_id = s.id) AS items
      FROM sales s JOIN public.branch b ON b.id = s.branch_id
     WHERE s.sold_at >= pg_catalog.now() - interval '30 days'
     ORDER BY s.sold_at DESC
     LIMIT 50
  ),
  recurring AS (
    SELECT l.product_id, p.display_name AS name,
           pg_catalog.count(DISTINCT l.sale_id)::integer AS purchases,
           pg_catalog.sum(l.quantity) AS quantity,
           pg_catalog.max(s.sold_at) AS last_at
      FROM sales s
      JOIN lines l ON l.sale_id = s.id
      JOIN public.product p ON p.id = l.product_id
     WHERE s.sold_at >= pg_catalog.now() - interval '180 days'
     GROUP BY l.product_id, p.display_name
    HAVING pg_catalog.count(DISTINCT l.sale_id) >= 2
     ORDER BY pg_catalog.count(DISTINCT l.sale_id) DESC, pg_catalog.max(s.sold_at) DESC
     LIMIT 20
  )
  SELECT pg_catalog.jsonb_build_object(
    'sales_12m', (SELECT pg_catalog.count(*)::integer FROM sales),
    'total_12m', (SELECT COALESCE(pg_catalog.sum(total), 0) FROM sales),
    'average_ticket', (SELECT pg_catalog.round(pg_catalog.avg(total), 2) FROM sales),
    'last_purchase_at', (SELECT pg_catalog.max(sold_at) FROM sales),
    'last_30_days', COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
               'sale_id', r.id, 'code', r.code, 'sold_at', r.sold_at, 'branch_name', r.branch_name,
               'total', r.total, 'items', r.items, 'imported', r.imported,
               'products', COALESCE((
                 SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                          'product_id', l.product_id, 'name', p.display_name, 'quantity', l.quantity,
                          'unit_price', pg_catalog.round(l.unit_price, 2), 'discount', l.discount, 'total', l.total) ORDER BY l.line)
                   FROM lines l JOIN public.product p ON p.id = l.product_id
                  WHERE l.sale_id = r.id), '[]'::jsonb)) ORDER BY r.sold_at DESC)
        FROM recent r), '[]'::jsonb),
    'recurring', COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
               'product_id', r.product_id, 'name', r.name, 'purchases', r.purchases, 'quantity', r.quantity,
               'last_at', r.last_at) ORDER BY r.purchases DESC, r.last_at DESC)
        FROM recurring r), '[]'::jsonb)
  )
$$;
