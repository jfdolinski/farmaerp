-- Up Migration

-- D4 (contrato do Flow, versão 2):
--   * A entrega vai ao Flow com a forma (normal, expressa, agendada), a taxa, a referência e o
--     pagamento: pago na loja, ou a receber com as formas combinadas, o troco para e o troco que o
--     entregador leva.
--   * O FarmaERP avisa o Flow: "accepted" quando a nota da venda é autorizada e "finished" quando o
--     caixa baixa a entrega (POST /erp/v1/deliveries/{id}/status). Fila com novas tentativas, como
--     a do envio.
--   * O Flow conta o romaneio e o entregador no aviso delivery.status (e a situação nova
--     "assigned": entrou num romaneio). A tela de entregas do caixa e a venda mostram.

ALTER TABLE sale_delivery DROP CONSTRAINT sale_delivery_flow_status_check;
ALTER TABLE sale_delivery ADD CONSTRAINT sale_delivery_flow_status_check
  CHECK (flow_status IN ('assigned', 'accepted', 'out_for_delivery', 'delivered', 'failed', 'cancelled'));
ALTER TABLE sale_delivery
  ADD COLUMN route_code text CONSTRAINT sale_delivery_route_code_check CHECK (pg_catalog.length(pg_catalog.btrim(route_code)) BETWEEN 1 AND 40),
  ADD COLUMN driver_name text CONSTRAINT sale_delivery_driver_name_check CHECK (pg_catalog.length(pg_catalog.btrim(driver_name)) BETWEEN 1 AND 120),
  -- Avisos ao Flow: quando foram, as tentativas, a próxima vez e o motivo da última falha.
  ADD COLUMN accepted_sent_at timestamptz,
  ADD COLUMN finished_sent_at timestamptz,
  ADD COLUMN notice_attempts integer NOT NULL DEFAULT 0 CONSTRAINT sale_delivery_notice_attempts_check CHECK (notice_attempts >= 0),
  ADD COLUMN notice_next_at timestamptz,
  ADD COLUMN notice_error text CONSTRAINT sale_delivery_notice_error_check
    CHECK (notice_error ~ '^(HTTP [0-9]{3}( [A-Z0-9_]{1,40})?|timeout|network|invalid_response|tentativas esgotadas)$');
-- Entregas que já existiam: o andamento delas não é avisado (já foram ou estão na rua). Só a baixa
-- que ainda falta vai, quando acontecer.
UPDATE sale_delivery SET accepted_sent_at = now(), finished_sent_at = CASE WHEN settled_at IS NOT NULL THEN now() END;
CREATE INDEX sale_delivery_notice_idx ON sale_delivery (notice_next_at)
  WHERE status = 'sent' AND deleted_at IS NULL AND finished_sent_at IS NULL AND (accepted_sent_at IS NULL OR settled_at IS NOT NULL);
CREATE OR REPLACE VIEW v_sale_delivery WITH (security_invoker = true) AS SELECT * FROM sale_delivery WHERE deleted_at IS NULL;

-- O aviso que falta para a entrega: 'accepted' (nota autorizada) e 'finished' (baixada no caixa).
-- Nenhum: NULL. Quem chama (flow_notice_claim) só olha entregas no Flow sem a finalizada avisada.
CREATE FUNCTION app.flow_notice_due(p_delivery_id uuid) RETURNS text
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT CASE
    WHEN d.accepted_sent_at IS NULL AND EXISTS (
      SELECT 1 FROM public.fiscal_document f WHERE f.sale_id = d.sale_id AND f.status = 'authorized' AND f.deleted_at IS NULL) THEN 'accepted'
    WHEN d.settled_at IS NOT NULL THEN 'finished'
  END
    FROM public.sale_delivery d
   WHERE d.id = p_delivery_id
$$;

