-- Up Migration

-- Conferência (checkout) do orçamento no caixa. Todo orçamento puxado no caixa é conferido pela
-- leitura do código de barras antes de pagar.
--   * Produto lido que não está no orçamento entra na venda.
--   * Leitura a mais só avisa.
-- Ficam na auditoria da venda: a quantidade digitada (função para quantidades grandes), o reinício
-- da conferência, o produto que entrou fora do orçamento e o fim. O fim é a conferência completa
-- ou a liberação do supervisor para finalizar sem conferir (permissão nova, só do Administrador
-- de início; os outros perfis em /perfis). O caixa confere a permissão na hora, como na venda sem
-- estoque; aqui a central guarda o registro. O caixa sobe tudo num item de sincronização logo
-- depois da venda ('sale_checkout'), idempotente pela venda.

INSERT INTO permission (code, module, name) VALUES ('pdv.checkout_release', 'Vendas', 'Liberar venda de orçamento sem conferência');

CREATE TABLE sale_checkout_event (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  branch_id uuid NOT NULL REFERENCES branch (id),
  sale_id uuid NOT NULL REFERENCES sale (id),
  -- quantity: quantidade digitada na conferência; reset: conferência reiniciada; added: produto lido
  -- fora do orçamento entrou na venda; release: supervisor liberou sem conferir; complete: tudo conferido.
  kind text NOT NULL CONSTRAINT sale_checkout_event_kind_check CHECK (kind IN ('quantity', 'reset', 'added', 'release', 'complete')),
  product_id uuid REFERENCES product (id),
  quantity numeric(12, 3) CONSTRAINT sale_checkout_event_quantity_check CHECK (quantity > 0 AND quantity <= 100000),
  -- Quem fez: o operador; na liberação, o supervisor.
  user_id uuid NOT NULL REFERENCES user_account (id),
  occurred_at timestamptz NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid,
  -- Quantidade e produto só onde fazem sentido.
  CONSTRAINT sale_checkout_event_shape_check CHECK (
    CASE WHEN kind IN ('quantity', 'added') THEN product_id IS NOT NULL AND quantity IS NOT NULL
         ELSE product_id IS NULL AND quantity IS NULL END
  )
);
-- Um fim por venda: conferida ou liberada.
CREATE UNIQUE INDEX sale_checkout_event_end_key ON sale_checkout_event (sale_id) WHERE kind IN ('release', 'complete') AND deleted_at IS NULL;
CREATE INDEX sale_checkout_event_sale_idx ON sale_checkout_event (sale_id, occurred_at);
CREATE INDEX sale_checkout_event_economic_group_id_idx ON sale_checkout_event (economic_group_id);
CREATE INDEX sale_checkout_event_branch_idx ON sale_checkout_event (branch_id);
CREATE INDEX sale_checkout_event_product_idx ON sale_checkout_event (product_id);
CREATE INDEX sale_checkout_event_user_idx ON sale_checkout_event (user_id);
CALL app.apply_table_standard('public.sale_checkout_event');
-- Registro de auditoria: não muda.
CREATE TRIGGER block_history_update BEFORE UPDATE ON sale_checkout_event
  FOR EACH ROW EXECUTE FUNCTION app.block_history_update();
CREATE POLICY sale_checkout_event_select ON sale_checkout_event FOR SELECT TO farmaerp_app
  USING (economic_group_id = (SELECT app.current_user_group()) AND app.has_permission('sales.view', branch_id));
CREATE VIEW v_sale_checkout_event WITH (security_invoker = true) AS SELECT * FROM sale_checkout_event WHERE deleted_at IS NULL;
GRANT SELECT ON sale_checkout_event, v_sale_checkout_event TO farmaerp_app;

-- Conferência vinda do caixa: da venda deste terminal que fechou um orçamento. Chegou de novo
-- (outra tentativa do mesmo envio): fica a primeira.
CREATE FUNCTION app.sync_apply_sale_checkout(p_terminal public.terminal, p_group_id uuid, p_payload jsonb)
RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  uuid_any constant text := '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$';
  target_sale public.sale;
  event jsonb;
  kind text;
