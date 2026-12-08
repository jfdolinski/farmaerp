-- Estoque, fase 6: pedido de compra gravado.
--
-- O pedido nasce da sugestão de compra ou à mão, como rascunho. Marcado como enviado, o saldo em
-- aberto passa a contar como mercadoria a caminho. Ao lançar a nota de compra, o banco dá baixa nos
-- pedidos enviados do mesmo fornecedor e filial, produto por produto, do mais antigo para o mais novo;
-- o estorno ou o cancelamento da nota desfaz a baixa. O saldo fica aberto até alguém encerrar.

INSERT INTO permission (code, module, name) VALUES
  ('purchases.order', 'Compras', 'Fazer pedidos de compra');

-- Quem já lança notas de compra passa a fazer pedidos.
INSERT INTO role_permission (role_id, permission_id)
SELECT DISTINCT rp.role_id, p.id
  FROM role_permission rp
  JOIN permission posted ON posted.id = rp.permission_id AND posted.code = 'purchases.post'
  JOIN role r ON r.id = rp.role_id AND r.deleted_at IS NULL AND r.system_key IS NULL
 CROSS JOIN permission p
 WHERE rp.deleted_at IS NULL AND p.code = 'purchases.order'
   AND NOT EXISTS (
     SELECT 1 FROM role_permission own WHERE own.role_id = rp.role_id AND own.permission_id = p.id AND own.deleted_at IS NULL
   );

-- O Gerente dos grupos novos também faz pedidos de compra.
CREATE OR REPLACE FUNCTION app.create_default_roles(p_group_id uuid)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  manager_id uuid;
BEGIN
  INSERT INTO public.role (economic_group_id, name, description, system_key)
  VALUES (p_group_id, 'Administrador', 'Acesso total. Não pode ser alterado.', 'administrator');

  INSERT INTO public.role (economic_group_id, name, description)
  VALUES (p_group_id, 'Gerente', 'Urgências da loja: terminais e senhas temporárias.')
  RETURNING id INTO manager_id;

  INSERT INTO public.role (economic_group_id, name, description) VALUES
    (p_group_id, 'Farmacêutico', 'Libera a venda de controlados no PDV e confere o SNGPC.'),
    (p_group_id, 'Operador de caixa', 'Abre o caixa, vende e orça no PDV.'),
    (p_group_id, 'Balconista', 'Monta orçamentos no PDV para o caixa fechar a venda.');

  -- A liberação do custo e o desconto acima do produto ficam só com o Administrador.
  INSERT INTO public.role_permission (role_id, permission_id)
  SELECT manager_id, p.id
    FROM public.permission p
   WHERE p.code IN (
     'users.view', 'users.reset_password', 'terminals.view', 'terminals.request', 'terminals.block',
     'products.view', 'products.abc_manage', 'stock.view', 'stock.sample_adjust', 'stock.sample_schedule', 'stock.sample_count', 'stock.loss', 'stock.transfer', 'stock.batch_override',
     'customers.view', 'customers.manage', 'fiscal.certificate', 'purchases.view', 'purchases.manage', 'purchases.receive', 'purchases.checkin_by_invoice',
     'purchases.post', 'purchases.suggest', 'purchases.order', 'releases.view', 'attendance.view', 'sales.margin_release', 'sync.view', 'sync.resolve', 'sales.sell', 'sales.view', 'sales.zero_stock_release', 'controlled.view', 'sales.quote', 'sales.return',
     'users.release_login', 'users.biometrics', 'credit.view', 'credit.manage', 'health_professionals.manage',
     'pdv.quote_clear', 'pdv.sale_cancel', 'pdv.self_service_cancel', 'pdv.customer_create', 'pdv.profit_indicator', 'pdv.prescriber_create'
   );
  INSERT INTO public.role_permission (role_id, permission_id)
  SELECT r.id, p.id
    FROM public.role r
    JOIN public.permission p ON p.code IN ('sales.sell', 'sales.quote', 'pdv.quote_clear', 'pdv.customer_create', 'pdv.profit_indicator', 'pdv.prescriber_create')
   WHERE r.economic_group_id = p_group_id AND r.name = 'Operador de caixa';
  INSERT INTO public.role_permission (role_id, permission_id)
  SELECT r.id, p.id
    FROM public.role r
    JOIN public.permission p ON p.code IN ('sales.quote', 'pdv.quote_clear', 'pdv.customer_create', 'pdv.profit_indicator')
   WHERE r.economic_group_id = p_group_id AND r.name = 'Balconista';
  INSERT INTO public.role_permission (role_id, permission_id)
  SELECT r.id, p.id
    FROM public.role r
    JOIN public.permission p ON p.code IN ('sales.sell', 'sales.quote', 'controlled.dispense', 'controlled.view', 'sngpc.manage',
                                           'health_professionals.manage', 'pdv.quote_clear', 'pdv.sale_cancel',
                                           'pdv.self_service_cancel', 'pdv.customer_create', 'pdv.profit_indicator', 'pdv.prescriber_create')
   WHERE r.economic_group_id = p_group_id AND r.name = 'Farmacêutico';
  PERFORM app.seed_manager_limits(manager_id, p_group_id);
END;
$function$;

-- Pedido de compra. number: sequencial por filial.
-- status: draft (rascunho), sent (enviado), partial (atendido em parte), received (atendido),
-- closed (encerrado com saldo em aberto) ou cancelled (cancelado sem nota).
CREATE TABLE purchase_order (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  branch_id uuid NOT NULL REFERENCES branch (id),
  supplier_id uuid NOT NULL REFERENCES supplier (id),
  number bigint NOT NULL CONSTRAINT purchase_order_number_check CHECK (number >= 1),
  status text NOT NULL DEFAULT 'draft' CONSTRAINT purchase_order_status_check CHECK (
    status IN ('draft', 'sent', 'partial', 'received', 'closed', 'cancelled')),
  sent_at timestamptz,
  finished_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid,
  CONSTRAINT purchase_order_sent_check CHECK ((status IN ('draft', 'cancelled')) OR sent_at IS NOT NULL)
);
CREATE UNIQUE INDEX purchase_order_branch_number_key ON purchase_order (branch_id, number);
CREATE INDEX purchase_order_open_idx ON purchase_order (branch_id, supplier_id, sent_at) WHERE status IN ('sent', 'partial');
CREATE INDEX purchase_order_supplier_id_idx ON purchase_order (supplier_id);
CREATE INDEX purchase_order_economic_group_id_idx ON purchase_order (economic_group_id);
CALL app.apply_table_standard('public.purchase_order');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON purchase_order
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns('economic_group_id', 'branch_id', 'supplier_id', 'number');
CREATE POLICY purchase_order_select ON purchase_order FOR SELECT TO farmaerp_app
  USING (economic_group_id = (SELECT app.current_user_group())
         AND (branch_id = ANY ((SELECT app.permitted_branch_ids('purchases.order'))::uuid[])
              OR branch_id = ANY ((SELECT app.permitted_branch_ids('purchases.suggest'))::uuid[])));
