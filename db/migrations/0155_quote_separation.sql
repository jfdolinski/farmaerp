-- Up Migration

-- Separação dos pedidos de canais (Flow agora; iFood e Farmácias App depois, pelo mesmo caminho).
--
-- O pedido (orçamento de origem de canal) continua como chegou: quote e quote_item guardam o que o
-- cliente pediu e não mudam. A separação guarda à parte:
--   * quem pegou o pedido (um por vez, com devolução e tomada pela outra pessoa);
--   * cada proposta concluída: itens conferidos na loja, com preço e desconto;
--   * o histórico (registro que não muda), incluindo o que o caixa da separação conferiu.
--
-- Andamento: a separar (sem linha ou pending) -> em separação -> pronto, ou aguardando o cliente
-- quando mudou produto ou quantidade -> pronto (aceitou) ou recusado (volta para a separação).
-- Vendido, cancelado e vencido vêm do próprio orçamento.
--
-- Pedido já pago no app: a separação só diminui quantidade ou tira item.
-- O que a plataforma precisa saber (em separação, pronto, alteração para o cliente, cancelado) entra
-- numa fila; o envio é do contrato v3 (P3).
-- A trava do caixa ("só pedido pronto vai para a venda") é por filial e começa desligada.

INSERT INTO permission (code, module, name) VALUES ('pdv.separation', 'Vendas', 'Separar pedidos de canais no PDV');

-- Trava do caixa por filial: ligada, só o pedido de canal pronto chega ao caixa, já com os itens separados.
ALTER TABLE branch ADD COLUMN channel_separation boolean NOT NULL DEFAULT false;
CREATE OR REPLACE VIEW v_branch WITH (security_invoker = true) AS
  SELECT * FROM branch WHERE deleted_at IS NULL;

CREATE FUNCTION app.set_channel_separation(p_branch_id uuid, p_enabled boolean) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  PERFORM app.require_branch_permission('flow.manage', p_branch_id);
  UPDATE public.branch SET channel_separation = COALESCE(p_enabled, false) WHERE id = p_branch_id;
END;
$$;

CREATE TABLE quote_separation (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  branch_id uuid NOT NULL REFERENCES branch (id),
  quote_id uuid NOT NULL REFERENCES quote (id),
  status text NOT NULL CONSTRAINT quote_separation_status_check
    CHECK (status IN ('pending', 'separating', 'awaiting_customer', 'ready', 'rejected')),
  -- Quem está separando (só em separação).
  holder_id uuid REFERENCES user_account (id),
  holder_terminal_id uuid REFERENCES terminal (id),
  claimed_at timestamptz,
  -- Proposta em vigor (aguardando o cliente ou pronta).
  proposal_id uuid,
  concluded_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid,
  CONSTRAINT quote_separation_holder_check CHECK (
    (status = 'separating') = (holder_id IS NOT NULL) AND (holder_id IS NULL) = (holder_terminal_id IS NULL)
    AND (holder_id IS NULL) = (claimed_at IS NULL)
  ),
  CONSTRAINT quote_separation_proposal_check CHECK (
    (status IN ('awaiting_customer', 'ready')) = (proposal_id IS NOT NULL) AND (proposal_id IS NULL) = (concluded_at IS NULL)
  )
);
CREATE UNIQUE INDEX quote_separation_quote_key ON quote_separation (quote_id) WHERE deleted_at IS NULL;
CREATE INDEX quote_separation_branch_idx ON quote_separation (branch_id, status);
CREATE INDEX quote_separation_economic_group_id_idx ON quote_separation (economic_group_id);
CREATE INDEX quote_separation_holder_idx ON quote_separation (holder_id);
CREATE INDEX quote_separation_holder_terminal_idx ON quote_separation (holder_terminal_id);
CALL app.apply_table_standard('public.quote_separation');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON quote_separation
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns('economic_group_id', 'branch_id', 'quote_id');
CREATE POLICY quote_separation_select ON quote_separation FOR SELECT TO farmaerp_app
  USING (economic_group_id = (SELECT app.current_user_group()) AND app.has_permission('sales.view', branch_id));
CREATE VIEW v_quote_separation WITH (security_invoker = true) AS SELECT * FROM quote_separation WHERE deleted_at IS NULL;
GRANT SELECT ON quote_separation, v_quote_separation TO farmaerp_app;

-- Itens de cada proposta concluída (não mudam): o caixa leva os da proposta pronta.
CREATE TABLE quote_separation_item (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  separation_id uuid NOT NULL REFERENCES quote_separation (id),
  proposal_id uuid NOT NULL,
  line smallint NOT NULL CONSTRAINT quote_separation_item_line_check CHECK (line BETWEEN 1 AND 999),
  product_id uuid NOT NULL REFERENCES product (id),
  quantity numeric(12, 3) NOT NULL CONSTRAINT quote_separation_item_quantity_check CHECK (quantity > 0 AND quantity <= 100000),
  unit_price numeric(12, 2) NOT NULL CONSTRAINT quote_separation_item_unit_price_check CHECK (unit_price >= 0),
  discount numeric(12, 2) NOT NULL CONSTRAINT quote_separation_item_discount_check CHECK (discount >= 0),
  total numeric(12, 2) NOT NULL CONSTRAINT quote_separation_item_total_check CHECK (total >= 0),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid
);
CREATE UNIQUE INDEX quote_separation_item_line_key ON quote_separation_item (proposal_id, line) WHERE deleted_at IS NULL;
CREATE INDEX quote_separation_item_separation_idx ON quote_separation_item (separation_id);
CREATE INDEX quote_separation_item_economic_group_id_idx ON quote_separation_item (economic_group_id);
CREATE INDEX quote_separation_item_product_idx ON quote_separation_item (product_id);
CALL app.apply_table_standard('public.quote_separation_item');
CREATE TRIGGER block_history_update BEFORE UPDATE ON quote_separation_item
  FOR EACH ROW EXECUTE FUNCTION app.block_history_update();
