-- Up Migration

-- Desempenho da descida para o PDV (app.pdv_pull). Numa carga inicial com 30 mil produtos, cada
-- página gastava quase todo o tempo recalculando a lista do que desce, e a maior parte disso em
-- app.pdv_product_in_scope: uma consulta para cada produto da filial, a cada página.
--
-- 1. app.pdv_targets: a regra do produto no escopo passa a ser conferida na própria linha lida
--    (a situação do produto na filial já está ali; só o bloqueado precisa consultar o saldo). É a
--    mesma regra de app.pdv_product_in_scope, que continua existindo para os outros usos; o teste
--    pdv-pull-performance compara as duas, produto por produto.
-- 2. app.pdv_pull: na primeira página, a lista era calculada duas vezes (uma para o total, outra
--    para a página). Agora é calculada uma vez.
--
-- O que desce, a ordem e as páginas não mudam.

CREATE OR REPLACE FUNCTION app.pdv_targets(p_branch_id uuid, p_group_id uuid, p_terminal_id uuid, p_since xid8, p_until xid8)
 RETURNS TABLE(rank integer, id uuid)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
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
       -- A mesma regra de app.pdv_product_in_scope, escrita aqui para não virar uma consulta por
       -- produto: a situação já está na linha lida, e só o bloqueado precisa do saldo.
       AND (s.status IN ('active', 'on_order')
            OR (s.status = 'blocked' AND app.branch_stock_quantity(s.product_id, p_branch_id) > 0))
       AND (SELECT EXISTS (
              SELECT 1 FROM public.branch b
                JOIN public.company c ON c.id = b.company_id AND c.economic_group_id = p_group_id
               WHERE b.id = p_branch_id AND b.deleted_at IS NULL))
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
$function$;

CREATE OR REPLACE FUNCTION app.pdv_pull(p_cursor text, p_until text, p_after text, p_limit integer)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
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
    -- Primeira página: o que desce é calculado uma vez só, para o total e para a página.
    WITH targets AS MATERIALIZED (
      SELECT DISTINCT tg.rank, tg.id
        FROM app.pdv_targets(terminal_row.branch_id, group_id, terminal_row.id, since, until) tg
    )
    SELECT (SELECT pg_catalog.count(*) FROM targets),
           pg_catalog.array_agg(t.rank ORDER BY t.rank, t.id), pg_catalog.array_agg(t.id ORDER BY t.rank, t.id)
      INTO total, page_rank, page_id
      FROM (SELECT targets.rank, targets.id FROM targets ORDER BY targets.rank, targets.id LIMIT p_limit + 1) t;
  ELSE
    SELECT pg_catalog.array_agg(t.rank ORDER BY t.rank, t.id), pg_catalog.array_agg(t.id ORDER BY t.rank, t.id)
      INTO page_rank, page_id
      FROM (
        SELECT DISTINCT tg.rank, tg.id
          FROM app.pdv_targets(terminal_row.branch_id, group_id, terminal_row.id, since, until) tg
         WHERE (tg.rank, tg.id) > (after_rank, after_id)
         ORDER BY tg.rank, tg.id
         LIMIT p_limit + 1
      ) t;
  END IF;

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
$function$;

REVOKE ALL ON ALL FUNCTIONS IN SCHEMA app FROM PUBLIC;