CREATE VIEW v_purchase_order WITH (security_invoker = true) AS SELECT * FROM purchase_order WHERE deleted_at IS NULL;

-- Produto do pedido, na unidade do estoque. received_quantity é a soma das baixas pelas notas.
-- pack, supplier_code e unit_cost são os da hora em que o produto entrou no pedido.
CREATE TABLE purchase_order_item (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  branch_id uuid NOT NULL REFERENCES branch (id),
  order_id uuid NOT NULL REFERENCES purchase_order (id),
  product_id uuid NOT NULL REFERENCES product (id),
  quantity numeric(14, 3) NOT NULL CONSTRAINT purchase_order_item_quantity_check CHECK (quantity > 0 AND quantity <= 9999999),
  received_quantity numeric(14, 3) NOT NULL DEFAULT 0 CONSTRAINT purchase_order_item_received_check CHECK (
    received_quantity >= 0 AND received_quantity <= quantity),
  pack numeric(10, 3) NOT NULL DEFAULT 1 CONSTRAINT purchase_order_item_pack_check CHECK (pack > 0),
  supplier_code text CONSTRAINT purchase_order_item_supplier_code_check CHECK (btrim(supplier_code) <> '' AND length(supplier_code) <= 60),
  unit_cost numeric(19, 6) CONSTRAINT purchase_order_item_unit_cost_check CHECK (unit_cost >= 0),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid
);
CREATE UNIQUE INDEX purchase_order_item_product_key ON purchase_order_item (order_id, product_id) WHERE deleted_at IS NULL;
CREATE INDEX purchase_order_item_product_idx ON purchase_order_item (product_id, branch_id);
CREATE INDEX purchase_order_item_branch_id_idx ON purchase_order_item (branch_id);
CREATE INDEX purchase_order_item_economic_group_id_idx ON purchase_order_item (economic_group_id);
CALL app.apply_table_standard('public.purchase_order_item');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON purchase_order_item
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns('economic_group_id', 'branch_id', 'order_id', 'product_id');
CREATE POLICY purchase_order_item_select ON purchase_order_item FOR SELECT TO farmaerp_app
  USING (economic_group_id = (SELECT app.current_user_group())
         AND (branch_id = ANY ((SELECT app.permitted_branch_ids('purchases.order'))::uuid[])
              OR branch_id = ANY ((SELECT app.permitted_branch_ids('purchases.suggest'))::uuid[])));
CREATE VIEW v_purchase_order_item WITH (security_invoker = true) AS SELECT * FROM purchase_order_item WHERE deleted_at IS NULL;

-- Baixa do pedido por uma nota lançada. A exclusão lógica é o estorno da baixa.
CREATE TABLE purchase_order_receipt (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  branch_id uuid NOT NULL REFERENCES branch (id),
  order_id uuid NOT NULL REFERENCES purchase_order (id),
  order_item_id uuid NOT NULL REFERENCES purchase_order_item (id),
  product_id uuid NOT NULL REFERENCES product (id),
  invoice_id uuid NOT NULL REFERENCES purchase_invoice (id),
  quantity numeric(14, 3) NOT NULL CONSTRAINT purchase_order_receipt_quantity_check CHECK (quantity > 0),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid
);
CREATE INDEX purchase_order_receipt_order_idx ON purchase_order_receipt (order_id);
CREATE INDEX purchase_order_receipt_order_item_id_idx ON purchase_order_receipt (order_item_id);
CREATE INDEX purchase_order_receipt_invoice_idx ON purchase_order_receipt (invoice_id);
CREATE INDEX purchase_order_receipt_product_id_idx ON purchase_order_receipt (product_id);
CREATE INDEX purchase_order_receipt_branch_id_idx ON purchase_order_receipt (branch_id);
CREATE INDEX purchase_order_receipt_economic_group_id_idx ON purchase_order_receipt (economic_group_id);
CALL app.apply_table_standard('public.purchase_order_receipt');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON purchase_order_receipt
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns(
    'economic_group_id', 'branch_id', 'order_id', 'order_item_id', 'product_id', 'invoice_id', 'quantity');
CREATE POLICY purchase_order_receipt_select ON purchase_order_receipt FOR SELECT TO farmaerp_app
  USING (economic_group_id = (SELECT app.current_user_group())
         AND (branch_id = ANY ((SELECT app.permitted_branch_ids('purchases.order'))::uuid[])
              OR branch_id = ANY ((SELECT app.permitted_branch_ids('purchases.suggest'))::uuid[])));
CREATE VIEW v_purchase_order_receipt WITH (security_invoker = true) AS SELECT * FROM purchase_order_receipt WHERE deleted_at IS NULL;