CREATE POLICY quote_separation_item_select ON quote_separation_item FOR SELECT TO farmaerp_app
  USING (economic_group_id = (SELECT app.current_user_group()));
CREATE VIEW v_quote_separation_item WITH (security_invoker = true) AS SELECT * FROM quote_separation_item WHERE deleted_at IS NULL;
GRANT SELECT ON quote_separation_item, v_quote_separation_item TO farmaerp_app;

-- Histórico da separação (não muda).
CREATE TABLE quote_separation_event (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  separation_id uuid NOT NULL REFERENCES quote_separation (id),
  -- claimed / unclaimed / taken_over: pegou, devolveu, tomou de outra pessoa;
  -- quantity / reset / added: o que o PDV conferiu (como no caixa); release: liberou sem conferir;
  -- ready / sent_to_customer: concluiu sem mudança / com mudança; accepted / rejected: resposta do
  -- cliente; cancelled: pedido cancelado na separação.
  kind text NOT NULL CONSTRAINT quote_separation_event_kind_check CHECK (kind IN (
    'claimed', 'unclaimed', 'taken_over', 'quantity', 'reset', 'added', 'release', 'ready', 'sent_to_customer',
    'accepted', 'rejected', 'cancelled'
  )),
  product_id uuid REFERENCES product (id),
  quantity numeric(12, 3) CONSTRAINT quote_separation_event_quantity_check CHECK (quantity > 0 AND quantity <= 100000),
  -- Quem fez (na resposta do cliente, vazio).
  user_id uuid REFERENCES user_account (id),
  terminal_id uuid REFERENCES terminal (id),
  proposal_id uuid,
  note text CONSTRAINT quote_separation_event_note_check CHECK (pg_catalog.length(pg_catalog.btrim(note)) BETWEEN 1 AND 500),
  occurred_at timestamptz NOT NULL DEFAULT now(),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid,
  CONSTRAINT quote_separation_event_shape_check CHECK (
    CASE WHEN kind IN ('quantity', 'added') THEN product_id IS NOT NULL AND quantity IS NOT NULL
         ELSE product_id IS NULL AND quantity IS NULL END
    AND (kind IN ('accepted', 'rejected')) = (user_id IS NULL)
  )
);
CREATE INDEX quote_separation_event_separation_idx ON quote_separation_event (separation_id, occurred_at);
CREATE INDEX quote_separation_event_economic_group_id_idx ON quote_separation_event (economic_group_id);
CREATE INDEX quote_separation_event_product_idx ON quote_separation_event (product_id);
CREATE INDEX quote_separation_event_user_idx ON quote_separation_event (user_id);
CREATE INDEX quote_separation_event_terminal_idx ON quote_separation_event (terminal_id);
CALL app.apply_table_standard('public.quote_separation_event');
CREATE TRIGGER block_history_update BEFORE UPDATE ON quote_separation_event
  FOR EACH ROW EXECUTE FUNCTION app.block_history_update();
CREATE POLICY quote_separation_event_select ON quote_separation_event FOR SELECT TO farmaerp_app
  USING (economic_group_id = (SELECT app.current_user_group()));
CREATE VIEW v_quote_separation_event WITH (security_invoker = true) AS SELECT * FROM quote_separation_event WHERE deleted_at IS NULL;
GRANT SELECT ON quote_separation_event, v_quote_separation_event TO farmaerp_app;

-- Fila de avisos à plataforma do pedido (o envio é do contrato v3).
CREATE TABLE channel_order_notice (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  branch_id uuid NOT NULL REFERENCES branch (id),
  quote_id uuid NOT NULL REFERENCES quote (id),
  -- separating: começou a separar; change: alteração para o cliente aceitar; ready: pronto;
  -- cancelled: a loja cancelou o pedido.
  kind text NOT NULL CONSTRAINT channel_order_notice_kind_check CHECK (kind IN ('separating', 'change', 'ready', 'cancelled')),
  payload jsonb NOT NULL CONSTRAINT channel_order_notice_payload_check CHECK (pg_catalog.jsonb_typeof(payload) = 'object'),
  status text NOT NULL DEFAULT 'pending' CONSTRAINT channel_order_notice_status_check CHECK (status IN ('pending', 'sent', 'failed')),
  attempts integer NOT NULL DEFAULT 0 CONSTRAINT channel_order_notice_attempts_check CHECK (attempts BETWEEN 0 AND 100),
  next_attempt_at timestamptz NOT NULL DEFAULT now(),
  last_error text CONSTRAINT channel_order_notice_error_check CHECK (pg_catalog.length(last_error) <= 300),
  sent_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid,
  CONSTRAINT channel_order_notice_sent_check CHECK ((status = 'sent') = (sent_at IS NOT NULL))
);
CREATE INDEX channel_order_notice_pending_idx ON channel_order_notice (next_attempt_at) WHERE status = 'pending' AND deleted_at IS NULL;
CREATE INDEX channel_order_notice_quote_idx ON channel_order_notice (quote_id, created_at);
CREATE INDEX channel_order_notice_economic_group_id_idx ON channel_order_notice (economic_group_id);
CREATE INDEX channel_order_notice_branch_idx ON channel_order_notice (branch_id);
CALL app.apply_table_standard('public.channel_order_notice');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON channel_order_notice
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns('economic_group_id', 'branch_id', 'quote_id', 'kind', 'payload');
CREATE POLICY channel_order_notice_select ON channel_order_notice FOR SELECT TO farmaerp_app
  USING (economic_group_id = (SELECT app.current_user_group()) AND app.has_permission('sales.view', branch_id));
