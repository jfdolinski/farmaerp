-- Compras: anotação de compra e encomenda de cliente.
--
-- Anotação (note): alguém da loja percebeu que o produto precisa estar no estoque. Só destaca o
-- produto para o comprador. Encomenda (customer_order): um cliente quer o produto; a quantidade soma
-- na sugestão de compra, mesmo com estoque acima do mínimo ou sem mínimo e máximo gravados.
-- As duas saem da sugestão quando o produto entra num pedido de compra enviado e são dadas como
-- chegadas quando a nota de compra do produto é lançada na filial.

INSERT INTO permission (code, module, name) VALUES
  ('purchases.request', 'Compras', 'Lançar anotações de compra e encomendas de cliente');

-- Quem atende no balcão (monta orçamento) ou lança notas passa a anotar e encomendar.
INSERT INTO role_permission (role_id, permission_id)
SELECT DISTINCT rp.role_id, p.id
  FROM role_permission rp
  JOIN permission has ON has.id = rp.permission_id AND has.code IN ('sales.quote', 'purchases.post')
  JOIN role r ON r.id = rp.role_id AND r.deleted_at IS NULL AND r.system_key IS NULL
 CROSS JOIN permission p
 WHERE rp.deleted_at IS NULL AND p.code = 'purchases.request'
   AND NOT EXISTS (
     SELECT 1 FROM role_permission own WHERE own.role_id = rp.role_id AND own.permission_id = p.id AND own.deleted_at IS NULL
   );

-- Os perfis da loja dos grupos novos também anotam e encomendam.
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
     'purchases.post', 'purchases.suggest', 'purchases.order', 'purchases.request', 'releases.view', 'attendance.view', 'sales.margin_release', 'sync.view', 'sync.resolve', 'sales.sell', 'sales.view', 'sales.zero_stock_release', 'controlled.view', 'sales.quote', 'sales.return',
     'users.release_login', 'users.biometrics', 'credit.view', 'credit.manage', 'health_professionals.manage',
     'pdv.quote_clear', 'pdv.sale_cancel', 'pdv.self_service_cancel', 'pdv.customer_create', 'pdv.profit_indicator', 'pdv.prescriber_create'
   );
  INSERT INTO public.role_permission (role_id, permission_id)
  SELECT r.id, p.id
    FROM public.role r
    JOIN public.permission p ON p.code IN ('sales.sell', 'sales.quote', 'pdv.quote_clear', 'pdv.customer_create', 'pdv.profit_indicator', 'pdv.prescriber_create', 'purchases.request')
   WHERE r.economic_group_id = p_group_id AND r.name = 'Operador de caixa';
  INSERT INTO public.role_permission (role_id, permission_id)
  SELECT r.id, p.id
    FROM public.role r
    JOIN public.permission p ON p.code IN ('sales.quote', 'pdv.quote_clear', 'pdv.customer_create', 'pdv.profit_indicator', 'purchases.request')
   WHERE r.economic_group_id = p_group_id AND r.name = 'Balconista';
  INSERT INTO public.role_permission (role_id, permission_id)
  SELECT r.id, p.id
    FROM public.role r
    JOIN public.permission p ON p.code IN ('sales.sell', 'sales.quote', 'controlled.dispense', 'controlled.view', 'sngpc.manage',
                                           'health_professionals.manage', 'pdv.quote_clear', 'pdv.sale_cancel',
                                           'pdv.self_service_cancel', 'pdv.customer_create', 'pdv.profit_indicator', 'pdv.prescriber_create', 'purchases.request')
   WHERE r.economic_group_id = p_group_id AND r.name = 'Farmacêutico';
  PERFORM app.seed_manager_limits(manager_id, p_group_id);
END;
$function$;


