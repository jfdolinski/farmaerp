-- Up Migration

-- P4 da separação: a venda de pedido de entrega de um canal (o Flow, hoje) já entra como entrega no
-- caixa. A entrega fica só no FarmaERP: aparece no controle de entregas (baixa, troco, turno), mas
-- não vai ao Flow como entrega nova, porque o Flow já tem o pedido. Antes o caixa recusava (FA666).
--   * channel: entrega de pedido de canal, só no FarmaERP;
--   * cancelada a venda, a entrega fica cancelada;
--   * na lista do caixa, o pedido com entrega sai do bloco "pedidos do Flow" e vai para as entregas.

ALTER TABLE sale_delivery DROP CONSTRAINT sale_delivery_status_check;
ALTER TABLE sale_delivery ADD CONSTRAINT sale_delivery_status_check
  CHECK (status IN ('pending', 'sent', 'failed', 'cancelled', 'cancel_pending', 'cancel_sent', 'cancel_failed', 'channel'));

CREATE OR REPLACE FUNCTION app.sync_apply_sale_delivery(p_terminal public.terminal, p_group_id uuid, p_payload jsonb)
RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  target_sale public.sale;
  data jsonb;
  cash numeric;
  from_channel boolean;
BEGIN
  IF pg_catalog.jsonb_typeof(p_payload) IS DISTINCT FROM 'object'
     OR (p_payload ->> 'sale_id') !~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' THEN
    RAISE EXCEPTION 'A entrega enviada pelo terminal está inconsistente.'
      USING ERRCODE = 'FA665', DETAIL = 'Entrega fora do formato.';
  END IF;
  -- Os pagamentos combinados são os da própria venda.
  data := app.clean_delivery(p_payload - 'sale_id' - 'payments');
  SELECT s.* INTO target_sale FROM public.sale s
   WHERE s.id = (p_payload ->> 'sale_id')::uuid AND s.terminal_id = p_terminal.id AND s.economic_group_id = p_group_id
     AND s.deleted_at IS NULL;
  IF target_sale.id IS NULL THEN
    RAISE EXCEPTION 'A entrega enviada pelo terminal está inconsistente.'
      USING ERRCODE = 'FA665', DETAIL = 'Venda não encontrada neste terminal.';
  END IF;
  -- Venda de pedido de canal: a entrega fica só no FarmaERP (o canal já tem o pedido dele).
  from_channel := EXISTS (SELECT 1 FROM public.quote q WHERE q.id = target_sale.quote_id AND q.source <> 'pdv');
  -- Troco para: pelo menos o que vai em dinheiro.
  SELECT COALESCE(pg_catalog.sum(p.amount), 0) INTO cash FROM public.sale_payment p
   WHERE p.sale_id = target_sale.id AND p.method = 'cash' AND p.deleted_at IS NULL;
  IF (data ->> 'change_for')::numeric < cash THEN
    RAISE EXCEPTION 'A entrega enviada pelo terminal está inconsistente.'
      USING ERRCODE = 'FA665', DETAIL = 'Troco para menor que o dinheiro.';
  END IF;
  INSERT INTO public.sale_delivery (
    economic_group_id, branch_id, sale_id, address, contact_name, phone, note, status, mode, scheduled_for, fee, fee_source,
    payment_on_delivery, change_for, reference
  ) VALUES (
    p_group_id, target_sale.branch_id, target_sale.id, data ->> 'address', data ->> 'contact_name', data ->> 'phone', data ->> 'note',
    CASE WHEN target_sale.canceled_at IS NOT NULL THEN 'cancelled' WHEN from_channel THEN 'channel' ELSE 'pending' END,
    data ->> 'mode', (data ->> 'scheduled_for')::timestamptz, (data ->> 'fee')::numeric, data ->> 'fee_source',
    (data ->> 'payment_on_delivery')::boolean, (data ->> 'change_for')::numeric, data ->> 'reference'
  )
  ON CONFLICT (sale_id) WHERE deleted_at IS NULL DO NOTHING;
  -- Pagar na entrega: dinheiro, cartão e PIX ficam com o entregador (fora do esperado do caixa).
  IF FOUND AND (data ->> 'payment_on_delivery')::boolean THEN
    UPDATE public.sale_payment p SET on_delivery = true
     WHERE p.sale_id = target_sale.id AND p.method IN ('cash', 'credit_card', 'debit_card', 'pix') AND p.deleted_at IS NULL;
  END IF;
END;
$$;

CREATE OR REPLACE FUNCTION app.cancel_sale_delivery() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  UPDATE public.sale_delivery d
     SET status = CASE WHEN d.status = 'sent' THEN 'cancel_pending' ELSE 'cancelled' END,
         attempts = CASE WHEN d.status = 'sent' THEN 0 ELSE d.attempts END,
         next_attempt_at = CASE WHEN d.status = 'sent' THEN pg_catalog.now() ELSE d.next_attempt_at END
   WHERE d.sale_id = NEW.id AND d.status IN ('pending', 'failed', 'sent', 'channel') AND d.deleted_at IS NULL;
  RETURN NULL;