CREATE VIEW v_channel_order_notice WITH (security_invoker = true) AS SELECT * FROM channel_order_notice WHERE deleted_at IS NULL;
GRANT SELECT ON channel_order_notice, v_channel_order_notice TO farmaerp_app;

-- Quem está no terminal separa na filial dele.
CREATE FUNCTION app.require_separation_user(p_terminal public.terminal, p_user_id uuid) RETURNS void
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF NOT app.user_has_permission(p_user_id, 'pdv.separation', p_terminal.branch_id) THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.'
      USING ERRCODE = 'FA002', DETAIL = 'Separação no PDV sem pdv.separation.';
  END IF;
END;
$$;

-- Itens que valem para o caixa: os da proposta pronta, ou os do pedido como chegou.
CREATE FUNCTION app.quote_effective_items(p_quote_id uuid) RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT CASE WHEN s.id IS NOT NULL THEN (
    SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
      'line', i.line, 'product_id', i.product_id, 'quantity', i.quantity, 'unit_price', i.unit_price,
      'discount', i.discount, 'total', i.total, 'release', NULL, 'zero_stock_release', NULL
    ) ORDER BY i.line)
      FROM public.quote_separation_item i WHERE i.proposal_id = s.proposal_id AND i.deleted_at IS NULL
  ) ELSE (
    SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
      'line', i.line, 'product_id', i.product_id, 'quantity', i.quantity, 'unit_price', i.unit_price,
      'discount', i.discount, 'total', i.total,
      'release', CASE WHEN i.released_by IS NULL THEN NULL
                      ELSE pg_catalog.jsonb_build_object('supervisor_id', i.released_by, 'reason', i.release_reason) END,
      'zero_stock_release', CASE WHEN i.stock_released_by IS NULL THEN NULL
                                 ELSE pg_catalog.jsonb_build_object('supervisor_id', i.stock_released_by, 'stock', i.stock_release_balance) END
    ) ORDER BY i.line)
      FROM public.quote_item i WHERE i.quote_id = p_quote_id AND i.deleted_at IS NULL
  ) END
    FROM (SELECT 1) one
    LEFT JOIN public.quote_separation s ON s.quote_id = p_quote_id AND s.status = 'ready' AND s.deleted_at IS NULL
$$;

-- Pedido de canal da filial do terminal, aberto, travado para a mudança.
CREATE FUNCTION app.separation_quote(p_terminal public.terminal, p_quote_id uuid) RETURNS public.quote
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  found_quote public.quote;
BEGIN
  SELECT q.* INTO found_quote FROM public.quote q
   WHERE q.id = p_quote_id AND q.branch_id = p_terminal.branch_id AND q.source <> 'pdv' AND q.deleted_at IS NULL
   FOR UPDATE;
  IF found_quote.id IS NULL THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.' USING ERRCODE = 'FA006', DETAIL = 'Pedido da separação.';
  END IF;
  IF app.quote_status_now(found_quote.status, found_quote.expires_at) <> 'open' THEN
    RAISE EXCEPTION 'Este pedido não está nesta etapa da separação.'
      USING ERRCODE = 'FA715', DETAIL = pg_catalog.format('Pedido %s %s.', found_quote.code,
        app.quote_status_now(found_quote.status, found_quote.expires_at));
  END IF;
  RETURN found_quote;
END;
$$;

-- Aviso para a plataforma, com o número do pedido nela.
CREATE FUNCTION app.queue_channel_notice(p_quote public.quote, p_kind text, p_payload jsonb) RETURNS void
LANGUAGE sql SECURITY DEFINER
SET search_path = ''
AS $$
  INSERT INTO public.channel_order_notice (economic_group_id, branch_id, quote_id, kind, payload)
  VALUES (p_quote.economic_group_id, p_quote.branch_id, p_quote.id, p_kind,
          pg_catalog.jsonb_build_object('source', p_quote.source, 'order_id', p_quote.external_id, 'quote_code', p_quote.code) || p_payload)
$$;

-- Lista da separação: os pedidos de canal abertos da filial, com o andamento.
CREATE FUNCTION app.pdv_separation_list(p_user_id uuid, p_statuses text[]) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_terminal public.terminal := app.require_active_terminal();
BEGIN
  PERFORM app.require_separation_user(v_terminal, p_user_id);
  IF p_statuses IS NOT NULL AND NOT p_statuses <@ ARRAY['pending', 'separating', 'awaiting_customer', 'ready', 'rejected'] THEN
    RAISE EXCEPTION 'O pedido da separação está inconsistente.'
      USING ERRCODE = 'FA699', DETAIL = 'Filtro de andamento.';
  END IF;
  RETURN COALESCE((
    SELECT pg_catalog.jsonb_agg(row ORDER BY (row ->> 'quoted_at'), (row ->> 'id'))
      FROM (
        SELECT pg_catalog.jsonb_build_object(
                 'id', q.id, 'code', q.code, 'source', q.source, 'external_id', q.external_id,
                 'fulfillment', q.fulfillment, 'prepaid', q.prepaid, 'quoted_at', q.quoted_at, 'expires_at', q.expires_at,
                 'customer_name', COALESCE(c.name, q.contact_name), 'total', q.total,
                 'item_count', (SELECT pg_catalog.count(*) FROM public.quote_item i WHERE i.quote_id = q.id AND i.deleted_at IS NULL),
                 'status', COALESCE(s.status, 'pending'), 'holder_name', u.name, 'claimed_at', s.claimed_at
               ) AS row
          FROM public.quote q
          LEFT JOIN public.quote_separation s ON s.quote_id = q.id AND s.deleted_at IS NULL
          LEFT JOIN public.user_account u ON u.id = s.holder_id
          LEFT JOIN public.customer c ON c.id = q.customer_id
         WHERE q.branch_id = v_terminal.branch_id AND q.source <> 'pdv' AND q.status = 'open'
           AND q.expires_at > pg_catalog.now() AND q.deleted_at IS NULL
           AND (p_statuses IS NULL OR COALESCE(s.status, 'pending') = ANY (p_statuses))
         LIMIT 300
      ) rows
  ), '[]'::jsonb);
