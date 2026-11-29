-- Up Migration

-- Etapa 9 (9F-3b): pedidos do Flow descem como orçamento e o Flow conta a situação das entregas
-- (contrato em docs/flow-api.md, seções 4 e 5).
--   * A rotina da API (app.worker = 'flow') busca os pedidos pendentes de cada filial com chave a cada
--     2 minutos, ou na hora em que o Flow avisa "order.created". A filial fica reservada por 5 minutos
--     enquanto a busca roda (duas instâncias da API não buscam a mesma loja ao mesmo tempo).
--   * Cada pedido é aplicado aqui: "new" vira orçamento F (app.flow_create_quote, do 9F-1) e
--     "cancelled" cancela o orçamento aberto. O resultado (created, cancelled, already_sold ou
--     rejected) é o que a rotina confirma ao Flow. Pedido recusado fica registrado com o motivo para a
--     retaguarda. Confirmar de novo não duplica: o orçamento é achado pelo número do pedido.
--   * Situação da entrega (webhook delivery.status): grava na entrega a situação contada pelo Flow;
--     aviso mais antigo que o último gravado não volta a situação.

-- Busca dos pedidos por filial: quando é a vez, a reserva e como terminou a última.
ALTER TABLE branch_flow_key
  ADD COLUMN orders_due_at timestamptz NOT NULL DEFAULT now(),
  ADD COLUMN orders_locked_until timestamptz,
  ADD COLUMN orders_polled_at timestamptz,
  ADD COLUMN orders_error text CONSTRAINT branch_flow_key_orders_error_check
    CHECK (orders_error ~ '^(HTTP [0-9]{3}( [A-Z0-9_]{1,40})?|timeout|network|invalid_response)$');
CREATE INDEX branch_flow_key_orders_due_idx ON branch_flow_key (orders_due_at) WHERE deleted_at IS NULL;
CREATE OR REPLACE VIEW v_branch_flow_key WITH (security_invoker = true) AS SELECT * FROM branch_flow_key WHERE deleted_at IS NULL;

-- Situação da entrega no Flow (só das que o FarmaERP enviou).
ALTER TABLE sale_delivery
  ADD COLUMN flow_status text CONSTRAINT sale_delivery_flow_status_check
    CHECK (flow_status IN ('accepted', 'out_for_delivery', 'delivered', 'failed', 'cancelled')),
  ADD COLUMN flow_status_at timestamptz,
  ADD CONSTRAINT sale_delivery_flow_status_at_check CHECK ((flow_status IS NULL) = (flow_status_at IS NULL));
CREATE OR REPLACE VIEW v_sale_delivery WITH (security_invoker = true) AS SELECT * FROM sale_delivery WHERE deleted_at IS NULL;

-- Pedidos do Flow que a loja recebeu e o que foi feito com cada um. Um registro por pedido e
-- situação ("new" e "cancelled"); o pedido que volta (confirmação perdida) atualiza o registro.
CREATE TABLE flow_order_receipt (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  branch_id uuid NOT NULL REFERENCES branch (id),
  external_id text NOT NULL CONSTRAINT flow_order_receipt_external_id_check
    CHECK (pg_catalog.length(external_id) BETWEEN 1 AND 100 AND external_id !~ '[[:cntrl:][:space:]]'),
  order_status text NOT NULL CONSTRAINT flow_order_receipt_order_status_check CHECK (order_status IN ('new', 'cancelled')),
  result text NOT NULL CONSTRAINT flow_order_receipt_result_check
    CHECK (result IN ('created', 'cancelled', 'already_sold', 'rejected')),
  quote_id uuid REFERENCES quote (id),
  -- Por que foi recusado: o código do catálogo e o item (sem dados do cliente).
  error_code text CONSTRAINT flow_order_receipt_error_code_check CHECK (error_code IN ('FA662', 'FA663', 'FA664')),
  error_detail text CONSTRAINT flow_order_receipt_error_detail_check CHECK (pg_catalog.length(error_detail) BETWEEN 1 AND 200),
  received_at timestamptz NOT NULL DEFAULT now(),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid,
  CONSTRAINT flow_order_receipt_rejected_check CHECK ((result = 'rejected') = (error_code IS NOT NULL))
);
CREATE UNIQUE INDEX flow_order_receipt_order_key ON flow_order_receipt (branch_id, external_id, order_status) WHERE deleted_at IS NULL;
CREATE INDEX flow_order_receipt_economic_group_id_idx ON flow_order_receipt (economic_group_id);
CREATE INDEX flow_order_receipt_quote_id_idx ON flow_order_receipt (quote_id);
CREATE INDEX flow_order_receipt_rejected_idx ON flow_order_receipt (branch_id, received_at) WHERE result = 'rejected' AND deleted_at IS NULL;
CALL app.apply_table_standard('public.flow_order_receipt');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON flow_order_receipt
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns('economic_group_id', 'branch_id', 'external_id', 'order_status');
-- A aplicação lê só pelas funções abaixo.
CREATE POLICY flow_order_receipt_select ON flow_order_receipt FOR SELECT TO farmaerp_app USING (false);
CREATE VIEW v_flow_order_receipt WITH (security_invoker = true) AS SELECT * FROM flow_order_receipt WHERE deleted_at IS NULL;
GRANT SELECT ON flow_order_receipt, v_flow_order_receipt TO farmaerp_app;

