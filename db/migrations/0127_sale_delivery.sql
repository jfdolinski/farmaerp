-- Up Migration

-- Etapa 9 (9F-2): venda do balcão com entrega. No caixa o operador marca "Entrega" e informa o
-- endereço; a entrega sobe pela outbox logo depois da venda e fica na fila para o Flow (o envio de
-- verdade é do 9F-3). Venda que veio de pedido do Flow não leva entrega: o Flow já cuida dela.
-- Venda cancelada antes do envio: a entrega é cancelada junto.

CREATE TABLE sale_delivery (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  branch_id uuid NOT NULL REFERENCES branch (id),
  sale_id uuid NOT NULL REFERENCES sale (id),
  address text NOT NULL CONSTRAINT sale_delivery_address_check CHECK (pg_catalog.length(pg_catalog.btrim(address)) BETWEEN 5 AND 500),
  contact_name text CONSTRAINT sale_delivery_contact_name_check CHECK (pg_catalog.length(pg_catalog.btrim(contact_name)) BETWEEN 1 AND 120),
  phone text CONSTRAINT sale_delivery_phone_check CHECK (phone ~ '^[0-9]{10,11}$'),
  note text CONSTRAINT sale_delivery_note_check CHECK (pg_catalog.length(pg_catalog.btrim(note)) BETWEEN 1 AND 500),
  -- pending: na fila para o Flow; sent: o Flow recebeu; failed: o Flow recusou (vê o erro);
  -- cancelled: a venda foi cancelada antes do envio.
  status text NOT NULL DEFAULT 'pending' CONSTRAINT sale_delivery_status_check CHECK (status IN ('pending', 'sent', 'failed', 'cancelled')),
  -- Número da entrega no Flow, quando ele recebe.
  external_id text CONSTRAINT sale_delivery_external_id_check CHECK (pg_catalog.length(external_id) BETWEEN 1 AND 100),
  attempts integer NOT NULL DEFAULT 0 CONSTRAINT sale_delivery_attempts_check CHECK (attempts BETWEEN 0 AND 100),
  next_attempt_at timestamptz NOT NULL DEFAULT now(),
  last_error text CONSTRAINT sale_delivery_error_check CHECK (pg_catalog.length(last_error) <= 300),
  sent_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid,
  CONSTRAINT sale_delivery_sent_check CHECK ((status = 'sent') = (sent_at IS NOT NULL AND external_id IS NOT NULL))
);
-- Uma entrega por venda.
CREATE UNIQUE INDEX sale_delivery_sale_key ON sale_delivery (sale_id) WHERE deleted_at IS NULL;
CREATE INDEX sale_delivery_pending_idx ON sale_delivery (next_attempt_at) WHERE status = 'pending' AND deleted_at IS NULL;
CREATE INDEX sale_delivery_economic_group_id_idx ON sale_delivery (economic_group_id);
CREATE INDEX sale_delivery_branch_idx ON sale_delivery (branch_id, created_at DESC);
CALL app.apply_table_standard('public.sale_delivery');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON sale_delivery
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns(
    'economic_group_id', 'branch_id', 'sale_id', 'address', 'contact_name', 'phone', 'note');
CREATE POLICY sale_delivery_select ON sale_delivery FOR SELECT TO farmaerp_app
  USING (economic_group_id = (SELECT app.current_user_group()) AND app.has_permission('sales.view', branch_id));
CREATE VIEW v_sale_delivery WITH (security_invoker = true) AS SELECT * FROM sale_delivery WHERE deleted_at IS NULL;
GRANT SELECT ON sale_delivery, v_sale_delivery TO farmaerp_app;

-- Entrega vinda do caixa: da venda deste terminal, que não veio de pedido do Flow. Chegou de novo
-- (outra tentativa do mesmo envio): fica a primeira.
CREATE FUNCTION app.sync_apply_sale_delivery(p_terminal public.terminal, p_group_id uuid, p_payload jsonb)
RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  target_sale public.sale;
  phone text := app.clean_digits(p_payload ->> 'phone');