-- Reserva os avisos que faltam (só a rotina): a próxima vez fica para daqui a 5 minutos enquanto a
-- chamada roda. Devolve a chave cifrada da filial, o número no Flow, o aviso e a hora dele.
CREATE FUNCTION app.flow_notice_claim(p_limit integer) RETURNS TABLE (
  out_id uuid, out_branch_id uuid, out_key bytea, out_external_id text, out_status text, out_at timestamptz
)
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  PERFORM app.require_flow_worker();
  RETURN QUERY
    WITH due AS (
      SELECT d.id, app.flow_notice_due(d.id) AS notice FROM public.sale_delivery d
        JOIN public.branch_flow_key k ON k.branch_id = d.branch_id AND k.deleted_at IS NULL
       WHERE d.status = 'sent' AND d.deleted_at IS NULL AND d.finished_sent_at IS NULL
         AND (d.accepted_sent_at IS NULL OR d.settled_at IS NOT NULL)
         AND (d.notice_next_at IS NULL OR d.notice_next_at <= pg_catalog.now())
         AND (k.refused_until IS NULL OR k.refused_until <= pg_catalog.now())
         AND app.flow_notice_due(d.id) IS NOT NULL
       ORDER BY d.notice_next_at NULLS FIRST, d.id
       LIMIT GREATEST(1, LEAST(COALESCE(p_limit, 20), 100))
       FOR UPDATE OF d SKIP LOCKED
    ), claimed AS (
      UPDATE public.sale_delivery d SET notice_next_at = pg_catalog.now() + interval '5 minutes', notice_attempts = d.notice_attempts + 1
        FROM due WHERE d.id = due.id
      RETURNING d.id, d.branch_id, d.sale_id, d.external_id, d.settled_at, due.notice
    )
    SELECT c.id, c.branch_id, k.encrypted_key, c.external_id, c.notice,
           CASE WHEN c.notice = 'finished' THEN c.settled_at
                ELSE (SELECT f.authorized_at FROM public.fiscal_document f
                       WHERE f.sale_id = c.sale_id AND f.status = 'authorized' AND f.deleted_at IS NULL) END
      FROM claimed c
      JOIN public.branch_flow_key k ON k.branch_id = c.branch_id AND k.deleted_at IS NULL
     ORDER BY c.id;
END;
$$;

-- Resultado do aviso: ok marca enviado; retry espera (1, 5, 15 minutos e depois de hora em hora) e,
-- na 24ª, desiste; rejected desiste (o Flow recusou de vez); unauthorized pausa a filial por 6 h sem
-- gastar tentativa. Desistir marca o aviso como feito, com o motivo, para a fila andar.
CREATE FUNCTION app.flow_notice_result(p_id uuid, p_status text, p_outcome text, p_error text) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  d public.sale_delivery;
BEGIN
  PERFORM app.require_flow_worker();
  IF p_status IS NULL OR p_status NOT IN ('accepted', 'finished')
     OR p_outcome IS NULL OR p_outcome NOT IN ('ok', 'retry', 'rejected', 'unauthorized')
     OR p_error !~ '^(HTTP [0-9]{3}( [A-Z0-9_]{1,40})?|timeout|network|invalid_response)$' THEN
    RAISE EXCEPTION 'A resposta do Flow está inconsistente.' USING ERRCODE = 'FA673', DETAIL = 'Resultado do aviso da entrega.';
  END IF;
  SELECT x.* INTO d FROM public.sale_delivery x WHERE x.id = p_id AND x.deleted_at IS NULL FOR UPDATE;
  IF d.id IS NULL THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.' USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('sale_delivery %s.', p_id);
  END IF;
  IF p_outcome IN ('ok', 'rejected') OR (p_outcome = 'retry' AND d.notice_attempts >= 24) THEN
    UPDATE public.sale_delivery x
       SET accepted_sent_at = CASE WHEN p_status = 'accepted' THEN pg_catalog.now() ELSE x.accepted_sent_at END,
           finished_sent_at = CASE WHEN p_status = 'finished' THEN pg_catalog.now() ELSE x.finished_sent_at END,
           notice_attempts = 0, notice_next_at = NULL,
           notice_error = CASE WHEN p_outcome = 'ok' THEN NULL
                               WHEN p_outcome = 'retry' THEN 'tentativas esgotadas'
                               ELSE COALESCE(p_error, 'invalid_response') END
     WHERE x.id = d.id;
  ELSIF p_outcome = 'retry' THEN
    UPDATE public.sale_delivery x
       SET notice_next_at = pg_catalog.now() + CASE d.notice_attempts WHEN 1 THEN interval '1 minute' WHEN 2 THEN interval '5 minutes'
                                                                       WHEN 3 THEN interval '15 minutes' ELSE interval '1 hour' END,
           notice_error = p_error
     WHERE x.id = d.id;
  ELSE
    UPDATE public.sale_delivery x
       SET notice_attempts = GREATEST(x.notice_attempts - 1, 0), notice_next_at = NULL, notice_error = p_error
     WHERE x.id = d.id;
    UPDATE public.branch_flow_key k SET refused_until = pg_catalog.now() + interval '6 hours'
     WHERE k.branch_id = d.branch_id AND k.deleted_at IS NULL;
  END IF;
