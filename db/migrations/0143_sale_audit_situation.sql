-- Up Migration

-- Auditoria da venda (aba na retaguarda) e a situação na lista de vendas.
--   * app.sale_audit: a linha do tempo da venda, do mais antigo ao mais novo: quando foi feita e
--     chegou, os alertas, a nota (emissão, autorização, situação, reenvio, cancelamento, o motivo da
--     nota pendente), a entrega e o Flow (envio, situação, avisos, baixa), os e-mails (endereço
--     mascarado), o cancelamento e as devoluções. Cada evento tem o tipo e os dados; a tela escreve.
--   * app.list_sales: a situação (normal, devolvida em parte, devolvida, cancelada) e o filtro. A venda
--     cancelada (que fica com a exclusão lógica) volta para a lista, a auditoria e o detalhe, que
--     mostra o motivo e os pagamentos que ela tinha.

CREATE FUNCTION app.sale_audit(p_sale_id uuid) RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  WITH s AS (
    SELECT s.* FROM public.sale s
     WHERE s.id = p_sale_id AND (s.deleted_at IS NULL OR s.canceled_at IS NOT NULL)
       AND s.economic_group_id = app.current_user_group()
       AND app.has_permission('sales.view', s.branch_id)
  ), events (at, kind, data) AS (
    SELECT s.sold_at, 'sold', pg_catalog.jsonb_build_object('operator', u.name) FROM s JOIN public.user_account u ON u.id = s.sold_by
    UNION ALL
    SELECT s.created_at, 'received', '{}'::jsonb FROM s
    UNION ALL
    SELECT a.created_at, 'alert', pg_catalog.jsonb_build_object('alert', a.kind, 'line', i.line, 'detail', a.detail)
      FROM s JOIN public.sale_alert a ON a.sale_id = s.id AND a.deleted_at IS NULL
      LEFT JOIN public.sale_item i ON i.id = a.sale_item_id
    UNION ALL
    SELECT s.nfce_pending_at, 'nfce_pending', pg_catalog.jsonb_build_object('code', s.nfce_pending_code, 'detail', s.nfce_pending_detail)
      FROM s WHERE s.nfce_pending_at IS NOT NULL
    UNION ALL
    SELECT d.emitted_at, 'nfce_emitted', pg_catalog.jsonb_build_object(
             'model', d.model, 'series', d.series, 'number', d.number, 'environment', d.environment,
             'contingency', d.emission_type <> 1)
      FROM s JOIN public.fiscal_document d ON d.sale_id = s.id AND d.deleted_at IS NULL
    UNION ALL
    SELECT d.authorized_at, 'nfce_authorized', pg_catalog.jsonb_build_object('model', d.model, 'protocol', d.protocol)
      FROM s JOIN public.fiscal_document d ON d.sale_id = s.id AND d.deleted_at IS NULL
     WHERE d.authorized_at IS NOT NULL
    UNION ALL
    SELECT d.updated_at, 'nfce_status', pg_catalog.jsonb_build_object(
             'model', d.model, 'status', d.status, 'status_code', d.status_code, 'reason', d.reason)
      FROM s JOIN public.fiscal_document d ON d.sale_id = s.id AND d.deleted_at IS NULL
     WHERE d.status IN ('rejected', 'pending', 'contingency')
    UNION ALL
    SELECT d.resend_attempted_at, 'nfce_resend', pg_catalog.jsonb_build_object(
             'status', d.resend_status, 'message', d.resend_message, 'attempts', d.resend_attempts)
      FROM s JOIN public.fiscal_document d ON d.sale_id = s.id AND d.deleted_at IS NULL
     WHERE d.resend_attempted_at IS NOT NULL
    UNION ALL
    SELECT d.updated_at, 'nfce_canceled', pg_catalog.jsonb_build_object('model', d.model, 'note', d.cancel_note)
      FROM s JOIN public.fiscal_document d ON d.sale_id = s.id AND d.deleted_at IS NULL
     WHERE d.status = 'canceled'
    UNION ALL
    SELECT dl.created_at, 'delivery', pg_catalog.jsonb_build_object('mode', dl.mode, 'on_delivery', dl.payment_on_delivery)
      FROM s JOIN public.sale_delivery dl ON dl.sale_id = s.id AND dl.deleted_at IS NULL
    UNION ALL
    SELECT dl.sent_at, 'delivery_sent', pg_catalog.jsonb_build_object('external_id', dl.external_id)
      FROM s JOIN public.sale_delivery dl ON dl.sale_id = s.id AND dl.deleted_at IS NULL
     WHERE dl.sent_at IS NOT NULL
    UNION ALL
    SELECT dl.updated_at, 'delivery_error', pg_catalog.jsonb_build_object('status', dl.status, 'error', dl.last_error, 'attempts', dl.attempts)
      FROM s JOIN public.sale_delivery dl ON dl.sale_id = s.id AND dl.deleted_at IS NULL
     WHERE dl.last_error IS NOT NULL AND dl.status NOT IN ('sent', 'cancel_sent')
    UNION ALL
    SELECT dl.flow_status_at, 'flow_status', pg_catalog.jsonb_build_object(
             'status', dl.flow_status, 'route', dl.route_code, 'driver', dl.driver_name)
      FROM s JOIN public.sale_delivery dl ON dl.sale_id = s.id AND dl.deleted_at IS NULL
     WHERE dl.flow_status_at IS NOT NULL
    UNION ALL
    SELECT dl.accepted_sent_at, 'flow_accepted', '{}'::jsonb
      FROM s JOIN public.sale_delivery dl ON dl.sale_id = s.id AND dl.deleted_at IS NULL
     WHERE dl.accepted_sent_at IS NOT NULL
    UNION ALL
    SELECT dl.finished_sent_at, 'flow_finished', '{}'::jsonb
      FROM s JOIN public.sale_delivery dl ON dl.sale_id = s.id AND dl.deleted_at IS NULL
     WHERE dl.finished_sent_at IS NOT NULL
    UNION ALL
    SELECT dl.updated_at, 'flow_notice_error', pg_catalog.jsonb_build_object('error', dl.notice_error)
      FROM s JOIN public.sale_delivery dl ON dl.sale_id = s.id AND dl.deleted_at IS NULL
     WHERE dl.notice_error IS NOT NULL
    UNION ALL
    SELECT dl.settled_at, 'delivery_settled', pg_catalog.jsonb_build_object('by', u.name)
      FROM s JOIN public.sale_delivery dl ON dl.sale_id = s.id AND dl.deleted_at IS NULL
      LEFT JOIN public.user_account u ON u.id = dl.settled_by
     WHERE dl.settled_at IS NOT NULL
    UNION ALL
    SELECT COALESCE(e.sent_at, e.created_at), 'email', pg_catalog.jsonb_build_object(
             'status', e.status, 'kind', e.kind, 'to', app.mask_email(e.sent_to), 'skip_reason', e.skip_reason, 'error', e.last_error)
      FROM s JOIN public.sale_email e ON e.sale_id = s.id AND e.deleted_at IS NULL
    UNION ALL
    SELECT s.canceled_at, 'canceled', pg_catalog.jsonb_build_object('reason', s.cancel_reason, 'by', u.name)
      FROM s LEFT JOIN public.user_account u ON u.id = s.canceled_by
     WHERE s.canceled_at IS NOT NULL
    UNION ALL
    SELECT r.returned_at, 'return', pg_catalog.jsonb_build_object('code', r.code, 'total', r.total, 'destination', r.destination)
      FROM s JOIN public.sale_return r ON r.sale_id = s.id AND r.deleted_at IS NULL
  )
  SELECT CASE WHEN NOT EXISTS (SELECT 1 FROM s) THEN NULL ELSE COALESCE((
    SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('at', e.at, 'kind', e.kind, 'data', e.data)
                                ORDER BY e.at, e.kind)
      FROM events e WHERE e.at IS NOT NULL
  ), '[]'::jsonb) END
