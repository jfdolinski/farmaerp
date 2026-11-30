-- Up Migration

-- D3 (controle de entregas): baixa da venda paga na entrega e o troco do entregador.
--   * Troco: ao fechar a venda com "pagar na entrega" e troco para (ex.: R$ 100 para R$ 23 em
--     dinheiro), o caixa entrega a diferença (R$ 77) ao entregador. Ela sai do esperado do turno da
--     venda e volta no turno da baixa, com o que foi recebido.
--   * Baixa: o caixa inicia (prende a entrega ao turno dele; precisa da central) e conclui (pode ser
--     sem internet, pelo item de sincronização 'delivery_settlement'), com o que foi recebido em cada
--     forma (o combinado, ou o que mudou na entrega; a soma é a do combinado). O valor entra no turno
--     que baixou.
--   * Quem baixa: enquanto o turno da venda está aberto, ele (ou quem ele iniciar); com o turno
--     fechado, qualquer caixa da loja; iniciada, só o turno que iniciou.

ALTER TABLE sale_delivery
  ADD COLUMN settle_session_id uuid REFERENCES cash_session (id),
  ADD COLUMN claimed_at timestamptz,
  ADD COLUMN settled_at timestamptz,
  ADD COLUMN settled_by uuid REFERENCES user_account (id),
  ADD CONSTRAINT sale_delivery_settle_check CHECK (
    (settle_session_id IS NULL OR payment_on_delivery)
    AND (settled_at IS NULL OR (settle_session_id IS NOT NULL AND settled_by IS NOT NULL)));
CREATE INDEX sale_delivery_settle_session_idx ON sale_delivery (settle_session_id) WHERE settle_session_id IS NOT NULL;
CREATE INDEX sale_delivery_open_idx ON sale_delivery (branch_id) WHERE payment_on_delivery AND settled_at IS NULL AND deleted_at IS NULL;
CREATE INDEX sale_delivery_settled_by_idx ON sale_delivery (settled_by);
CREATE OR REPLACE VIEW v_sale_delivery WITH (security_invoker = true) AS SELECT * FROM sale_delivery WHERE deleted_at IS NULL;

-- O que o entregador trouxe, por forma, no turno da baixa.
CREATE TABLE delivery_receipt (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  branch_id uuid NOT NULL REFERENCES branch (id),
  sale_delivery_id uuid NOT NULL REFERENCES sale_delivery (id),
  cash_session_id uuid NOT NULL REFERENCES cash_session (id),
  method text NOT NULL CONSTRAINT delivery_receipt_method_check CHECK (method IN ('cash', 'credit_card', 'debit_card', 'pix')),
  amount numeric(12, 2) NOT NULL CONSTRAINT delivery_receipt_amount_check CHECK (amount > 0),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid
);
CREATE INDEX delivery_receipt_delivery_idx ON delivery_receipt (sale_delivery_id);
CREATE INDEX delivery_receipt_session_idx ON delivery_receipt (cash_session_id);
CREATE INDEX delivery_receipt_economic_group_id_idx ON delivery_receipt (economic_group_id);
CREATE INDEX delivery_receipt_branch_idx ON delivery_receipt (branch_id);
CALL app.apply_table_standard('public.delivery_receipt');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON delivery_receipt
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns(
    'economic_group_id', 'branch_id', 'sale_delivery_id', 'cash_session_id', 'method', 'amount');
CREATE POLICY delivery_receipt_select ON delivery_receipt FOR SELECT TO farmaerp_app
  USING (economic_group_id = (SELECT app.current_user_group()) AND app.has_permission('sales.view', branch_id));
CREATE VIEW v_delivery_receipt WITH (security_invoker = true) AS SELECT * FROM delivery_receipt WHERE deleted_at IS NULL;
GRANT SELECT ON delivery_receipt, v_delivery_receipt TO farmaerp_app;

-- Troco que o entregador levou: o troco para menos o dinheiro a receber (nunca negativo).
CREATE FUNCTION app.delivery_change_out(p_delivery_id uuid) RETURNS numeric
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT CASE WHEN d.payment_on_delivery AND d.change_for IS NOT NULL THEN GREATEST(0, d.change_for - COALESCE((
           SELECT pg_catalog.sum(p.amount) FROM public.sale_payment p
            WHERE p.sale_id = d.sale_id AND p.on_delivery AND p.method = 'cash' AND p.deleted_at IS NULL), 0)) ELSE 0 END
    FROM public.sale_delivery d WHERE d.id = p_delivery_id