END;
$$;

-- Aviso delivery.status, agora com o romaneio: a situação (aviso mais antigo que o gravado não muda
-- nada) e, quando vier, o código do romaneio e o nome do entregador. Devolve se a entrega foi achada.
DROP FUNCTION app.flow_delivery_status(uuid, uuid, text, timestamptz);
CREATE FUNCTION app.flow_delivery_status(p_branch_id uuid, p_delivery_id uuid, p_status text, p_at timestamptz, p_route jsonb)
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
   WHERE x.id = p_delivery_id AND x.branch_id = p_branch_id AND x.external_id IS NOT NULL AND x.deleted_at IS NULL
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

CREATE OR REPLACE FUNCTION app.flow_delivery_claim(p_limit integer) RETURNS TABLE (
  out_id uuid, out_branch_id uuid, out_action text, out_key bytea, out_external_id text, out_payload jsonb
)
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  PERFORM app.require_flow_worker();
  UPDATE public.sale_delivery d SET status = 'failed', last_error = 'fila antiga'
   WHERE d.status = 'pending' AND d.deleted_at IS NULL
     AND d.created_at < (SELECT pg_catalog.min(k.created_at) FROM public.branch_flow_key k WHERE k.branch_id = d.branch_id)
                        - interval '24 hours';
  UPDATE public.sale_delivery d
     SET status = CASE WHEN d.status = 'pending' THEN 'failed' ELSE 'cancel_failed' END,
         last_error = 'tentativas esgotadas', locked_until = NULL
   WHERE d.status IN ('pending', 'cancel_pending') AND d.deleted_at IS NULL AND d.attempts >= 48
     AND (d.locked_until IS NULL OR d.locked_until <= pg_catalog.now());
  RETURN QUERY
    WITH due AS (
      SELECT d.id FROM public.sale_delivery d
        JOIN public.branch_flow_key k ON k.branch_id = d.branch_id AND k.deleted_at IS NULL
       WHERE d.status IN ('pending', 'cancel_pending') AND d.deleted_at IS NULL AND d.next_attempt_at <= pg_catalog.now()
         AND (d.locked_until IS NULL OR d.locked_until <= pg_catalog.now())
         AND (k.refused_until IS NULL OR k.refused_until <= pg_catalog.now())
       ORDER BY d.next_attempt_at, d.id
       LIMIT GREATEST(1, LEAST(COALESCE(p_limit, 20), 100))
       FOR UPDATE OF d SKIP LOCKED
    ), claimed AS (
      UPDATE public.sale_delivery d SET locked_until = pg_catalog.now() + interval '5 minutes', attempts = d.attempts + 1
        FROM due WHERE d.id = due.id
      RETURNING d.*
    )
    SELECT c.id, c.branch_id, CASE WHEN c.status = 'pending' THEN 'create' ELSE 'cancel' END, k.encrypted_key, c.external_id,
           CASE WHEN c.status = 'pending' THEN pg_catalog.jsonb_strip_nulls(pg_catalog.jsonb_build_object(
             'id', c.id,
             'sale', pg_catalog.jsonb_build_object(
               'code', s.code, 'sold_at', s.sold_at, 'total', s.total::text,
               'items', COALESCE((
                 SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                          'description', p.display_name, 'quantity', pg_catalog.trim_scale(i.quantity)::text) ORDER BY i.line)
                   FROM public.sale_item i JOIN public.product p ON p.id = i.product_id
                  WHERE i.sale_id = s.id AND i.deleted_at IS NULL), '[]'::jsonb)),
             'recipient', pg_catalog.jsonb_build_object('name', c.contact_name, 'phone', c.phone),
             'address', c.address, 'reference', c.reference, 'note', c.note,
             'mode', c.mode, 'scheduled_for', c.scheduled_for, 'fee', c.fee::numeric(12, 2)::text,
             'paid', NOT c.payment_on_delivery,
             'amount_to_collect', app.delivery_due(c.id)::numeric(12, 2)::text,
             'payment', pg_catalog.jsonb_build_object(
               'on_delivery', c.payment_on_delivery,
               'methods', COALESCE((
                 SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('method', p.method, 'amount', p.amount::numeric(12, 2)::text)
                                             ORDER BY p.method)
                   FROM public.sale_payment p WHERE p.sale_id = c.sale_id AND p.on_delivery AND p.deleted_at IS NULL), '[]'::jsonb),
               'change_for', c.change_for::numeric(12, 2)::text,
               'change_out', app.delivery_change_out(c.id)::numeric(12, 2)::text)))
           ELSE pg_catalog.jsonb_build_object('reason', 'sale_cancelled') END
      FROM claimed c
      JOIN public.branch_flow_key k ON k.branch_id = c.branch_id AND k.deleted_at IS NULL
      JOIN public.sale s ON s.id = c.sale_id
     ORDER BY c.next_attempt_at, c.id;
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
    ), '[]'::jsonb)
  );
