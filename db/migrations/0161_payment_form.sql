-- Up Migration

-- Formas de pagamento cadastradas na retaguarda, por grupo econômico.
-- Cada forma tem um tipo base (os mesmos de sempre: dinheiro, cartão de crédito, cartão de débito,
-- PIX, convênio, crédito de devolução, crediário e cashback). O tipo base continua decidindo as
-- regras: troco só no dinheiro, código fiscal da NFC-e (tPag), desconto por forma de pagamento e
-- fechamento do caixa. A forma acrescenta o nome que o caixa vê, a bandeira fixa do cartão, se pede
-- o código de autorização, a taxa e os dias para receber (para o financeiro) e a ordem no caixa.
-- Todo grupo começa com uma forma padrão de cada tipo, assim nenhum caixa fica sem forma.
-- O tipo base não muda depois que a forma foi usada numa venda. Ninguém apaga: desativa.

CREATE TABLE payment_form (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  name text NOT NULL CONSTRAINT payment_form_name_check CHECK (length(name) BETWEEN 2 AND 40 AND name = btrim(name)),
  kind text NOT NULL CONSTRAINT payment_form_kind_check CHECK (kind IN (
    'cash', 'credit_card', 'debit_card', 'pix', 'agreement', 'return_credit', 'store_credit', 'cashback'
  )),
  -- Bandeira fixa (ex.: "Crédito Visa"): só nos cartões; o caixa já preenche.
  card_brand text CONSTRAINT payment_form_card_brand_check CHECK (
    card_brand IS NULL OR (kind IN ('credit_card', 'debit_card') AND length(card_brand) BETWEEN 2 AND 30 AND card_brand = btrim(card_brand))
  ),
  asks_authorization boolean NOT NULL DEFAULT false CONSTRAINT payment_form_authorization_check CHECK (
    NOT asks_authorization OR kind IN ('credit_card', 'debit_card', 'pix')
  ),
  fee_percent numeric(5, 2) NOT NULL DEFAULT 0 CONSTRAINT payment_form_fee_check CHECK (fee_percent >= 0 AND fee_percent < 100),
  settlement_days integer NOT NULL DEFAULT 0 CONSTRAINT payment_form_settlement_check CHECK (settlement_days BETWEEN 0 AND 365),
  position integer NOT NULL DEFAULT 0 CONSTRAINT payment_form_position_check CHECK (position BETWEEN 0 AND 999),
  active boolean NOT NULL DEFAULT true,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid
);
CREATE UNIQUE INDEX payment_form_name_key ON payment_form (economic_group_id, lower(name)) WHERE deleted_at IS NULL;
CREATE INDEX payment_form_economic_group_id_idx ON payment_form (economic_group_id);
CALL app.apply_table_standard('public.payment_form');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON payment_form
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns('economic_group_id');
CREATE POLICY payment_form_select ON payment_form FOR SELECT TO farmaerp_app
  USING (economic_group_id = app.current_user_group());
CREATE VIEW v_payment_form WITH (security_invoker = true) AS
  SELECT * FROM payment_form WHERE deleted_at IS NULL;
GRANT SELECT ON payment_form, v_payment_form TO farmaerp_app;

-- Histórico do cadastro: quem criou, mudou, ativou ou desativou, com o que ficou. Imutável.
CREATE TABLE payment_form_event (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  payment_form_id uuid NOT NULL REFERENCES payment_form (id),
  kind text NOT NULL CONSTRAINT payment_form_event_kind_check CHECK (kind IN ('created', 'changed', 'activated', 'deactivated')),
  user_id uuid REFERENCES user_account (id),
  data jsonb NOT NULL CONSTRAINT payment_form_event_data_check CHECK (jsonb_typeof(data) = 'object'),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid
);
CREATE INDEX payment_form_event_form_idx ON payment_form_event (payment_form_id, created_at);
CREATE INDEX payment_form_event_economic_group_id_idx ON payment_form_event (economic_group_id);
CREATE INDEX payment_form_event_user_idx ON payment_form_event (user_id);
CALL app.apply_table_standard('public.payment_form_event');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON payment_form_event
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns(
    'economic_group_id', 'payment_form_id', 'kind', 'user_id', 'data', 'deleted_at');
CREATE POLICY payment_form_event_select ON payment_form_event FOR SELECT TO farmaerp_app
  USING (economic_group_id = app.current_user_group());
CREATE VIEW v_payment_form_event WITH (security_invoker = true) AS
  SELECT * FROM payment_form_event WHERE deleted_at IS NULL;
GRANT SELECT ON payment_form_event, v_payment_form_event TO farmaerp_app;

-- Forma usada em cada pagamento da venda (nula nas vendas de antes e nos caixas desatualizados).
ALTER TABLE sale_payment ADD COLUMN payment_form_id uuid REFERENCES payment_form (id);
CREATE INDEX sale_payment_payment_form_idx ON sale_payment (payment_form_id);

-- O tipo base não muda depois que a forma entrou numa venda.
CREATE FUNCTION app.guard_payment_form_kind() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF NEW.kind IS DISTINCT FROM OLD.kind AND EXISTS (
    SELECT 1 FROM public.sale_payment sp WHERE sp.payment_form_id = OLD.id AND sp.deleted_at IS NULL
  ) THEN
    RAISE EXCEPTION 'O tipo da forma de pagamento não muda depois de usada numa venda.'
      USING ERRCODE = 'FA018', DETAIL = pg_catalog.format('payment_form %s.', OLD.id);
  END IF;
  RETURN NEW;
END;
$$;
CREATE TRIGGER guard_payment_form_kind BEFORE UPDATE OF kind ON payment_form
  FOR EACH ROW EXECUTE FUNCTION app.guard_payment_form_kind();

-- Exclusão lógica não existe aqui: a forma é desativada (a venda antiga continua apontando para ela).
CREATE FUNCTION app.block_payment_form_delete() RETURNS trigger
LANGUAGE plpgsql
SET search_path = ''
AS $$
BEGIN
  RAISE EXCEPTION 'A forma de pagamento não é apagada; desative-a.'
    USING ERRCODE = 'FA019', DETAIL = pg_catalog.format('Exclusão lógica de payment_form %s.', OLD.id);
END;
$$;
CREATE TRIGGER block_payment_form_delete BEFORE UPDATE OF deleted_at ON payment_form
  FOR EACH ROW WHEN (OLD.deleted_at IS NULL AND NEW.deleted_at IS NOT NULL)
  EXECUTE FUNCTION app.block_payment_form_delete();

-- Formas padrão: uma de cada tipo, na ordem de sempre do caixa.
CREATE FUNCTION app.create_default_payment_forms(p_group_id uuid) RETURNS void
LANGUAGE sql SECURITY DEFINER
SET search_path = ''
AS $$
  INSERT INTO public.payment_form (economic_group_id, name, kind, position)
  SELECT p_group_id, d.name, d.kind, d.position
    FROM (VALUES
      ('Dinheiro', 'cash', 10), ('Cartão de crédito', 'credit_card', 20), ('Cartão de débito', 'debit_card', 30),
      ('PIX', 'pix', 40), ('Convênio', 'agreement', 50), ('Crédito de devolução', 'return_credit', 60),
      ('Crediário', 'store_credit', 70), ('Cashback', 'cashback', 80)
    ) AS d(name, kind, position)
   WHERE NOT EXISTS (
     SELECT 1 FROM public.payment_form f
      WHERE f.economic_group_id = p_group_id AND f.kind = d.kind AND f.deleted_at IS NULL
   )
     AND NOT EXISTS (
     SELECT 1 FROM public.payment_form f
      WHERE f.economic_group_id = p_group_id AND pg_catalog.lower(f.name) = pg_catalog.lower(d.name) AND f.deleted_at IS NULL
   );
$$;

CREATE FUNCTION app.create_default_payment_forms_trigger() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  PERFORM app.create_default_payment_forms(NEW.id);
  RETURN NULL;
END;
$$;
CREATE TRIGGER create_default_payment_forms AFTER INSERT ON economic_group
  FOR EACH ROW EXECUTE FUNCTION app.create_default_payment_forms_trigger();

SELECT app.create_default_payment_forms(g.id) FROM economic_group g WHERE g.deleted_at IS NULL;

INSERT INTO permission (code, module, name) VALUES
  ('payment_forms.manage', 'Vendas', 'Cadastrar formas de pagamento');

-- Inclui (p_id nulo) ou altera. Nome repetido: FA016; dados inválidos: FA017; tipo usado: FA018.
-- Cada inclusão ou mudança fica no histórico com o que ficou.
CREATE FUNCTION app.save_payment_form(p_id uuid, p_data jsonb) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  group_id uuid := app.current_user_group();
  before public.payment_form;
  saved public.payment_form;
  event_kind text;