-- Anotação de compra ou encomenda de cliente, por filial.
-- status: open (aguardando compra), ordered (o produto está num pedido de compra enviado), arrived
-- (a nota do produto foi lançada; a encomenda espera o cliente), delivered (encomenda entregue ao
-- cliente) ou dismissed (dispensada, com motivo).
CREATE TABLE purchase_request (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  branch_id uuid NOT NULL REFERENCES branch (id),
  kind text NOT NULL CONSTRAINT purchase_request_kind_check CHECK (kind IN ('note', 'customer_order')),
  product_id uuid NOT NULL REFERENCES product (id),
  quantity numeric(14, 3) CONSTRAINT purchase_request_quantity_check CHECK (quantity > 0 AND quantity <= 9999999),
  customer_id uuid REFERENCES customer (id),
  note text CONSTRAINT purchase_request_note_check CHECK (btrim(note) <> '' AND length(note) <= 300),
  status text NOT NULL DEFAULT 'open' CONSTRAINT purchase_request_status_check CHECK (
    status IN ('open', 'ordered', 'arrived', 'delivered', 'dismissed')),
  order_id uuid REFERENCES purchase_order (id),
  invoice_id uuid REFERENCES purchase_invoice (id),
  requested_by uuid REFERENCES user_account (id),
  dismiss_reason text CONSTRAINT purchase_request_dismiss_reason_check CHECK (btrim(dismiss_reason) <> '' AND length(dismiss_reason) <= 300),
  finished_at timestamptz,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid,
  -- A encomenda tem cliente e quantidade; a anotação, nenhum dos dois.
  CONSTRAINT purchase_request_kind_data_check CHECK (
    (kind = 'customer_order') = (customer_id IS NOT NULL) AND (kind = 'customer_order') = (quantity IS NOT NULL)),
  CONSTRAINT purchase_request_dismiss_check CHECK ((status = 'dismissed') = (dismiss_reason IS NOT NULL)),
  CONSTRAINT purchase_request_delivered_check CHECK (status <> 'delivered' OR kind = 'customer_order')
);
CREATE INDEX purchase_request_open_idx ON purchase_request (branch_id, product_id) WHERE status IN ('open', 'ordered');
CREATE INDEX purchase_request_branch_idx ON purchase_request (branch_id, created_at DESC);
CREATE INDEX purchase_request_product_id_idx ON purchase_request (product_id);
CREATE INDEX purchase_request_customer_id_idx ON purchase_request (customer_id);
CREATE INDEX purchase_request_order_id_idx ON purchase_request (order_id);
CREATE INDEX purchase_request_invoice_id_idx ON purchase_request (invoice_id);
CREATE INDEX purchase_request_requested_by_idx ON purchase_request (requested_by);
CREATE INDEX purchase_request_economic_group_id_idx ON purchase_request (economic_group_id);
CALL app.apply_table_standard('public.purchase_request');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON purchase_request
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns(
    'economic_group_id', 'branch_id', 'kind', 'product_id', 'quantity', 'customer_id', 'note', 'requested_by');
CREATE POLICY purchase_request_select ON purchase_request FOR SELECT TO farmaerp_app
  USING (economic_group_id = (SELECT app.current_user_group())
         AND (branch_id = ANY ((SELECT app.permitted_branch_ids('purchases.request'))::uuid[])
              OR branch_id = ANY ((SELECT app.permitted_branch_ids('purchases.order'))::uuid[])
              OR branch_id = ANY ((SELECT app.permitted_branch_ids('purchases.suggest'))::uuid[])));
CREATE VIEW v_purchase_request WITH (security_invoker = true) AS SELECT * FROM purchase_request WHERE deleted_at IS NULL;

-- Histórico da anotação ou encomenda. Ninguém altera.
-- kind: created, ordered (entrou num pedido enviado), reopened (o pedido foi desfeito ou a nota
-- estornada), arrived, delivered ou dismissed.
CREATE TABLE purchase_request_event (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  branch_id uuid NOT NULL REFERENCES branch (id),
  request_id uuid NOT NULL REFERENCES purchase_request (id),
  kind text NOT NULL CONSTRAINT purchase_request_event_kind_check CHECK (
    kind IN ('created', 'ordered', 'reopened', 'arrived', 'delivered', 'dismissed')),
  user_id uuid REFERENCES user_account (id),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid
);
CREATE INDEX purchase_request_event_request_idx ON purchase_request_event (request_id, created_at, id);
CREATE INDEX purchase_request_event_user_id_idx ON purchase_request_event (user_id);
CREATE INDEX purchase_request_event_branch_id_idx ON purchase_request_event (branch_id);
CREATE INDEX purchase_request_event_economic_group_id_idx ON purchase_request_event (economic_group_id);
CALL app.apply_table_standard('public.purchase_request_event');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON purchase_request_event
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns('economic_group_id', 'branch_id', 'request_id', 'kind', 'user_id', 'deleted_at');
CREATE POLICY purchase_request_event_select ON purchase_request_event FOR SELECT TO farmaerp_app
  USING (economic_group_id = (SELECT app.current_user_group())
         AND (branch_id = ANY ((SELECT app.permitted_branch_ids('purchases.request'))::uuid[])
              OR branch_id = ANY ((SELECT app.permitted_branch_ids('purchases.order'))::uuid[])
              OR branch_id = ANY ((SELECT app.permitted_branch_ids('purchases.suggest'))::uuid[])));
CREATE VIEW v_purchase_request_event WITH (security_invoker = true) AS SELECT * FROM purchase_request_event WHERE deleted_at IS NULL;

-- Quem vê as anotações e encomendas da filial: quem lança, quem faz pedidos ou vê a sugestão.
CREATE FUNCTION app.can_view_purchase_requests(p_branch_id uuid) RETURNS boolean
LANGUAGE sql STABLE
SET search_path = ''
AS $$
  SELECT app.has_permission('purchases.request', p_branch_id) OR app.has_permission('purchases.order', p_branch_id)
      OR app.has_permission('purchases.suggest', p_branch_id)
$$;