-- Histórico do pedido. Ninguém altera.
-- kind: created, sent, reopened (voltou para rascunho), receipt (baixa por nota), receipt_reversed
-- (nota estornada ou cancelada), closed ou cancelled.
CREATE TABLE purchase_order_event (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  branch_id uuid NOT NULL REFERENCES branch (id),
  order_id uuid NOT NULL REFERENCES purchase_order (id),
  kind text NOT NULL CONSTRAINT purchase_order_event_kind_check CHECK (
    kind IN ('created', 'sent', 'reopened', 'receipt', 'receipt_reversed', 'closed', 'cancelled')),
  invoice_id uuid REFERENCES purchase_invoice (id),
  user_id uuid REFERENCES user_account (id),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid,
  CONSTRAINT purchase_order_event_invoice_check CHECK ((kind IN ('receipt', 'receipt_reversed')) = (invoice_id IS NOT NULL))
);
CREATE INDEX purchase_order_event_order_idx ON purchase_order_event (order_id, created_at, id);
CREATE INDEX purchase_order_event_invoice_id_idx ON purchase_order_event (invoice_id);
CREATE INDEX purchase_order_event_user_id_idx ON purchase_order_event (user_id);
CREATE INDEX purchase_order_event_branch_id_idx ON purchase_order_event (branch_id);
CREATE INDEX purchase_order_event_economic_group_id_idx ON purchase_order_event (economic_group_id);
CALL app.apply_table_standard('public.purchase_order_event');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON purchase_order_event
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns(
    'economic_group_id', 'branch_id', 'order_id', 'kind', 'invoice_id', 'user_id', 'deleted_at');
CREATE POLICY purchase_order_event_select ON purchase_order_event FOR SELECT TO farmaerp_app
  USING (economic_group_id = (SELECT app.current_user_group())
         AND (branch_id = ANY ((SELECT app.permitted_branch_ids('purchases.order'))::uuid[])
              OR branch_id = ANY ((SELECT app.permitted_branch_ids('purchases.suggest'))::uuid[])));
CREATE VIEW v_purchase_order_event WITH (security_invoker = true) AS SELECT * FROM purchase_order_event WHERE deleted_at IS NULL;

-- Quem vê os pedidos da filial: quem faz pedidos ou vê a sugestão de compra.
CREATE FUNCTION app.can_view_purchase_orders(p_branch_id uuid) RETURNS boolean
LANGUAGE sql STABLE
SET search_path = ''
AS $$
  SELECT app.has_permission('purchases.order', p_branch_id) OR app.has_permission('purchases.suggest', p_branch_id)
$$;

-- Trava o pedido do grupo de quem pede. p_manage: exige a permissão de fazer pedidos.
CREATE FUNCTION app.lock_purchase_order(p_order_id uuid, p_manage boolean DEFAULT true) RETURNS public.purchase_order
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  target public.purchase_order;
BEGIN
  SELECT * INTO target FROM public.purchase_order o
   WHERE o.id = p_order_id AND o.economic_group_id = app.current_user_group() AND o.deleted_at IS NULL
   FOR UPDATE;
  IF NOT FOUND OR NOT app.can_view_purchase_orders(target.branch_id) THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.'
      USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('purchase_order %s.', p_order_id);
  END IF;
  IF p_manage THEN
    PERFORM app.require_purchase_permission('purchases.order', target.branch_id);
  END IF;
  RETURN target;
END;
$$;

CREATE FUNCTION app.purchase_order_status_error(p_order public.purchase_order, p_action text) RETURNS void
LANGUAGE plpgsql
SET search_path = ''
AS $$
BEGIN
  RAISE EXCEPTION 'A situação do pedido de compra não permite esta operação.'
    USING ERRCODE = 'FA257', DETAIL = pg_catalog.format('purchase_order %s em %s: %s.', p_order.id, p_order.status, p_action);
END;
$$;

-- Troca os produtos do rascunho pelos de p_items ([{productId, quantity}], na unidade do estoque).
-- A embalagem e o código vêm da ligação do produto com o fornecedor; o custo, da última compra do
-- produto na filial.
CREATE FUNCTION app.purchase_order_set_items(p_order public.purchase_order, p_items jsonb) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  entry record;
  link public.product_supplier;
  cost numeric;
  seen uuid[] := '{}';
BEGIN
  IF p_items IS NULL OR pg_catalog.jsonb_typeof(p_items) <> 'array' OR pg_catalog.jsonb_array_length(p_items) > 1000 THEN
    RAISE EXCEPTION 'Os dados do pedido de compra são inválidos.'
      USING ERRCODE = 'FA256', DETAIL = 'Itens ausentes ou acima de 1000.';
  END IF;
  FOR entry IN
    SELECT e.value AS item, e.ordinality AS position FROM pg_catalog.jsonb_array_elements(p_items) WITH ORDINALITY e
  LOOP
    DECLARE
      v_product uuid;
      v_quantity numeric;
    BEGIN
      BEGIN
        v_product := (entry.item ->> 'productId')::uuid;
        v_quantity := (entry.item ->> 'quantity')::numeric;
      EXCEPTION WHEN invalid_text_representation OR numeric_value_out_of_range THEN
        v_product := NULL;
      END;
      IF v_product IS NULL OR v_quantity IS NULL OR v_quantity <= 0 OR v_quantity > 9999999
         OR v_quantity <> pg_catalog.round(v_quantity, 3) OR v_product = ANY (seen) THEN
        RAISE EXCEPTION 'Os dados do pedido de compra são inválidos.'
          USING ERRCODE = 'FA256', DETAIL = pg_catalog.format('Item %s inválido ou repetido.', entry.position);
      END IF;
      IF NOT EXISTS (SELECT 1 FROM public.product p
                      WHERE p.id = v_product AND p.economic_group_id = p_order.economic_group_id AND p.deleted_at IS NULL
                        AND app.kind_has_stock(p.kind)) THEN
        RAISE EXCEPTION 'Produto não encontrado.'
          USING ERRCODE = 'FA970', DETAIL = pg_catalog.format('Item %s do pedido: produto %s.', entry.position, v_product);
      END IF;
      seen := seen || v_product;

      IF EXISTS (SELECT 1 FROM public.purchase_order_item oi
                  WHERE oi.order_id = p_order.id AND oi.product_id = v_product AND oi.deleted_at IS NULL) THEN
        UPDATE public.purchase_order_item oi SET quantity = v_quantity
         WHERE oi.order_id = p_order.id AND oi.product_id = v_product AND oi.deleted_at IS NULL
           AND oi.quantity <> v_quantity;
      ELSE
        link := NULL;
        SELECT * INTO link FROM public.product_supplier ps
         WHERE ps.product_id = v_product AND ps.supplier_id = p_order.supplier_id AND ps.deleted_at IS NULL
         ORDER BY ps.updated_at DESC, ps.id DESC LIMIT 1;
        SELECT c.entry_cost INTO cost FROM public.product_cost c
         WHERE c.product_id = v_product AND c.branch_id = p_order.branch_id AND c.deleted_at IS NULL
           AND c.reversal_of IS NULL
           AND NOT EXISTS (SELECT 1 FROM public.product_cost r WHERE r.reversal_of = c.id AND r.deleted_at IS NULL)
         ORDER BY c.created_at DESC, c.id DESC LIMIT 1;
        IF NOT FOUND THEN
          cost := NULL;
        END IF;
        INSERT INTO public.purchase_order_item (economic_group_id, branch_id, order_id, product_id, quantity, pack, supplier_code, unit_cost)
        VALUES (p_order.economic_group_id, p_order.branch_id, p_order.id, v_product, v_quantity,
                app.effective_fraction(v_product, NULL, link.id), link.supplier_code, cost);
      END IF;
    END;
  END LOOP;
  UPDATE public.purchase_order_item oi SET deleted_at = pg_catalog.clock_timestamp()
   WHERE oi.order_id = p_order.id AND oi.deleted_at IS NULL AND NOT (oi.product_id = ANY (seen));
