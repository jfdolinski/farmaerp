-- Up Migration

-- Anotação de compra e encomenda de cliente lançadas pelo PDV. O lançamento sobe pela fila de envio
-- do terminal (funciona sem internet e não duplica, porque o UUID nasce no caixa); a lista das
-- pendentes da loja e a entrega da encomenda ao cliente são consultas diretas, só com internet.
--   Quem lança e quem marca a entrega é a pessoa que está no caixa: precisa de purchases.request na
--   filial do terminal, a mesma regra da retaguarda.

-- Terminal de origem do lançamento (vazio nos lançados pela retaguarda).
ALTER TABLE purchase_request ADD COLUMN terminal_id uuid REFERENCES terminal (id);
CREATE INDEX purchase_request_terminal_id_idx ON purchase_request (terminal_id);
DROP TRIGGER block_immutable_columns ON purchase_request;
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON purchase_request
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns(
    'economic_group_id', 'branch_id', 'kind', 'product_id', 'quantity', 'customer_id', 'note', 'requested_by', 'terminal_id');

-- Quem está no caixa lança anotações e encomendas na filial do terminal (a função já exige usuário
-- ativo e do grupo da filial).
CREATE FUNCTION app.require_pdv_request_user(p_terminal public.terminal, p_user_id uuid) RETURNS void
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF p_user_id IS NULL OR NOT app.user_has_permission(p_user_id, 'purchases.request', p_terminal.branch_id) THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.'
      USING ERRCODE = 'FA002', DETAIL = 'Anotação ou encomenda no caixa sem purchases.request.';
  END IF;
END;
$$;
REVOKE ALL ON FUNCTION app.require_pdv_request_user(public.terminal, uuid) FROM PUBLIC;

-- Lançamento vindo da fila do terminal: {id, kind, product_id, quantity, customer_id, note, user_id}.
-- As regras são as do lançamento pela retaguarda (app.create_purchase_request). O mesmo id de novo,
-- do mesmo terminal, não faz nada.
CREATE FUNCTION app.sync_apply_purchase_request(p_terminal public.terminal, p_group_id uuid, p_payload jsonb)
RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  uuid_any constant text := '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$';
  request_id uuid;
  person uuid;
  request_kind text := p_payload ->> 'kind';
  product uuid;
  customer uuid;
  amount numeric;
  clean_note text := NULLIF(pg_catalog.btrim(COALESCE(p_payload ->> 'note', '')), '');
  existing public.purchase_request;
BEGIN
  IF pg_catalog.jsonb_typeof(p_payload) IS DISTINCT FROM 'object'
     OR COALESCE(p_payload ->> 'id', '') !~ '^[0-9a-f]{8}-[0-9a-f]{4}-7[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$'
     OR COALESCE(p_payload ->> 'user_id', '') !~ uuid_any
     OR COALESCE(p_payload ->> 'product_id', '') !~ uuid_any
     OR request_kind IS NULL OR request_kind NOT IN ('note', 'customer_order')
     OR pg_catalog.jsonb_typeof(COALESCE(p_payload -> 'note', 'null'::jsonb)) NOT IN ('string', 'null')
     OR pg_catalog.length(COALESCE(clean_note, '')) > 300
     OR (request_kind = 'note' AND (COALESCE(p_payload -> 'quantity', 'null'::jsonb) <> 'null'::jsonb
                                    OR COALESCE(p_payload -> 'customer_id', 'null'::jsonb) <> 'null'::jsonb))
     OR (request_kind = 'customer_order' AND (COALESCE(p_payload ->> 'customer_id', '') !~ uuid_any
                                              OR pg_catalog.jsonb_typeof(p_payload -> 'quantity') IS DISTINCT FROM 'number'
                                              OR (p_payload ->> 'quantity') !~ '^\d{1,7}(\.\d{1,3})?$')) THEN
    RAISE EXCEPTION 'A venda enviada pelo terminal está inconsistente.'
      USING ERRCODE = 'FA962', DETAIL = 'Anotação ou encomenda fora do formato.';
  END IF;
  request_id := (p_payload ->> 'id')::uuid;
  person := (p_payload ->> 'user_id')::uuid;
  product := (p_payload ->> 'product_id')::uuid;
  customer := NULLIF(p_payload ->> 'customer_id', '')::uuid;
  amount := NULLIF(p_payload ->> 'quantity', '')::numeric;

  SELECT r.* INTO existing FROM public.purchase_request r WHERE r.id = request_id;
  IF FOUND THEN
    IF existing.terminal_id IS NOT DISTINCT FROM p_terminal.id THEN
      RETURN;
    END IF;
    RAISE EXCEPTION 'Esta venda ou turno já foi recebido com outro registro.'
      USING ERRCODE = 'FA963', DETAIL = pg_catalog.format('purchase_request %s.', request_id);
  END IF;

  PERFORM app.require_pdv_request_user(p_terminal, person);
  IF request_kind = 'customer_order' AND (amount <= 0 OR amount > 9999999) THEN
    RAISE EXCEPTION 'Os dados da anotação ou da encomenda são inválidos.'
      USING ERRCODE = 'FA258', DETAIL = 'Encomenda do caixa com quantidade fora do limite.';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.product p
                  WHERE p.id = product AND p.economic_group_id = p_group_id AND p.deleted_at IS NULL AND app.kind_has_stock(p.kind)) THEN
    RAISE EXCEPTION 'Produto não encontrado.'
      USING ERRCODE = 'FA970', DETAIL = pg_catalog.format('Anotação ou encomenda do caixa: produto %s.', product);
  END IF;
  IF request_kind = 'customer_order' AND NOT EXISTS (
       SELECT 1 FROM public.customer c WHERE c.id = customer AND c.economic_group_id = p_group_id AND c.deleted_at IS NULL) THEN
    RAISE EXCEPTION 'Os dados da anotação ou da encomenda são inválidos.'
      USING ERRCODE = 'FA258', DETAIL = 'Encomenda do caixa com cliente não encontrado.';
  END IF;
  INSERT INTO public.purchase_request (id, economic_group_id, branch_id, kind, product_id, quantity, customer_id, note, requested_by, terminal_id)
  VALUES (request_id, p_group_id, p_terminal.branch_id, request_kind, product, amount, customer, clean_note, person, p_terminal.id);
  INSERT INTO public.purchase_request_event (economic_group_id, branch_id, request_id, kind, user_id)
  VALUES (p_group_id, p_terminal.branch_id, request_id, 'created', person);