-- Chave nova: a busca dos pedidos começa já, sem erro antigo.
-- (set_branch_flow_key grava uma linha nova, que nasce com orders_due_at = now().)

-- ===== Busca dos pedidos (só a rotina) =====

-- Reserva as filiais cuja vez de buscar chegou: com chave, sem a pausa da chave recusada. A próxima
-- vez fica para daqui a 2 minutos (o aviso order.created antecipa). Devolve a chave cifrada.
CREATE FUNCTION app.flow_order_claim(p_limit integer) RETURNS TABLE (out_branch_id uuid, out_key bytea)
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  PERFORM app.require_flow_worker();
  RETURN QUERY
    WITH due AS (
      SELECT k.id FROM public.branch_flow_key k
       WHERE k.deleted_at IS NULL AND k.orders_due_at <= pg_catalog.now()
         AND (k.orders_locked_until IS NULL OR k.orders_locked_until <= pg_catalog.now())
         AND (k.refused_until IS NULL OR k.refused_until <= pg_catalog.now())
       ORDER BY k.orders_due_at, k.id
       LIMIT GREATEST(1, LEAST(COALESCE(p_limit, 20), 100))
       FOR UPDATE OF k SKIP LOCKED
    )
    UPDATE public.branch_flow_key k
       SET orders_locked_until = pg_catalog.now() + interval '5 minutes',
           orders_due_at = pg_catalog.now() + interval '2 minutes'
      FROM due WHERE k.id = due.id
    RETURNING k.branch_id, k.encrypted_key;
END;
$$;

