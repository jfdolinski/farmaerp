-- Up Migration

-- Pedir ao caixa reenviar a nota (retaguarda, na venda): a central grava o pedido e ele desce ao
-- caixa da venda nos dados fiscais. O caixa retransmite a nota em contingência ou pendente, monta de
-- novo a recusada (mesmo número) ou emite a que não saiu, e devolve o resultado, que aparece na
-- auditoria da venda. Só NFC-e; quem pede precisa da permissão nova (só o Administrador, de início).

INSERT INTO permission (code, module, name) VALUES ('fiscal.pdv_resend', 'Fiscal', 'Pedir ao caixa reenviar a nota');

CREATE TABLE nfce_resend_request (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  branch_id uuid NOT NULL REFERENCES branch (id),
  terminal_id uuid NOT NULL REFERENCES terminal (id),
  sale_id uuid NOT NULL REFERENCES sale (id),
  requested_by uuid NOT NULL REFERENCES user_account (id),
  requested_at timestamptz NOT NULL DEFAULT now(),
  status text NOT NULL DEFAULT 'pending' CONSTRAINT nfce_resend_request_status_check CHECK (status IN ('pending', 'done', 'failed')),
  result_code text CONSTRAINT nfce_resend_request_result_code_check CHECK (result_code ~ '^FA[0-9]{3}$'),
  result_detail text CONSTRAINT nfce_resend_request_result_detail_check CHECK (length(result_detail) BETWEEN 1 AND 300),
  finished_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid,
  CONSTRAINT nfce_resend_request_finished_check CHECK ((status = 'pending') = (finished_at IS NULL))
);
CREATE UNIQUE INDEX nfce_resend_request_open_key ON nfce_resend_request (sale_id) WHERE status = 'pending' AND deleted_at IS NULL;
CREATE INDEX nfce_resend_request_sale_idx ON nfce_resend_request (sale_id, requested_at DESC);
CREATE INDEX nfce_resend_request_terminal_idx ON nfce_resend_request (terminal_id) WHERE status = 'pending' AND deleted_at IS NULL;
CREATE INDEX nfce_resend_request_economic_group_id_idx ON nfce_resend_request (economic_group_id);
CREATE INDEX nfce_resend_request_branch_id_idx ON nfce_resend_request (branch_id);
CREATE INDEX nfce_resend_request_requested_by_idx ON nfce_resend_request (requested_by);
CALL app.apply_table_standard('public.nfce_resend_request');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON nfce_resend_request
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns(
    'economic_group_id', 'branch_id', 'terminal_id', 'sale_id', 'requested_by', 'requested_at');
-- A tela lê pelas funções (com a permissão de ver as vendas da filial).
CREATE POLICY nfce_resend_request_select ON nfce_resend_request FOR SELECT TO farmaerp_app USING (false);
CREATE VIEW v_nfce_resend_request WITH (security_invoker = true) AS SELECT * FROM nfce_resend_request WHERE deleted_at IS NULL;
GRANT SELECT ON nfce_resend_request, v_nfce_resend_request TO farmaerp_app;

-- A nota da venda pode ser pedida de novo ao caixa? NFC-e, venda não cancelada, nota que não está
-- autorizada nem cancelada.
CREATE FUNCTION app.nfce_resend_allowed(p_sale public.sale) RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT p_sale.deleted_at IS NULL AND p_sale.canceled_at IS NULL AND COALESCE(p_sale.fiscal_model, '65') = '65'
     AND NOT EXISTS (
       SELECT 1 FROM public.fiscal_document d
        WHERE d.sale_id = p_sale.id AND d.deleted_at IS NULL AND d.status IN ('authorized', 'canceled')
     )
$$;

CREATE FUNCTION app.request_nfce_resend(p_sale_id uuid) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  target public.sale;
  new_id uuid;
BEGIN
  SELECT s.* INTO target FROM public.sale s
   WHERE s.id = p_sale_id AND s.economic_group_id = app.current_user_group();
  IF NOT FOUND OR NOT app.has_permission('sales.view', target.branch_id) THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.' USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('sale %s.', p_sale_id);
  END IF;
  IF NOT app.has_permission('fiscal.pdv_resend', target.branch_id) THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.'
      USING ERRCODE = 'FA002', DETAIL = pg_catalog.format('fiscal.pdv_resend na filial %s.', target.branch_id);
  END IF;
  IF NOT app.nfce_resend_allowed(target) THEN
    RAISE EXCEPTION 'Esta nota não precisa ser reenviada.' USING ERRCODE = 'FA696', DETAIL = pg_catalog.format('sale %s.', p_sale_id);
  END IF;
  -- Um pedido aberto por venda: o índice único recusa o segundo (FA697).
  INSERT INTO public.nfce_resend_request (economic_group_id, branch_id, terminal_id, sale_id, requested_by)
  VALUES (target.economic_group_id, target.branch_id, target.terminal_id, target.id, app.current_user_id())
  RETURNING id INTO new_id;
  -- O pedido desce ao caixa com os dados fiscais da filial.
  PERFORM app.mark_sync_change('fiscal', target.branch_id, target.economic_group_id, target.branch_id);
  RETURN new_id;
