-- Up Migration

-- P5 da separação.
--   * Regra fixa: o pedido de canal não aparece no "Puxar orçamento" nem é puxado antes de a separação
--     estar concluída (sem mudança, ou com o aceite do cliente). A trava por filial (0155) deixa de valer.
--   * Concluído, ele aparece marcado como separado e o caixa vende travado como entrega.
--   * Venda concluída: aviso "invoiced" ao Flow pela fila do pedido. Leva o código da venda e, na
--     entrega, o id da entrega no FarmaERP. Com esse id, o Flow manda a situação (delivery.status), e
--     ela atualiza a entrega e a venda.
--   * Venda do pedido cancelada: aviso "cancelled".

ALTER TABLE channel_order_notice DROP CONSTRAINT channel_order_notice_kind_check;
ALTER TABLE channel_order_notice ADD CONSTRAINT channel_order_notice_kind_check
  CHECK (kind IN ('separating', 'change', 'ready', 'cancelled', 'invoiced'));

-- A trava não depende mais da filial: a coluna fica sem uso.
COMMENT ON COLUMN branch.channel_separation IS 'Sem uso desde a 0158: o pedido de canal sempre passa pela separação.';
DROP FUNCTION app.set_channel_separation(uuid, boolean);
DROP FUNCTION app.channel_separation_settings();

CREATE OR REPLACE FUNCTION app.channel_quote_blocked(p_quote public.quote) RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT p_quote.source <> 'pdv'
     AND NOT EXISTS (SELECT 1 FROM public.quote_separation s WHERE s.quote_id = p_quote.id AND s.status = 'ready' AND s.deleted_at IS NULL)
$$;

-- Retaguarda (tela do Flow): os avisos dos pedidos que esperam ou que o Flow não aceitou, por filial.
CREATE FUNCTION app.channel_notice_counts() RETURNS TABLE (branch_id uuid, notices_waiting integer, notices_failed integer)
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT b.id,
         (SELECT pg_catalog.count(*)::integer FROM public.channel_order_notice n
           WHERE n.branch_id = b.id AND n.status = 'pending' AND n.deleted_at IS NULL),
         (SELECT pg_catalog.count(*)::integer FROM public.channel_order_notice n
           WHERE n.branch_id = b.id AND n.status = 'failed' AND n.deleted_at IS NULL)
    FROM public.branch b
   WHERE b.deleted_at IS NULL AND app.has_permission('flow.manage', b.id)
   ORDER BY b.id
$$;

CREATE OR REPLACE FUNCTION app.pdv_open_quotes() RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  terminal_row public.terminal := app.require_active_terminal();
BEGIN
  RETURN COALESCE((
    SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
             'id', q.id, 'code', q.code, 'card_number', q.card_number, 'seller_name', u.name,
             'customer_name', COALESCE(c.name, q.contact_name),
             'total', COALESCE((SELECT pg_catalog.sum((e.value ->> 'total')::numeric)
                                  FROM pg_catalog.jsonb_array_elements(app.quote_effective_items(q.id)) e), q.total),
             'quoted_at', q.quoted_at, 'expires_at', q.expires_at,
             'item_count', COALESCE(pg_catalog.jsonb_array_length(app.quote_effective_items(q.id)), 0),
             'source', q.source, 'fulfillment', q.fulfillment, 'prepaid', q.prepaid,
             -- Pedido de canal só aparece depois de separado (e aceito, se mudou).
             'separated', q.source <> 'pdv'
           ) ORDER BY q.quoted_at DESC, q.id DESC)
      FROM (
        SELECT * FROM public.quote q
         WHERE q.branch_id = terminal_row.branch_id AND q.status = 'open' AND q.expires_at > pg_catalog.now()
           AND q.deleted_at IS NULL AND NOT app.channel_quote_blocked(q)
         ORDER BY q.quoted_at DESC LIMIT 200
      ) q
      LEFT JOIN public.user_account u ON u.id = q.seller_id
      LEFT JOIN public.customer c ON c.id = q.customer_id
  ), '[]'::jsonb);
END;
$$;