END;
$$;

-- Detalhe: o pedido como chegou, a proposta em vigor e o histórico.
CREATE FUNCTION app.pdv_separation_detail(p_user_id uuid, p_quote_id uuid) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_terminal public.terminal := app.require_active_terminal();
  found_quote public.quote;
  separation public.quote_separation;
BEGIN
  PERFORM app.require_separation_user(v_terminal, p_user_id);
  SELECT q.* INTO found_quote FROM public.quote q
   WHERE q.id = p_quote_id AND q.branch_id = v_terminal.branch_id AND q.source <> 'pdv' AND q.deleted_at IS NULL;
  IF found_quote.id IS NULL THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.' USING ERRCODE = 'FA006', DETAIL = 'Pedido da separação.';
  END IF;
  SELECT s.* INTO separation FROM public.quote_separation s WHERE s.quote_id = found_quote.id AND s.deleted_at IS NULL;
  RETURN pg_catalog.jsonb_build_object(
    'id', found_quote.id, 'code', found_quote.code, 'source', found_quote.source, 'external_id', found_quote.external_id,
    'fulfillment', found_quote.fulfillment, 'delivery_address', found_quote.delivery_address, 'prepaid', found_quote.prepaid,
    'customer_note', found_quote.customer_note, 'contact_name', found_quote.contact_name,
    'contact_phone', found_quote.contact_phone, 'quoted_at', found_quote.quoted_at, 'total', found_quote.total,
    'quote_status', app.quote_status_now(found_quote.status, found_quote.expires_at),
    'status', COALESCE(separation.status, 'pending'),
    'holder_id', separation.holder_id,
    'holder_name', (SELECT u.name FROM public.user_account u WHERE u.id = separation.holder_id),
    'claimed_at', separation.claimed_at, 'proposal_id', separation.proposal_id, 'concluded_at', separation.concluded_at,
    'items', (
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
        'line', i.line, 'product_id', i.product_id, 'product_code', p.code, 'name', p.display_name,
        'quantity', i.quantity, 'unit_price', i.unit_price, 'discount', i.discount, 'total', i.total
      ) ORDER BY i.line)
        FROM public.quote_item i JOIN public.product p ON p.id = i.product_id
       WHERE i.quote_id = found_quote.id AND i.deleted_at IS NULL
    ),
    'proposal', (
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
        'line', i.line, 'product_id', i.product_id, 'product_code', p.code, 'name', p.display_name,
        'quantity', i.quantity, 'unit_price', i.unit_price, 'discount', i.discount, 'total', i.total
      ) ORDER BY i.line)
        FROM public.quote_separation_item i JOIN public.product p ON p.id = i.product_id
       WHERE i.proposal_id = separation.proposal_id AND i.deleted_at IS NULL
    ),
    'events', COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
        'kind', e.kind, 'at', e.occurred_at, 'by', u.name, 'product', p.display_name, 'quantity', e.quantity, 'note', e.note
      ) ORDER BY e.occurred_at, e.id)
        FROM public.quote_separation_event e
        LEFT JOIN public.user_account u ON u.id = e.user_id
        LEFT JOIN public.product p ON p.id = e.product_id
       WHERE e.separation_id = separation.id AND e.deleted_at IS NULL
    ), '[]'::jsonb)
  );
END;
$$;

-- Pega o pedido para separar: a separar ou recusado pelo cliente. Em separação por outra pessoa,
-- só tomando ([p_take_over]); pela mesma pessoa, segue com ela.
CREATE FUNCTION app.pdv_separation_claim(p_user_id uuid, p_quote_id uuid, p_take_over boolean) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_terminal public.terminal := app.require_active_terminal();
  found_quote public.quote;
  separation public.quote_separation;
  first_time boolean;