$$;

-- Valor a receber na entrega (o combinado que o entregador cobra).
CREATE FUNCTION app.delivery_due(p_delivery_id uuid) RETURNS numeric
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT COALESCE(pg_catalog.sum(p.amount), 0) FROM public.sale_delivery d
    JOIN public.sale_payment p ON p.sale_id = d.sale_id AND p.on_delivery AND p.deleted_at IS NULL
   WHERE d.id = p_delivery_id
$$;

-- ===== Lista do caixa =====

-- Entregas da loja do terminal: as que esperam a baixa e as do dia. Os pedidos do Flow vendidos no
-- caixa aparecem também (o Flow cuida da entrega; mostra se foi pago no Flow).
CREATE FUNCTION app.pdv_deliveries() RETURNS jsonb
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

-- ===== Iniciar a baixa (com a central) =====

-- Prende a entrega ao turno aberto deste terminal. Pode: o turno da venda (aberto) ou, com ele
-- fechado, qualquer turno da loja; já presa ao mesmo turno, nada muda; presa a outro turno, FA685.
CREATE FUNCTION app.pdv_delivery_claim(p_delivery_id uuid, p_session_id uuid) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  terminal_row public.terminal := app.require_active_terminal();
  d public.sale_delivery;
  sale_session public.cash_session;
  claimer public.cash_session;
BEGIN
  SELECT cs.* INTO claimer FROM public.cash_session cs
   WHERE cs.id = p_session_id AND cs.terminal_id = terminal_row.id AND cs.status = 'open' AND cs.deleted_at IS NULL;
  IF claimer.id IS NULL THEN
    RAISE EXCEPTION 'Abra o caixa antes de baixar a entrega.' USING ERRCODE = 'FA686', DETAIL = 'Turno da baixa não está aberto neste terminal.';
  END IF;
  SELECT x.* INTO d FROM public.sale_delivery x
   WHERE x.id = p_delivery_id AND x.branch_id = terminal_row.branch_id AND x.deleted_at IS NULL
   FOR UPDATE;
  IF d.id IS NULL OR NOT d.payment_on_delivery THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.' USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('sale_delivery %s.', p_delivery_id);
  END IF;
  IF d.settled_at IS NOT NULL THEN
    RAISE EXCEPTION 'Esta entrega já foi baixada.' USING ERRCODE = 'FA687', DETAIL = pg_catalog.format('sale_delivery %s.', d.id);
  END IF;
  IF d.settle_session_id IS DISTINCT FROM claimer.id THEN
    SELECT cs.* INTO sale_session FROM public.cash_session cs JOIN public.sale s ON s.cash_session_id = cs.id WHERE s.id = d.sale_id;
    IF d.settle_session_id IS NOT NULL
       OR (sale_session.status = 'open' AND sale_session.id <> claimer.id) THEN
      RAISE EXCEPTION 'Esta entrega está com outro caixa.' USING ERRCODE = 'FA685', DETAIL = pg_catalog.format('sale_delivery %s.', d.id);
    END IF;
    UPDATE public.sale_delivery x SET settle_session_id = claimer.id, claimed_at = pg_catalog.now() WHERE x.id = d.id;
  END IF;
  RETURN pg_catalog.jsonb_build_object('id', d.id, 'settle_session_id', claimer.id, 'due', app.delivery_due(d.id),
                                       'change_out', app.delivery_change_out(d.id));
END;
$$;

-- ===== Concluir a baixa (pelo item de sincronização) =====

-- O turno da baixa precisa ser o que iniciou; sem ter iniciado, só o turno da própria venda. O
-- recebido soma o combinado. Mandado de novo (o mesmo turno), não repete.
CREATE FUNCTION app.sync_apply_delivery_settlement(p_terminal public.terminal, p_group_id uuid, p_payload jsonb)
RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  uuid_any constant text := '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$';
  d public.sale_delivery;
  session_row public.cash_session;
  sale_row public.sale;
  receipt jsonb;
  received numeric := 0;