END;
$$;

CREATE OR REPLACE FUNCTION app.sale_delivery_detail(p_sale_id uuid) RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT pg_catalog.jsonb_build_object(
    'address', d.address, 'contact_name', d.contact_name, 'phone', d.phone, 'note', d.note, 'status', d.status,
    'external_id', d.external_id, 'attempts', d.attempts, 'last_error', d.last_error, 'sent_at', d.sent_at,
    'created_at', d.created_at, 'flow_status', d.flow_status, 'flow_status_at', d.flow_status_at,
    'mode', d.mode, 'scheduled_for', d.scheduled_for, 'fee', d.fee, 'payment_on_delivery', d.payment_on_delivery,
    'change_for', d.change_for, 'due', app.delivery_due(d.id), 'settled_at', d.settled_at,
    'route_code', d.route_code, 'driver_name', d.driver_name, 'accepted_sent_at', d.accepted_sent_at,
    'finished_sent_at', d.finished_sent_at, 'notice_error', d.notice_error,
    'receipts', COALESCE((SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('method', r.method, 'amount', r.amount) ORDER BY r.method)
                            FROM public.delivery_receipt r WHERE r.sale_delivery_id = d.id AND r.deleted_at IS NULL), '[]'::jsonb))
    FROM public.sale_delivery d
    JOIN public.sale s ON s.id = d.sale_id
   WHERE d.sale_id = p_sale_id AND d.deleted_at IS NULL AND s.deleted_at IS NULL
     AND d.economic_group_id = app.current_user_group() AND app.has_permission('sales.view', d.branch_id)
$$;


REVOKE ALL ON FUNCTION app.flow_notice_due(uuid), app.flow_notice_claim(integer), app.flow_notice_result(uuid, text, text, text),
  app.flow_delivery_status(uuid, uuid, text, timestamptz, jsonb) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.flow_notice_claim(integer), app.flow_notice_result(uuid, text, text, text),
  app.flow_delivery_status(uuid, uuid, text, timestamptz, jsonb) TO farmaerp_app;