BEGIN
  PERFORM app.require_separation_user(v_terminal, p_user_id);
  found_quote := app.separation_quote(v_terminal, p_quote_id);
  SELECT s.* INTO separation FROM public.quote_separation s WHERE s.quote_id = found_quote.id AND s.deleted_at IS NULL;
  first_time := separation.id IS NULL;
  IF separation.status = 'separating' AND separation.holder_id = p_user_id AND separation.holder_terminal_id = v_terminal.id THEN
    RETURN pg_catalog.jsonb_build_object('status', 'separating', 'taken_over', false);
  END IF;
  IF separation.status IN ('awaiting_customer', 'ready') THEN
    RAISE EXCEPTION 'Este pedido não está nesta etapa da separação.'
      USING ERRCODE = 'FA715', DETAIL = pg_catalog.format('Pegar pedido %s.', separation.status);
  END IF;
  IF separation.status = 'separating' AND NOT COALESCE(p_take_over, false) THEN
    RAISE EXCEPTION 'Este pedido já está sendo separado por outra pessoa.'
      USING ERRCODE = 'FA716', DETAIL = found_quote.code;
  END IF;
  IF first_time THEN
    INSERT INTO public.quote_separation (economic_group_id, branch_id, quote_id, status, holder_id, holder_terminal_id, claimed_at)
    VALUES (found_quote.economic_group_id, found_quote.branch_id, found_quote.id, 'separating', p_user_id, v_terminal.id, pg_catalog.now())
    RETURNING * INTO separation;
    PERFORM app.queue_channel_notice(found_quote, 'separating', '{}'::jsonb);
  ELSE
    INSERT INTO public.quote_separation_event (economic_group_id, separation_id, kind, user_id, terminal_id)
    VALUES (found_quote.economic_group_id, separation.id, CASE WHEN separation.status = 'separating' THEN 'taken_over' ELSE 'claimed' END,
            p_user_id, v_terminal.id);
    UPDATE public.quote_separation
       SET status = 'separating', holder_id = p_user_id, holder_terminal_id = v_terminal.id, claimed_at = pg_catalog.now()
     WHERE id = separation.id;
  END IF;
  IF first_time THEN
    INSERT INTO public.quote_separation_event (economic_group_id, separation_id, kind, user_id, terminal_id)
    VALUES (found_quote.economic_group_id, separation.id, 'claimed', p_user_id, v_terminal.id);
  END IF;
  RETURN pg_catalog.jsonb_build_object('status', 'separating', 'taken_over', separation.status = 'separating' AND NOT first_time);
END;
$$;

-- Devolve o pedido para a lista (a separar), sem concluir.
CREATE FUNCTION app.pdv_separation_unclaim(p_user_id uuid, p_quote_id uuid) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_terminal public.terminal := app.require_active_terminal();
  found_quote public.quote;
  separation public.quote_separation;
BEGIN
  PERFORM app.require_separation_user(v_terminal, p_user_id);
  found_quote := app.separation_quote(v_terminal, p_quote_id);
  SELECT s.* INTO separation FROM public.quote_separation s WHERE s.quote_id = found_quote.id AND s.deleted_at IS NULL;
  IF separation.status IS DISTINCT FROM 'separating' OR separation.holder_id <> p_user_id THEN
    RAISE EXCEPTION 'Este pedido não está nesta etapa da separação.'
      USING ERRCODE = 'FA715', DETAIL = 'Devolver pedido que não está com quem pediu.';
  END IF;
  UPDATE public.quote_separation SET status = 'pending', holder_id = NULL, holder_terminal_id = NULL, claimed_at = NULL
   WHERE id = separation.id;
  INSERT INTO public.quote_separation_event (economic_group_id, separation_id, kind, user_id, terminal_id)
  VALUES (found_quote.economic_group_id, separation.id, 'unclaimed', p_user_id, v_terminal.id);
END;
$$;