END;
$$;

CREATE OR REPLACE FUNCTION app.pdv_deliveries() RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  terminal_row public.terminal := app.require_active_terminal();
  today_start timestamptz := ((pg_catalog.now() AT TIME ZONE 'America/Sao_Paulo')::date)::timestamp AT TIME ZONE 'America/Sao_Paulo';
BEGIN
  RETURN pg_catalog.jsonb_build_object(
    'deliveries', COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
               'id', d.id, 'sale_id', s.id, 'sale_code', s.code, 'sold_at', s.sold_at, 'total', s.total,
               'customer_name', c.name, 'address', d.address, 'reference', d.reference, 'contact_name', d.contact_name,
               'phone', d.phone, 'note', d.note, 'mode', d.mode, 'scheduled_for', d.scheduled_for, 'fee', d.fee,
               'status', d.status, 'external_id', d.external_id, 'flow_status', d.flow_status, 'flow_status_at', d.flow_status_at,
               'route_code', d.route_code, 'driver_name', d.driver_name,
               'payment_on_delivery', d.payment_on_delivery, 'change_for', d.change_for,
               'change_out', app.delivery_change_out(d.id), 'due', app.delivery_due(d.id),
               'planned', COALESCE((
                 SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('method', p.method, 'amount', p.amount) ORDER BY p.method)
                   FROM public.sale_payment p WHERE p.sale_id = s.id AND p.on_delivery AND p.deleted_at IS NULL), '[]'::jsonb),
               'sale_session_id', s.cash_session_id,
               'sale_session_open', ss.status = 'open',
               'settle_session_id', d.settle_session_id, 'claimed_at', d.claimed_at,
               'settle_terminal', st.name, 'settled_at', d.settled_at,
               'receipts', COALESCE((
                 SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('method', r.method, 'amount', r.amount) ORDER BY r.method)
                   FROM public.delivery_receipt r WHERE r.sale_delivery_id = d.id AND r.deleted_at IS NULL), '[]'::jsonb),
               'canceled', s.canceled_at IS NOT NULL
             ) ORDER BY s.sold_at DESC, d.id)
        FROM public.sale_delivery d
        JOIN public.sale s ON s.id = d.sale_id
        JOIN public.cash_session ss ON ss.id = s.cash_session_id
        LEFT JOIN public.customer c ON c.id = s.customer_id
        LEFT JOIN public.cash_session sst ON sst.id = d.settle_session_id
        LEFT JOIN public.terminal st ON st.id = sst.terminal_id
       WHERE d.branch_id = terminal_row.branch_id AND d.deleted_at IS NULL
         AND ((d.payment_on_delivery AND d.settled_at IS NULL AND s.canceled_at IS NULL) OR s.sold_at >= today_start)
    ), '[]'::jsonb),
    'flow_orders', COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
               'sale_id', s.id, 'sale_code', s.code, 'sold_at', s.sold_at, 'total', s.total, 'order', q.external_id,
               'quote_code', q.code, 'customer_name', COALESCE(c.name, q.contact_name), 'address', q.delivery_address,
               'prepaid', q.prepaid) ORDER BY s.sold_at DESC, s.id)
        FROM public.sale s
        JOIN public.quote q ON q.id = s.quote_id AND q.source = 'flow' AND q.fulfillment = 'delivery'
        LEFT JOIN public.customer c ON c.id = s.customer_id
       WHERE s.branch_id = terminal_row.branch_id AND s.deleted_at IS NULL AND s.sold_at >= today_start
         AND NOT EXISTS (SELECT 1 FROM public.sale_delivery d WHERE d.sale_id = s.id AND d.deleted_at IS NULL)
    ), '[]'::jsonb)
  );
END;
$$;

-- Retaguarda (tela do Flow): a trava da separação por filial e os avisos dos pedidos que esperam ou
-- não foram aceitos pelo Flow, nas filiais que o usuário configura.
CREATE FUNCTION app.channel_separation_settings() RETURNS TABLE (
  branch_id uuid, enabled boolean, notices_waiting integer, notices_failed integer
)
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT b.id, b.channel_separation,
         (SELECT pg_catalog.count(*)::integer FROM public.channel_order_notice n
           WHERE n.branch_id = b.id AND n.status = 'pending' AND n.deleted_at IS NULL),
         (SELECT pg_catalog.count(*)::integer FROM public.channel_order_notice n
           WHERE n.branch_id = b.id AND n.status = 'failed' AND n.deleted_at IS NULL)
    FROM public.branch b
   WHERE b.deleted_at IS NULL AND app.has_permission('flow.manage', b.id)
   ORDER BY b.id
$$;

REVOKE ALL ON FUNCTION app.channel_separation_settings() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.channel_separation_settings() TO farmaerp_app;