BEGIN
  IF NOT app.has_permission_anywhere('payment_forms.manage') THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.'
      USING ERRCODE = 'FA002', DETAIL = 'Forma de pagamento sem payment_forms.manage.';
  END IF;
  IF pg_catalog.jsonb_typeof(p_data) IS DISTINCT FROM 'object'
     OR (p_data ? 'active' AND pg_catalog.jsonb_typeof(p_data -> 'active') IS DISTINCT FROM 'boolean')
     OR (p_data ? 'asks_authorization' AND pg_catalog.jsonb_typeof(p_data -> 'asks_authorization') IS DISTINCT FROM 'boolean')
     OR (p_data ? 'fee_percent' AND pg_catalog.jsonb_typeof(p_data -> 'fee_percent') IS DISTINCT FROM 'number')
     OR (p_data ? 'settlement_days' AND (pg_catalog.jsonb_typeof(p_data -> 'settlement_days') IS DISTINCT FROM 'number'
                                         OR (p_data ->> 'settlement_days') !~ '^[0-9]{1,3}$'))
     OR (p_data ? 'position' AND (pg_catalog.jsonb_typeof(p_data -> 'position') IS DISTINCT FROM 'number'
                                  OR (p_data ->> 'position') !~ '^[0-9]{1,3}$')) THEN
    RAISE EXCEPTION 'Os dados da forma de pagamento são inválidos.' USING ERRCODE = 'FA017';
  END IF;
  BEGIN
    IF p_id IS NULL THEN
      INSERT INTO public.payment_form (
        economic_group_id, name, kind, card_brand, asks_authorization, fee_percent, settlement_days, position, active
      ) VALUES (
        group_id, app.clean_text(p_data ->> 'name'), p_data ->> 'kind', app.clean_text(p_data ->> 'card_brand'),
        COALESCE((p_data ->> 'asks_authorization')::boolean, false), COALESCE((p_data ->> 'fee_percent')::numeric, 0),
        COALESCE((p_data ->> 'settlement_days')::integer, 0), COALESCE((p_data ->> 'position')::integer, 0),
        COALESCE((p_data ->> 'active')::boolean, true)
      )
      RETURNING * INTO saved;
      event_kind := 'created';
    ELSE
      SELECT f.* INTO before FROM public.payment_form f
       WHERE f.id = p_id AND f.economic_group_id = group_id AND f.deleted_at IS NULL
       FOR UPDATE;
      IF NOT FOUND THEN
        RAISE EXCEPTION 'O recurso solicitado não foi encontrado.'
          USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('payment_form %s.', p_id);
      END IF;
      UPDATE public.payment_form f
         SET name = app.clean_text(p_data ->> 'name'), kind = p_data ->> 'kind',
             card_brand = app.clean_text(p_data ->> 'card_brand'),
             asks_authorization = COALESCE((p_data ->> 'asks_authorization')::boolean, false),
             fee_percent = COALESCE((p_data ->> 'fee_percent')::numeric, 0),
             settlement_days = COALESCE((p_data ->> 'settlement_days')::integer, 0),
             position = COALESCE((p_data ->> 'position')::integer, 0),
             active = COALESCE((p_data ->> 'active')::boolean, f.active)
       WHERE f.id = p_id
      RETURNING f.* INTO saved;
      event_kind := CASE
        WHEN before.active AND NOT saved.active THEN 'deactivated'
        WHEN NOT before.active AND saved.active THEN 'activated'
        ELSE 'changed'
      END;
    END IF;
  EXCEPTION
    WHEN unique_violation THEN
      RAISE EXCEPTION 'Já existe uma forma de pagamento com este nome.' USING ERRCODE = 'FA016';
    WHEN not_null_violation OR check_violation OR invalid_text_representation OR numeric_value_out_of_range THEN
      RAISE EXCEPTION 'Os dados da forma de pagamento são inválidos.' USING ERRCODE = 'FA017', DETAIL = SQLERRM;
  END;
  INSERT INTO public.payment_form_event (economic_group_id, payment_form_id, kind, user_id, data)
  VALUES (group_id, saved.id, event_kind, app.current_user_id(), pg_catalog.jsonb_build_object(
    'name', saved.name, 'kind', saved.kind, 'card_brand', saved.card_brand,
    'asks_authorization', saved.asks_authorization, 'fee_percent', saved.fee_percent,
    'settlement_days', saved.settlement_days, 'position', saved.position, 'active', saved.active));
  RETURN saved.id;
END;
$$;

-- Lista da retaguarda (quem cadastra ou vê as vendas), na ordem do caixa.
CREATE FUNCTION app.list_payment_forms(p_include_inactive boolean)
RETURNS TABLE (
  id uuid, name text, kind text, card_brand text, asks_authorization boolean, fee_percent numeric,
  settlement_days integer, "position" integer, active boolean, used boolean, updated_at timestamptz, can_manage boolean
)
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  allowed boolean := app.has_permission_anywhere('payment_forms.manage');
BEGIN
  IF NOT allowed AND NOT app.has_permission_anywhere('sales.view') THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.'
      USING ERRCODE = 'FA002', DETAIL = 'Lista de formas de pagamento sem permissão.';
  END IF;
  RETURN QUERY
  SELECT f.id, f.name, f.kind, f.card_brand, f.asks_authorization, f.fee_percent, f.settlement_days, f.position, f.active,
         EXISTS (SELECT 1 FROM public.sale_payment sp WHERE sp.payment_form_id = f.id AND sp.deleted_at IS NULL),
         f.updated_at, allowed
    FROM public.payment_form f
   WHERE f.economic_group_id = app.current_user_group() AND f.deleted_at IS NULL
     AND (f.active OR COALESCE(p_include_inactive, false))
   ORDER BY f.position, f.name;
END;
$$;

-- Histórico de uma forma, do mais novo ao mais antigo, com o nome de quem mudou.
CREATE FUNCTION app.payment_form_history(p_id uuid)
RETURNS TABLE (kind text, data jsonb, user_name text, at timestamptz)
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF NOT app.has_permission_anywhere('payment_forms.manage') THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.'
      USING ERRCODE = 'FA002', DETAIL = 'Histórico de forma de pagamento sem payment_forms.manage.';
  END IF;
  RETURN QUERY
  SELECT e.kind, e.data, u.name, e.created_at
    FROM public.payment_form_event e
    LEFT JOIN public.user_account u ON u.id = e.user_id
   WHERE e.payment_form_id = p_id AND e.economic_group_id = app.current_user_group() AND e.deleted_at IS NULL
   ORDER BY e.created_at DESC, e.id DESC
   LIMIT 200;
END;
$$;

-- Toda mudança desce para os caixas do grupo.
ALTER TABLE sync_change DROP CONSTRAINT sync_change_entity_check;
ALTER TABLE sync_change ADD CONSTRAINT sync_change_entity_check CHECK (entity IN (
  'product', 'catalog_product', 'manufacturer', 'stock', 'user', 'role', 'branch', 'fiscal', 'customer', 'discount_rule',
  'health_professional', 'payment_form'
));

CREATE FUNCTION app.track_payment_form() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  PERFORM app.mark_sync_change('payment_form', NEW.id, NEW.economic_group_id, NULL);
  RETURN NULL;
END;
$$;
CREATE TRIGGER track_sync_change AFTER INSERT OR UPDATE ON payment_form
  FOR EACH ROW EXECUTE FUNCTION app.track_payment_form();

-- Dados da forma para o PDV. Inativa desce vazia (o PDV apaga).
CREATE FUNCTION app.pdv_payment_form_data(p_group_id uuid, p_ids uuid[])
RETURNS TABLE (id uuid, data jsonb)
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT ids.id,
         CASE WHEN f.id IS NOT NULL THEN pg_catalog.jsonb_build_object(
           'name', f.name, 'kind', f.kind, 'card_brand', f.card_brand,
           'asks_authorization', f.asks_authorization, 'position', f.position) END
    FROM pg_catalog.unnest(p_ids) AS ids(id)
    LEFT JOIN public.payment_form f
      ON f.id = ids.id AND f.economic_group_id = p_group_id AND f.deleted_at IS NULL AND f.active
$$;