-- Conclui a separação: os itens separados, o que foi conferido e, sem conferir tudo, quem liberou.
--   p_payload = { items: [{product_id, quantity}], complete: bool, release_user_id, events: [{kind, product_id, quantity, at}] }
-- Sem mudança de produto ou quantidade: pronto. Com mudança: vai ao cliente (aguardando o cliente).
-- Pedido já pago no app: só diminuir ou tirar item. Os itens que já estavam no pedido ficam com o
-- preço e o desconto (por unidade) dele; os novos, com o preço da loja e sem desconto.
CREATE FUNCTION app.pdv_separation_conclude(p_user_id uuid, p_quote_id uuid, p_payload jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  uuid_any constant text := '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$';
  quantity_format constant text := '^[0-9]{1,6}(\.[0-9]{1,3})?$';
  v_terminal public.terminal := app.require_active_terminal();
  found_quote public.quote;
  separation public.quote_separation;
  new_proposal uuid := pg_catalog.uuidv7();
  item jsonb;
  event jsonb;
  product uuid;
  amount numeric;
  original record;
  price numeric;
  line_gross numeric;
  line_discount numeric;
  line_number integer := 0;
  release_user uuid;
  changed boolean;
  original_items jsonb;
  proposed_items jsonb;
  lines jsonb := '[]'::jsonb;
BEGIN
  PERFORM app.require_separation_user(v_terminal, p_user_id);
  found_quote := app.separation_quote(v_terminal, p_quote_id);
  SELECT s.* INTO separation FROM public.quote_separation s WHERE s.quote_id = found_quote.id AND s.deleted_at IS NULL;
  IF separation.status IS DISTINCT FROM 'separating' OR separation.holder_id <> p_user_id OR separation.holder_terminal_id <> v_terminal.id THEN
    RAISE EXCEPTION 'Este pedido não está nesta etapa da separação.'
      USING ERRCODE = 'FA715', DETAIL = 'Concluir pedido que não está com quem pediu.';
  END IF;
  IF COALESCE(pg_catalog.jsonb_typeof(p_payload) <> 'object'
       OR pg_catalog.jsonb_typeof(p_payload -> 'items') <> 'array'
       OR pg_catalog.jsonb_typeof(p_payload -> 'complete') <> 'boolean'
       OR (p_payload ? 'events' AND pg_catalog.jsonb_typeof(p_payload -> 'events') <> 'array')
       OR (p_payload ->> 'release_user_id' IS NOT NULL AND (p_payload ->> 'release_user_id') !~ uuid_any), true)
     OR pg_catalog.jsonb_array_length(p_payload -> 'items') > 999
     OR pg_catalog.jsonb_array_length(COALESCE(p_payload -> 'events', '[]'::jsonb)) > 500 THEN
    RAISE EXCEPTION 'O pedido da separação está inconsistente.'
      USING ERRCODE = 'FA699', DETAIL = 'Conclusão fora do formato.';
  END IF;
  IF pg_catalog.jsonb_array_length(p_payload -> 'items') = 0 THEN
    RAISE EXCEPTION 'O pedido ficou sem itens.'
      USING ERRCODE = 'FA718', DETAIL = found_quote.code;
  END IF;

  -- Sem conferir tudo: quem libera tem a permissão na filial.
  release_user := (p_payload ->> 'release_user_id')::uuid;
  IF NOT (p_payload ->> 'complete')::boolean AND (release_user IS NULL OR NOT app.user_has_permission(release_user, 'pdv.checkout_release', v_terminal.branch_id)) THEN
    RAISE EXCEPTION 'Ainda há itens do orçamento sem conferir.'
      USING ERRCODE = 'FA711', DETAIL = 'Separação sem conferir tudo e sem liberação válida.';
  END IF;

  -- Os itens: um por produto, quantidade positiva, produto vendido na loja e com preço.
  FOR item IN SELECT value FROM pg_catalog.jsonb_array_elements(p_payload -> 'items') LOOP
    IF COALESCE(pg_catalog.jsonb_typeof(item) <> 'object' OR (item ->> 'product_id') !~ uuid_any
         OR (item ->> 'quantity') !~ quantity_format, true) THEN
      RAISE EXCEPTION 'O pedido da separação está inconsistente.'
        USING ERRCODE = 'FA699', DETAIL = 'Item fora do formato.';
    END IF;
    product := (item ->> 'product_id')::uuid;
    amount := (item ->> 'quantity')::numeric;
    IF amount NOT BETWEEN 0.001 AND 100000 OR lines @> pg_catalog.jsonb_build_array(pg_catalog.jsonb_build_object('product_id', product)) THEN
      RAISE EXCEPTION 'O pedido da separação está inconsistente.'
        USING ERRCODE = 'FA699', DETAIL = 'Quantidade fora do limite ou produto repetido.';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM public.product p WHERE p.id = product AND p.economic_group_id = found_quote.economic_group_id AND p.deleted_at IS NULL)
       OR NOT app.pdv_product_in_scope(product, found_quote.branch_id) THEN
      RAISE EXCEPTION 'Este produto não pode entrar no pedido.'
        USING ERRCODE = 'FA700', DETAIL = 'Produto fora da loja.';
    END IF;
    lines := lines || pg_catalog.jsonb_build_object('product_id', product, 'quantity', amount);
  END LOOP;

  -- Mudou produto ou quantidade em relação ao pedido?
  changed := EXISTS (
    SELECT 1 FROM pg_catalog.jsonb_to_recordset(lines) AS l(product_id uuid, quantity numeric)
      FULL JOIN (SELECT i.product_id, pg_catalog.sum(i.quantity) AS quantity FROM public.quote_item i
                  WHERE i.quote_id = found_quote.id AND i.deleted_at IS NULL GROUP BY i.product_id) o
        ON o.product_id = l.product_id
     WHERE l.quantity IS DISTINCT FROM o.quantity
  );
  -- Já pago: nada novo e nada a mais.
  IF found_quote.prepaid AND EXISTS (
    SELECT 1 FROM pg_catalog.jsonb_to_recordset(lines) AS l(product_id uuid, quantity numeric)
      LEFT JOIN (SELECT i.product_id, pg_catalog.sum(i.quantity) AS quantity FROM public.quote_item i
                  WHERE i.quote_id = found_quote.id AND i.deleted_at IS NULL GROUP BY i.product_id) o
        ON o.product_id = l.product_id
     WHERE o.product_id IS NULL OR l.quantity > o.quantity
  ) THEN
    RAISE EXCEPTION 'Pedido já pago: na separação só dá para diminuir ou tirar itens.'
      USING ERRCODE = 'FA717', DETAIL = found_quote.code;
  END IF;

  -- Itens da proposta, na ordem enviada.
  FOR item IN SELECT value FROM pg_catalog.jsonb_array_elements(p_payload -> 'items') LOOP
    line_number := line_number + 1;
    product := (item ->> 'product_id')::uuid;
    amount := (item ->> 'quantity')::numeric;
    SELECT pg_catalog.sum(i.quantity) AS quantity, pg_catalog.sum(i.discount) AS discount, pg_catalog.min(i.unit_price) AS unit_price
      INTO original FROM public.quote_item i
     WHERE i.quote_id = found_quote.id AND i.product_id = product AND i.deleted_at IS NULL;
    IF original.quantity IS NOT NULL THEN
      price := original.unit_price;
      line_gross := pg_catalog.round(amount * price, 2);
      line_discount := LEAST(line_gross, pg_catalog.round(original.discount * amount / original.quantity, 2));
    ELSE
      price := app.effective_price(product, found_quote.branch_id);
      IF price IS NULL THEN
        RAISE EXCEPTION 'Este produto não pode entrar no pedido.'
          USING ERRCODE = 'FA700', DETAIL = 'Produto sem preço na loja.';
      END IF;
      line_gross := pg_catalog.round(amount * price, 2);
      line_discount := 0;
    END IF;
    INSERT INTO public.quote_separation_item (
      economic_group_id, separation_id, proposal_id, line, product_id, quantity, unit_price, discount, total
    ) VALUES (
      found_quote.economic_group_id, separation.id, new_proposal, line_number, product, amount, price, line_discount,
      line_gross - line_discount
    );
  END LOOP;

  -- O que o PDV conferiu (quantidade digitada, reinício, produto que entrou) e a liberação.
  FOR event IN SELECT value FROM pg_catalog.jsonb_array_elements(COALESCE(p_payload -> 'events', '[]'::jsonb)) LOOP
    IF COALESCE(pg_catalog.jsonb_typeof(event) <> 'object'
         OR (event ->> 'kind') NOT IN ('quantity', 'reset', 'added')
         OR (event ->> 'at') !~ '^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(\.\d+)?Z$'
         OR ((event ->> 'kind') IN ('quantity', 'added') AND ((event ->> 'product_id') !~ uuid_any OR (event ->> 'quantity') !~ quantity_format))
         OR ((event ->> 'kind') = 'reset' AND (event ? 'product_id' OR event ? 'quantity')), true) THEN
      RAISE EXCEPTION 'O pedido da separação está inconsistente.'
        USING ERRCODE = 'FA699', DETAIL = 'Registro da conferência fora do formato.';
    END IF;
    IF (event ->> 'kind') <> 'reset' AND ((event ->> 'quantity')::numeric NOT BETWEEN 0.001 AND 100000 OR NOT EXISTS (
      SELECT 1 FROM public.product p WHERE p.id = (event ->> 'product_id')::uuid AND p.economic_group_id = found_quote.economic_group_id
    )) THEN
      RAISE EXCEPTION 'O pedido da separação está inconsistente.'
        USING ERRCODE = 'FA699', DETAIL = 'Produto ou quantidade da conferência.';
    END IF;
    INSERT INTO public.quote_separation_event (
      economic_group_id, separation_id, kind, product_id, quantity, user_id, terminal_id, proposal_id, occurred_at
    ) VALUES (
      found_quote.economic_group_id, separation.id, event ->> 'kind', (event ->> 'product_id')::uuid,
      (event ->> 'quantity')::numeric, p_user_id, v_terminal.id, new_proposal, (event ->> 'at')::timestamptz
    );
  END LOOP;
  IF NOT (p_payload ->> 'complete')::boolean THEN
    INSERT INTO public.quote_separation_event (economic_group_id, separation_id, kind, user_id, terminal_id, proposal_id)
    VALUES (found_quote.economic_group_id, separation.id, 'release', release_user, v_terminal.id, new_proposal);
  END IF;

  UPDATE public.quote_separation
     SET status = CASE WHEN changed THEN 'awaiting_customer' ELSE 'ready' END, holder_id = NULL, holder_terminal_id = NULL,
         claimed_at = NULL, proposal_id = new_proposal, concluded_at = pg_catalog.now()
   WHERE id = separation.id;
  INSERT INTO public.quote_separation_event (economic_group_id, separation_id, kind, user_id, terminal_id, proposal_id)
  VALUES (found_quote.economic_group_id, separation.id, CASE WHEN changed THEN 'sent_to_customer' ELSE 'ready' END,
          p_user_id, v_terminal.id, new_proposal);

  IF changed THEN
    SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
             'barcode', (SELECT b.code FROM public.product_barcode b WHERE b.product_id = i.product_id AND b.deleted_at IS NULL
                          ORDER BY b.is_primary DESC, b.id LIMIT 1),
             'product_code', p.code, 'name', p.display_name, 'quantity', i.quantity, 'unit_price', i.unit_price,
             'discount', i.discount, 'total', i.total) ORDER BY i.line)
      INTO original_items
      FROM public.quote_item i JOIN public.product p ON p.id = i.product_id
     WHERE i.quote_id = found_quote.id AND i.deleted_at IS NULL;
    SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
             'barcode', (SELECT b.code FROM public.product_barcode b WHERE b.product_id = i.product_id AND b.deleted_at IS NULL
                          ORDER BY b.is_primary DESC, b.id LIMIT 1),
             'product_code', p.code, 'name', p.display_name, 'quantity', i.quantity, 'unit_price', i.unit_price,
             'discount', i.discount, 'total', i.total) ORDER BY i.line)
      INTO proposed_items
      FROM public.quote_separation_item i JOIN public.product p ON p.id = i.product_id
     WHERE i.proposal_id = new_proposal;
    PERFORM app.queue_channel_notice(found_quote, 'change', pg_catalog.jsonb_build_object(
      'change_id', new_proposal, 'original', original_items, 'proposed', proposed_items,
      'total_before', found_quote.total,
      'total_after', (SELECT pg_catalog.sum(i.total) FROM public.quote_separation_item i WHERE i.proposal_id = new_proposal)
    ));
  ELSE
    PERFORM app.queue_channel_notice(found_quote, 'ready', '{}'::jsonb);
  END IF;
  RETURN pg_catalog.jsonb_build_object('status', CASE WHEN changed THEN 'awaiting_customer' ELSE 'ready' END, 'proposal_id', new_proposal);