BEGIN
  IF pg_catalog.jsonb_typeof(p_payload) IS DISTINCT FROM 'object'
     OR (p_payload ->> 'sale_id') !~ uuid_any
     OR pg_catalog.jsonb_typeof(p_payload -> 'events') IS DISTINCT FROM 'array'
     OR pg_catalog.jsonb_array_length(p_payload -> 'events') > 500 THEN
    RAISE EXCEPTION 'A conferência enviada pelo terminal está inconsistente.'
      USING ERRCODE = 'FA710', DETAIL = 'Conferência fora do formato.';
  END IF;
  -- A venda deste terminal (cancelada também: a conferência aconteceu).
  SELECT s.* INTO target_sale FROM public.sale s
   WHERE s.id = (p_payload ->> 'sale_id')::uuid AND s.terminal_id = p_terminal.id;
  IF target_sale.id IS NULL OR target_sale.quote_id IS NULL THEN
    RAISE EXCEPTION 'A conferência enviada pelo terminal está inconsistente.'
      USING ERRCODE = 'FA710', DETAIL = 'Venda de orçamento não encontrada neste terminal.';
  END IF;
  IF EXISTS (SELECT 1 FROM public.sale_checkout_event e WHERE e.sale_id = target_sale.id) THEN
    RETURN;
  END IF;
  -- Termina sempre: conferida ou liberada, uma vez só.
  IF (SELECT pg_catalog.count(*) FROM pg_catalog.jsonb_array_elements(p_payload -> 'events') e
       WHERE e.value ->> 'kind' IN ('release', 'complete')) <> 1 THEN
    RAISE EXCEPTION 'A conferência enviada pelo terminal está inconsistente.'
      USING ERRCODE = 'FA710', DETAIL = 'Conferência sem fim, ou com mais de um.';
  END IF;
  FOR event IN SELECT value FROM pg_catalog.jsonb_array_elements(p_payload -> 'events') LOOP
    kind := event ->> 'kind';
    -- Campo que falta deixa a conta vazia (NULL): vale como fora do formato.
    IF COALESCE(pg_catalog.jsonb_typeof(event) IS DISTINCT FROM 'object'
       OR kind IS NULL OR kind NOT IN ('quantity', 'reset', 'added', 'release', 'complete')
       OR (event ->> 'user_id') !~ uuid_any
       OR (event ->> 'at') IS NULL OR (event ->> 'at') !~ '^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(\.\d+)?Z$'
       OR (kind IN ('quantity', 'added') AND ((event ->> 'product_id') !~ uuid_any OR (event ->> 'quantity') !~ '^[0-9]{1,6}(\.[0-9]{1,3})?$'))
       OR (kind NOT IN ('quantity', 'added') AND (event ? 'product_id' OR event ? 'quantity')), true) THEN
      RAISE EXCEPTION 'A conferência enviada pelo terminal está inconsistente.'
        USING ERRCODE = 'FA710', DETAIL = 'Registro da conferência fora do formato.';
    END IF;
    -- A tabela aceita de 0,001 a 100.000; fora disso, a conferência volta ao caixa como conflito.
    IF kind IN ('quantity', 'added') AND (event ->> 'quantity')::numeric NOT BETWEEN 0.001 AND 100000 THEN
      RAISE EXCEPTION 'A conferência enviada pelo terminal está inconsistente.'
        USING ERRCODE = 'FA710', DETAIL = 'Quantidade da conferência fora do limite.';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM public.user_account u WHERE u.id = (event ->> 'user_id')::uuid AND u.economic_group_id = p_group_id) THEN
      RAISE EXCEPTION 'Um dos itens informados não foi encontrado.'
        USING ERRCODE = 'FA004', DETAIL = 'Quem fez a conferência está fora do grupo.';
    END IF;
    IF kind IN ('quantity', 'added') AND NOT EXISTS (
      SELECT 1 FROM public.product p WHERE p.id = (event ->> 'product_id')::uuid AND p.economic_group_id = p_group_id
    ) THEN
      RAISE EXCEPTION 'Um dos itens informados não foi encontrado.'
        USING ERRCODE = 'FA004', DETAIL = 'Produto da conferência fora do grupo.';
    END IF;
    INSERT INTO public.sale_checkout_event (
      economic_group_id, branch_id, sale_id, kind, product_id, quantity, user_id, occurred_at
    ) VALUES (
      p_group_id, target_sale.branch_id, target_sale.id, kind, (event ->> 'product_id')::uuid,
      (event ->> 'quantity')::numeric, (event ->> 'user_id')::uuid, (event ->> 'at')::timestamptz
    );
  END LOOP;
END;
$$;

-- O caixa sobe a conferência como um item próprio.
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
    ELSE
      RAISE EXCEPTION 'O terminal enviou um tipo de registro desconhecido.'
        USING ERRCODE = 'FA959', DETAIL = pg_catalog.format('Tipo %s.', p_kind);
  END CASE;
END;
$$;

-- Auditoria: a conferência do orçamento (quantidade digitada, reinício, produto fora do orçamento,
-- liberação sem conferir e o fim).
CREATE OR REPLACE FUNCTION app.sale_audit(p_sale_id uuid) RETURNS jsonb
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
    SELECT r.requested_at, 'nfce_resend_requested', pg_catalog.jsonb_build_object('by', u.name)
      FROM s JOIN public.nfce_resend_request r ON r.sale_id = s.id AND r.deleted_at IS NULL
      JOIN public.user_account u ON u.id = r.requested_by
    UNION ALL
    SELECT r.finished_at, 'nfce_resend_result', pg_catalog.jsonb_build_object(
             'status', r.status, 'code', r.result_code, 'detail', r.result_detail)
      FROM s JOIN public.nfce_resend_request r ON r.sale_id = s.id AND r.deleted_at IS NULL
     WHERE r.finished_at IS NOT NULL
    UNION ALL
    SELECT e.occurred_at, 'checkout_' || e.kind, pg_catalog.jsonb_build_object(
             'by', u.name, 'product', p.display_name, 'product_code', p.code, 'quantity', e.quantity)
      FROM s JOIN public.sale_checkout_event e ON e.sale_id = s.id AND e.deleted_at IS NULL
      JOIN public.user_account u ON u.id = e.user_id
      LEFT JOIN public.product p ON p.id = e.product_id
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

REVOKE ALL ON FUNCTION app.sync_apply_sale_checkout(public.terminal, uuid, jsonb) FROM PUBLIC;