CREATE OR REPLACE FUNCTION app.pdv_quote(p_key text) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  terminal_row public.terminal := app.require_active_terminal();
  key text := pg_catalog.upper(pg_catalog.btrim(COALESCE(p_key, '')));
  found_quote public.quote;
  items jsonb;
BEGIN
  IF key ~ '^[0-9]{1,4}$' THEN
    SELECT q.* INTO found_quote FROM public.quote q
     WHERE q.branch_id = terminal_row.branch_id AND q.card_number = key::integer AND q.status = 'open' AND q.deleted_at IS NULL;
  ELSIF key ~ '^O[0-9]+-[0-9]{6,}$' OR key ~ '^F[0-9]{6,}$' THEN
    SELECT q.* INTO found_quote FROM public.quote q
     WHERE q.branch_id = terminal_row.branch_id AND q.code = key AND q.deleted_at IS NULL;
  END IF;
  IF found_quote.id IS NULL OR found_quote.status = 'cancelled' THEN
    RAISE EXCEPTION 'Orçamento não encontrado nesta loja.'
      USING ERRCODE = 'FA885', DETAIL = pg_catalog.format('Chave %s.', key);
  END IF;
  IF found_quote.status = 'converted' THEN
    RAISE EXCEPTION 'Este orçamento já virou venda.'
      USING ERRCODE = 'FA886', DETAIL = found_quote.code;
  END IF;
  IF found_quote.status = 'replaced' THEN
    RAISE EXCEPTION 'A plaquinha deste orçamento foi usada em outro orçamento.'
      USING ERRCODE = 'FA888', DETAIL = found_quote.code;
  END IF;
  IF found_quote.status = 'expired' OR found_quote.expires_at <= pg_catalog.now() THEN
    RAISE EXCEPTION 'Este orçamento venceu.'
      USING ERRCODE = 'FA887', DETAIL = found_quote.code;
  END IF;
  IF app.channel_quote_blocked(found_quote) THEN
    RAISE EXCEPTION 'Este pedido ainda está na separação.'
      USING ERRCODE = 'FA719', DETAIL = found_quote.code;
  END IF;
  items := app.quote_effective_items(found_quote.id);
  RETURN pg_catalog.jsonb_build_object(
    'id', found_quote.id, 'code', found_quote.code, 'card_number', found_quote.card_number,
    'seller_id', found_quote.seller_id, 'customer_id', found_quote.customer_id, 'expires_at', found_quote.expires_at,
    'total', COALESCE((SELECT pg_catalog.sum((e.value ->> 'total')::numeric) FROM pg_catalog.jsonb_array_elements(items) e), found_quote.total),
    'source', found_quote.source, 'fulfillment', found_quote.fulfillment,
    'delivery_address', found_quote.delivery_address, 'prepaid', found_quote.prepaid,
    'customer_note', found_quote.customer_note, 'contact_name', found_quote.contact_name,
    'contact_phone', found_quote.contact_phone,
    'delivery', found_quote.delivery,
    'separated', found_quote.source <> 'pdv',
    'items', items
  );
END;
$$;

-- Venda do pedido de canal: o aviso de vendido. Na entrega, sai quando a entrega chega (com o id
-- dela); na retirada, com a venda.
CREATE FUNCTION app.queue_channel_invoiced() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  target_sale public.sale;
  found_quote public.quote;
BEGIN
  IF TG_TABLE_NAME = 'sale_delivery' THEN
    SELECT s.* INTO target_sale FROM public.sale s WHERE s.id = NEW.sale_id;
  ELSE
    target_sale := NEW;
  END IF;
  SELECT q.* INTO found_quote FROM public.quote q WHERE q.id = target_sale.quote_id AND q.source <> 'pdv';
  IF found_quote.id IS NULL OR (TG_TABLE_NAME = 'sale' AND found_quote.fulfillment <> 'pickup') THEN
    RETURN NULL;
  END IF;
  PERFORM app.queue_channel_notice(found_quote, 'invoiced', pg_catalog.jsonb_build_object(
    'sale_code', target_sale.code, 'total', target_sale.total,
    'delivery_id', CASE WHEN TG_TABLE_NAME = 'sale_delivery' THEN NEW.id END));
  RETURN NULL;