-- Descida para o caixa: as formas ativas entram no fim da fila (posição 8).
CREATE OR REPLACE FUNCTION app.pdv_targets(p_branch_id uuid, p_group_id uuid, p_terminal_id uuid, p_since xid8, p_until xid8)
RETURNS TABLE (rank integer, id uuid)
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  WITH changed AS (
    SELECT sc.entity, sc.entity_id
      FROM public.sync_change sc
     WHERE p_since IS NOT NULL AND sc.deleted_at IS NULL
       AND sc.xid >= p_since AND sc.xid < p_until
       AND (sc.economic_group_id IS NULL OR sc.economic_group_id = p_group_id)
       AND (sc.branch_id IS NULL OR sc.branch_id = p_branch_id)
  ),
  branch_products AS (
    SELECT s.product_id AS id
      FROM public.product_branch_status s
      JOIN public.product p ON p.id = s.product_id AND p.deleted_at IS NULL
     WHERE s.branch_id = p_branch_id AND s.deleted_at IS NULL AND p.economic_group_id = p_group_id
       AND app.pdv_product_in_scope(s.product_id, p_branch_id)
  ),
  products AS (
    SELECT bp.id FROM branch_products bp
     WHERE p_since IS NULL OR EXISTS (SELECT 1 FROM changed WHERE entity = 'branch')
    UNION
    SELECT c.entity_id FROM changed c WHERE c.entity = 'product'
    UNION
    SELECT p.id FROM changed c
      JOIN public.product p ON p.catalog_product_id = c.entity_id AND p.economic_group_id = p_group_id
     WHERE c.entity = 'catalog_product'
    UNION
    SELECT p.id FROM changed c
      JOIN public.catalog_product cp ON cp.manufacturer_id = c.entity_id
      JOIN public.product p ON p.catalog_product_id = cp.id AND p.economic_group_id = p_group_id
     WHERE c.entity = 'manufacturer'
    -- Bloqueado só desce com saldo: a mudança no estoque pode incluir ou retirar o produto.
    UNION
    SELECT c.entity_id FROM changed c
      JOIN public.product_branch_status s ON s.product_id = c.entity_id AND s.branch_id = p_branch_id
       AND s.deleted_at IS NULL AND s.status = 'blocked'
     WHERE c.entity = 'stock'
  ),
  stock AS (
    SELECT bp.id FROM branch_products bp WHERE p_since IS NULL
    UNION
    SELECT c.entity_id FROM changed c WHERE c.entity IN ('stock', 'product')
  ),
  users AS (
    SELECT u.id FROM public.user_account u
     WHERE p_since IS NULL AND u.economic_group_id = p_group_id AND u.deleted_at IS NULL
       AND EXISTS (SELECT 1 FROM app.user_roles_at(u.id, p_branch_id))
    UNION
    SELECT c.entity_id FROM changed c WHERE c.entity = 'user'
    UNION
    SELECT ur.user_id FROM changed c
      JOIN public.user_role ur ON ur.role_id = c.entity_id
     WHERE c.entity = 'role'
  ),
  customers AS (
    SELECT cc.customer_id AS id FROM public.pdv_customer_cache cc
     WHERE p_since IS NULL AND cc.terminal_id = p_terminal_id AND cc.deleted_at IS NULL
    UNION
    SELECT c.entity_id FROM changed c
      JOIN public.pdv_customer_cache cc
        ON cc.customer_id = c.entity_id AND cc.terminal_id = p_terminal_id AND cc.deleted_at IS NULL
     WHERE c.entity = 'customer'
    -- Crediário: quem deve desce para toda a rede. Mudança no crediário desce (ou retira, quando o
    -- débito acaba e o terminal não guardou o cliente).
    UNION
    SELECT a.customer_id FROM public.credit_account a
     WHERE p_since IS NULL AND a.economic_group_id = p_group_id AND a.deleted_at IS NULL
       AND app.credit_has_debt(a.customer_id)
    UNION
    SELECT c.entity_id FROM changed c
      JOIN public.credit_account a ON a.customer_id = c.entity_id AND a.economic_group_id = p_group_id
     WHERE c.entity = 'customer'
  ),
  discounts AS (
    SELECT r.id FROM public.discount_rule r
     WHERE p_since IS NULL AND r.economic_group_id = p_group_id AND r.deleted_at IS NULL
       AND (r.branch_id IS NULL OR r.branch_id = p_branch_id)
       AND (r.valid_to IS NULL OR r.valid_to > pg_catalog.now())
    UNION
    SELECT c.entity_id FROM changed c WHERE c.entity = 'discount_rule'
  ),
  professionals AS (
    SELECT hp.id FROM public.health_professional hp
     WHERE p_since IS NULL AND hp.economic_group_id = p_group_id AND hp.deleted_at IS NULL AND hp.active
    UNION
    SELECT c.entity_id FROM changed c WHERE c.entity = 'health_professional'
  ),
  payment_forms AS (
    SELECT f.id FROM public.payment_form f
     WHERE p_since IS NULL AND f.economic_group_id = p_group_id AND f.deleted_at IS NULL AND f.active
    UNION
    SELECT c.entity_id FROM changed c WHERE c.entity = 'payment_form'
  )
  SELECT 1, p_branch_id
   WHERE p_since IS NULL OR EXISTS (SELECT 1 FROM changed WHERE entity IN ('fiscal', 'branch'))
  UNION ALL SELECT 2, users.id FROM users
  UNION ALL SELECT 3, products.id FROM products
  UNION ALL SELECT 4, stock.id FROM stock
  UNION ALL SELECT 5, customers.id FROM customers
  UNION ALL SELECT 6, discounts.id FROM discounts
  UNION ALL SELECT 7, professionals.id FROM professionals
  UNION ALL SELECT 8, payment_forms.id FROM payment_forms
$$;

CREATE OR REPLACE FUNCTION app.pdv_pull(p_cursor text, p_until text, p_after text, p_limit integer)
RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  terminal_row public.terminal;
  group_id uuid;
  since xid8;
  until xid8;
  after_rank integer := 0;
  after_id uuid := '00000000-0000-0000-0000-000000000000';
  page_rank integer[];
  page_id uuid[];
  items jsonb := '[]'::jsonb;
  next_token text;
  total bigint;
  fiscal jsonb;
BEGIN
  SELECT t.* INTO terminal_row FROM public.terminal t
   WHERE t.id = app.current_terminal_id() AND t.deleted_at IS NULL;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Não foi possível confirmar a identidade do terminal.'
      USING ERRCODE = 'FA306', DETAIL = 'Descida sem app.terminal_id válido.';
  ELSIF terminal_row.status = 'pending' THEN
    RAISE EXCEPTION 'Este terminal ainda não foi aprovado.' USING ERRCODE = 'FA307';
  ELSIF terminal_row.status = 'blocked' THEN
    RAISE EXCEPTION 'Este terminal está bloqueado.' USING ERRCODE = 'FA304';
  ELSIF terminal_row.status = 'revoked' THEN
    RAISE EXCEPTION 'Este terminal foi revogado.' USING ERRCODE = 'FA305';
  END IF;

  IF (p_cursor IS NOT NULL AND p_cursor !~ '^[0-9]{1,19}$')
     OR (p_until IS NOT NULL AND p_until !~ '^[0-9]{1,19}$')
     OR (p_after IS NOT NULL AND (p_until IS NULL OR p_after !~ '^[1-8]:[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'))
     OR p_limit IS NULL OR p_limit NOT BETWEEN 1 AND 5000 THEN
    RAISE EXCEPTION 'Os dados da sincronização são inválidos.'
      USING ERRCODE = 'FA956', DETAIL = 'Cursor, janela, posição ou tamanho do pacote fora do formato.';
  END IF;

  SELECT c.economic_group_id INTO group_id
    FROM public.branch b JOIN public.company c ON c.id = b.company_id
   WHERE b.id = terminal_row.branch_id;

  since := p_cursor::xid8;
  until := COALESCE(p_until::xid8, pg_catalog.pg_snapshot_xmin(pg_catalog.pg_current_snapshot()));
  -- O cursor nunca volta: sem janela nova, nada desce.
  IF since IS NOT NULL AND since > until THEN
    until := since;
  END IF;
  IF p_after IS NOT NULL THEN
    after_rank := pg_catalog.split_part(p_after, ':', 1)::integer;
    after_id := pg_catalog.split_part(p_after, ':', 2)::uuid;
  END IF;

  IF p_after IS NULL THEN
    SELECT pg_catalog.count(*) INTO total
      FROM (SELECT DISTINCT tg.rank, tg.id FROM app.pdv_targets(terminal_row.branch_id, group_id, terminal_row.id, since, until) tg) t;
  END IF;

  SELECT pg_catalog.array_agg(t.rank ORDER BY t.rank, t.id), pg_catalog.array_agg(t.id ORDER BY t.rank, t.id)
    INTO page_rank, page_id
    FROM (
      SELECT DISTINCT tg.rank, tg.id
        FROM app.pdv_targets(terminal_row.branch_id, group_id, terminal_row.id, since, until) tg
       WHERE (tg.rank, tg.id) > (after_rank, after_id)
       ORDER BY tg.rank, tg.id
       LIMIT p_limit + 1
    ) t;

  IF pg_catalog.cardinality(page_id) > p_limit THEN
    next_token := page_rank[p_limit] || ':' || page_id[p_limit];
    page_rank := page_rank[1:p_limit];
    page_id := page_id[1:p_limit];
  END IF;

  IF 1 = ANY (page_rank) THEN
    fiscal := app.pdv_fiscal_data(terminal_row.branch_id, terminal_row.id);
    items := items || pg_catalog.jsonb_build_array(pg_catalog.jsonb_build_object(
      'type', 'fiscal', 'id', terminal_row.branch_id, 'data', fiscal));
  END IF;

  SELECT items || COALESCE(pg_catalog.jsonb_agg(page.item ORDER BY page.rank_order, page.id), '[]'::jsonb) INTO items
    FROM (
      SELECT 2 AS rank_order, d.id, pg_catalog.jsonb_build_object('type', 'user', 'id', d.id, 'data', d.data) AS item
        FROM app.pdv_user_data(terminal_row.branch_id, ARRAY(
          SELECT page_id[i] FROM pg_catalog.generate_subscripts(page_id, 1) i WHERE page_rank[i] = 2)) d
      UNION ALL
      SELECT 3, d.id, pg_catalog.jsonb_build_object('type', 'product', 'id', d.id, 'data', d.data)
        FROM app.pdv_product_data(terminal_row.branch_id, ARRAY(
          SELECT page_id[i] FROM pg_catalog.generate_subscripts(page_id, 1) i WHERE page_rank[i] = 3)) d
      UNION ALL
      SELECT 4, d.id, pg_catalog.jsonb_build_object('type', 'stock', 'id', d.id, 'data', d.data)
        FROM app.pdv_stock_data(terminal_row.branch_id, ARRAY(
          SELECT page_id[i] FROM pg_catalog.generate_subscripts(page_id, 1) i WHERE page_rank[i] = 4)) d
      UNION ALL
      SELECT 5, d.id, pg_catalog.jsonb_build_object('type', 'customer', 'id', d.id, 'data', d.data)
        FROM app.pdv_customer_data(terminal_row.id, ARRAY(
          SELECT page_id[i] FROM pg_catalog.generate_subscripts(page_id, 1) i WHERE page_rank[i] = 5)) d
      UNION ALL
      SELECT 6, d.id, pg_catalog.jsonb_build_object('type', 'discount_rule', 'id', d.id, 'data', d.data)
        FROM app.pdv_discount_rule_data(terminal_row.branch_id, ARRAY(
          SELECT page_id[i] FROM pg_catalog.generate_subscripts(page_id, 1) i WHERE page_rank[i] = 6)) d
      UNION ALL
      SELECT 7, d.id, pg_catalog.jsonb_build_object('type', 'health_professional', 'id', d.id, 'data', d.data)
        FROM app.pdv_health_professional_data(group_id, ARRAY(
          SELECT page_id[i] FROM pg_catalog.generate_subscripts(page_id, 1) i WHERE page_rank[i] = 7)) d
      UNION ALL
      SELECT 8, d.id, pg_catalog.jsonb_build_object('type', 'payment_form', 'id', d.id, 'data', d.data)
        FROM app.pdv_payment_form_data(group_id, ARRAY(
          SELECT page_id[i] FROM pg_catalog.generate_subscripts(page_id, 1) i WHERE page_rank[i] = 8)) d
    ) page;

  IF next_token IS NULL THEN
    PERFORM app.record_terminal_sync('pull', until, since IS NULL);
  END IF;

  RETURN pg_catalog.jsonb_build_object(
    'format', app.pdv_sync_format(),
    'until', until::text,
    'total', total,
    'items', items,
    'next', next_token
  );