END;
$$;
REVOKE ALL ON FUNCTION app.sync_apply_purchase_request(public.terminal, uuid, jsonb) FROM PUBLIC;

-- O caixa sobe a anotação e a encomenda como um item próprio.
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

-- Pendentes da loja para a tela do caixa: aguardando compra, pedido feito e encomenda que chegou.
-- Até 200, das mais novas para as mais antigas. O nome do cliente vai junto (quem lança encomendas
-- o vê, como na retaguarda); telefone e documento, não.
CREATE FUNCTION app.pdv_purchase_requests(p_user_id uuid) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  terminal_row public.terminal := app.require_active_terminal();
  result jsonb;
BEGIN
  PERFORM app.require_pdv_request_user(terminal_row, p_user_id);
  WITH pending AS (
    SELECT r.* FROM public.purchase_request r
     WHERE r.branch_id = terminal_row.branch_id AND r.deleted_at IS NULL
       AND (r.status IN ('open', 'ordered') OR (r.status = 'arrived' AND r.kind = 'customer_order'))
  )
  SELECT pg_catalog.jsonb_build_object(
    'waiting', (SELECT pg_catalog.count(*) FROM pending p WHERE p.status = 'open'),
    'ordered', (SELECT pg_catalog.count(*) FROM pending p WHERE p.status = 'ordered'),
    'toDeliver', (SELECT pg_catalog.count(*) FROM pending p WHERE p.status = 'arrived'),
    'total', (SELECT pg_catalog.count(*) FROM pending),
    'requests', COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
               'id', t.id, 'kind', t.kind, 'status', t.status, 'productId', t.product_id, 'code', p.code, 'name', p.display_name,
               'quantity', t.quantity, 'customerName', c.name, 'note', t.note, 'requestedBy', u.name,
               'createdAt', t.created_at, 'orderNumber', o.number,
               'stock', (SELECT COALESCE(pg_catalog.sum(sb.quantity), 0) FROM public.stock_balance sb
                          WHERE sb.branch_id = terminal_row.branch_id AND sb.product_id = t.product_id AND sb.deleted_at IS NULL),
               'canDeliver', t.kind = 'customer_order')
             ORDER BY t.created_at DESC, t.id DESC)
        FROM (SELECT * FROM pending l ORDER BY l.created_at DESC, l.id DESC LIMIT 200) t
        JOIN public.product p ON p.id = t.product_id
        LEFT JOIN public.customer c ON c.id = t.customer_id
        LEFT JOIN public.user_account u ON u.id = t.requested_by
        LEFT JOIN public.purchase_order o ON o.id = t.order_id), '[]'::jsonb)
  ) INTO result;
  RETURN result;
END;
$$;

-- Encomenda entregue ao cliente, marcada no caixa por quem está nele. Só encomenda da filial do
-- terminal, ainda aberta (aguardando compra, pedido feito ou chegou).
CREATE FUNCTION app.pdv_purchase_request_deliver(p_user_id uuid, p_request_id uuid) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  terminal_row public.terminal := app.require_active_terminal();
  target public.purchase_request;
BEGIN
  PERFORM app.require_pdv_request_user(terminal_row, p_user_id);
  SELECT * INTO target FROM public.purchase_request r
   WHERE r.id = p_request_id AND r.branch_id = terminal_row.branch_id AND r.deleted_at IS NULL
   FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.'
      USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('purchase_request %s na filial do terminal.', p_request_id);
  END IF;
  IF target.kind <> 'customer_order' OR target.status NOT IN ('open', 'ordered', 'arrived') THEN
    RAISE EXCEPTION 'A situação da anotação ou da encomenda não permite esta operação.'
      USING ERRCODE = 'FA259', DETAIL = pg_catalog.format('purchase_request %s (%s) em %s: entregar no caixa.', target.id, target.kind, target.status);
  END IF;
  UPDATE public.purchase_request SET status = 'delivered', finished_at = pg_catalog.clock_timestamp() WHERE id = target.id;
  INSERT INTO public.purchase_request_event (economic_group_id, branch_id, request_id, kind, user_id)
  VALUES (target.economic_group_id, target.branch_id, target.id, 'delivered', p_user_id);
  RETURN pg_catalog.jsonb_build_object('id', target.id, 'status', 'delivered');
END;
$$;

REVOKE ALL ON ALL FUNCTIONS IN SCHEMA app FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.pdv_purchase_requests(uuid), app.pdv_purchase_request_deliver(uuid, uuid) TO farmaerp_app;