END;
$$;
CREATE TRIGGER queue_channel_invoiced AFTER INSERT ON sale_delivery
  FOR EACH ROW WHEN (NEW.status = 'channel') EXECUTE FUNCTION app.queue_channel_invoiced();
CREATE TRIGGER queue_channel_invoiced AFTER INSERT ON sale
  FOR EACH ROW WHEN (NEW.quote_id IS NOT NULL AND NEW.canceled_at IS NULL) EXECUTE FUNCTION app.queue_channel_invoiced();

-- Venda do pedido de canal cancelada: a plataforma é avisada.
CREATE FUNCTION app.queue_channel_sale_cancelled() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  found_quote public.quote;
BEGIN
  SELECT q.* INTO found_quote FROM public.quote q WHERE q.id = NEW.quote_id AND q.source <> 'pdv';
  IF found_quote.id IS NOT NULL THEN
    PERFORM app.queue_channel_notice(found_quote, 'cancelled', pg_catalog.jsonb_build_object(
      'reason', 'Venda cancelada na loja', 'sale_code', NEW.code));
  END IF;
  RETURN NULL;
END;
$$;
CREATE TRIGGER queue_channel_sale_cancelled AFTER UPDATE OF canceled_at ON sale
  FOR EACH ROW WHEN (OLD.canceled_at IS NULL AND NEW.canceled_at IS NOT NULL AND NEW.quote_id IS NOT NULL)
  EXECUTE FUNCTION app.queue_channel_sale_cancelled();

-- Situação contada pelo Flow: também para a entrega de pedido de canal (pelo id que foi no aviso).
CREATE OR REPLACE FUNCTION app.flow_delivery_status(p_branch_id uuid, p_delivery_id uuid, p_status text, p_at timestamptz, p_route jsonb)
RETURNS boolean
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  d public.sale_delivery;
  v_route text := app.clean_text(p_route ->> 'code');
  v_driver text := app.clean_text(p_route ->> 'driver');
BEGIN
  PERFORM app.require_flow_worker();
  IF p_status IS NULL OR p_status NOT IN ('assigned', 'accepted', 'out_for_delivery', 'delivered', 'failed', 'cancelled')
     OR p_at IS NULL OR p_at > pg_catalog.now() + interval '1 day'
     OR COALESCE(pg_catalog.jsonb_typeof(p_route), 'null') NOT IN ('object', 'null')
     OR COALESCE(pg_catalog.jsonb_typeof(p_route -> 'code'), 'null') NOT IN ('string', 'null')
     OR COALESCE(pg_catalog.jsonb_typeof(p_route -> 'driver'), 'null') NOT IN ('string', 'null')
     OR pg_catalog.length(v_route) > 40 OR pg_catalog.length(v_driver) > 120 THEN
    RAISE EXCEPTION 'A resposta do Flow está inconsistente.' USING ERRCODE = 'FA673', DETAIL = 'Situação da entrega fora do formato.';
  END IF;
  SELECT x.* INTO d FROM public.sale_delivery x
   WHERE x.id = p_delivery_id AND x.branch_id = p_branch_id AND (x.external_id IS NOT NULL OR x.status = 'channel') AND x.deleted_at IS NULL
   FOR UPDATE;
  IF d.id IS NULL THEN
    RETURN false;
  END IF;
  IF d.flow_status_at IS NULL OR p_at >= d.flow_status_at THEN
    UPDATE public.sale_delivery x
       SET flow_status = p_status, flow_status_at = p_at,
           route_code = COALESCE(v_route, x.route_code),
           driver_name = COALESCE(v_driver, x.driver_name)
     WHERE x.id = d.id;
  END IF;
  RETURN true;
END;
$$;

REVOKE ALL ON FUNCTION app.channel_notice_counts(), app.queue_channel_invoiced(), app.queue_channel_sale_cancelled() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.channel_notice_counts() TO farmaerp_app;