-- Quem vê o cliente da encomenda na filial: quem vê clientes ou quem lança encomendas (precisa
-- escolher o cliente e avisá-lo quando a mercadoria chega).
CREATE FUNCTION app.sees_request_customers(p_branch_id uuid) RETURNS boolean
LANGUAGE sql STABLE
SET search_path = ''
AS $$
  SELECT app.has_permission('customers.view', p_branch_id) OR app.has_permission('purchases.request', p_branch_id)
$$;

-- Busca de cliente para a encomenda, para quem lança encomendas mesmo sem ver o cadastro de
-- clientes. Exige ao menos 3 caracteres e devolve só o nome e o documento mascarado, até 20.
CREATE FUNCTION app.search_request_customers(p_branch_id uuid, p_query text)
RETURNS TABLE (id uuid, name text, document_masked text)
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  group_id uuid := app.current_user_group();
  raw text := pg_catalog.btrim(COALESCE(p_query, ''));
BEGIN
  IF p_branch_id IS NULL OR group_id IS NULL OR app.branch_group(p_branch_id) IS DISTINCT FROM group_id
     OR NOT app.has_permission('purchases.request', p_branch_id) THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.'
      USING ERRCODE = 'FA002', DETAIL = 'Busca de cliente para encomenda sem purchases.request.';
  END IF;
  IF pg_catalog.length(raw) < 3 THEN
    RAISE EXCEPTION 'Os dados da anotação ou da encomenda são inválidos.'
      USING ERRCODE = 'FA258', DETAIL = 'Busca de cliente com menos de 3 caracteres.';
  END IF;
  RETURN QUERY
    SELECT c.id, c.name, app.mask_document(c.document)
      FROM public.customer c
     WHERE c.deleted_at IS NULL AND c.economic_group_id = group_id
       AND (c.search_text LIKE ALL (app.search_patterns(raw))
            OR c.code::text = raw
            OR c.document = app.clean_document(raw))
     ORDER BY c.name, c.id
     LIMIT 20;
END;
$$;

-- Muda a situação de um conjunto de anotações e encomendas e grava o histórico. Uso interno.
CREATE FUNCTION app.purchase_request_move(p_ids uuid[], p_status text, p_kind text, p_order_id uuid, p_invoice_id uuid) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF p_ids IS NULL OR pg_catalog.cardinality(p_ids) = 0 THEN
    RETURN;
  END IF;
  UPDATE public.purchase_request r
     SET status = p_status, order_id = p_order_id, invoice_id = p_invoice_id,
         finished_at = CASE WHEN p_status = 'arrived' AND r.kind = 'note' THEN pg_catalog.clock_timestamp() END
   WHERE r.id = ANY (p_ids);
  INSERT INTO public.purchase_request_event (economic_group_id, branch_id, request_id, kind, user_id)
  SELECT r.economic_group_id, r.branch_id, r.id, p_kind, app.current_user_id()
    FROM public.purchase_request r WHERE r.id = ANY (p_ids);
END;
$$;

-- Lança uma anotação de compra (p_kind 'note') ou uma encomenda de cliente ('customer_order', com
-- cliente e quantidade na unidade do estoque). Devolve o id.
CREATE FUNCTION app.create_purchase_request(p_branch_id uuid, p_kind text, p_product_id uuid, p_quantity numeric DEFAULT NULL,
                                            p_customer_id uuid DEFAULT NULL, p_note text DEFAULT NULL)
RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  group_id uuid := app.current_user_group();
  clean_note text := NULLIF(pg_catalog.btrim(COALESCE(p_note, '')), '');
  created uuid;
BEGIN
  IF p_branch_id IS NULL OR group_id IS NULL OR app.branch_group(p_branch_id) IS DISTINCT FROM group_id
     OR NOT app.has_permission('purchases.request', p_branch_id) THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.'
      USING ERRCODE = 'FA002', DETAIL = 'Anotação ou encomenda sem purchases.request.';
  END IF;
  IF p_kind IS NULL OR p_kind NOT IN ('note', 'customer_order') OR pg_catalog.length(COALESCE(clean_note, '')) > 300
     OR (p_kind = 'note' AND (p_quantity IS NOT NULL OR p_customer_id IS NOT NULL))
     OR (p_kind = 'customer_order' AND (p_customer_id IS NULL OR p_quantity IS NULL OR p_quantity <= 0 OR p_quantity > 9999999
                                        OR p_quantity <> pg_catalog.round(p_quantity, 3))) THEN
    RAISE EXCEPTION 'Os dados da anotação ou da encomenda são inválidos.'
      USING ERRCODE = 'FA258', DETAIL = pg_catalog.format('Lançamento %s com dados fora do esperado.', COALESCE(p_kind, 'sem tipo'));
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.product p
                  WHERE p.id = p_product_id AND p.economic_group_id = group_id AND p.deleted_at IS NULL AND app.kind_has_stock(p.kind)) THEN
    RAISE EXCEPTION 'Produto não encontrado.'
      USING ERRCODE = 'FA970', DETAIL = pg_catalog.format('Anotação ou encomenda: produto %s.', p_product_id);
  END IF;
  IF p_kind = 'customer_order' AND NOT EXISTS (
       SELECT 1 FROM public.customer c WHERE c.id = p_customer_id AND c.economic_group_id = group_id AND c.deleted_at IS NULL) THEN
    RAISE EXCEPTION 'Os dados da anotação ou da encomenda são inválidos.'
      USING ERRCODE = 'FA258', DETAIL = 'Encomenda com cliente não encontrado.';
  END IF;
  INSERT INTO public.purchase_request (economic_group_id, branch_id, kind, product_id, quantity, customer_id, note, requested_by)
  VALUES (group_id, p_branch_id, p_kind, p_product_id, p_quantity, p_customer_id, clean_note, app.current_user_id())
  RETURNING id INTO created;
  INSERT INTO public.purchase_request_event (economic_group_id, branch_id, request_id, kind, user_id)
  VALUES (group_id, p_branch_id, created, 'created', app.current_user_id());
  RETURN created;