-- Aplica um pedido vindo do Flow e devolve o que confirmar a ele: { result, quote_code }.
--   new: cria o orçamento (ou acha o que já existe); pedido que não fecha (produto que a loja não
--        vende, sem preço, fora do formato) fica recusado com o motivo.
--   cancelled: cancela o orçamento aberto; já vendido responde already_sold; vencido, já cancelado
--        ou nunca recebido responde cancelled (não há o que cancelar).
-- Pedido sem número ou com situação desconhecida não tem como ser confirmado: FA673.
CREATE FUNCTION app.flow_order_apply(p_branch_id uuid, p_order jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  group_id uuid;
  v_order_id text := p_order ->> 'id';
  v_order_status text := p_order ->> 'status';
  created jsonb;
  outcome text;
  found_quote public.quote;
  failure_code text;
  failure_detail text;
BEGIN
  PERFORM app.require_flow_worker();
  SELECT c.economic_group_id INTO group_id
    FROM public.branch b JOIN public.company c ON c.id = b.company_id
   WHERE b.id = p_branch_id AND b.deleted_at IS NULL;
  IF group_id IS NULL THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.' USING ERRCODE = 'FA006', DETAIL = 'Filial do pedido do Flow.';
  END IF;
  IF pg_catalog.jsonb_typeof(p_order) IS DISTINCT FROM 'object'
     OR pg_catalog.jsonb_typeof(p_order -> 'id') IS DISTINCT FROM 'string'
     OR pg_catalog.length(v_order_id) NOT BETWEEN 1 AND 100 OR v_order_id ~ '[[:cntrl:][:space:]]'
     OR v_order_status IS NULL OR v_order_status NOT IN ('new', 'cancelled') THEN
    RAISE EXCEPTION 'A resposta do Flow está inconsistente.' USING ERRCODE = 'FA673', DETAIL = 'Pedido sem número ou situação.';
  END IF;

  IF v_order_status = 'new' THEN
    BEGIN
      created := app.flow_create_quote(p_branch_id, p_order);
      outcome := 'created';
      SELECT q.* INTO found_quote FROM public.quote q WHERE q.id = (created ->> 'id')::uuid;
    EXCEPTION
      WHEN SQLSTATE 'FA662' OR SQLSTATE 'FA663' OR SQLSTATE 'FA664' THEN
        GET STACKED DIAGNOSTICS failure_code = RETURNED_SQLSTATE, failure_detail = PG_EXCEPTION_DETAIL;
        outcome := 'rejected';
      WHEN check_violation OR not_null_violation OR invalid_text_representation OR numeric_value_out_of_range
           OR string_data_right_truncation OR datetime_field_overflow THEN
        -- Campo do pedido fora do que o orçamento aceita (observação longa demais, por exemplo).
        failure_code := 'FA662';
        failure_detail := 'Pedido fora do formato.';
        outcome := 'rejected';
    END;
  ELSE
    outcome := app.flow_cancel_quote(p_branch_id, v_order_id);
    outcome := CASE WHEN outcome = 'converted' THEN 'already_sold' ELSE 'cancelled' END;
    SELECT q.* INTO found_quote FROM public.quote q
     WHERE q.branch_id = p_branch_id AND q.source = 'flow' AND q.external_id = v_order_id AND q.deleted_at IS NULL;
  END IF;

  INSERT INTO public.flow_order_receipt (economic_group_id, branch_id, external_id, order_status, result, quote_id, error_code, error_detail)
  VALUES (group_id, p_branch_id, v_order_id, v_order_status, outcome, found_quote.id, failure_code,
          pg_catalog.left(NULLIF(pg_catalog.btrim(failure_detail), ''), 200))
  ON CONFLICT (branch_id, external_id, order_status) WHERE deleted_at IS NULL DO UPDATE
     SET result = EXCLUDED.result, quote_id = EXCLUDED.quote_id, error_code = EXCLUDED.error_code,
         error_detail = EXCLUDED.error_detail, received_at = pg_catalog.now();

  RETURN pg_catalog.jsonb_build_object('result', outcome, 'quote_code', found_quote.code);
END;
$$;

-- Como terminou a busca da filial:
--   ok: buscou e confirmou tudo (sem motivo); retry/rejected: guarda o motivo curto e tenta na próxima vez;
--   unauthorized: o Flow recusou a chave; a filial para por 6 h (envio de entregas também).
CREATE FUNCTION app.flow_poll_result(p_branch_id uuid, p_outcome text, p_error text) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  PERFORM app.require_flow_worker();
  IF p_outcome IS NULL OR p_outcome NOT IN ('ok', 'retry', 'rejected', 'unauthorized')
     OR (p_error IS NOT NULL AND p_error !~ '^(HTTP [0-9]{3}( [A-Z0-9_]{1,40})?|timeout|network|invalid_response)$')
     OR (p_outcome <> 'ok') <> (p_error IS NOT NULL) THEN
    RAISE EXCEPTION 'A resposta do Flow está inconsistente.' USING ERRCODE = 'FA673', DETAIL = 'Resultado da busca de pedidos.';
  END IF;
  UPDATE public.branch_flow_key k
     SET orders_locked_until = NULL,
         orders_polled_at = CASE WHEN p_outcome = 'ok' THEN pg_catalog.now() ELSE k.orders_polled_at END,
         orders_error = p_error,
         refused_until = CASE WHEN p_outcome = 'unauthorized' THEN pg_catalog.now() + interval '6 hours' ELSE k.refused_until END
   WHERE k.branch_id = p_branch_id AND k.deleted_at IS NULL;
END;
$$;

-- ===== Webhook (só a rotina) =====

-- Chave cifrada da filial, para conferir a assinatura do aviso do Flow. Sem chave: nada.
CREATE FUNCTION app.flow_webhook_key(p_branch_id uuid) RETURNS bytea
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  PERFORM app.require_flow_worker();
  RETURN (SELECT k.encrypted_key FROM public.branch_flow_key k WHERE k.branch_id = p_branch_id AND k.deleted_at IS NULL);
END;
$$;

-- Aviso order.created: a filial busca os pedidos na próxima rodada da rotina.
CREATE FUNCTION app.flow_order_request(p_branch_id uuid) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  PERFORM app.require_flow_worker();
  UPDATE public.branch_flow_key k SET orders_due_at = pg_catalog.now()
   WHERE k.branch_id = p_branch_id AND k.deleted_at IS NULL AND k.orders_due_at > pg_catalog.now();
END;
$$;

-- Aviso delivery.status: grava a situação na entrega enviada por esta filial. Aviso mais antigo que
-- o gravado não muda nada. Devolve se a entrega foi achada.
CREATE FUNCTION app.flow_delivery_status(p_branch_id uuid, p_delivery_id uuid, p_status text, p_at timestamptz) RETURNS boolean
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  d public.sale_delivery;
BEGIN
  PERFORM app.require_flow_worker();
  IF p_status IS NULL OR p_status NOT IN ('accepted', 'out_for_delivery', 'delivered', 'failed', 'cancelled')
     OR p_at IS NULL OR p_at > pg_catalog.now() + interval '1 day' THEN
    RAISE EXCEPTION 'A resposta do Flow está inconsistente.' USING ERRCODE = 'FA673', DETAIL = 'Situação da entrega fora do formato.';
  END IF;
  SELECT x.* INTO d FROM public.sale_delivery x
   WHERE x.id = p_delivery_id AND x.branch_id = p_branch_id AND x.external_id IS NOT NULL AND x.deleted_at IS NULL
   FOR UPDATE;
  IF d.id IS NULL THEN
    RETURN false;
  END IF;
  IF d.flow_status_at IS NULL OR p_at >= d.flow_status_at THEN
    UPDATE public.sale_delivery x SET flow_status = p_status, flow_status_at = p_at WHERE x.id = d.id;
  END IF;
  RETURN true;
END;
$$;

-- ===== Retaguarda =====

-- A tela do Flow ganha a busca de pedidos de cada filial.
DROP FUNCTION app.branch_flow_keys();
CREATE FUNCTION app.branch_flow_keys() RETURNS TABLE (
  branch_id uuid, branch_name text, company_name text, key_prefix text, key_updated_at timestamptz,
  refused_until timestamptz, waiting integer, failed integer, orders_polled_at timestamptz, orders_error text
)
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT b.id, b.name, COALESCE(c.trade_name, c.legal_name), k.key_prefix, k.created_at,
         CASE WHEN k.refused_until > pg_catalog.now() THEN k.refused_until END,
         (SELECT pg_catalog.count(*)::integer FROM public.sale_delivery d
           WHERE d.branch_id = b.id AND d.status IN ('pending', 'cancel_pending') AND d.deleted_at IS NULL),
         (SELECT pg_catalog.count(*)::integer FROM public.sale_delivery d
           WHERE d.branch_id = b.id AND d.status IN ('failed', 'cancel_failed') AND d.deleted_at IS NULL),
         k.orders_polled_at, k.orders_error
    FROM public.branch b
    JOIN public.company c ON c.id = b.company_id
    LEFT JOIN public.branch_flow_key k ON k.branch_id = b.id AND k.deleted_at IS NULL
   -- A permissão já é só da filial do grupo do usuário.
   WHERE b.deleted_at IS NULL AND app.has_permission('flow.manage', b.id)
   ORDER BY COALESCE(c.trade_name, c.legal_name), b.name, b.id
$$;

-- Pedidos do Flow recusados nos últimos dias, com o motivo, nas filiais que o usuário configura.
CREATE FUNCTION app.flow_order_rejections(p_days integer DEFAULT 7) RETURNS TABLE (
  branch_id uuid, external_id text, error_code text, error_detail text, received_at timestamptz
)
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT r.branch_id, r.external_id, r.error_code, r.error_detail, r.received_at
    FROM public.flow_order_receipt r
   WHERE r.result = 'rejected' AND r.deleted_at IS NULL
     AND r.received_at >= pg_catalog.now() - pg_catalog.make_interval(days => GREATEST(1, LEAST(COALESCE(p_days, 7), 90)))
     AND r.economic_group_id = app.current_user_group()
     AND app.has_permission('flow.manage', r.branch_id)
   ORDER BY r.received_at DESC, r.id DESC
   LIMIT 200
$$;

-- Venda: a entrega mostra a situação contada pelo Flow.
CREATE OR REPLACE FUNCTION app.sale_delivery_detail(p_sale_id uuid) RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT pg_catalog.jsonb_build_object(
    'address', d.address, 'contact_name', d.contact_name, 'phone', d.phone, 'note', d.note, 'status', d.status,
    'external_id', d.external_id, 'attempts', d.attempts, 'last_error', d.last_error, 'sent_at', d.sent_at,
    'created_at', d.created_at, 'flow_status', d.flow_status, 'flow_status_at', d.flow_status_at)
    FROM public.sale_delivery d
    JOIN public.sale s ON s.id = d.sale_id
   WHERE d.sale_id = p_sale_id AND d.deleted_at IS NULL AND s.deleted_at IS NULL
     AND d.economic_group_id = app.current_user_group() AND app.has_permission('sales.view', d.branch_id)
$$;

REVOKE ALL ON FUNCTION app.flow_order_claim(integer), app.flow_order_apply(uuid, jsonb), app.flow_poll_result(uuid, text, text),
  app.flow_webhook_key(uuid), app.flow_order_request(uuid), app.flow_delivery_status(uuid, uuid, text, timestamptz),
  app.branch_flow_keys(), app.flow_order_rejections(integer) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.flow_order_claim(integer), app.flow_order_apply(uuid, jsonb), app.flow_poll_result(uuid, text, text),
  app.flow_webhook_key(uuid), app.flow_order_request(uuid), app.flow_delivery_status(uuid, uuid, text, timestamptz),
  app.branch_flow_keys(), app.flow_order_rejections(integer) TO farmaerp_app;