END;
$$;

-- Resultado do caixa: feito ou não, com o código e o motivo (sem dado pessoal). Repetido, nada muda.
CREATE FUNCTION app.sync_apply_nfce_resend_result(p_terminal public.terminal, p_group_id uuid, p_payload jsonb) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_id uuid;
  v_status text := p_payload ->> 'status';
  v_code text := NULLIF(p_payload ->> 'code', '');
  v_detail text := NULLIF(pg_catalog.left(pg_catalog.btrim(COALESCE(p_payload ->> 'detail', '')), 300), '');
  v_branch uuid;
BEGIN
  BEGIN
    v_id := (p_payload ->> 'request_id')::uuid;
  EXCEPTION WHEN invalid_text_representation THEN
    RAISE EXCEPTION 'A NFC-e recebida do caixa é inválida.' USING ERRCODE = 'FA735', DETAIL = 'Resultado do reenvio sem o pedido.';
  END;
  IF v_id IS NULL OR v_status IS NULL OR v_status NOT IN ('done', 'failed') OR (v_code IS NOT NULL AND v_code !~ '^FA[0-9]{3}$') THEN
    RAISE EXCEPTION 'A NFC-e recebida do caixa é inválida.' USING ERRCODE = 'FA735', DETAIL = 'Resultado do reenvio fora do formato.';
  END IF;
  UPDATE public.nfce_resend_request r
     SET status = v_status, result_code = v_code, result_detail = v_detail, finished_at = pg_catalog.now()
   WHERE r.id = v_id AND r.terminal_id = p_terminal.id AND r.economic_group_id = p_group_id AND r.status = 'pending'
  RETURNING r.branch_id INTO v_branch;
  IF v_branch IS NOT NULL THEN
    PERFORM app.mark_sync_change('fiscal', v_branch, p_group_id, v_branch);
  ELSIF NOT EXISTS (SELECT 1 FROM public.nfce_resend_request r WHERE r.id = v_id AND r.terminal_id = p_terminal.id) THEN
    RAISE EXCEPTION 'A NFC-e recebida do caixa é inválida.' USING ERRCODE = 'FA735', DETAIL = 'Resultado de pedido que não é deste terminal.';
  END IF;
END;
$$;

-- O último pedido da venda e se pode pedir de novo (para o botão na venda).
CREATE FUNCTION app.sale_nfce_resend(p_sale_id uuid) RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT pg_catalog.jsonb_build_object(
    'can_request', app.has_permission('fiscal.pdv_resend', s.branch_id) AND app.nfce_resend_allowed(s)
                   AND NOT EXISTS (SELECT 1 FROM public.nfce_resend_request r WHERE r.sale_id = s.id AND r.status = 'pending' AND r.deleted_at IS NULL),
    'last', (
      SELECT pg_catalog.jsonb_build_object(
               'status', r.status, 'requested_at', r.requested_at, 'requested_by', u.name, 'result_code', r.result_code,
               'result_detail', r.result_detail, 'finished_at', r.finished_at)
        FROM public.nfce_resend_request r JOIN public.user_account u ON u.id = r.requested_by
       WHERE r.sale_id = s.id AND r.deleted_at IS NULL
       ORDER BY r.requested_at DESC, r.id DESC LIMIT 1
    ))
    FROM public.sale s
   WHERE s.id = p_sale_id AND (s.deleted_at IS NULL OR s.canceled_at IS NOT NULL)
     AND s.economic_group_id = app.current_user_group()
     AND app.has_permission('sales.view', s.branch_id)
$$;