END;
$$;

-- Grava um pedido novo, em rascunho, e devolve o id.
CREATE FUNCTION app.create_purchase_order(p_branch_id uuid, p_supplier_id uuid, p_items jsonb) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  group_id uuid := app.current_user_group();
  created public.purchase_order;
BEGIN
  IF p_branch_id IS NULL OR group_id IS NULL OR app.branch_group(p_branch_id) IS DISTINCT FROM group_id THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.'
      USING ERRCODE = 'FA002', DETAIL = 'Pedido de compra em filial fora do grupo.';
  END IF;
  PERFORM app.require_purchase_permission('purchases.order', p_branch_id);
  IF NOT EXISTS (SELECT 1 FROM public.supplier s
                  WHERE s.id = p_supplier_id AND s.economic_group_id = group_id AND s.deleted_at IS NULL) THEN
    RAISE EXCEPTION 'Os dados do pedido de compra são inválidos.'
      USING ERRCODE = 'FA256', DETAIL = pg_catalog.format('Fornecedor %s não encontrado.', p_supplier_id);
  END IF;
  -- Um número por vez em cada filial.
  PERFORM pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended('purchase_order:' || p_branch_id::text, 0));
  INSERT INTO public.purchase_order (economic_group_id, branch_id, supplier_id, number)
  VALUES (group_id, p_branch_id, p_supplier_id,
          (SELECT COALESCE(pg_catalog.max(o.number), 0) + 1 FROM public.purchase_order o WHERE o.branch_id = p_branch_id))
  RETURNING * INTO created;
  PERFORM app.purchase_order_set_items(created, COALESCE(p_items, '[]'::jsonb));
  INSERT INTO public.purchase_order_event (economic_group_id, branch_id, order_id, kind, user_id)
  VALUES (group_id, p_branch_id, created.id, 'created', app.current_user_id());
  RETURN created.id;
END;
$$;

-- Troca os produtos do rascunho.
CREATE FUNCTION app.update_purchase_order(p_order_id uuid, p_items jsonb) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  target public.purchase_order := app.lock_purchase_order(p_order_id);
BEGIN
  IF target.status <> 'draft' THEN
    PERFORM app.purchase_order_status_error(target, 'alterar produtos');
  END IF;
  PERFORM app.purchase_order_set_items(target, p_items);
END;
$$;

-- Muda a situação do pedido pela retaguarda.
--   send: rascunho com produtos passa a enviado e conta como mercadoria a caminho.
--   reopen: enviado sem nenhuma baixa volta para rascunho.
--   close: enviado ou atendido em parte é encerrado; o saldo deixa de contar como a caminho.
--   cancel: rascunho ou enviado sem nenhuma baixa.
CREATE FUNCTION app.purchase_order_action(p_order_id uuid, p_action text) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  target public.purchase_order := app.lock_purchase_order(p_order_id);
  moment timestamptz := pg_catalog.clock_timestamp();
  kind text;
BEGIN
  IF p_action = 'send' THEN
    IF target.status <> 'draft' THEN
      PERFORM app.purchase_order_status_error(target, p_action);
    END IF;
    IF NOT EXISTS (SELECT 1 FROM public.purchase_order_item oi WHERE oi.order_id = target.id AND oi.deleted_at IS NULL) THEN
      RAISE EXCEPTION 'Os dados do pedido de compra são inválidos.'
        USING ERRCODE = 'FA256', DETAIL = pg_catalog.format('purchase_order %s sem produtos.', target.id);
    END IF;
    UPDATE public.purchase_order SET status = 'sent', sent_at = moment WHERE id = target.id;
    kind := 'sent';
  ELSIF p_action = 'reopen' THEN
    IF target.status <> 'sent' THEN
      PERFORM app.purchase_order_status_error(target, p_action);
    END IF;
    UPDATE public.purchase_order SET status = 'draft', sent_at = NULL WHERE id = target.id;
    kind := 'reopened';
  ELSIF p_action = 'close' THEN
    IF target.status NOT IN ('sent', 'partial') THEN
      PERFORM app.purchase_order_status_error(target, p_action);
    END IF;
    UPDATE public.purchase_order SET status = 'closed', finished_at = moment WHERE id = target.id;
    kind := 'closed';
  ELSIF p_action = 'cancel' THEN
    IF target.status NOT IN ('draft', 'sent') THEN
      PERFORM app.purchase_order_status_error(target, p_action);
    END IF;
    UPDATE public.purchase_order SET status = 'cancelled', finished_at = moment WHERE id = target.id;
    kind := 'cancelled';
  ELSE
    RAISE EXCEPTION 'Os dados do pedido de compra são inválidos.'
      USING ERRCODE = 'FA256', DETAIL = 'Ação desconhecida.';
  END IF;
  INSERT INTO public.purchase_order_event (economic_group_id, branch_id, order_id, kind, user_id)
  VALUES (target.economic_group_id, target.branch_id, target.id, kind, app.current_user_id());