$$;

-- Situação da venda: cancelada; devolvida (as devoluções somam o total); devolvida em parte; normal.
CREATE FUNCTION app.sale_situation(p_sale public.sale) RETURNS text
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT CASE
    WHEN p_sale.canceled_at IS NOT NULL THEN 'canceled'
    ELSE (
      SELECT CASE WHEN COALESCE(pg_catalog.sum(r.total), 0) = 0 THEN 'normal'
                  WHEN pg_catalog.sum(r.total) >= p_sale.total THEN 'returned'
                  ELSE 'partially_returned' END
        FROM public.sale_return r WHERE r.sale_id = p_sale.id AND r.deleted_at IS NULL
    )
  END
$$;

DROP FUNCTION app.list_sales(uuid, date, date);
CREATE FUNCTION app.list_sales(p_branch_id uuid DEFAULT NULL, p_from date DEFAULT NULL, p_to date DEFAULT NULL, p_situation text DEFAULT NULL)
RETURNS TABLE (
  id uuid, code text, branch_id uuid, branch_name text, terminal_name text, sold_at timestamptz, operator_name text,
  customer_name text, total numeric, item_count integer, payment_methods text[], fiscal_status text, alert_count integer,
  situation text
)
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT * FROM (
    SELECT s.id, s.code, s.branch_id, b.name, t.name, s.sold_at, u.name, c.name, s.total,
           (SELECT pg_catalog.count(*)::integer FROM public.sale_item i WHERE i.sale_id = s.id AND i.deleted_at IS NULL),
           ARRAY(SELECT DISTINCT p.method FROM public.sale_payment p WHERE p.sale_id = s.id AND p.deleted_at IS NULL ORDER BY 1),
           s.fiscal_status,
           (SELECT pg_catalog.count(*)::integer FROM public.sale_alert a WHERE a.sale_id = s.id AND a.deleted_at IS NULL),
           app.sale_situation(s) AS situation
      FROM public.sale s
      JOIN public.branch b ON b.id = s.branch_id
      JOIN public.terminal t ON t.id = s.terminal_id
      JOIN public.user_account u ON u.id = s.sold_by
      LEFT JOIN public.customer c ON c.id = s.customer_id
     WHERE (s.deleted_at IS NULL OR s.canceled_at IS NOT NULL)
       AND s.economic_group_id = app.current_user_group()
       AND app.has_permission('sales.view', s.branch_id)
       AND (p_branch_id IS NULL OR s.branch_id = p_branch_id)
       AND (p_from IS NULL OR s.sold_at >= p_from::timestamp AT TIME ZONE 'America/Sao_Paulo')
       AND (p_to IS NULL OR s.sold_at < (p_to + 1)::timestamp AT TIME ZONE 'America/Sao_Paulo')
  ) AS listed
   WHERE p_situation IS NULL OR listed.situation = p_situation
   ORDER BY listed.sold_at DESC, listed.id DESC
   LIMIT 500