END;
$$;

-- A loja cancela o pedido (falta de produto, cliente desistiu pelo telefone...). A plataforma é avisada.
CREATE FUNCTION app.pdv_separation_cancel(p_user_id uuid, p_quote_id uuid, p_reason text) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_terminal public.terminal := app.require_active_terminal();
  found_quote public.quote;
  separation public.quote_separation;
  reason text := app.clean_text(p_reason);
BEGIN
  PERFORM app.require_separation_user(v_terminal, p_user_id);
  found_quote := app.separation_quote(v_terminal, p_quote_id);
  IF reason IS NULL OR pg_catalog.length(reason) NOT BETWEEN 3 AND 500 THEN
    RAISE EXCEPTION 'O pedido da separação está inconsistente.'
      USING ERRCODE = 'FA699', DETAIL = 'Motivo do cancelamento.';
  END IF;
  SELECT s.* INTO separation FROM public.quote_separation s WHERE s.quote_id = found_quote.id AND s.deleted_at IS NULL;
  IF separation.status = 'separating' AND separation.holder_id <> p_user_id THEN
    RAISE EXCEPTION 'Este pedido já está sendo separado por outra pessoa.'
      USING ERRCODE = 'FA716', DETAIL = found_quote.code;
  END IF;
  IF separation.id IS NULL THEN
    INSERT INTO public.quote_separation (economic_group_id, branch_id, quote_id, status)
    VALUES (found_quote.economic_group_id, found_quote.branch_id, found_quote.id, 'pending')
    RETURNING * INTO separation;
  ELSIF separation.status = 'separating' THEN
    UPDATE public.quote_separation SET status = 'pending', holder_id = NULL, holder_terminal_id = NULL, claimed_at = NULL
     WHERE id = separation.id;
  END IF;
  UPDATE public.quote SET status = 'cancelled' WHERE id = found_quote.id;
  INSERT INTO public.quote_separation_event (economic_group_id, separation_id, kind, user_id, terminal_id, note)
  VALUES (found_quote.economic_group_id, separation.id, 'cancelled', p_user_id, v_terminal.id, reason);
  PERFORM app.queue_channel_notice(found_quote, 'cancelled', pg_catalog.jsonb_build_object('reason', reason));