END;
$$;

-- Depois de uma baixa ou do estorno dela: a situação do pedido acompanha o que já chegou. Pedido
-- encerrado ou cancelado não muda de situação.
CREATE FUNCTION app.purchase_order_refresh(p_order_id uuid, p_invoice_id uuid, p_kind text) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  target public.purchase_order;
  complete boolean;
  started boolean;
  next_status text;
BEGIN
  SELECT * INTO target FROM public.purchase_order o WHERE o.id = p_order_id FOR UPDATE;
  SELECT COALESCE(pg_catalog.bool_and(oi.received_quantity >= oi.quantity), false), COALESCE(pg_catalog.bool_or(oi.received_quantity > 0), false)
    INTO complete, started
    FROM public.purchase_order_item oi WHERE oi.order_id = p_order_id AND oi.deleted_at IS NULL;
  next_status := CASE WHEN complete THEN 'received' WHEN started THEN 'partial' ELSE 'sent' END;
  IF target.status IN ('sent', 'partial', 'received') AND target.status <> next_status THEN
    UPDATE public.purchase_order
       SET status = next_status, finished_at = CASE WHEN next_status = 'received' THEN pg_catalog.clock_timestamp() END
     WHERE id = p_order_id;
  END IF;
  INSERT INTO public.purchase_order_event (economic_group_id, branch_id, order_id, kind, invoice_id, user_id)
  VALUES (target.economic_group_id, target.branch_id, target.id, p_kind, p_invoice_id, app.current_user_id());
END;
$$;

-- Nota lançada: o que entrou no estoque abate os pedidos enviados do mesmo fornecedor e filial, do
-- mais antigo para o mais novo. O que vier a mais, ou sem pedido, não mexe em pedido nenhum.
CREATE FUNCTION app.purchase_order_receive(p_invoice public.purchase_invoice) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  arrived record;
  open_item record;
  remaining numeric;
  taken numeric;
  touched uuid[] := '{}';
  order_id uuid;
BEGIN
  FOR arrived IN
    SELECT c.product_id, pg_catalog.sum(c.entry_quantity) AS quantity
      FROM public.purchase_invoice_item it
      JOIN public.product_cost c ON c.purchase_invoice_item_id = it.id AND c.deleted_at IS NULL AND c.reversal_of IS NULL
       AND NOT EXISTS (SELECT 1 FROM public.product_cost r WHERE r.reversal_of = c.id AND r.deleted_at IS NULL)
     WHERE it.invoice_id = p_invoice.id AND it.deleted_at IS NULL
     GROUP BY c.product_id
     ORDER BY c.product_id
  LOOP
    remaining := arrived.quantity;
    FOR open_item IN
      SELECT oi.id, oi.order_id, oi.quantity - oi.received_quantity AS pending
        FROM public.purchase_order_item oi
        JOIN public.purchase_order o ON o.id = oi.order_id AND o.deleted_at IS NULL AND o.status IN ('sent', 'partial')
       WHERE o.branch_id = p_invoice.branch_id AND o.supplier_id = p_invoice.supplier_id
         AND oi.product_id = arrived.product_id AND oi.deleted_at IS NULL AND oi.quantity > oi.received_quantity
       ORDER BY o.sent_at, o.number
         FOR UPDATE OF oi
    LOOP
      EXIT WHEN remaining <= 0;
      taken := LEAST(remaining, open_item.pending);
      INSERT INTO public.purchase_order_receipt (economic_group_id, branch_id, order_id, order_item_id, product_id, invoice_id, quantity)
      VALUES (p_invoice.economic_group_id, p_invoice.branch_id, open_item.order_id, open_item.id, arrived.product_id, p_invoice.id, taken);
      UPDATE public.purchase_order_item SET received_quantity = received_quantity + taken WHERE id = open_item.id;
      remaining := remaining - taken;
      IF NOT (open_item.order_id = ANY (touched)) THEN
        touched := touched || open_item.order_id;
      END IF;
    END LOOP;
  END LOOP;
  FOREACH order_id IN ARRAY touched LOOP
    PERFORM app.purchase_order_refresh(order_id, p_invoice.id, 'receipt');
  END LOOP;
END;
$$;

-- Nota estornada ou cancelada: as baixas dela são desfeitas.
CREATE FUNCTION app.purchase_order_unreceive(p_invoice public.purchase_invoice) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  receipt public.purchase_order_receipt;
  touched uuid[] := '{}';
  order_id uuid;
BEGIN
  FOR receipt IN
    SELECT * FROM public.purchase_order_receipt r
     WHERE r.invoice_id = p_invoice.id AND r.deleted_at IS NULL
     ORDER BY r.id
       FOR UPDATE
  LOOP
    UPDATE public.purchase_order_item SET received_quantity = received_quantity - receipt.quantity WHERE id = receipt.order_item_id;
    UPDATE public.purchase_order_receipt SET deleted_at = pg_catalog.clock_timestamp() WHERE id = receipt.id;
    IF NOT (receipt.order_id = ANY (touched)) THEN
      touched := touched || receipt.order_id;
    END IF;
  END LOOP;
  FOREACH order_id IN ARRAY touched LOOP
    PERFORM app.purchase_order_refresh(order_id, p_invoice.id, 'receipt_reversed');
  END LOOP;
END;
$$;

CREATE FUNCTION app.purchase_order_on_invoice_status() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF NEW.status = 'posted' AND OLD.status <> 'posted' THEN
    PERFORM app.purchase_order_receive(NEW);
  ELSIF OLD.status = 'posted' AND NEW.status <> 'posted' THEN
    PERFORM app.purchase_order_unreceive(NEW);
  END IF;
  RETURN NULL;
END;
$$;
CREATE TRIGGER purchase_order_on_invoice_status AFTER UPDATE OF status ON purchase_invoice
  FOR EACH ROW EXECUTE FUNCTION app.purchase_order_on_invoice_status();