BEGIN
  IF pg_catalog.jsonb_typeof(p_payload) IS DISTINCT FROM 'object'
     OR (p_payload ->> 'sale_id') !~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
     OR pg_catalog.jsonb_typeof(p_payload -> 'address') IS DISTINCT FROM 'string'
     OR COALESCE(pg_catalog.length(app.clean_text(p_payload ->> 'address')), 0) NOT BETWEEN 5 AND 500
     OR pg_catalog.jsonb_typeof(p_payload -> 'phone') NOT IN ('string', 'null')
     OR (pg_catalog.jsonb_typeof(p_payload -> 'phone') = 'string' AND COALESCE(phone, '') !~ '^[0-9]{10,11}$')
     OR pg_catalog.jsonb_typeof(p_payload -> 'contact_name') NOT IN ('string', 'null')
     OR pg_catalog.length(app.clean_text(p_payload ->> 'contact_name')) > 120
     OR pg_catalog.jsonb_typeof(p_payload -> 'note') NOT IN ('string', 'null')
     OR pg_catalog.length(app.clean_text(p_payload ->> 'note')) > 500 THEN
    RAISE EXCEPTION 'A entrega enviada pelo terminal está inconsistente.'
      USING ERRCODE = 'FA665', DETAIL = 'Entrega fora do formato.';
  END IF;
  SELECT s.* INTO target_sale FROM public.sale s
   WHERE s.id = (p_payload ->> 'sale_id')::uuid AND s.terminal_id = p_terminal.id AND s.economic_group_id = p_group_id
     AND s.deleted_at IS NULL;
  IF target_sale.id IS NULL THEN
    RAISE EXCEPTION 'A entrega enviada pelo terminal está inconsistente.'
      USING ERRCODE = 'FA665', DETAIL = 'Venda não encontrada neste terminal.';
  END IF;
  IF EXISTS (SELECT 1 FROM public.quote q WHERE q.id = target_sale.quote_id AND q.source = 'flow') THEN
    RAISE EXCEPTION 'Esta venda veio de um pedido do Flow, que já cuida da entrega.'
      USING ERRCODE = 'FA666', DETAIL = 'Entrega de venda do Flow.';
  END IF;
  INSERT INTO public.sale_delivery (economic_group_id, branch_id, sale_id, address, contact_name, phone, note, status)
  VALUES (
    p_group_id, target_sale.branch_id, target_sale.id, app.clean_text(p_payload ->> 'address'),
    app.clean_text(p_payload ->> 'contact_name'), phone, app.clean_text(p_payload ->> 'note'),
    CASE WHEN target_sale.canceled_at IS NULL THEN 'pending' ELSE 'cancelled' END
  )
  ON CONFLICT (sale_id) WHERE deleted_at IS NULL DO NOTHING;
END;
$$;

-- Venda cancelada: a entrega que ainda não foi para o Flow é cancelada junto (a já enviada o 9F-3
-- avisa ao Flow).
CREATE FUNCTION app.cancel_sale_delivery() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  UPDATE public.sale_delivery d SET status = 'cancelled'
   WHERE d.sale_id = NEW.id AND d.status IN ('pending', 'failed') AND d.deleted_at IS NULL;
  RETURN NULL;
END;
$$;
CREATE TRIGGER cancel_sale_delivery AFTER UPDATE OF canceled_at ON sale
  FOR EACH ROW WHEN (OLD.canceled_at IS NULL AND NEW.canceled_at IS NOT NULL)
  EXECUTE FUNCTION app.cancel_sale_delivery();

-- Entrega da venda para a tela da venda na retaguarda (quem vê as vendas da filial).
CREATE FUNCTION app.sale_delivery_detail(p_sale_id uuid) RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT pg_catalog.jsonb_build_object(
    'address', d.address, 'contact_name', d.contact_name, 'phone', d.phone, 'note', d.note, 'status', d.status,
    'external_id', d.external_id, 'attempts', d.attempts, 'last_error', d.last_error, 'sent_at', d.sent_at,
    'created_at', d.created_at)
    FROM public.sale_delivery d
    JOIN public.sale s ON s.id = d.sale_id
   WHERE d.sale_id = p_sale_id AND d.deleted_at IS NULL AND s.deleted_at IS NULL
     AND d.economic_group_id = app.current_user_group() AND app.has_permission('sales.view', d.branch_id)
$$;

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
    ELSE
      RAISE EXCEPTION 'O terminal enviou um tipo de registro desconhecido.'
        USING ERRCODE = 'FA959', DETAIL = pg_catalog.format('Tipo %s.', p_kind);
  END CASE;
END;
$$;

REVOKE ALL ON FUNCTION app.sync_apply_sale_delivery(public.terminal, uuid, jsonb), app.cancel_sale_delivery(),
  app.sale_delivery_detail(uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.sale_delivery_detail(uuid) TO farmaerp_app;