END;
$$;

-- deliver: a encomenda foi entregue ao cliente (vale em qualquer situação ainda aberta).
-- dismiss: dispensa a anotação ou a encomenda, com motivo. Dispensa quem faz pedidos de compra, ou
-- quem lançou.
CREATE FUNCTION app.purchase_request_action(p_request_id uuid, p_action text, p_reason text DEFAULT NULL) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  target public.purchase_request;
  clean_reason text;
BEGIN
  SELECT * INTO target FROM public.purchase_request r
   WHERE r.id = p_request_id AND r.economic_group_id = app.current_user_group() AND r.deleted_at IS NULL
   FOR UPDATE;
  IF NOT FOUND OR NOT app.can_view_purchase_requests(target.branch_id) THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.'
      USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('purchase_request %s.', p_request_id);
  END IF;
  IF p_action = 'deliver' THEN
    PERFORM app.require_purchase_permission('purchases.request', target.branch_id);
    IF target.kind <> 'customer_order' OR target.status NOT IN ('open', 'ordered', 'arrived') THEN
      RAISE EXCEPTION 'A situação da anotação ou da encomenda não permite esta operação.'
        USING ERRCODE = 'FA259', DETAIL = pg_catalog.format('purchase_request %s (%s) em %s: entregar.', target.id, target.kind, target.status);
    END IF;
    UPDATE public.purchase_request SET status = 'delivered', finished_at = pg_catalog.clock_timestamp() WHERE id = target.id;
    INSERT INTO public.purchase_request_event (economic_group_id, branch_id, request_id, kind, user_id)
    VALUES (target.economic_group_id, target.branch_id, target.id, 'delivered', app.current_user_id());
  ELSIF p_action = 'dismiss' THEN
    IF NOT (app.has_permission('purchases.order', target.branch_id)
            OR (target.requested_by = app.current_user_id() AND app.has_permission('purchases.request', target.branch_id))) THEN
      RAISE EXCEPTION 'Você não tem permissão para esta operação.'
        USING ERRCODE = 'FA002', DETAIL = 'Dispensar anotação ou encomenda de outra pessoa sem purchases.order.';
    END IF;
    IF target.status NOT IN ('open', 'ordered') AND NOT (target.status = 'arrived' AND target.kind = 'customer_order') THEN
      RAISE EXCEPTION 'A situação da anotação ou da encomenda não permite esta operação.'
        USING ERRCODE = 'FA259', DETAIL = pg_catalog.format('purchase_request %s (%s) em %s: dispensar.', target.id, target.kind, target.status);
    END IF;
    clean_reason := app.require_reason(p_reason);
    IF pg_catalog.length(clean_reason) > 300 THEN
      RAISE EXCEPTION 'Os dados da anotação ou da encomenda são inválidos.'
        USING ERRCODE = 'FA258', DETAIL = 'Motivo da dispensa acima de 300 caracteres.';
    END IF;
    UPDATE public.purchase_request
       SET status = 'dismissed', dismiss_reason = clean_reason, finished_at = pg_catalog.clock_timestamp()
     WHERE id = target.id;
    INSERT INTO public.purchase_request_event (economic_group_id, branch_id, request_id, kind, user_id)
    VALUES (target.economic_group_id, target.branch_id, target.id, 'dismissed', app.current_user_id());
  ELSE
    RAISE EXCEPTION 'Os dados da anotação ou da encomenda são inválidos.'
      USING ERRCODE = 'FA258', DETAIL = 'Ação desconhecida.';
  END IF;
END;
$$;