-- Mercadoria a caminho do produto na filial, na unidade do estoque.
--   Notas de compra em conferência emitidas nos últimos 30 dias, mais o saldo em aberto dos pedidos
--   enviados. Por fornecedor vale o maior dos dois: a nota em conferência é a entrega do pedido, e
--   não se conta a mesma mercadoria duas vezes.
--   ordered: só o saldo em aberto dos pedidos.
CREATE FUNCTION app.purchase_incoming(p_branch_id uuid, p_product_id uuid, OUT incoming numeric, OUT ordered numeric)
LANGUAGE sql STABLE
SET search_path = ''
AS $$
  WITH review AS (
    SELECT i.supplier_id,
           pg_catalog.sum(pg_catalog.round(it.quantity * app.effective_fraction(it.product_id, it.barcode_id, it.product_supplier_id), 3)) AS quantity
      FROM public.purchase_invoice_item it
      JOIN public.purchase_invoice i ON i.id = it.invoice_id AND i.deleted_at IS NULL AND i.status = 'review'
     WHERE it.product_id = p_product_id AND it.branch_id = p_branch_id AND it.deleted_at IS NULL
       AND i.issued_at >= pg_catalog.now() - INTERVAL '30 days'
     GROUP BY i.supplier_id
  ), pending AS (
    SELECT o.supplier_id, pg_catalog.sum(oi.quantity - oi.received_quantity) AS quantity
      FROM public.purchase_order_item oi
      JOIN public.purchase_order o ON o.id = oi.order_id AND o.deleted_at IS NULL AND o.status IN ('sent', 'partial')
     WHERE oi.product_id = p_product_id AND oi.branch_id = p_branch_id AND oi.deleted_at IS NULL
       AND oi.quantity > oi.received_quantity
     GROUP BY o.supplier_id
  )
  SELECT COALESCE(pg_catalog.sum(GREATEST(COALESCE(r.quantity, 0), COALESCE(p.quantity, 0))), 0),
         COALESCE(pg_catalog.sum(p.quantity), 0)
    FROM review r FULL JOIN pending p ON p.supplier_id = r.supplier_id
$$;

-- A sugestão de compra passa a contar os pedidos enviados como mercadoria a caminho (ordered) e
-- avisa quanto do produto já está em rascunho de pedido (drafted).
CREATE OR REPLACE FUNCTION app.purchase_suggestion(p_branch_id uuid, p_supplier_id uuid DEFAULT NULL, p_without_supplier boolean DEFAULT false,
                                        p_search text DEFAULT NULL)
RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  group_id uuid := app.current_user_group();
  search text := NULLIF(pg_catalog.btrim(p_search), '');
  result jsonb;