BEGIN
  IF pg_catalog.jsonb_typeof(p_payload) IS DISTINCT FROM 'object'
     OR (p_payload ->> 'sale_delivery_id') !~ uuid_any OR (p_payload ->> 'cash_session_id') !~ uuid_any
     OR (p_payload ->> 'operator_id') !~ uuid_any
     OR (p_payload ->> 'settled_at') !~ '^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(\.\d+)?Z$'
     OR pg_catalog.jsonb_typeof(p_payload -> 'receipts') IS DISTINCT FROM 'array'
     OR pg_catalog.jsonb_array_length(p_payload -> 'receipts') NOT BETWEEN 1 AND 4 THEN
    RAISE EXCEPTION 'A baixa da entrega está inconsistente.' USING ERRCODE = 'FA688', DETAIL = 'Baixa fora do formato.';
  END IF;
  FOR receipt IN SELECT value FROM pg_catalog.jsonb_array_elements(p_payload -> 'receipts') LOOP
    IF (receipt ->> 'method') IS NULL OR (receipt ->> 'method') NOT IN ('cash', 'credit_card', 'debit_card', 'pix')
       OR (receipt ->> 'amount') !~ '^\d{1,8}(\.\d{1,2})?$' OR (receipt ->> 'amount')::numeric <= 0 THEN
      RAISE EXCEPTION 'A baixa da entrega está inconsistente.' USING ERRCODE = 'FA688', DETAIL = 'Recebido fora do formato.';
    END IF;
    received := received + (receipt ->> 'amount')::numeric;
  END LOOP;
  SELECT x.* INTO d FROM public.sale_delivery x
   WHERE x.id = (p_payload ->> 'sale_delivery_id')::uuid AND x.branch_id = p_terminal.branch_id AND x.deleted_at IS NULL
   FOR UPDATE;
  SELECT cs.* INTO session_row FROM public.cash_session cs
   WHERE cs.id = (p_payload ->> 'cash_session_id')::uuid AND cs.terminal_id = p_terminal.id AND cs.deleted_at IS NULL;
  IF d.id IS NULL OR NOT d.payment_on_delivery OR session_row.id IS NULL THEN
    RAISE EXCEPTION 'A baixa da entrega está inconsistente.' USING ERRCODE = 'FA688', DETAIL = 'Entrega ou turno não encontrado.';
  END IF;
  -- Já baixada por este turno (mandada de novo): nada muda.
  IF d.settled_at IS NOT NULL AND d.settle_session_id = session_row.id THEN
    RETURN;
  END IF;
  IF d.settled_at IS NOT NULL THEN
    RAISE EXCEPTION 'Esta entrega já foi baixada.' USING ERRCODE = 'FA687', DETAIL = pg_catalog.format('sale_delivery %s.', d.id);
  END IF;
  SELECT s.* INTO sale_row FROM public.sale s WHERE s.id = d.sale_id;
  -- (Sem ter iniciado, a comparação com nulo não pode deixar passar: IS NOT DISTINCT FROM.)
  IF NOT (d.settle_session_id IS NOT DISTINCT FROM session_row.id
          OR (d.settle_session_id IS NULL AND sale_row.cash_session_id IS NOT DISTINCT FROM session_row.id)) THEN
    RAISE EXCEPTION 'Esta entrega está com outro caixa.' USING ERRCODE = 'FA685', DETAIL = pg_catalog.format('sale_delivery %s.', d.id);
  END IF;
  IF received <> app.delivery_due(d.id) THEN
    RAISE EXCEPTION 'O recebido não fecha com o valor a receber da entrega.' USING ERRCODE = 'FA689',
      DETAIL = pg_catalog.format('Recebido %s, a receber %s.', received, app.delivery_due(d.id));
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM public.user_account u WHERE u.id = (p_payload ->> 'operator_id')::uuid AND u.economic_group_id = p_group_id
  ) THEN
    RAISE EXCEPTION 'A baixa da entrega está inconsistente.' USING ERRCODE = 'FA688', DETAIL = 'Operador de outro grupo.';
  END IF;
  INSERT INTO public.delivery_receipt (economic_group_id, branch_id, sale_delivery_id, cash_session_id, method, amount)
  SELECT p_group_id, d.branch_id, d.id, session_row.id, r.value ->> 'method', (r.value ->> 'amount')::numeric
    FROM pg_catalog.jsonb_array_elements(p_payload -> 'receipts') r;
  UPDATE public.sale_delivery x
     SET settle_session_id = session_row.id, claimed_at = COALESCE(x.claimed_at, (p_payload ->> 'settled_at')::timestamptz),
         settled_at = (p_payload ->> 'settled_at')::timestamptz, settled_by = (p_payload ->> 'operator_id')::uuid
   WHERE x.id = d.id;
END;
$$;