-- Pedido de compra enviado: as anotações e encomendas abertas dos produtos dele passam a "pedido
-- feito". Pedido que volta para rascunho, é cancelado ou encerrado: as que ainda esperavam por ele
-- voltam a aguardar compra.
CREATE FUNCTION app.purchase_request_on_order_status() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF NEW.status = 'sent' AND OLD.status = 'draft' THEN
    PERFORM app.purchase_request_move(
      ARRAY(SELECT r.id FROM public.purchase_request r
             WHERE r.branch_id = NEW.branch_id AND r.status = 'open' AND r.deleted_at IS NULL
               AND r.product_id IN (SELECT oi.product_id FROM public.purchase_order_item oi
                                     WHERE oi.order_id = NEW.id AND oi.deleted_at IS NULL)
             ORDER BY r.id FOR UPDATE),
      'ordered', 'ordered', NEW.id, NULL);
  ELSIF NEW.status IN ('draft', 'cancelled', 'closed') AND OLD.status IN ('sent', 'partial') THEN
    PERFORM app.purchase_request_move(
      ARRAY(SELECT r.id FROM public.purchase_request r
             WHERE r.order_id = NEW.id AND r.status = 'ordered' AND r.deleted_at IS NULL ORDER BY r.id FOR UPDATE),
      'open', 'reopened', NULL, NULL);
  END IF;
  RETURN NULL;
END;
$$;
CREATE TRIGGER purchase_request_on_order_status AFTER UPDATE OF status ON purchase_order
  FOR EACH ROW EXECUTE FUNCTION app.purchase_request_on_order_status();

-- Nota de compra lançada: as anotações e encomendas do produto na filial, abertas ou com pedido
-- feito, são dadas como chegadas. Nota estornada ou cancelada: as que chegaram por ela voltam para
-- onde estavam (pedido feito, se o pedido continua aberto; senão, aguardando compra).
CREATE FUNCTION app.purchase_request_on_invoice_status() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  entry record;
BEGIN
  IF NEW.status = 'posted' AND OLD.status <> 'posted' THEN
    FOR entry IN
      SELECT r.order_id, pg_catalog.array_agg(r.id ORDER BY r.id) AS ids
        FROM public.purchase_request r
       WHERE r.branch_id = NEW.branch_id AND r.status IN ('open', 'ordered') AND r.deleted_at IS NULL
         AND r.product_id IN (
           SELECT c.product_id
             FROM public.purchase_invoice_item it
             JOIN public.product_cost c ON c.purchase_invoice_item_id = it.id AND c.deleted_at IS NULL AND c.reversal_of IS NULL
              AND NOT EXISTS (SELECT 1 FROM public.product_cost x WHERE x.reversal_of = c.id AND x.deleted_at IS NULL)
            WHERE it.invoice_id = NEW.id AND it.deleted_at IS NULL)
       GROUP BY r.order_id
    LOOP
      PERFORM app.purchase_request_move(entry.ids, 'arrived', 'arrived', entry.order_id, NEW.id);
    END LOOP;
  ELSIF OLD.status = 'posted' AND NEW.status <> 'posted' THEN
    FOR entry IN
      SELECT r.order_id, (o.status IN ('sent', 'partial', 'received')) IS TRUE AS still_ordered, pg_catalog.array_agg(r.id ORDER BY r.id) AS ids
        FROM public.purchase_request r
        LEFT JOIN public.purchase_order o ON o.id = r.order_id
       WHERE r.invoice_id = NEW.id AND r.status = 'arrived' AND r.deleted_at IS NULL
       GROUP BY r.order_id, 2
    LOOP
      IF entry.still_ordered THEN
        PERFORM app.purchase_request_move(entry.ids, 'ordered', 'reopened', entry.order_id, NULL);
      ELSE
        PERFORM app.purchase_request_move(entry.ids, 'open', 'reopened', NULL, NULL);
      END IF;
    END LOOP;
  END IF;
  RETURN NULL;
END;
$$;
-- Depois da baixa do pedido (purchase_order_on_invoice_status): os triggers rodam em ordem de nome.
CREATE TRIGGER purchase_request_on_invoice_status AFTER UPDATE OF status ON purchase_invoice
  FOR EACH ROW EXECUTE FUNCTION app.purchase_request_on_invoice_status();

-- Anotações e encomendas da filial. p_kind: note, customer_order ou vazio. p_status: pending (o que
-- ainda pede ação: aguardando compra, pedido feito e encomenda que chegou), uma situação ou vazio.
-- O nome do cliente só vai para quem vê clientes. Até 500, das mais novas para as mais antigas.
CREATE FUNCTION app.purchase_requests(p_branch_id uuid, p_kind text DEFAULT NULL, p_status text DEFAULT NULL) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  group_id uuid := app.current_user_group();
  me uuid := app.current_user_id();
  sees_customers boolean;
  can_request boolean;
  can_manage boolean;
  result jsonb;