BEGIN
  IF p_branch_id IS NULL OR group_id IS NULL OR app.branch_group(p_branch_id) IS DISTINCT FROM group_id
     OR NOT app.has_permission('purchases.suggest', p_branch_id) THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.'
      USING ERRCODE = 'FA002', DETAIL = 'Sugestão de compra sem purchases.suggest.';
  END IF;

  WITH level AS (
    SELECT l.product_id, l.minimum, l.maximum, l.locked, p.code, p.display_name AS name, p.search_text, p.fraction_quantity,
           (SELECT COALESCE(pg_catalog.sum(sb.quantity), 0) FROM public.stock_balance sb
             WHERE sb.branch_id = p_branch_id AND sb.product_id = l.product_id AND sb.deleted_at IS NULL) AS stock,
           way.incoming, way.ordered,
           (SELECT COALESCE(pg_catalog.sum(oi.quantity), 0)
              FROM public.purchase_order_item oi
              JOIN public.purchase_order o ON o.id = oi.order_id AND o.deleted_at IS NULL AND o.status = 'draft'
             WHERE oi.product_id = l.product_id AND oi.branch_id = p_branch_id AND oi.deleted_at IS NULL) AS drafted
      FROM public.product_stock_level l
      JOIN public.product p ON p.id = l.product_id AND p.deleted_at IS NULL
     CROSS JOIN LATERAL app.purchase_incoming(p_branch_id, l.product_id) way
     WHERE l.branch_id = p_branch_id AND l.deleted_at IS NULL AND l.minimum IS NOT NULL
       AND NOT EXISTS (SELECT 1 FROM public.product_branch_status s
                        WHERE s.product_id = l.product_id AND s.branch_id = p_branch_id AND s.deleted_at IS NULL
                          AND s.status <> 'active')
  ), due AS (
    SELECT l.*, l.stock + l.incoming AS available, l.maximum - (l.stock + l.incoming) AS needed
      FROM level l
     WHERE l.stock + l.incoming <= l.minimum AND l.maximum - (l.stock + l.incoming) > 0
  ), bought AS (
    SELECT d.*, last.supplier_id, last.supplier_name, last.supplier_code, last.entry_cost AS last_cost, last.created_at AS last_purchase_at,
           COALESCE(last.pack, d.fraction_quantity) AS pack,
           pa.curve,
           (SELECT b.code FROM public.product_barcode b
             WHERE b.product_id = d.product_id AND b.deleted_at IS NULL
             ORDER BY b.is_primary DESC, b.is_internal, b.created_at, b.id LIMIT 1) AS barcode
      FROM due d
      LEFT JOIN public.product_abc pa ON pa.branch_id = p_branch_id AND pa.product_id = d.product_id AND pa.deleted_at IS NULL
      LEFT JOIN LATERAL (
        SELECT i.supplier_id, COALESCE(NULLIF(s.trade_name, ''), s.legal_name) AS supplier_name, it.supplier_code, c.entry_cost, c.created_at,
               app.effective_fraction(it.product_id, it.barcode_id, it.product_supplier_id) AS pack
          FROM public.product_cost c
          JOIN public.purchase_invoice_item it ON it.id = c.purchase_invoice_item_id
          JOIN public.purchase_invoice i ON i.id = it.invoice_id
          JOIN public.supplier s ON s.id = i.supplier_id
         WHERE c.product_id = d.product_id AND c.branch_id = p_branch_id AND c.deleted_at IS NULL AND c.reversal_of IS NULL
           AND NOT EXISTS (SELECT 1 FROM public.product_cost r WHERE r.reversal_of = c.id AND r.deleted_at IS NULL)
         ORDER BY c.created_at DESC, c.id DESC LIMIT 1
      ) last ON true
  ), sized AS (
    SELECT b.*, pg_catalog.ceil(b.needed / b.pack) AS packs, pg_catalog.ceil(b.needed / b.pack) * b.pack AS suggested
      FROM bought b
  ), priced AS (
    SELECT s.*, pg_catalog.round(s.suggested * s.last_cost, 2) AS total,
           COALESCE((
             SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('branchId', o.branch_id, 'branchName', o.branch_name, 'quantity', o.surplus)
                                         ORDER BY o.surplus DESC, o.branch_name)
               FROM (
                 SELECT ob.id AS branch_id, ob.name AS branch_name,
                        (SELECT COALESCE(pg_catalog.sum(sb.quantity), 0) FROM public.stock_balance sb
                          WHERE sb.branch_id = ob.id AND sb.product_id = s.product_id AND sb.deleted_at IS NULL) - ol.maximum AS surplus
                   FROM public.product_stock_level ol
                   JOIN public.branch ob ON ob.id = ol.branch_id AND ob.deleted_at IS NULL
                  WHERE ol.product_id = s.product_id AND ol.branch_id <> p_branch_id AND ol.deleted_at IS NULL
                    AND ol.maximum IS NOT NULL AND ol.economic_group_id = group_id
                    AND app.has_permission('products.view', ol.branch_id)
               ) o WHERE o.surplus > 0), '[]'::jsonb) AS surplus
      FROM sized s
  ), listed AS (
    SELECT p.* FROM priced p
     WHERE (p_supplier_id IS NULL OR p.supplier_id = p_supplier_id)
       AND (NOT COALESCE(p_without_supplier, false) OR p.supplier_id IS NULL)
       AND (search IS NULL
            OR p.search_text LIKE '%' || app.normalize_search(search) || '%'
            OR p.code::text = search
            OR EXISTS (SELECT 1 FROM public.product_barcode pb
                        WHERE pb.product_id = p.product_id AND pb.deleted_at IS NULL AND pb.code = search))
  )
  SELECT pg_catalog.jsonb_build_object(
    'total', (SELECT pg_catalog.count(*) FROM priced),
    'withoutSupplier', (SELECT pg_catalog.count(*) FROM priced p WHERE p.supplier_id IS NULL),
    'estimatedTotal', (SELECT COALESCE(pg_catalog.sum(p.total), 0) FROM priced p),
    'suppliers', COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('id', g.supplier_id, 'name', g.supplier_name, 'products', g.products, 'total', g.total)
                                  ORDER BY g.supplier_name, g.supplier_id)
        FROM (SELECT p.supplier_id, p.supplier_name, pg_catalog.count(*) AS products, COALESCE(pg_catalog.sum(p.total), 0) AS total
                FROM priced p WHERE p.supplier_id IS NOT NULL GROUP BY p.supplier_id, p.supplier_name) g), '[]'::jsonb),
    'listed', (SELECT pg_catalog.count(*) FROM listed),
    'listedTotal', (SELECT COALESCE(pg_catalog.sum(l.total), 0) FROM listed l),
    'products', COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
               'id', t.product_id, 'code', t.code, 'name', t.name, 'barcode', t.barcode, 'curve', t.curve,
               'supplierId', t.supplier_id, 'supplierName', t.supplier_name, 'supplierCode', t.supplier_code,
               'stock', t.stock, 'incoming', t.incoming, 'ordered', t.ordered, 'drafted', t.drafted, 'minimum', t.minimum, 'maximum', t.maximum, 'locked', t.locked,
               'needed', t.needed, 'pack', t.pack, 'packs', t.packs, 'suggested', t.suggested,
               'lastCost', t.last_cost, 'lastPurchaseAt', t.last_purchase_at, 'total', t.total, 'surplus', t.surplus)
             ORDER BY t.supplier_name NULLS LAST, t.name, t.product_id)
        FROM (SELECT * FROM listed l ORDER BY l.supplier_name NULLS LAST, l.name, l.product_id LIMIT 1000) t
    ), '[]'::jsonb)
  ) INTO result;
  RETURN result;
END;
$$;


-- Pedidos de compra da filial. p_status: open (rascunho, enviado e atendido em parte), uma situação
-- ou vazio (todos). Devolve até 500 pedidos, do mais novo para o mais antigo.
CREATE FUNCTION app.purchase_orders(p_branch_id uuid, p_status text DEFAULT NULL, p_supplier_id uuid DEFAULT NULL)
RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  group_id uuid := app.current_user_group();
  result jsonb;
BEGIN
  IF p_branch_id IS NULL OR group_id IS NULL OR app.branch_group(p_branch_id) IS DISTINCT FROM group_id
     OR NOT app.can_view_purchase_orders(p_branch_id) THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.'
      USING ERRCODE = 'FA002', DETAIL = 'Pedidos de compra sem purchases.order nem purchases.suggest.';
  END IF;
  IF p_status IS NOT NULL AND p_status NOT IN ('open', 'draft', 'sent', 'partial', 'received', 'closed', 'cancelled') THEN
    RAISE EXCEPTION 'Os dados do pedido de compra são inválidos.'
      USING ERRCODE = 'FA256', DETAIL = 'Situação desconhecida no filtro.';
  END IF;
  WITH base AS (
    SELECT o.*, COALESCE(NULLIF(s.trade_name, ''), s.legal_name) AS supplier_name
      FROM public.purchase_order o
      JOIN public.supplier s ON s.id = o.supplier_id
     WHERE o.branch_id = p_branch_id AND o.deleted_at IS NULL
  ), listed AS (
    SELECT b.*, sums.products, sums.total, sums.pending
      FROM base b
      CROSS JOIN LATERAL (
        SELECT pg_catalog.count(*) AS products,
               COALESCE(pg_catalog.sum(pg_catalog.round(oi.quantity * oi.unit_cost, 2)), 0) AS total,
               pg_catalog.count(*) FILTER (WHERE oi.quantity > oi.received_quantity) AS pending
          FROM public.purchase_order_item oi WHERE oi.order_id = b.id AND oi.deleted_at IS NULL
      ) sums
     WHERE (p_supplier_id IS NULL OR b.supplier_id = p_supplier_id)
       AND (p_status IS NULL OR b.status = p_status OR (p_status = 'open' AND b.status IN ('draft', 'sent', 'partial')))
  )
  SELECT pg_catalog.jsonb_build_object(
    'canManage', app.has_permission('purchases.order', p_branch_id),
    'total', (SELECT pg_catalog.count(*) FROM listed),
    'suppliers', COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('id', g.supplier_id, 'name', g.supplier_name) ORDER BY g.supplier_name, g.supplier_id)
        FROM (SELECT DISTINCT b.supplier_id, b.supplier_name FROM base b) g), '[]'::jsonb),
    'orders', COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
               'id', t.id, 'number', t.number, 'status', t.status, 'supplierId', t.supplier_id, 'supplierName', t.supplier_name,
               'products', t.products, 'pending', t.pending, 'total', t.total,
               'createdAt', t.created_at, 'sentAt', t.sent_at, 'finishedAt', t.finished_at)
             ORDER BY t.number DESC)
        FROM (SELECT * FROM listed l ORDER BY l.number DESC LIMIT 500) t), '[]'::jsonb)
  ) INTO result;
  RETURN result;