$$;

-- Detalhe da venda: abre também a cancelada, com a situação e o motivo.
CREATE OR REPLACE FUNCTION app.sale_detail(p_id uuid) RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT pg_catalog.jsonb_build_object(
    'id', s.id, 'code', s.code, 'branch_name', b.name, 'terminal_name', t.name, 'sold_at', s.sold_at,
    'quote_id', s.quote_id, 'quote_code', (SELECT q.code FROM public.quote q WHERE q.id = s.quote_id),
    'operator_name', u.name, 'seller_name', (SELECT us.name FROM public.user_account us WHERE us.id = s.seller_id),
    'customer_name', c.name, 'customer_code', c.code, 'fiscal_model', s.fiscal_model,
    'fiscal_status', s.fiscal_status, 'subtotal', s.subtotal, 'discount_total', s.discount_total, 'total', s.total,
    'received_at', s.created_at, 'coupon', s.coupon,
    'situation', app.sale_situation(s), 'canceled_at', s.canceled_at, 'cancel_reason', s.cancel_reason,
    'items', (
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
        'id', i.id, 'line', i.line, 'product_id', i.product_id, 'product_code', p.code, 'product_name', p.display_name,
        'quantity', i.quantity, 'unit_price', i.unit_price, 'central_price', i.central_price, 'discount', i.discount,
        'auto_discount', i.auto_discount, 'total', i.total,
        'seller_name', (SELECT us.name FROM public.user_account us WHERE us.id = i.seller_id),
        'quote_code', (SELECT q.code FROM public.quote q WHERE q.id = i.quote_id),
        'discount_rules', COALESCE((
          SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('rule_id', d.discount_rule_id, 'name', r.name, 'amount', d.amount) ORDER BY r.name)
            FROM public.sale_item_discount d JOIN public.discount_rule r ON r.id = d.discount_rule_id
           WHERE d.sale_item_id = i.id AND d.deleted_at IS NULL
        ), '[]'::jsonb),
        'batches', COALESCE((
          SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('number', pb.batch_number, 'quantity', -m.quantity) ORDER BY pb.batch_number)
            FROM public.stock_movement m JOIN public.product_batch pb ON pb.id = m.batch_id
           WHERE m.sale_item_id = i.id AND m.deleted_at IS NULL
        ), '[]'::jsonb)
      ) ORDER BY i.line)
        FROM public.sale_item i JOIN public.product p ON p.id = i.product_id
       WHERE i.sale_id = s.id AND i.deleted_at IS NULL
    ),
    'payments', (
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
        'method', p.method, 'amount', p.amount, 'change', p.change_amount, 'card_brand', p.card_brand,
        'authorization_code', p.authorization_code, 'agreement_name', a.name, 'agreement_registration', p.agreement_registration,
        'return_id', p.return_id, 'return_code', (SELECT r.code FROM public.sale_return r WHERE r.id = p.return_id)
      ) ORDER BY p.created_at, p.id)
        FROM public.sale_payment p LEFT JOIN public.agreement a ON a.id = p.agreement_id
       WHERE p.sale_id = s.id AND (p.deleted_at IS NULL OR s.canceled_at IS NOT NULL)
    ),
    'returns', COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
        'id', r.id, 'code', r.code, 'returned_at', r.returned_at, 'total', r.total, 'destination', r.destination,
        'reason', r.reason, 'paid', r.paid_movement_id IS NOT NULL
      ) ORDER BY r.returned_at, r.id)
        FROM public.sale_return r WHERE r.sale_id = s.id AND r.deleted_at IS NULL
    ), '[]'::jsonb),
    'alerts', COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
        'kind', al.kind, 'line', i.line, 'detail', al.detail
      ) ORDER BY i.line NULLS FIRST, al.created_at)
        FROM public.sale_alert al LEFT JOIN public.sale_item i ON i.id = al.sale_item_id
       WHERE al.sale_id = s.id AND al.deleted_at IS NULL
    ), '[]'::jsonb)
  )
    FROM public.sale s
    JOIN public.branch b ON b.id = s.branch_id
    JOIN public.terminal t ON t.id = s.terminal_id
    JOIN public.user_account u ON u.id = s.sold_by
    LEFT JOIN public.customer c ON c.id = s.customer_id
   WHERE s.id = p_id AND (s.deleted_at IS NULL OR s.canceled_at IS NOT NULL)
     AND s.economic_group_id = app.current_user_group()
     AND app.has_permission('sales.view', s.branch_id)
$$;

REVOKE ALL ON FUNCTION app.sale_audit(uuid), app.sale_situation(public.sale), app.list_sales(uuid, date, date, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.sale_audit(uuid), app.list_sales(uuid, date, date, text) TO farmaerp_app;