BEGIN
  IF p_branch_id IS NULL OR group_id IS NULL OR app.branch_group(p_branch_id) IS DISTINCT FROM group_id
     OR NOT app.can_view_purchase_requests(p_branch_id) THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.'
      USING ERRCODE = 'FA002', DETAIL = 'Anotações e encomendas sem purchases.request, purchases.order nem purchases.suggest.';
  END IF;
  IF (p_kind IS NOT NULL AND p_kind NOT IN ('note', 'customer_order'))
     OR (p_status IS NOT NULL AND p_status NOT IN ('pending', 'open', 'ordered', 'arrived', 'delivered', 'dismissed')) THEN
    RAISE EXCEPTION 'Os dados da anotação ou da encomenda são inválidos.'
      USING ERRCODE = 'FA258', DETAIL = 'Filtro desconhecido.';
  END IF;
  sees_customers := app.sees_request_customers(p_branch_id);
  can_request := app.has_permission('purchases.request', p_branch_id);
  can_manage := app.has_permission('purchases.order', p_branch_id);
  WITH base AS (
    SELECT r.* FROM public.purchase_request r WHERE r.branch_id = p_branch_id AND r.deleted_at IS NULL
  ), listed AS (
    SELECT b.* FROM base b
     WHERE (p_kind IS NULL OR b.kind = p_kind)
       AND (p_status IS NULL OR b.status = p_status
            OR (p_status = 'pending' AND (b.status IN ('open', 'ordered') OR (b.status = 'arrived' AND b.kind = 'customer_order'))))
  )
  SELECT pg_catalog.jsonb_build_object(
    'canRequest', can_request, 'canManage', can_manage, 'seesCustomers', sees_customers,
    'waiting', (SELECT pg_catalog.count(*) FROM base b WHERE b.status = 'open'),
    'ordered', (SELECT pg_catalog.count(*) FROM base b WHERE b.status = 'ordered'),
    'toDeliver', (SELECT pg_catalog.count(*) FROM base b WHERE b.status = 'arrived' AND b.kind = 'customer_order'),
    'total', (SELECT pg_catalog.count(*) FROM listed),
    'requests', COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
               'id', t.id, 'kind', t.kind, 'status', t.status, 'productId', t.product_id, 'code', p.code, 'name', p.display_name,
               'quantity', t.quantity, 'customerId', CASE WHEN sees_customers THEN t.customer_id END,
               'customerName', CASE WHEN sees_customers THEN c.name END,
               'customerPhone', CASE WHEN sees_customers THEN c.phone END,
               'note', t.note, 'requestedBy', u.name, 'createdAt', t.created_at, 'finishedAt', t.finished_at,
               'dismissReason', t.dismiss_reason, 'orderId', t.order_id, 'orderNumber', o.number,
               'stock', (SELECT COALESCE(pg_catalog.sum(sb.quantity), 0) FROM public.stock_balance sb
                          WHERE sb.branch_id = p_branch_id AND sb.product_id = t.product_id AND sb.deleted_at IS NULL),
               'canDeliver', can_request AND t.kind = 'customer_order' AND t.status IN ('open', 'ordered', 'arrived'),
               'canDismiss', (can_manage OR (can_request AND t.requested_by = me))
                             AND (t.status IN ('open', 'ordered') OR (t.status = 'arrived' AND t.kind = 'customer_order')))
             ORDER BY t.created_at DESC, t.id DESC)
        FROM (SELECT * FROM listed l ORDER BY l.created_at DESC, l.id DESC LIMIT 500) t
        JOIN public.product p ON p.id = t.product_id
        LEFT JOIN public.customer c ON c.id = t.customer_id
        LEFT JOIN public.user_account u ON u.id = t.requested_by
        LEFT JOIN public.purchase_order o ON o.id = t.order_id), '[]'::jsonb)
  ) INTO result;
  RETURN result;
END;
$$;

-- A sugestão de compra passa a trazer as encomendas e as anotações que aguardam compra.
--   Encomenda: o produto entra mesmo com estoque acima do mínimo, sem mínimo e máximo gravados ou
--   fora de linha na filial; a quantidade encomendada (requested) soma no que falta comprar.
--   Anotação: só destaca. Produto anotado que não tem o que comprar vem em "noted", com a
--   quantidade zerada, para o comprador decidir.
--   requests: os lançamentos do produto; o nome do cliente só vai para quem vê clientes.
DROP FUNCTION app.purchase_suggestion(uuid, uuid, boolean, text);
CREATE FUNCTION app.purchase_suggestion(p_branch_id uuid, p_supplier_id uuid DEFAULT NULL, p_without_supplier boolean DEFAULT false,
                                        p_search text DEFAULT NULL)
RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  group_id uuid := app.current_user_group();
  search text := NULLIF(pg_catalog.btrim(p_search), '');
  sees_customers boolean;
  result jsonb;