END;
$$;

-- Formato novo: os caixas recarregam tudo uma vez e recebem as formas de pagamento.
CREATE OR REPLACE FUNCTION app.pdv_sync_format() RETURNS integer
LANGUAGE sql IMMUTABLE
SET search_path = ''
AS $$ SELECT 10 $$;

-- Venda que sobe do caixa: o pagamento leva a forma usada (payment_form_id, opcional).
CREATE OR REPLACE FUNCTION app.sync_apply_sale(p_terminal public.terminal, p_group_id uuid, p_payload jsonb)
RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  fee_product uuid := app.delivery_fee_product(p_group_id);
  uuid_v7 constant text := '^[0-9a-f]{8}-[0-9a-f]{4}-7[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$';
  uuid_any constant text := '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$';
  money constant text := '^\d{1,10}(\.\d{1,2})?$';
  sale_id uuid;
  sale_at timestamptz;
  operator_id uuid;
  buyer_id uuid;
  seller uuid;
  from_quote uuid;
  credit public.sale_return;
  credit_used numeric;
  credit_problem text;
  quote_row public.quote;
  merged uuid;
  item jsonb;
  payment jsonb;
  item_id uuid;
  product_row public.product;
  line_gross numeric;
  sum_gross numeric := 0;
  sum_discount numeric := 0;
  sum_items numeric := 0;
  sum_paid numeric := 0;
  sum_change numeric := 0;
  lines integer[] := '{}';
  central numeric;
  percent numeric;
  rule_max numeric;
  operator_limit numeric;
  releaser uuid;
  releaser_limit numeric;
  allocation record;
  balance numeric;
  status_now text;
  terminal_number smallint;
  auto numeric;
  pbm_problem text;
  manual numeric;
  sale_lines jsonb := '[]'::jsonb;
  expected jsonb;
  expected_cents numeric;