CREATE OR REPLACE FUNCTION app.cash_expected(p_session_id uuid)
RETURNS TABLE (method text, expected numeric)
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT m.method,
         CASE WHEN m.method = 'cash' THEN
           cs.opening_float
           + COALESCE((SELECT pg_catalog.sum(p.amount - p.change_amount) FROM public.sale_payment p
                         JOIN public.sale s ON s.id = p.sale_id
                        WHERE s.cash_session_id = cs.id AND s.deleted_at IS NULL AND p.deleted_at IS NULL AND p.method = 'cash' AND NOT p.on_delivery), 0)
           + COALESCE((SELECT pg_catalog.sum(mv.amount) FROM public.cash_movement mv
                        WHERE mv.cash_session_id = cs.id AND mv.deleted_at IS NULL AND mv.kind = 'supply'), 0)
           + COALESCE((SELECT pg_catalog.sum(cp.amount) FROM public.credit_payment cp
                        WHERE cp.cash_session_id = cs.id AND cp.deleted_at IS NULL AND cp.method = 'cash'), 0)
           - COALESCE((SELECT pg_catalog.sum(mv.amount) FROM public.cash_movement mv
                        WHERE mv.cash_session_id = cs.id AND mv.deleted_at IS NULL AND mv.kind = 'withdrawal'), 0)
           - COALESCE((SELECT pg_catalog.sum(app.delivery_change_out(d.id)) FROM public.sale_delivery d
                         JOIN public.sale s ON s.id = d.sale_id
                        WHERE s.cash_session_id = cs.id AND d.payment_on_delivery AND d.deleted_at IS NULL), 0)
           + COALESCE((SELECT pg_catalog.sum(app.delivery_change_out(d.id)) FROM public.sale_delivery d
                        WHERE d.settle_session_id = cs.id AND d.settled_at IS NOT NULL AND d.deleted_at IS NULL), 0)
           + COALESCE((SELECT pg_catalog.sum(r.amount) FROM public.delivery_receipt r
                        WHERE r.cash_session_id = cs.id AND r.deleted_at IS NULL AND r.method = 'cash'), 0)
         ELSE
           COALESCE((SELECT pg_catalog.sum(p.amount) FROM public.sale_payment p
                       JOIN public.sale s ON s.id = p.sale_id
                      WHERE s.cash_session_id = cs.id AND s.deleted_at IS NULL AND p.deleted_at IS NULL AND p.method = m.method AND NOT p.on_delivery), 0)
           + COALESCE((SELECT pg_catalog.sum(cp.amount) FROM public.credit_payment cp
                        WHERE cp.cash_session_id = cs.id AND cp.deleted_at IS NULL AND cp.method = m.method), 0)
           + COALESCE((SELECT pg_catalog.sum(r.amount) FROM public.delivery_receipt r
                        WHERE r.cash_session_id = cs.id AND r.deleted_at IS NULL AND r.method = m.method), 0)
         END
    FROM public.cash_session cs
   CROSS JOIN (VALUES ('cash', 1), ('credit_card', 2), ('debit_card', 3), ('pix', 4)) AS m (method, position)
   WHERE cs.id = p_session_id
   ORDER BY m.position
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
    ELSE
      RAISE EXCEPTION 'O terminal enviou um tipo de registro desconhecido.'
        USING ERRCODE = 'FA959', DETAIL = pg_catalog.format('Tipo %s.', p_kind);
  END CASE;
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
    'receipts', COALESCE((SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('method', r.method, 'amount', r.amount) ORDER BY r.method)
                            FROM public.delivery_receipt r WHERE r.sale_delivery_id = d.id AND r.deleted_at IS NULL), '[]'::jsonb))
    FROM public.sale_delivery d
    JOIN public.sale s ON s.id = d.sale_id
   WHERE d.sale_id = p_sale_id AND d.deleted_at IS NULL AND s.deleted_at IS NULL
     AND d.economic_group_id = app.current_user_group() AND app.has_permission('sales.view', d.branch_id)
$$;


REVOKE ALL ON FUNCTION app.delivery_change_out(uuid), app.delivery_due(uuid),
  app.sync_apply_delivery_settlement(public.terminal, uuid, jsonb) FROM PUBLIC;
REVOKE ALL ON FUNCTION app.pdv_deliveries(), app.pdv_delivery_claim(uuid, uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.pdv_deliveries(), app.pdv_delivery_claim(uuid, uuid) TO farmaerp_app;