BEGIN
  IF p_branch_id IS NULL OR group_id IS NULL OR app.branch_group(p_branch_id) IS DISTINCT FROM group_id
     OR NOT app.has_permission('purchases.suggest', p_branch_id) THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.'
      USING ERRCODE = 'FA002', DETAIL = 'Sugestão de compra sem purchases.suggest.';
  END IF;
  sees_customers := app.sees_request_customers(p_branch_id);

  WITH asked AS (
    SELECT r.product_id,
           COALESCE(pg_catalog.sum(r.quantity) FILTER (WHERE r.kind = 'customer_order'), 0) AS requested,
           pg_catalog.count(*) FILTER (WHERE r.kind = 'customer_order') AS customer_orders,
           pg_catalog.count(*) FILTER (WHERE r.kind = 'note') AS notes,
           pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
             'id', r.id, 'kind', r.kind, 'quantity', r.quantity, 'customerName', CASE WHEN sees_customers THEN c.name END,
             'note', r.note, 'requestedBy', u.name, 'createdAt', r.created_at)
             ORDER BY r.kind, r.created_at, r.id) AS requests
      FROM public.purchase_request r
      LEFT JOIN public.customer c ON c.id = r.customer_id
      LEFT JOIN public.user_account u ON u.id = r.requested_by
     WHERE r.branch_id = p_branch_id AND r.deleted_at IS NULL AND r.status = 'open'
     GROUP BY r.product_id
  ), picked AS (
    SELECT l.product_id FROM public.product_stock_level l
     WHERE l.branch_id = p_branch_id AND l.deleted_at IS NULL AND l.minimum IS NOT NULL
    UNION
    SELECT a.product_id FROM asked a
  ), level AS (
    SELECT p.id AS product_id, l.minimum, l.maximum, COALESCE(l.locked, false) AS locked, p.code, p.display_name AS name,
           p.search_text, p.fraction_quantity,
           (SELECT COALESCE(pg_catalog.sum(sb.quantity), 0) FROM public.stock_balance sb
             WHERE sb.branch_id = p_branch_id AND sb.product_id = p.id AND sb.deleted_at IS NULL) AS stock,
           way.incoming, way.ordered,
           (SELECT COALESCE(pg_catalog.sum(oi.quantity), 0)
              FROM public.purchase_order_item oi
              JOIN public.purchase_order o ON o.id = oi.order_id AND o.deleted_at IS NULL AND o.status = 'draft'
             WHERE oi.product_id = p.id AND oi.branch_id = p_branch_id AND oi.deleted_at IS NULL) AS drafted,
           COALESCE(a.requested, 0) AS requested, COALESCE(a.customer_orders, 0) AS customer_orders, COALESCE(a.notes, 0) AS notes,
           COALESCE(a.requests, '[]'::jsonb) AS requests,
           -- Entra na conta do mínimo e máximo: tem os dois gravados e está ativo na filial.
           l.minimum IS NOT NULL AND NOT EXISTS (SELECT 1 FROM public.product_branch_status s
                                                  WHERE s.product_id = p.id AND s.branch_id = p_branch_id AND s.deleted_at IS NULL
                                                    AND s.status <> 'active') AS counted
      FROM picked k
      JOIN public.product p ON p.id = k.product_id AND p.deleted_at IS NULL
      LEFT JOIN public.product_stock_level l ON l.product_id = p.id AND l.branch_id = p_branch_id AND l.deleted_at IS NULL
                                            AND l.minimum IS NOT NULL
      LEFT JOIN asked a ON a.product_id = p.id
     CROSS JOIN LATERAL app.purchase_incoming(p_branch_id, p.id) way
  ), measured AS (
    SELECT l.*, l.stock + l.incoming AS available,
           CASE WHEN l.counted AND l.stock + l.incoming <= l.minimum AND l.maximum - (l.stock + l.incoming) > 0
                THEN l.maximum - (l.stock + l.incoming) ELSE 0 END AS base_needed
      FROM level l
  ), due AS (
    SELECT m.*, m.base_needed + m.requested AS needed
      FROM measured m
     WHERE m.base_needed + m.requested > 0 OR m.notes > 0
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
  ), filtered AS (
    SELECT p.* FROM priced p
     WHERE (p_supplier_id IS NULL OR p.supplier_id = p_supplier_id)
       AND (NOT COALESCE(p_without_supplier, false) OR p.supplier_id IS NULL)
       AND (search IS NULL
            OR p.search_text LIKE '%' || app.normalize_search(search) || '%'
            OR p.code::text = search
            OR EXISTS (SELECT 1 FROM public.product_barcode pb
                        WHERE pb.product_id = p.product_id AND pb.deleted_at IS NULL AND pb.code = search))
  ), buying AS (
    SELECT p.* FROM priced p WHERE p.needed > 0
  ), listed AS (
    SELECT f.* FROM filtered f WHERE f.needed > 0
  ), rows AS (
    SELECT t.needed > 0 AS buying, pg_catalog.jsonb_build_object(
             'id', t.product_id, 'code', t.code, 'name', t.name, 'barcode', t.barcode, 'curve', t.curve,
             'supplierId', t.supplier_id, 'supplierName', t.supplier_name, 'supplierCode', t.supplier_code,
             'stock', t.stock, 'incoming', t.incoming, 'ordered', t.ordered, 'drafted', t.drafted,
             'minimum', t.minimum, 'maximum', t.maximum, 'locked', t.locked,
             'baseNeeded', t.base_needed, 'requested', t.requested, 'customerOrders', t.customer_orders, 'notes', t.notes,
             'requests', t.requests,
             'needed', t.needed, 'pack', t.pack, 'packs', t.packs, 'suggested', t.suggested,
             'lastCost', t.last_cost, 'lastPurchaseAt', t.last_purchase_at, 'total', t.total, 'surplus', t.surplus) AS item,
           t.supplier_name, t.name, t.product_id
      FROM (
        (SELECT * FROM listed l ORDER BY l.supplier_name NULLS LAST, l.name, l.product_id LIMIT 1000)
        UNION ALL
        (SELECT * FROM filtered f WHERE f.needed = 0 ORDER BY f.name, f.product_id LIMIT 500)
      ) t
  )
  SELECT pg_catalog.jsonb_build_object(
    'total', (SELECT pg_catalog.count(*) FROM buying),
    'withoutSupplier', (SELECT pg_catalog.count(*) FROM buying p WHERE p.supplier_id IS NULL),
    'estimatedTotal', (SELECT COALESCE(pg_catalog.sum(p.total), 0) FROM buying p),
    'customerOrders', (SELECT COALESCE(pg_catalog.sum(a.customer_orders), 0) FROM asked a),
    'notes', (SELECT COALESCE(pg_catalog.sum(a.notes), 0) FROM asked a),
    'suppliers', COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('id', g.supplier_id, 'name', g.supplier_name, 'products', g.products, 'total', g.total)
                                  ORDER BY g.supplier_name, g.supplier_id)
        FROM (SELECT p.supplier_id, p.supplier_name, pg_catalog.count(*) AS products, COALESCE(pg_catalog.sum(p.total), 0) AS total
                FROM buying p WHERE p.supplier_id IS NOT NULL GROUP BY p.supplier_id, p.supplier_name) g), '[]'::jsonb),
    'listed', (SELECT pg_catalog.count(*) FROM listed),
    'listedTotal', (SELECT COALESCE(pg_catalog.sum(l.total), 0) FROM listed l),
    'products', COALESCE((SELECT pg_catalog.jsonb_agg(r.item ORDER BY r.supplier_name NULLS LAST, r.name, r.product_id)
                            FROM rows r WHERE r.buying), '[]'::jsonb),
    'noted', COALESCE((SELECT pg_catalog.jsonb_agg(r.item ORDER BY r.name, r.product_id)
                         FROM rows r WHERE NOT r.buying), '[]'::jsonb)
  ) INTO result;
  RETURN result;