BEGIN
  -- Forma geral.
  IF (p_payload ->> 'id') !~ uuid_v7
     OR (p_payload ->> 'cash_session_id') !~ uuid_any
     OR (p_payload ->> 'operator_id') !~ uuid_any
     OR (p_payload ->> 'customer_id') !~ uuid_any
     OR (p_payload ->> 'seller_id') !~ uuid_any
     OR (p_payload ->> 'quote_id') !~ uuid_any
     OR (p_payload ->> 'number') !~ '^[1-9][0-9]{0,8}$'
     OR p_payload ->> 'sold_at' IS NULL
     OR (p_payload ->> 'sold_at') !~ '^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(\.\d+)?Z$'
     OR (p_payload ->> 'fiscal_model') NOT IN ('65', '55')
     OR pg_catalog.jsonb_typeof(p_payload -> 'items') IS DISTINCT FROM 'array'
     OR pg_catalog.jsonb_array_length(p_payload -> 'items') NOT BETWEEN 1 AND 999
     OR pg_catalog.jsonb_typeof(p_payload -> 'payments') IS DISTINCT FROM 'array'
     OR pg_catalog.jsonb_array_length(p_payload -> 'payments') NOT BETWEEN 1 AND 20
     OR (p_payload ->> 'subtotal') !~ money OR (p_payload ->> 'discount_total') !~ money
     OR (p_payload ->> 'total') !~ money
     OR (p_payload ? 'coupon' AND p_payload -> 'coupon' <> 'null'::jsonb
         AND (pg_catalog.jsonb_typeof(p_payload -> 'coupon') <> 'string' OR pg_catalog.length(p_payload ->> 'coupon') > 40)) THEN
    RAISE EXCEPTION 'A venda enviada pelo terminal está inconsistente.'
      USING ERRCODE = 'FA962', DETAIL = 'Venda fora do formato.';
  END IF;
  sale_id := (p_payload ->> 'id')::uuid;
  operator_id := (p_payload ->> 'operator_id')::uuid;
  buyer_id := (p_payload ->> 'customer_id')::uuid;
  seller := (p_payload ->> 'seller_id')::uuid;
  from_quote := (p_payload ->> 'quote_id')::uuid;
  BEGIN
    sale_at := (p_payload ->> 'sold_at')::timestamptz;
  EXCEPTION WHEN datetime_field_overflow OR invalid_datetime_format THEN
    RAISE EXCEPTION 'A venda enviada pelo terminal está inconsistente.'
      USING ERRCODE = 'FA962', DETAIL = 'Data da venda impossível.';
  END;

  IF EXISTS (SELECT 1 FROM public.sale s WHERE s.id = sale_id)
     OR EXISTS (
       SELECT 1 FROM public.sale s
        WHERE s.terminal_id = p_terminal.id AND s.number = (p_payload ->> 'number')::bigint AND s.deleted_at IS NULL
     ) THEN
    RAISE EXCEPTION 'Esta venda ou turno já foi recebido com outro registro.'
      USING ERRCODE = 'FA963', DETAIL = pg_catalog.format('Venda %s, número %s.', sale_id, p_payload ->> 'number');
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM public.cash_session s
     WHERE s.id = (p_payload ->> 'cash_session_id')::uuid AND s.terminal_id = p_terminal.id AND s.deleted_at IS NULL
  ) THEN
    RAISE EXCEPTION 'A venda enviada pelo terminal está inconsistente.'
      USING ERRCODE = 'FA962', DETAIL = 'Turno de caixa desconhecido neste terminal.';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.user_account u WHERE u.id = operator_id AND u.economic_group_id = p_group_id)
     OR (buyer_id IS NOT NULL AND NOT EXISTS (
       SELECT 1 FROM public.customer c WHERE c.id = buyer_id AND c.economic_group_id = p_group_id
     ))
     OR (seller IS NOT NULL AND NOT EXISTS (
       SELECT 1 FROM public.user_account u WHERE u.id = seller AND u.economic_group_id = p_group_id
     ))
     OR (from_quote IS NOT NULL AND NOT EXISTS (
       SELECT 1 FROM public.quote q WHERE q.id = from_quote AND q.economic_group_id = p_group_id
     )) THEN
    RAISE EXCEPTION 'Um dos itens informados não foi encontrado.'
      USING ERRCODE = 'FA004', DETAIL = 'Operador, vendedor, cliente ou orçamento fora do grupo.';
  END IF;

  -- Itens: forma, produto do grupo e contas.
  FOR item IN SELECT value FROM pg_catalog.jsonb_array_elements(p_payload -> 'items') LOOP
    IF pg_catalog.jsonb_typeof(item) IS DISTINCT FROM 'object'
       OR (item ->> 'id') !~ uuid_v7 OR (item ->> 'product_id') !~ uuid_any
       OR (item ->> 'barcode_id') !~ uuid_any OR (item ->> 'batch_id') !~ uuid_any
       OR (item ->> 'line') !~ '^[1-9][0-9]{0,2}$'
       OR (item ->> 'quantity') !~ '^\d{1,11}(\.\d{1,3})?$' OR (item ->> 'quantity')::numeric <= 0
       OR (item ->> 'unit_price') !~ money OR (item ->> 'discount') !~ money OR (item ->> 'total') !~ money
       OR (item ->> 'auto_discount') !~ money
       OR (item ? 'discount_rules' AND item -> 'discount_rules' <> 'null'::jsonb AND (
             pg_catalog.jsonb_typeof(item -> 'discount_rules') <> 'array'
             OR pg_catalog.jsonb_array_length(item -> 'discount_rules') > 20
             OR EXISTS (
               SELECT 1 FROM pg_catalog.jsonb_array_elements(item -> 'discount_rules') r
                WHERE pg_catalog.jsonb_typeof(r.value) <> 'object' OR (r.value ->> 'rule_id') !~ uuid_any
                   OR (r.value ->> 'amount') !~ money OR (r.value ->> 'amount')::numeric <= 0)
             OR (SELECT COALESCE(pg_catalog.sum((r.value ->> 'amount')::numeric), 0)
                   FROM pg_catalog.jsonb_array_elements(item -> 'discount_rules') r)
                <> COALESCE((item ->> 'auto_discount')::numeric, 0)))
       OR (COALESCE((item ->> 'auto_discount')::numeric, 0) > 0
           AND (item -> 'discount_rules' IS NULL OR item -> 'discount_rules' = 'null'::jsonb))
       OR COALESCE((item ->> 'auto_discount')::numeric, 0) > COALESCE((item ->> 'discount')::numeric, 0)
       -- PBM: a autorização e o desconto do programa, que não passa do desconto do item junto com os automáticos.
       OR (item ? 'pbm' AND item -> 'pbm' <> 'null'::jsonb AND (
             pg_catalog.jsonb_typeof(item -> 'pbm') <> 'object'
             OR (item -> 'pbm' ->> 'authorization_id') IS NULL OR (item -> 'pbm' ->> 'discount') IS NULL
             OR (item -> 'pbm' ->> 'authorization_id') !~ uuid_any
             OR (item -> 'pbm' ->> 'discount') !~ money
             OR (item -> 'pbm' ->> 'discount')::numeric + COALESCE((item ->> 'auto_discount')::numeric, 0)
                > COALESCE((item ->> 'discount')::numeric, 0)))
       OR (item ->> 'line')::integer = ANY (lines) THEN
      RAISE EXCEPTION 'A venda enviada pelo terminal está inconsistente.'
        USING ERRCODE = 'FA962', DETAIL = 'Item fora do formato.';
    END IF;
    lines := lines || (item ->> 'line')::integer;
    IF NOT EXISTS (
         SELECT 1 FROM public.product p WHERE p.id = (item ->> 'product_id')::uuid AND p.economic_group_id = p_group_id
       )
       OR (item ->> 'barcode_id' IS NOT NULL AND NOT EXISTS (
         SELECT 1 FROM public.product_barcode pb
          WHERE pb.id = (item ->> 'barcode_id')::uuid AND pb.product_id = (item ->> 'product_id')::uuid
       ))
       OR (item ->> 'batch_id' IS NOT NULL AND NOT EXISTS (
         SELECT 1 FROM public.product_batch pb
          WHERE pb.id = (item ->> 'batch_id')::uuid AND pb.product_id = (item ->> 'product_id')::uuid
            AND pb.branch_id = p_terminal.branch_id AND pb.deleted_at IS NULL
       )) THEN
      RAISE EXCEPTION 'Um dos itens informados não foi encontrado.'
        USING ERRCODE = 'FA004', DETAIL = pg_catalog.format('Item da linha %s.', item ->> 'line');
    END IF;
    IF EXISTS (
      SELECT 1 FROM pg_catalog.jsonb_array_elements(COALESCE(NULLIF(item -> 'discount_rules', 'null'::jsonb), '[]'::jsonb)) r
       WHERE NOT EXISTS (
         SELECT 1 FROM public.discount_rule d WHERE d.id = (r.value ->> 'rule_id')::uuid AND d.economic_group_id = p_group_id
       )
    ) THEN
      RAISE EXCEPTION 'Um dos itens informados não foi encontrado.'
        USING ERRCODE = 'FA004', DETAIL = pg_catalog.format('Regra de desconto do item da linha %s.', item ->> 'line');
    END IF;
    line_gross := round((item ->> 'quantity')::numeric * (item ->> 'unit_price')::numeric, 2);
    IF (item ->> 'discount')::numeric > line_gross
       OR (item ->> 'total')::numeric <> line_gross - (item ->> 'discount')::numeric THEN
      RAISE EXCEPTION 'A venda enviada pelo terminal está inconsistente.'
        USING ERRCODE = 'FA962', DETAIL = pg_catalog.format('Conta do item da linha %s.', item ->> 'line');
    END IF;
    IF item ? 'zero_stock_release' AND item -> 'zero_stock_release' <> 'null'::jsonb AND (
         pg_catalog.jsonb_typeof(item -> 'zero_stock_release') <> 'object'
         OR (item -> 'zero_stock_release' ->> 'supervisor_id') !~ uuid_any
         OR (item -> 'zero_stock_release' ->> 'minutes_offline') !~ '^[0-9]{1,7}$'
         OR (item -> 'zero_stock_release' ->> 'stock') !~ '^-?\d{1,9}(\.\d{1,3})?$'
       ) THEN
      RAISE EXCEPTION 'A venda enviada pelo terminal está inconsistente.'
        USING ERRCODE = 'FA962', DETAIL = pg_catalog.format('Venda sem estoque do item da linha %s.', item ->> 'line');
    END IF;
    IF item -> 'zero_stock_release' ->> 'supervisor_id' IS NOT NULL AND NOT EXISTS (
      SELECT 1 FROM public.user_account u
       WHERE u.id = (item -> 'zero_stock_release' ->> 'supervisor_id')::uuid AND u.economic_group_id = p_group_id
    ) THEN
      RAISE EXCEPTION 'Um dos itens informados não foi encontrado.'
        USING ERRCODE = 'FA004', DETAIL = 'Quem autorizou a venda sem estoque está fora do grupo.';
    END IF;
    -- Item de orçamento juntado no caixa: o vendedor e o orçamento de origem.
    IF (item ->> 'seller_id') !~ uuid_any OR (item ->> 'quote_id') !~ uuid_any THEN
      RAISE EXCEPTION 'A venda enviada pelo terminal está inconsistente.'
        USING ERRCODE = 'FA962', DETAIL = pg_catalog.format('Vendedor ou orçamento do item da linha %s.', item ->> 'line');
    END IF;
    IF (item ->> 'seller_id' IS NOT NULL AND NOT EXISTS (
         SELECT 1 FROM public.user_account u WHERE u.id = (item ->> 'seller_id')::uuid AND u.economic_group_id = p_group_id
       ))
       OR (item ->> 'quote_id' IS NOT NULL AND NOT EXISTS (
         SELECT 1 FROM public.quote q WHERE q.id = (item ->> 'quote_id')::uuid AND q.economic_group_id = p_group_id
       )) THEN
      RAISE EXCEPTION 'Um dos itens informados não foi encontrado.'
        USING ERRCODE = 'FA004', DETAIL = 'Vendedor ou orçamento do item fora do grupo.';
    END IF;
    -- Controlado: objeto com o identificador, a situação e quem liberou; o resto a tabela confere.
    IF item ? 'controlled' AND item -> 'controlled' <> 'null'::jsonb AND (
         pg_catalog.jsonb_typeof(item -> 'controlled') <> 'object'
         OR (item -> 'controlled' ->> 'id') !~ uuid_v7
         OR (item -> 'controlled' ->> 'pharmacist_id') !~ uuid_any
         OR item -> 'controlled' ->> 'status' IS NULL
         OR (item -> 'controlled' ->> 'status') NOT IN ('complete', 'pending')
       ) THEN
      RAISE EXCEPTION 'Os dados do controlado vendido estão incompletos ou inválidos.'
        USING ERRCODE = 'FA990', DETAIL = pg_catalog.format('Controlado do item da linha %s.', item ->> 'line');
    END IF;
    IF item -> 'controlled' ->> 'pharmacist_id' IS NOT NULL AND NOT EXISTS (
      SELECT 1 FROM public.user_account u
       WHERE u.id = (item -> 'controlled' ->> 'pharmacist_id')::uuid AND u.economic_group_id = p_group_id
    ) THEN
      RAISE EXCEPTION 'Um dos itens informados não foi encontrado.'
        USING ERRCODE = 'FA004', DETAIL = 'Farmacêutico fora do grupo.';
    END IF;
    IF item ? 'release' AND item -> 'release' <> 'null'::jsonb AND (
         pg_catalog.jsonb_typeof(item -> 'release') <> 'object'
         OR (item -> 'release' ->> 'supervisor_id') !~ uuid_any
         OR pg_catalog.length(pg_catalog.btrim(COALESCE(item -> 'release' ->> 'reason', ''))) NOT BETWEEN 1 AND 500
       ) THEN
      RAISE EXCEPTION 'A venda enviada pelo terminal está inconsistente.'
        USING ERRCODE = 'FA962', DETAIL = pg_catalog.format('Liberação do item da linha %s.', item ->> 'line');
    END IF;
    sum_gross := sum_gross + line_gross;
    sum_discount := sum_discount + (item ->> 'discount')::numeric;
    sum_items := sum_items + (item ->> 'total')::numeric;
  END LOOP;

  -- Pagamentos.
  FOR payment IN SELECT value FROM pg_catalog.jsonb_array_elements(p_payload -> 'payments') LOOP
    IF pg_catalog.jsonb_typeof(payment) IS DISTINCT FROM 'object'
       OR (payment ->> 'id') !~ uuid_v7
       OR payment ->> 'method' IS NULL
       OR (payment ->> 'method') NOT IN ('cash', 'credit_card', 'debit_card', 'pix', 'agreement', 'return_credit', 'store_credit', 'cashback')
       OR (payment ->> 'amount') !~ money OR (payment ->> 'amount')::numeric <= 0
       OR (payment ->> 'change') !~ money
       OR COALESCE((payment ->> 'change')::numeric, 0) >= (payment ->> 'amount')::numeric
       OR (COALESCE((payment ->> 'change')::numeric, 0) > 0 AND payment ->> 'method' <> 'cash')
       OR pg_catalog.length(payment ->> 'card_brand') > 30 OR pg_catalog.length(payment ->> 'authorization_code') > 30
       OR (payment ->> 'agreement_id') !~ uuid_any OR pg_catalog.length(payment ->> 'agreement_registration') > 40
       OR ((payment ->> 'method') = 'agreement') <> (payment ->> 'agreement_id' IS NOT NULL)
       OR (payment ->> 'return_id') !~ uuid_any
       OR ((payment ->> 'method') = 'return_credit') <> (payment ->> 'return_id' IS NOT NULL)
       OR (payment ->> 'dependent_id') !~ uuid_any
       OR ((payment ->> 'method') = 'store_credit') <> (payment -> 'installments' IS NOT NULL)
       OR (payment ->> 'dependent_id' IS NOT NULL AND (payment ->> 'method') <> 'store_credit')
       OR (payment ->> 'reservation_id') !~ uuid_any
       OR (payment ->> 'payment_form_id') !~ uuid_any
       OR ((payment ->> 'method') = 'cashback') <> (payment ->> 'reservation_id' IS NOT NULL)
       OR (payment ->> 'method' = 'cashback' AND buyer_id IS NULL)
       OR (payment -> 'release' IS NOT NULL AND payment -> 'release' <> 'null'::jsonb AND (
             (payment ->> 'method') <> 'store_credit' OR pg_catalog.jsonb_typeof(payment -> 'release') <> 'object'
             OR (payment -> 'release' ->> 'supervisor_id') !~ uuid_any
             OR pg_catalog.length(payment -> 'release' ->> 'reason') > 500)) THEN
      RAISE EXCEPTION 'A venda enviada pelo terminal está inconsistente.'
        USING ERRCODE = 'FA962', DETAIL = 'Pagamento fora do formato.';
    END IF;
    -- Crediário: parcelas no formato e cliente com conta.
    IF payment ->> 'method' = 'store_credit' THEN
      IF NOT app.credit_installments_valid(payment, sale_at) THEN
        RAISE EXCEPTION 'A venda enviada pelo terminal está inconsistente.'
          USING ERRCODE = 'FA962', DETAIL = 'Parcelas do crediário fora do formato.';
      END IF;
      IF NOT EXISTS (
        SELECT 1 FROM public.credit_account a
         WHERE a.customer_id = buyer_id AND a.economic_group_id = p_group_id AND a.deleted_at IS NULL
      ) THEN
        RAISE EXCEPTION 'Este cliente não tem crediário.'
          USING ERRCODE = 'FA834', DETAIL = 'Venda no crediário sem conta do cliente.';
      END IF;
      IF payment ->> 'dependent_id' IS NOT NULL AND NOT EXISTS (
        SELECT 1 FROM public.customer_dependent d
         WHERE d.id = (payment ->> 'dependent_id')::uuid AND d.economic_group_id = p_group_id
      ) THEN
        RAISE EXCEPTION 'Um dos itens informados não foi encontrado.'
          USING ERRCODE = 'FA004', DETAIL = 'Dependente do crediário fora do grupo.';
      END IF;
    END IF;
    IF payment ->> 'agreement_id' IS NOT NULL AND NOT EXISTS (
      SELECT 1 FROM public.agreement a WHERE a.id = (payment ->> 'agreement_id')::uuid AND a.economic_group_id = p_group_id
    ) THEN
      RAISE EXCEPTION 'Um dos itens informados não foi encontrado.'
        USING ERRCODE = 'FA004', DETAIL = 'Convênio fora do grupo.';
    END IF;
    IF payment ->> 'return_id' IS NOT NULL AND NOT EXISTS (
      SELECT 1 FROM public.sale_return r WHERE r.id = (payment ->> 'return_id')::uuid AND r.economic_group_id = p_group_id
    ) THEN
      RAISE EXCEPTION 'Um dos itens informados não foi encontrado.'
        USING ERRCODE = 'FA004', DETAIL = 'Devolução do crédito fora do grupo.';
    END IF;
    sum_paid := sum_paid + (payment ->> 'amount')::numeric;
    sum_change := sum_change + COALESCE((payment ->> 'change')::numeric, 0);
  END LOOP;

  IF (p_payload ->> 'subtotal')::numeric <> sum_gross OR (p_payload ->> 'discount_total')::numeric <> sum_discount
     OR (p_payload ->> 'total')::numeric <> sum_items OR sum_paid - sum_change <> sum_items THEN
    RAISE EXCEPTION 'A venda enviada pelo terminal está inconsistente.'
      USING ERRCODE = 'FA962', DETAIL = pg_catalog.format(
        'Totais: bruto %s/%s, desconto %s/%s, total %s/%s, pago %s menos troco %s.',
        p_payload ->> 'subtotal', sum_gross, p_payload ->> 'discount_total', sum_discount,
        p_payload ->> 'total', sum_items, sum_paid, sum_change);
  END IF;

  -- Conferida: grava.
  SELECT t.number INTO terminal_number FROM public.terminal t WHERE t.id = p_terminal.id;
  INSERT INTO public.sale (
    id, economic_group_id, branch_id, terminal_id, cash_session_id, number, code, sold_by, customer_id, sold_at,
    fiscal_model, subtotal, discount_total, total, seller_id, quote_id, coupon
  ) VALUES (
    sale_id, p_group_id, p_terminal.branch_id, p_terminal.id, (p_payload ->> 'cash_session_id')::uuid,
    (p_payload ->> 'number')::bigint,
    terminal_number || '-' || pg_catalog.lpad(p_payload ->> 'number', 6, '0'),
    operator_id, buyer_id, sale_at, p_payload ->> 'fiscal_model', sum_gross, sum_discount, sum_items, seller, from_quote,
    NULLIF(pg_catalog.upper(pg_catalog.btrim(p_payload ->> 'coupon')), '')
  );
  -- Orçamento aberto e válido na hora da venda, da mesma loja: vira venda. Senão, a venda vale e
  -- fica o alerta (outro caixa já fechou, venceu ou a plaquinha foi para outro orçamento).
  -- Orçamentos juntados no caixa: todos (o da venda e os dos itens) viram esta venda.
  FOR merged IN
    SELECT DISTINCT x.quote_id FROM (
      SELECT from_quote AS quote_id
      UNION ALL
      SELECT (value ->> 'quote_id')::uuid FROM pg_catalog.jsonb_array_elements(p_payload -> 'items')
    ) x WHERE x.quote_id IS NOT NULL
  LOOP
    SELECT q.* INTO quote_row FROM public.quote q WHERE q.id = merged FOR UPDATE;
    IF quote_row.status = 'open' AND quote_row.expires_at > sale_at AND quote_row.branch_id = p_terminal.branch_id THEN
      UPDATE public.quote SET status = 'converted', converted_sale_id = sale_id WHERE id = merged;
    ELSE
      INSERT INTO public.sale_alert (economic_group_id, branch_id, sale_id, kind, detail)
      VALUES (p_group_id, p_terminal.branch_id, sale_id, 'quote_status', pg_catalog.jsonb_build_object(
        'quote_code', quote_row.code,
        'status', CASE WHEN quote_row.branch_id <> p_terminal.branch_id THEN 'other_branch'
                       WHEN quote_row.status = 'open' THEN 'expired' ELSE quote_row.status END
      ));
    END IF;
  END LOOP;
  -- Vendedor precisa poder orçar ou vender na filial; sem isso, a venda vale e vira alerta.
  IF seller IS NOT NULL
     AND NOT app.user_has_permission(seller, 'sales.quote', p_terminal.branch_id)
     AND NOT app.user_has_permission(seller, 'sales.sell', p_terminal.branch_id) THEN
    INSERT INTO public.sale_alert (economic_group_id, branch_id, sale_id, kind, detail)
    VALUES (p_group_id, p_terminal.branch_id, sale_id, 'seller_permission', pg_catalog.jsonb_build_object('seller_id', seller));
  END IF;

  IF NOT app.user_has_permission(operator_id, 'sales.sell', p_terminal.branch_id) THEN
    INSERT INTO public.sale_alert (economic_group_id, branch_id, sale_id, kind, detail)
    VALUES (p_group_id, p_terminal.branch_id, sale_id, 'operator_permission', pg_catalog.jsonb_build_object('operator_id', operator_id));
  END IF;
  operator_limit := app.user_limit(operator_id, p_terminal.branch_id, 'sale_discount');

  FOR item IN SELECT value FROM pg_catalog.jsonb_array_elements(p_payload -> 'items') ORDER BY (value ->> 'line')::integer LOOP
    item_id := (item ->> 'id')::uuid;
    SELECT p.* INTO product_row FROM public.product p WHERE p.id = (item ->> 'product_id')::uuid;
    central := app.effective_price_at(product_row.id, p_terminal.branch_id, sale_at);
    INSERT INTO public.sale_item (
      id, economic_group_id, sale_id, line, product_id, barcode_id, quantity, unit_price, central_price, discount, total, batch_id,
      auto_discount, seller_id, quote_id, pbm_authorization_id, pbm_discount
    ) VALUES (
      item_id, p_group_id, sale_id, (item ->> 'line')::smallint, product_row.id, (item ->> 'barcode_id')::uuid,
      (item ->> 'quantity')::numeric, (item ->> 'unit_price')::numeric, central, (item ->> 'discount')::numeric,
      (item ->> 'total')::numeric, (item ->> 'batch_id')::uuid, COALESCE((item ->> 'auto_discount')::numeric, 0),
      COALESCE((item ->> 'seller_id')::uuid, seller), (item ->> 'quote_id')::uuid,
      (SELECT a.id FROM public.pbm_authorization a
        WHERE a.id = (item -> 'pbm' ->> 'authorization_id')::uuid AND a.economic_group_id = p_group_id),
      COALESCE((item -> 'pbm' ->> 'discount')::numeric, 0)
    );
    -- PBM que não confere com a autorização confirmada no programa: a venda vale e fica o alerta.
    IF item -> 'pbm' ->> 'authorization_id' IS NOT NULL THEN
      pbm_problem := app.pbm_sale_item_problem(p_terminal, p_group_id, sale_id, item);
      IF pbm_problem IS NOT NULL THEN
        INSERT INTO public.sale_alert (economic_group_id, branch_id, sale_id, sale_item_id, kind, detail)
        VALUES (p_group_id, p_terminal.branch_id, sale_id, item_id, 'pbm', pg_catalog.jsonb_build_object(
          'problem', pbm_problem, 'authorization_id', item -> 'pbm' ->> 'authorization_id', 'discount', (item -> 'pbm' ->> 'discount')::numeric));
      END IF;
    END IF;
    INSERT INTO public.sale_item_discount (economic_group_id, sale_item_id, discount_rule_id, amount)
    SELECT p_group_id, item_id, (r.value ->> 'rule_id')::uuid, (r.value ->> 'amount')::numeric
      FROM pg_catalog.jsonb_array_elements(COALESCE(NULLIF(item -> 'discount_rules', 'null'::jsonb), '[]'::jsonb)) r;
    sale_lines := sale_lines || pg_catalog.jsonb_build_array(pg_catalog.jsonb_build_object(
      'line', (item ->> 'line')::integer, 'product_id', product_row.id,
      'quantity', (item ->> 'quantity')::numeric, 'unit_price', (item ->> 'unit_price')::numeric));

    IF central IS DISTINCT FROM (item ->> 'unit_price')::numeric AND product_row.id IS DISTINCT FROM fee_product THEN
      INSERT INTO public.sale_alert (economic_group_id, branch_id, sale_id, sale_item_id, kind, detail)
      VALUES (p_group_id, p_terminal.branch_id, sale_id, item_id, 'price_divergence',
              pg_catalog.jsonb_build_object('pdv_price', (item ->> 'unit_price')::numeric, 'central_price', central));
    END IF;

    SELECT s.status INTO status_now FROM public.product_branch_status s
     WHERE s.product_id = product_row.id AND s.branch_id = p_terminal.branch_id AND s.deleted_at IS NULL;
    IF product_row.deleted_at IS NOT NULL OR status_now IS DISTINCT FROM 'active' AND status_now IS DISTINCT FROM 'on_order' THEN
      INSERT INTO public.sale_alert (economic_group_id, branch_id, sale_id, sale_item_id, kind, detail)
      VALUES (p_group_id, p_terminal.branch_id, sale_id, item_id, 'product_status',
              pg_catalog.jsonb_build_object('status', COALESCE(status_now, 'unknown'), 'deleted', product_row.deleted_at IS NOT NULL));
    END IF;

    -- Desconto manual (o que passa dos automáticos): regra do produto e limite do operador, com a
    -- liberação feita no PDV.
    -- O desconto do PBM é do programa: não conta como desconto manual.
    manual := (item ->> 'discount')::numeric - COALESCE((item ->> 'auto_discount')::numeric, 0)
              - COALESCE((item -> 'pbm' ->> 'discount')::numeric, 0);
    IF manual > 0 THEN
      line_gross := round((item ->> 'quantity')::numeric * (item ->> 'unit_price')::numeric, 2);
      percent := round(manual * 100 / line_gross, 4);
      SELECT r.value INTO rule_max FROM app.resolve_product_rule('max_discount', product_row.id, p_terminal.branch_id, sale_at) r;
      releaser := NULLIF(item -> 'release' ->> 'supervisor_id', '')::uuid;
      -- Acima da regra do produto: vale se o operador ou o supervisor que liberou pode passar dela.
      IF rule_max IS NOT NULL AND percent > rule_max
         AND NOT app.user_has_permission(operator_id, 'sales.discount_override', p_terminal.branch_id)
         AND NOT (releaser IS NOT NULL AND releaser <> operator_id
                  AND app.user_has_permission(releaser, 'sales.discount_override', p_terminal.branch_id)) THEN
        INSERT INTO public.sale_alert (economic_group_id, branch_id, sale_id, sale_item_id, kind, detail)
        VALUES (p_group_id, p_terminal.branch_id, sale_id, item_id, 'discount_above_rule',
                pg_catalog.jsonb_build_object('percent', percent, 'rule_max', rule_max));
      END IF;
      IF operator_limit IS NOT NULL AND percent > operator_limit THEN
        releaser := NULLIF(item -> 'release' ->> 'supervisor_id', '')::uuid;
        releaser_limit := CASE WHEN releaser IS NOT NULL THEN app.user_limit(releaser, p_terminal.branch_id, 'sale_discount') END;
        IF releaser IS NULL OR releaser = operator_id
           OR NOT EXISTS (SELECT 1 FROM public.user_account u WHERE u.id = releaser AND u.economic_group_id = p_group_id)
           OR (releaser_limit IS NOT NULL AND percent > releaser_limit) THEN
          INSERT INTO public.sale_alert (economic_group_id, branch_id, sale_id, sale_item_id, kind, detail)
          VALUES (p_group_id, p_terminal.branch_id, sale_id, item_id, 'discount_above_limit',
                  pg_catalog.jsonb_build_object('percent', percent, 'operator_limit', operator_limit,
                                                'supervisor_id', releaser, 'supervisor_limit', releaser_limit));
        ELSE
          INSERT INTO public.supervisor_release (
            economic_group_id, branch_id, action, limit_type_id, requested_by, released_by, value, requester_limit,
            releaser_limit, reason, reference_id
          )
          SELECT p_group_id, p_terminal.branch_id, 'sales.discount', t.id, operator_id, releaser, percent, operator_limit,
                 releaser_limit, pg_catalog.btrim(item -> 'release' ->> 'reason'), item_id
            FROM public.limit_type t WHERE t.code = 'sale_discount' AND t.deleted_at IS NULL;
        END IF;
      END IF;
    END IF;

    -- Controlado: registro da dispensação (receita, comprador, lote, farmacêutico) ou alerta.
    IF item -> 'controlled' IS NOT NULL AND item -> 'controlled' <> 'null'::jsonb THEN
      PERFORM app.record_controlled_dispensing(p_terminal, p_group_id, sale_id, item_id, product_row, item, sale_at);
    ELSIF (SELECT cp.controlled_class FROM public.catalog_product cp WHERE cp.id = product_row.catalog_product_id) IS NOT NULL THEN
      INSERT INTO public.sale_alert (economic_group_id, branch_id, sale_id, sale_item_id, kind, detail)
      VALUES (p_group_id, p_terminal.branch_id, sale_id, item_id, 'controlled_missing', '{}'::jsonb);
    END IF;

    -- Venda com estoque negativo liberada (quem vendeu com a permissão ou o supervisor; com ou sem
    -- internet): fica o registro completo, com o saldo da hora.
    IF item -> 'zero_stock_release' ->> 'supervisor_id' IS NOT NULL THEN
      INSERT INTO public.sale_alert (economic_group_id, branch_id, sale_id, sale_item_id, kind, detail)
      VALUES (p_group_id, p_terminal.branch_id, sale_id, item_id, 'offline_zero_stock', pg_catalog.jsonb_build_object(
        'supervisor_id', (item -> 'zero_stock_release' ->> 'supervisor_id')::uuid,
        'supervisor_allowed', app.user_has_permission(
          (item -> 'zero_stock_release' ->> 'supervisor_id')::uuid, 'sales.zero_stock_release', p_terminal.branch_id),
        'minutes_offline', (item -> 'zero_stock_release' ->> 'minutes_offline')::integer,
        'stock', (item -> 'zero_stock_release' ->> 'stock')::numeric
      ));
    END IF;

    -- Taxa de entrega é serviço: não mexe no estoque.
    IF product_row.id IS DISTINCT FROM fee_product THEN
      -- Estoque: o lote do PDV, ou o vencimento mais próximo.
      IF item ->> 'batch_id' IS NOT NULL THEN
        INSERT INTO public.stock_movement (economic_group_id, branch_id, product_id, batch_id, movement_type, quantity, occurred_at, sale_item_id)
        VALUES (p_group_id, p_terminal.branch_id, product_row.id, (item ->> 'batch_id')::uuid, 'sale',
                -(item ->> 'quantity')::numeric, sale_at, item_id);
      ELSIF app.batch_required(product_row.id, p_terminal.branch_id) THEN
        FOR allocation IN SELECT * FROM app.allocate_sale_batches(p_terminal.branch_id, product_row.id, (item ->> 'quantity')::numeric) LOOP
          INSERT INTO public.stock_movement (economic_group_id, branch_id, product_id, batch_id, movement_type, quantity, occurred_at, sale_item_id)
          VALUES (p_group_id, p_terminal.branch_id, product_row.id, allocation.batch_id, 'sale', -allocation.quantity, sale_at, item_id);
        END LOOP;
      ELSE
        INSERT INTO public.stock_movement (economic_group_id, branch_id, product_id, movement_type, quantity, occurred_at, sale_item_id)
        VALUES (p_group_id, p_terminal.branch_id, product_row.id, 'sale', -(item ->> 'quantity')::numeric, sale_at, item_id);
      END IF;
      balance := app.branch_stock_quantity(product_row.id, p_terminal.branch_id);
      IF balance < 0 OR EXISTS (
        SELECT 1 FROM public.stock_balance sb
          JOIN public.stock_movement m ON m.sale_item_id = item_id AND m.batch_id IS NOT DISTINCT FROM sb.batch_id
         WHERE sb.branch_id = p_terminal.branch_id AND sb.product_id = product_row.id AND sb.deleted_at IS NULL AND sb.quantity < 0
      ) THEN
        INSERT INTO public.sale_alert (economic_group_id, branch_id, sale_id, sale_item_id, kind, detail)
        VALUES (p_group_id, p_terminal.branch_id, sale_id, item_id, 'negative_stock', pg_catalog.jsonb_build_object('balance', balance));
      END IF;
    END IF;
  END LOOP;

  -- Descontos automáticos: a central refaz a conta com as regras da hora da venda. Deu mais que o
  -- esperado: a venda vale e fica o alerta.
  expected := app.auto_discounts(p_terminal.branch_id, sale_lines, pg_catalog.jsonb_build_object(
    'at', sale_at,
    'payment_methods', (SELECT pg_catalog.jsonb_agg(p.value ->> 'method') FROM pg_catalog.jsonb_array_elements(p_payload -> 'payments') p),
    'customer_id', buyer_id,
    'agreement_ids', COALESCE((
      SELECT pg_catalog.jsonb_agg(DISTINCT p.value ->> 'agreement_id')
        FROM pg_catalog.jsonb_array_elements(p_payload -> 'payments') p WHERE p.value ->> 'agreement_id' IS NOT NULL
    ), '[]'::jsonb),
    'coupon', p_payload ->> 'coupon'
  ));
  FOR item IN SELECT value FROM pg_catalog.jsonb_array_elements(p_payload -> 'items') LOOP
    auto := COALESCE((item ->> 'auto_discount')::numeric, 0);
    CONTINUE WHEN auto = 0;
    SELECT (e.value ->> 'total_cents')::numeric INTO expected_cents
      FROM pg_catalog.jsonb_array_elements(expected) e WHERE (e.value ->> 'line')::integer = (item ->> 'line')::integer;
    IF auto * 100 > COALESCE(expected_cents, 0) THEN
      INSERT INTO public.sale_alert (economic_group_id, branch_id, sale_id, sale_item_id, kind, detail)
      VALUES (p_group_id, p_terminal.branch_id, sale_id, (item ->> 'id')::uuid, 'auto_discount', pg_catalog.jsonb_build_object(
        'pdv_discount', auto, 'expected_discount', COALESCE(expected_cents, 0) / 100, 'rules', item -> 'discount_rules'));
    END IF;
  END LOOP;

  FOR payment IN SELECT value FROM pg_catalog.jsonb_array_elements(p_payload -> 'payments') LOOP
    INSERT INTO public.sale_payment (
      id, economic_group_id, sale_id, method, amount, change_amount, card_brand, authorization_code, agreement_id,
      agreement_registration, return_id, payment_form_id
    ) VALUES (
      (payment ->> 'id')::uuid, p_group_id, sale_id, payment ->> 'method', (payment ->> 'amount')::numeric,
      COALESCE((payment ->> 'change')::numeric, 0), NULLIF(pg_catalog.btrim(payment ->> 'card_brand'), ''),
      NULLIF(pg_catalog.btrim(payment ->> 'authorization_code'), ''), (payment ->> 'agreement_id')::uuid,
      NULLIF(pg_catalog.btrim(payment ->> 'agreement_registration'), ''), (payment ->> 'return_id')::uuid,
      -- Forma cadastrada: só vale a do grupo e do mesmo tipo. Outra (caixa desatualizado) fica nula;
      -- a venda já aconteceu e não é recusada por isso.
      (SELECT f.id FROM public.payment_form f
        WHERE f.id = (payment ->> 'payment_form_id')::uuid AND f.economic_group_id = p_group_id
          AND f.kind = payment ->> 'method' AND f.deleted_at IS NULL)
    );
    -- Crédito de devolução: da loja, de crédito e com saldo. Senão, a venda vale (já aconteceu) e fica o alerta.
    IF payment ->> 'return_id' IS NOT NULL THEN
      SELECT r.* INTO credit FROM public.sale_return r WHERE r.id = (payment ->> 'return_id')::uuid FOR UPDATE;
      SELECT COALESCE(pg_catalog.sum(sp.amount), 0) INTO credit_used
        FROM public.sale_payment sp WHERE sp.return_id = credit.id AND sp.deleted_at IS NULL;
      credit_problem := CASE
        WHEN credit.branch_id <> p_terminal.branch_id THEN 'other_branch'
        WHEN credit.destination <> 'credit' THEN 'not_credit'
        WHEN credit_used > credit.refund_amount THEN 'balance'
      END;
      IF credit_problem IS NOT NULL THEN
        INSERT INTO public.sale_alert (economic_group_id, branch_id, sale_id, kind, detail)
        VALUES (p_group_id, p_terminal.branch_id, sale_id, 'return_credit', pg_catalog.jsonb_build_object(
          'return_code', credit.code, 'problem', credit_problem, 'amount', (payment ->> 'amount')::numeric,
          'balance', credit.refund_amount - (credit_used - (payment ->> 'amount')::numeric)
        ));
      END IF;
    END IF;
    IF payment ->> 'method' = 'store_credit' THEN
      PERFORM app.credit_record_sale(p_group_id, p_terminal.branch_id, sale_id, buyer_id, sale_at, payment);
    END IF;
    -- Convênio sem o cliente vinculado a ele (ou sem cliente): a venda vale, a retaguarda confere.
    IF payment ->> 'agreement_id' IS NOT NULL AND NOT EXISTS (
      SELECT 1 FROM public.customer_agreement ca
       WHERE ca.customer_id = buyer_id AND ca.agreement_id = (payment ->> 'agreement_id')::uuid AND ca.deleted_at IS NULL
    ) THEN
      INSERT INTO public.sale_alert (economic_group_id, branch_id, sale_id, kind, detail)
      VALUES (p_group_id, p_terminal.branch_id, sale_id, 'agreement_link',
              pg_catalog.jsonb_build_object('agreement_id', payment ->> 'agreement_id'));
    ELSIF payment ->> 'agreement_id' IS NOT NULL AND app.agreement_used(buyer_id, (payment ->> 'agreement_id')::uuid) > (
      SELECT ca.credit_limit FROM public.customer_agreement ca
       WHERE ca.customer_id = buyer_id AND ca.agreement_id = (payment ->> 'agreement_id')::uuid AND ca.deleted_at IS NULL
       ORDER BY ca.created_at DESC LIMIT 1
    ) THEN
      INSERT INTO public.sale_alert (economic_group_id, branch_id, sale_id, kind, detail)
      VALUES (p_group_id, p_terminal.branch_id, sale_id, 'agreement_limit', pg_catalog.jsonb_build_object(
        'agreement_id', payment ->> 'agreement_id', 'amount', (payment ->> 'amount')::numeric,
        'used', app.agreement_used(buyer_id, (payment ->> 'agreement_id')::uuid)));
    END IF;
  END LOOP;
  PERFORM app.cashback_record_sale(p_group_id, p_terminal.branch_id, sale_id, buyer_id, sale_at, p_payload);
END;
$$;

REVOKE ALL ON ALL FUNCTIONS IN SCHEMA app FROM PUBLIC;
GRANT EXECUTE ON FUNCTION
  app.save_payment_form(uuid, jsonb),
  app.list_payment_forms(boolean),
  app.payment_form_history(uuid)
TO farmaerp_app;