CREATE OR REPLACE FUNCTION app.pdv_fiscal_data(p_branch_id uuid, p_terminal_id uuid)
RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT pg_catalog.jsonb_build_object(
           'branch', pg_catalog.jsonb_build_object(
             'id', b.id, 'name', b.name, 'cnpj', b.cnpj, 'state_registration', b.state_registration,
             'state', b.state, 'pmc_region', b.pmc_region, 'postal_code', b.postal_code, 'street', b.street,
             'street_number', b.street_number, 'complement', b.complement, 'district', b.district,
             'city', b.city, 'city_code', b.city_code, 'phone', b.phone
           ),
           'company', pg_catalog.jsonb_build_object(
             'id', c.id, 'legal_name', c.legal_name, 'trade_name', c.trade_name, 'tax_regime', c.tax_regime,
             -- Grupo IBS/CBS da reforma tributária na nota (por empresa).
             'ibs_cbs', c.ibs_cbs_enabled
           ),
           'nfce', pg_catalog.jsonb_build_object(
             'enabled', b.nfce_enabled,
             'environment', b.nfce_environment,
             'contingency_hours', b.nfce_contingency_hours,
             'credential_version', CASE WHEN b.nfce_enabled THEN app.nfce_credential_version(b.id) END
           ),
           'offline_zero_stock_minutes', COALESCE(
             (SELECT t.offline_zero_stock_minutes FROM public.terminal t WHERE t.id = p_terminal_id),
             b.offline_zero_stock_minutes
           ),
           'terminal_profile', (SELECT t.profile FROM public.terminal t WHERE t.id = p_terminal_id),
           'fixed_seller_id', (SELECT t.fixed_seller_id FROM public.terminal t WHERE t.id = p_terminal_id),
           'quote_validity_days', b.quote_validity_days,
           'delivery_fee_product_id', app.delivery_fee_product(c.economic_group_id),
           'return_days', b.return_days,
           'last_return_number', (
             SELECT pg_catalog.max(r.number) FROM public.sale_return r WHERE r.terminal_id = p_terminal_id AND r.deleted_at IS NULL
           ),
           'seller_pin_required', b.seller_pin_required,
           'last_quote_number', (
             SELECT pg_catalog.max(q.number) FROM public.quote q WHERE q.terminal_id = p_terminal_id AND q.deleted_at IS NULL
           ),
           'last_sale_number', (
             SELECT pg_catalog.max(s.number) FROM public.sale s WHERE s.terminal_id = p_terminal_id AND s.deleted_at IS NULL
           ),
           -- Pedidos de reenvio da nota que esperam este caixa.
           'nfce_requests', COALESCE((
             SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                      'id', r.id, 'sale_id', r.sale_id, 'requested_at', r.requested_at) ORDER BY r.requested_at)
               FROM public.nfce_resend_request r
              WHERE r.terminal_id = p_terminal_id AND r.status = 'pending' AND r.deleted_at IS NULL
           ), '[]'::jsonb),
           'series', COALESCE((
             SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                      'id', s.id, 'model', s.model, 'series', s.series, 'initial_number', s.initial_number,
                      'last_used_number', s.last_used_number) ORDER BY s.model)
               FROM public.terminal_fiscal_series s
              WHERE s.terminal_id = p_terminal_id AND s.deleted_at IS NULL
           ), '[]'::jsonb)
         )
    FROM public.branch b
    JOIN public.company c ON c.id = b.company_id
   WHERE b.id = p_branch_id AND b.deleted_at IS NULL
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
    WHEN 'quote_delivery' THEN
      PERFORM app.sync_apply_quote_delivery(p_terminal, p_group_id, p_payload);
    WHEN 'delivery_settlement' THEN
      PERFORM app.sync_apply_delivery_settlement(p_terminal, p_group_id, p_payload);
    WHEN 'nfce_pending' THEN
      PERFORM app.sync_apply_nfce_pending(p_terminal, p_group_id, p_payload);
    WHEN 'nfce_resend_result' THEN
      PERFORM app.sync_apply_nfce_resend_result(p_terminal, p_group_id, p_payload);
    ELSE
      RAISE EXCEPTION 'O terminal enviou um tipo de registro desconhecido.'
        USING ERRCODE = 'FA959', DETAIL = pg_catalog.format('Tipo %s.', p_kind);
  END CASE;
END;
$$;

-- Auditoria: o pedido de reenvio e o resultado do caixa.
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

REVOKE ALL ON FUNCTION app.nfce_resend_allowed(public.sale), app.request_nfce_resend(uuid),
  app.sync_apply_nfce_resend_result(public.terminal, uuid, jsonb), app.sale_nfce_resend(uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.request_nfce_resend(uuid), app.sale_nfce_resend(uuid) TO farmaerp_app;