END;
$$;

-- Resposta do cliente à alteração (rotina do canal; hoje o Flow). Só vale para a alteração em vigor:
-- aceita, o pedido fica pronto; recusada, volta para a separação (recusado). Devolve o que aconteceu:
-- accepted, rejected ou ignored (alteração antiga, pedido fechado ou não achado).
CREATE FUNCTION app.channel_answer_change(p_branch_id uuid, p_external_id text, p_change_id uuid, p_accepted boolean) RETURNS text
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  found_quote public.quote;
  separation public.quote_separation;
BEGIN
  PERFORM app.require_flow_worker();
  SELECT q.* INTO found_quote FROM public.quote q
   WHERE q.branch_id = p_branch_id AND q.source = 'flow' AND q.external_id = p_external_id AND q.deleted_at IS NULL
   FOR UPDATE;
  SELECT s.* INTO separation FROM public.quote_separation s WHERE s.quote_id = found_quote.id AND s.deleted_at IS NULL;
  IF found_quote.id IS NULL OR p_accepted IS NULL OR app.quote_status_now(found_quote.status, found_quote.expires_at) <> 'open'
     OR separation.status IS DISTINCT FROM 'awaiting_customer' OR separation.proposal_id IS DISTINCT FROM p_change_id THEN
    RETURN 'ignored';
  END IF;
  IF p_accepted THEN
    UPDATE public.quote_separation SET status = 'ready' WHERE id = separation.id;
    PERFORM app.queue_channel_notice(found_quote, 'ready', '{}'::jsonb);
  ELSE
    UPDATE public.quote_separation SET status = 'rejected', proposal_id = NULL, concluded_at = NULL WHERE id = separation.id;
  END IF;
  INSERT INTO public.quote_separation_event (economic_group_id, separation_id, kind, proposal_id)
  VALUES (found_quote.economic_group_id, separation.id, CASE WHEN p_accepted THEN 'accepted' ELSE 'rejected' END, p_change_id);
  RETURN CASE WHEN p_accepted THEN 'accepted' ELSE 'rejected' END;
END;
$$;

-- Caixa: com a separação ligada na filial, o pedido de canal só vai para a venda pronto, com os
-- itens separados.
CREATE FUNCTION app.channel_quote_blocked(p_quote public.quote) RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT p_quote.source <> 'pdv'
     AND EXISTS (SELECT 1 FROM public.branch b WHERE b.id = p_quote.branch_id AND b.channel_separation)
     AND NOT EXISTS (SELECT 1 FROM public.quote_separation s WHERE s.quote_id = p_quote.id AND s.status = 'ready' AND s.deleted_at IS NULL)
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
             'source', q.source, 'fulfillment', q.fulfillment, 'prepaid', q.prepaid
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
    'items', items
  );
END;
$$;

REVOKE ALL ON FUNCTION app.set_channel_separation(uuid, boolean), app.require_separation_user(public.terminal, uuid),
  app.quote_effective_items(uuid), app.separation_quote(public.terminal, uuid), app.queue_channel_notice(public.quote, text, jsonb),
  app.pdv_separation_list(uuid, text[]), app.pdv_separation_detail(uuid, uuid), app.pdv_separation_claim(uuid, uuid, boolean),
  app.pdv_separation_unclaim(uuid, uuid), app.pdv_separation_conclude(uuid, uuid, jsonb), app.pdv_separation_cancel(uuid, uuid, text),
  app.channel_answer_change(uuid, text, uuid, boolean), app.channel_quote_blocked(public.quote) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.set_channel_separation(uuid, boolean), app.pdv_separation_list(uuid, text[]),
  app.pdv_separation_detail(uuid, uuid), app.pdv_separation_claim(uuid, uuid, boolean), app.pdv_separation_unclaim(uuid, uuid),
  app.pdv_separation_conclude(uuid, uuid, jsonb), app.pdv_separation_cancel(uuid, uuid, text),
  app.channel_answer_change(uuid, text, uuid, boolean) TO farmaerp_app;