END;
$$;

-- Um pedido de compra: produtos, notas que deram baixa e histórico.
CREATE FUNCTION app.purchase_order_detail(p_order_id uuid) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  target public.purchase_order;
  result jsonb;
BEGIN
  SELECT * INTO target FROM public.purchase_order o
   WHERE o.id = p_order_id AND o.economic_group_id = app.current_user_group() AND o.deleted_at IS NULL;
  IF NOT FOUND OR NOT app.can_view_purchase_orders(target.branch_id) THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.'
      USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('purchase_order %s.', p_order_id);
  END IF;
  SELECT pg_catalog.jsonb_build_object(
    'id', target.id, 'number', target.number, 'status', target.status,
    'branchId', target.branch_id, 'branchName', (SELECT b.name FROM public.branch b WHERE b.id = target.branch_id),
    'supplierId', target.supplier_id,
    'supplierName', (SELECT COALESCE(NULLIF(s.trade_name, ''), s.legal_name) FROM public.supplier s WHERE s.id = target.supplier_id),
    'createdAt', target.created_at, 'sentAt', target.sent_at, 'finishedAt', target.finished_at,
    'canManage', app.has_permission('purchases.order', target.branch_id),
    'total', (SELECT COALESCE(pg_catalog.sum(pg_catalog.round(oi.quantity * oi.unit_cost, 2)), 0)
                FROM public.purchase_order_item oi WHERE oi.order_id = target.id AND oi.deleted_at IS NULL),
    'items', COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
               'productId', oi.product_id, 'code', p.code, 'name', p.display_name,
               'barcode', (SELECT b.code FROM public.product_barcode b
                            WHERE b.product_id = oi.product_id AND b.deleted_at IS NULL
                            ORDER BY b.is_primary DESC, b.is_internal, b.created_at, b.id LIMIT 1),
               'supplierCode', oi.supplier_code, 'quantity', oi.quantity, 'received', oi.received_quantity,
               'pending', oi.quantity - oi.received_quantity, 'pack', oi.pack, 'unitCost', oi.unit_cost,
               'total', pg_catalog.round(oi.quantity * oi.unit_cost, 2),
               'stock', (SELECT COALESCE(pg_catalog.sum(sb.quantity), 0) FROM public.stock_balance sb
                          WHERE sb.branch_id = target.branch_id AND sb.product_id = oi.product_id AND sb.deleted_at IS NULL))
             ORDER BY p.display_name, oi.product_id)
        FROM public.purchase_order_item oi
        JOIN public.product p ON p.id = oi.product_id
       WHERE oi.order_id = target.id AND oi.deleted_at IS NULL), '[]'::jsonb),
    'invoices', COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
               'id', g.invoice_id, 'number', i.number, 'series', i.series, 'issuedAt', i.issued_at,
               'products', g.products, 'quantity', g.quantity, 'receivedAt', g.received_at)
             ORDER BY g.received_at, g.invoice_id)
        FROM (SELECT r.invoice_id, pg_catalog.count(*) AS products, pg_catalog.sum(r.quantity) AS quantity, pg_catalog.min(r.created_at) AS received_at
                FROM public.purchase_order_receipt r WHERE r.order_id = target.id AND r.deleted_at IS NULL GROUP BY r.invoice_id) g
        JOIN public.purchase_invoice i ON i.id = g.invoice_id), '[]'::jsonb),
    'events', COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
               'kind', e.kind, 'at', e.created_at, 'userName', u.name, 'invoiceNumber', i.number)
             ORDER BY e.created_at, e.id)
        FROM public.purchase_order_event e
        LEFT JOIN public.user_account u ON u.id = e.user_id
        LEFT JOIN public.purchase_invoice i ON i.id = e.invoice_id
       WHERE e.order_id = target.id AND e.deleted_at IS NULL), '[]'::jsonb)
  ) INTO result;
  RETURN result;
END;
$$;

GRANT SELECT ON purchase_order, v_purchase_order, purchase_order_item, v_purchase_order_item, purchase_order_receipt, v_purchase_order_receipt,
  purchase_order_event, v_purchase_order_event TO farmaerp_app;
REVOKE ALL ON ALL FUNCTIONS IN SCHEMA app FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.create_purchase_order(uuid, uuid, jsonb) TO farmaerp_app;
GRANT EXECUTE ON FUNCTION app.update_purchase_order(uuid, jsonb) TO farmaerp_app;
GRANT EXECUTE ON FUNCTION app.purchase_order_action(uuid, text) TO farmaerp_app;
GRANT EXECUTE ON FUNCTION app.purchase_orders(uuid, text, uuid) TO farmaerp_app;
GRANT EXECUTE ON FUNCTION app.purchase_order_detail(uuid) TO farmaerp_app;