END;
$$;

-- O pedido de compra mostra, em cada produto, a encomenda de cliente e a anotação que ele atende:
-- as que aguardam compra (enquanto é rascunho) e as que estão ligadas a ele.
CREATE OR REPLACE FUNCTION app.purchase_order_detail(p_order_id uuid) RETURNS jsonb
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
               'customerOrder', asked.requested, 'noted', asked.notes > 0,
               'stock', (SELECT COALESCE(pg_catalog.sum(sb.quantity), 0) FROM public.stock_balance sb
                          WHERE sb.branch_id = target.branch_id AND sb.product_id = oi.product_id AND sb.deleted_at IS NULL))
             ORDER BY p.display_name, oi.product_id)
        FROM public.purchase_order_item oi
        JOIN public.product p ON p.id = oi.product_id
       CROSS JOIN LATERAL (
         SELECT COALESCE(pg_catalog.sum(r.quantity) FILTER (WHERE r.kind = 'customer_order'), 0) AS requested,
                pg_catalog.count(*) FILTER (WHERE r.kind = 'note') AS notes
           FROM public.purchase_request r
          WHERE r.branch_id = target.branch_id AND r.product_id = oi.product_id AND r.deleted_at IS NULL
            AND (r.order_id = target.id OR (target.status = 'draft' AND r.status = 'open'))
       ) asked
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


GRANT SELECT ON purchase_request, v_purchase_request, purchase_request_event, v_purchase_request_event TO farmaerp_app;
REVOKE ALL ON ALL FUNCTIONS IN SCHEMA app FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.create_purchase_request(uuid, text, uuid, numeric, uuid, text) TO farmaerp_app;
GRANT EXECUTE ON FUNCTION app.purchase_request_action(uuid, text, text) TO farmaerp_app;
GRANT EXECUTE ON FUNCTION app.purchase_requests(uuid, text, text) TO farmaerp_app;
GRANT EXECUTE ON FUNCTION app.search_request_customers(uuid, text) TO farmaerp_app;
GRANT EXECUTE ON FUNCTION app.purchase_suggestion(uuid, uuid, boolean, text) TO farmaerp_app;
