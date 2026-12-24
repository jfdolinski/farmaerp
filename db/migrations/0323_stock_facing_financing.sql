-- Up Migration

-- Faceamento e financiamento do produto, por filial (pedido de 23/12). Todo produto nasce com mínimo,
-- máximo, faceamento e financiamento em zero: sem linha gravada, vale zero. Na compra o estoque deve
-- chegar ao maior dos quatro; com tudo zerado, o estoque negativo pede o que falta para voltar a zero.
ALTER TABLE product_stock_level
  ADD COLUMN financing integer NOT NULL DEFAULT 0 CONSTRAINT product_stock_level_financing_check CHECK (financing BETWEEN 0 AND 9999999),
  ADD COLUMN facing integer NOT NULL DEFAULT 0 CONSTRAINT product_stock_level_facing_check CHECK (facing BETWEEN 0 AND 9999999);
CREATE OR REPLACE VIEW v_product_stock_level WITH (security_invoker = true) AS SELECT * FROM product_stock_level WHERE deleted_at IS NULL;

-- O histórico ganha o motivo "shelf" (faceamento e financiamento trocados à mão).
ALTER TABLE product_stock_level_event
  ADD COLUMN from_financing integer, ADD COLUMN to_financing integer, ADD COLUMN from_facing integer, ADD COLUMN to_facing integer;
ALTER TABLE product_stock_level_event DROP CONSTRAINT product_stock_level_event_reason_check;
ALTER TABLE product_stock_level_event ADD CONSTRAINT product_stock_level_event_reason_check
  CHECK (reason IN ('save', 'routine', 'lock', 'unlock', 'shelf'));
DROP TRIGGER block_immutable_columns ON product_stock_level_event;
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON product_stock_level_event
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns(
    'economic_group_id', 'branch_id', 'product_id', 'from_minimum', 'from_maximum', 'to_minimum', 'to_maximum', 'reason', 'occurred_at',
    'from_financing', 'to_financing', 'from_facing', 'to_facing');
CREATE OR REPLACE VIEW v_product_stock_level_event WITH (security_invoker = true) AS SELECT * FROM product_stock_level_event WHERE deleted_at IS NULL;

-- Grava o faceamento e o financiamento de até 500 produtos da filial, tudo ou nada:
-- [{productId, financing, facing}]. Quem configura a curva ABC da filial grava. Devolve quantos mudaram.
CREATE FUNCTION app.set_stock_shelf(p_branch_id uuid, p_items jsonb) RETURNS integer
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  group_id uuid := app.branch_group(p_branch_id);
  item jsonb;
  field text;
  changed integer;
BEGIN
  PERFORM app.require_product_abc_manage(p_branch_id);
  IF pg_catalog.jsonb_typeof(p_items) IS DISTINCT FROM 'array' OR pg_catalog.jsonb_array_length(p_items) NOT BETWEEN 1 AND 500 THEN
    RAISE EXCEPTION 'O faceamento ou o financiamento informado é inválido.' USING ERRCODE = 'FA412', DETAIL = 'De 1 a 500 produtos por vez.';
  END IF;
  FOR item IN SELECT value FROM pg_catalog.jsonb_array_elements(p_items) LOOP
    FOREACH field IN ARRAY ARRAY['financing', 'facing'] LOOP
      IF pg_catalog.jsonb_typeof(item -> field) IS DISTINCT FROM 'number' OR (item ->> field) !~ '^\d{1,7}$' THEN
        RAISE EXCEPTION 'O faceamento ou o financiamento informado é inválido.' USING ERRCODE = 'FA412', DETAIL = pg_catalog.format('Campo %s.', field);
      END IF;
    END LOOP;
    IF NOT EXISTS (SELECT 1 FROM public.product p
                    WHERE p.id = (item ->> 'productId')::uuid AND p.deleted_at IS NULL AND p.economic_group_id = group_id) THEN
      RAISE EXCEPTION 'O faceamento ou o financiamento informado é inválido.' USING ERRCODE = 'FA412', DETAIL = pg_catalog.format('product %s.', item ->> 'productId');
    END IF;
  END LOOP;
  IF (SELECT pg_catalog.count(DISTINCT value ->> 'productId') FROM pg_catalog.jsonb_array_elements(p_items)) <> pg_catalog.jsonb_array_length(p_items) THEN
    RAISE EXCEPTION 'O faceamento ou o financiamento informado é inválido.' USING ERRCODE = 'FA412', DETAIL = 'Produto repetido.';
  END IF;

  -- Trava as linhas antes de comparar: o histórico leva o valor de antes desta gravação.
  PERFORM 1 FROM public.product_stock_level l
   WHERE l.branch_id = p_branch_id AND l.deleted_at IS NULL
     AND l.product_id IN (SELECT (value ->> 'productId')::uuid FROM pg_catalog.jsonb_array_elements(p_items))
   ORDER BY l.product_id FOR UPDATE;
  WITH wanted AS (
    SELECT (value ->> 'productId')::uuid AS product_id, (value ->> 'financing')::integer AS financing, (value ->> 'facing')::integer AS facing
      FROM pg_catalog.jsonb_array_elements(p_items)
  ), diff AS MATERIALIZED (
    SELECT w.*, l.id AS level_id, l.minimum, l.maximum, COALESCE(l.financing, 0) AS old_financing, COALESCE(l.facing, 0) AS old_facing
      FROM wanted w
      LEFT JOIN public.product_stock_level l ON l.branch_id = p_branch_id AND l.product_id = w.product_id AND l.deleted_at IS NULL
     WHERE COALESCE(l.financing, 0) <> w.financing OR COALESCE(l.facing, 0) <> w.facing
  ), updated AS (
    UPDATE public.product_stock_level l SET financing = d.financing, facing = d.facing FROM diff d WHERE l.id = d.level_id
  ), inserted AS (
    INSERT INTO public.product_stock_level (economic_group_id, branch_id, product_id, financing, facing)
    SELECT group_id, p_branch_id, d.product_id, d.financing, d.facing FROM diff d WHERE d.level_id IS NULL
  ), logged AS (
    INSERT INTO public.product_stock_level_event (economic_group_id, branch_id, product_id, from_minimum, from_maximum, to_minimum, to_maximum,
                                                  from_financing, to_financing, from_facing, to_facing, reason, occurred_at)
    SELECT group_id, p_branch_id, d.product_id, d.minimum, d.maximum, d.minimum, d.maximum,
           d.old_financing, d.financing, d.old_facing, d.facing, 'shelf', pg_catalog.now()
      FROM diff d
  )
  SELECT pg_catalog.count(*) INTO changed FROM diff;
  RETURN changed;
END;
$$;

-- Cadastro do produto: a função da 0220 com o faceamento e o financiamento; sem cálculo, zero.
DROP FUNCTION app.product_stock_levels(uuid);
CREATE FUNCTION app.product_stock_levels(p_product_id uuid)
RETURNS TABLE (
  branch_id uuid, branch_name text, minimum integer, maximum integer, locked boolean, calculated_minimum integer,
  calculated_maximum integer, average numeric, curve text, min_days smallint, max_days smallint, calculated_at timestamptz,
  stock numeric, can_manage boolean, history jsonb, financing integer, facing integer
)
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT b.id, b.name, COALESCE(l.minimum, 0), COALESCE(l.maximum, 0), COALESCE(l.locked, false), l.calculated_minimum, l.calculated_maximum,
         l.average, l.curve, l.min_days, l.max_days, l.calculated_at,
         (SELECT COALESCE(pg_catalog.sum(sb.quantity), 0) FROM public.stock_balance sb
           WHERE sb.branch_id = b.id AND sb.product_id = p.id AND sb.deleted_at IS NULL),
         app.has_permission('products.abc_manage', b.id),
         COALESCE((
           SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                    'fromMinimum', e.from_minimum, 'fromMaximum', e.from_maximum, 'toMinimum', e.to_minimum,
                    'toMaximum', e.to_maximum, 'reason', e.reason, 'occurredAt', e.occurred_at,
                    'fromFinancing', e.from_financing, 'toFinancing', e.to_financing, 'fromFacing', e.from_facing, 'toFacing', e.to_facing)
                    ORDER BY e.occurred_at DESC, e.id DESC)
             FROM (SELECT * FROM public.product_stock_level_event e
                    WHERE e.product_id = p.id AND e.branch_id = b.id AND e.deleted_at IS NULL
                    ORDER BY e.occurred_at DESC, e.id DESC LIMIT 10) e), '[]'::jsonb),
         COALESCE(l.financing, 0), COALESCE(l.facing, 0)
    FROM public.product p
    JOIN public.branch b ON b.deleted_at IS NULL
    JOIN public.company c ON c.id = b.company_id AND c.economic_group_id = p.economic_group_id
    LEFT JOIN public.product_stock_level l ON l.branch_id = b.id AND l.product_id = p.id AND l.deleted_at IS NULL
   WHERE p.id = p_product_id AND p.deleted_at IS NULL AND p.economic_group_id = app.current_user_group()
     AND app.has_permission('products.view', b.id)
   ORDER BY b.name, b.id
$$;

-- Lista por curva: a função da 0276 com o faceamento e o financiamento; sem cálculo, zero.
DROP FUNCTION app.product_abc_products(uuid, text, text);
CREATE FUNCTION app.product_abc_products(p_branch_id uuid, p_curve text, p_search text DEFAULT NULL::text)
 RETURNS TABLE(product_id uuid, code bigint, name text, category text, curve text, quantity numeric, working_days numeric, monthly_average numeric, calculated_at timestamp with time zone, minimum integer, maximum integer, locked boolean, stock numeric, financing integer, facing integer)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $$
  SELECT p.id, p.code, p.display_name, c.name, a.curve, a.quantity, a.working_days, a.monthly_average, a.calculated_at,
         COALESCE(l.minimum, 0), COALESCE(l.maximum, 0), COALESCE(l.locked, false),
         (SELECT COALESCE(pg_catalog.sum(sb.quantity), 0) FROM public.stock_balance sb
           WHERE sb.branch_id = p_branch_id AND sb.product_id = p.id AND sb.deleted_at IS NULL),
         COALESCE(l.financing, 0), COALESCE(l.facing, 0)
    FROM public.product_abc a
    JOIN public.product p ON p.id = a.product_id AND p.deleted_at IS NULL
    LEFT JOIN public.product_category c ON c.id = p.category_id
    LEFT JOIN public.product_stock_level l ON l.branch_id = a.branch_id AND l.product_id = a.product_id AND l.deleted_at IS NULL
   WHERE a.branch_id = p_branch_id AND a.deleted_at IS NULL AND a.curve IS NOT NULL AND (p_curve IS NULL OR a.curve = p_curve)
     AND a.economic_group_id = app.current_user_group() AND app.has_permission('products.view', p_branch_id)
     AND (NULLIF(pg_catalog.btrim(p_search), '') IS NULL
          OR p.search_text LIKE '%' || app.normalize_search(p_search) || '%'
          OR p.code::text = pg_catalog.btrim(p_search)
          OR EXISTS (SELECT 1 FROM public.product_barcode pb
                      WHERE pb.product_id = p.id AND pb.deleted_at IS NULL AND pb.code = app.normalize_barcode(pg_catalog.btrim(p_search))))
   ORDER BY a.monthly_average DESC, p.display_name, p.id
   LIMIT 500
$$;

-- Sugestão de compra: a função da 0322 com a conta pelo maior dos quatro valores e a coluna que decidiu.
CREATE OR REPLACE FUNCTION app.purchase_suggestion_list(p_filters jsonb) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  row_limit CONSTANT integer := 1000;
  group_id uuid := app.current_user_group();
  v_branches uuid[] := app.jsonb_uuids(p_filters -> 'branches');
  v_basis text := COALESCE(p_filters ->> 'basis', 'minimum');
  v_today date := (pg_catalog.now() AT TIME ZONE 'America/Sao_Paulo')::date;
  v_to date := COALESCE((p_filters ->> 'to')::date, v_today);
  v_from date := COALESCE((p_filters ->> 'from')::date, v_to - 29);
  v_categories uuid[] := app.jsonb_uuids(p_filters -> 'categories');
  v_commission uuid[] := app.jsonb_uuids(p_filters -> 'commissionGroups');
  v_pricing uuid[] := app.jsonb_uuids(p_filters -> 'pricingGroups');
  v_families uuid[] := app.jsonb_uuids(p_filters -> 'priceFamilies');
  v_suppliers uuid[] := app.jsonb_uuids(p_filters -> 'suppliers');
  v_manufacturers text[];
  v_raw text := pg_catalog.btrim(COALESCE(p_filters ->> 'q', ''));
  v_patterns text[] := app.search_patterns(p_filters ->> 'q');
  v_sales_branches uuid[];
  v_stock_branches uuid[];
  result jsonb;
BEGIN
  IF v_branches IS NULL OR group_id IS NULL
     OR EXISTS (SELECT 1 FROM pg_catalog.unnest(v_branches) AS b(id)
                 WHERE app.branch_group(b.id) IS DISTINCT FROM group_id OR NOT app.has_permission('purchases.suggest', b.id)) THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.'
      USING ERRCODE = 'FA002', DETAIL = 'Sugestão de compra sem purchases.suggest em alguma das filiais.';
  END IF;
  v_sales_branches := ARRAY(SELECT DISTINCT b.id FROM pg_catalog.unnest(v_branches) AS b(id) WHERE app.has_permission('sales.view', b.id));
  -- Comprar pelo vendido sem ver as vendas sugeriria zero para tudo: melhor recusar do que enganar.
  IF v_basis = 'sales' AND EXISTS (SELECT 1 FROM pg_catalog.unnest(v_branches) AS b(id) WHERE b.id <> ALL (v_sales_branches)) THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.'
      USING ERRCODE = 'FA002', DETAIL = 'Sugestão de compra pelas vendas sem sales.view em alguma das filiais.';
  END IF;
  v_stock_branches := app.permitted_branch_ids('products.view');
  IF pg_catalog.jsonb_typeof(p_filters -> 'manufacturers') = 'array' AND pg_catalog.jsonb_array_length(p_filters -> 'manufacturers') > 0 THEN
    v_manufacturers := ARRAY(SELECT app.normalize_search(pg_catalog.btrim(m.value))
                               FROM pg_catalog.jsonb_array_elements_text(p_filters -> 'manufacturers') AS m(value));
  END IF;

  WITH area AS MATERIALIZED (
    SELECT b.id, b.name, app.sees_request_customers(b.id) AS sees_customers
      FROM public.branch b WHERE b.id = ANY (v_branches)
  ), scope AS MATERIALIZED (
    SELECT p.id
      FROM public.product p
      LEFT JOIN public.catalog_product cp ON cp.id = p.catalog_product_id
      LEFT JOIN public.catalog_manufacturer m ON m.id = cp.manufacturer_id
     WHERE p.economic_group_id = group_id AND p.deleted_at IS NULL AND app.kind_has_stock(p.kind)
       AND (v_categories IS NULL OR p.category_id = ANY (v_categories))
       AND (v_commission IS NULL OR p.commission_group_id = ANY (v_commission))
       AND (v_pricing IS NULL OR p.pricing_group_id = ANY (v_pricing))
       AND (v_families IS NULL OR p.price_family_id = ANY (v_families))
       AND (v_manufacturers IS NULL
            OR app.normalize_search(pg_catalog.btrim(COALESCE(m.name, p.own_manufacturer, ''))) = ANY (v_manufacturers))
       -- Só quem tem o código do fornecedor cadastrado; vários códigos não repetem o produto.
       AND (v_suppliers IS NULL OR EXISTS (SELECT 1 FROM public.product_supplier ps
                                            WHERE ps.product_id = p.id AND ps.supplier_id = ANY (v_suppliers) AND ps.deleted_at IS NULL))
       AND (v_raw = ''
            OR (p.search_text || ' ' || COALESCE(cp.search_text, '')) LIKE ALL (v_patterns)
            OR p.code::text = v_raw
            OR EXISTS (SELECT 1 FROM public.product_barcode pb
                        WHERE pb.product_id = p.id AND pb.deleted_at IS NULL AND pb.code = app.normalize_barcode(v_raw)))
  ), facts AS (
    -- Tudo empilhado e somado por filial e produto: uma passada só, sem depender de estatística em dia.
    SELECT f.branch_id, f.product_id, pg_catalog.sum(f.stock) AS stock, pg_catalog.sum(f.incoming) AS incoming,
           pg_catalog.sum(f.ordered) AS ordered, pg_catalog.sum(f.sold) AS sold, COALESCE(pg_catalog.max(f.minimum), 0) AS minimum,
           COALESCE(pg_catalog.max(f.maximum), 0) AS maximum, COALESCE(pg_catalog.max(f.financing), 0) AS financing,
           COALESCE(pg_catalog.max(f.facing), 0) AS facing, pg_catalog.bool_or(f.locked) AS locked, pg_catalog.bool_or(f.inactive) AS inactive,
           pg_catalog.sum(f.requested) AS requested, pg_catalog.sum(f.customer_orders) AS customer_orders, pg_catalog.sum(f.notes) AS notes
      FROM (
        SELECT a.id AS branch_id, s.id AS product_id, 0::numeric AS stock, 0::numeric AS incoming, 0::numeric AS ordered, 0::numeric AS sold,
               NULL::numeric AS minimum, NULL::numeric AS maximum, false AS locked, false AS inactive,
               0::numeric AS requested, 0 AS customer_orders, 0 AS notes, true AS wanted,
               NULL::numeric AS financing, NULL::numeric AS facing
          FROM scope s CROSS JOIN area a
        UNION ALL
        SELECT sb.branch_id, sb.product_id, sb.quantity, 0, 0, 0, NULL, NULL, false, false, 0, 0, 0, false, NULL, NULL
          FROM public.stock_balance sb WHERE sb.branch_id = ANY (v_branches) AND sb.deleted_at IS NULL
        UNION ALL
        SELECT w.branch_id, w.product_id, 0, w.incoming, w.ordered, 0, NULL, NULL, false, false, 0, 0, 0, false, NULL, NULL
          FROM app.purchase_incoming_by_product(v_branches) w
        UNION ALL
        SELECT v.id, q.product_id, 0, 0, 0, q.quantity, NULL, NULL, false, false, 0, 0, 0, false, NULL, NULL
          FROM (SELECT DISTINCT u.id FROM pg_catalog.unnest(v_sales_branches) AS u(id)) v
         CROSS JOIN LATERAL app.product_abc_quantities(v.id, v_from, v_to) q
        UNION ALL
        SELECT l.branch_id, l.product_id, 0, 0, 0, 0, l.minimum, l.maximum, COALESCE(l.locked, false), false, 0, 0, 0, false,
               l.financing, l.facing
          FROM public.product_stock_level l
         WHERE l.branch_id = ANY (v_branches) AND l.deleted_at IS NULL
        UNION ALL
        SELECT st.branch_id, st.product_id, 0, 0, 0, 0, NULL, NULL, false, true, 0, 0, 0, false, NULL, NULL
          FROM public.product_branch_status st
         WHERE st.branch_id = ANY (v_branches) AND st.deleted_at IS NULL AND st.status <> 'active'
        UNION ALL
        SELECT r.branch_id, r.product_id, 0, 0, 0, 0, NULL, NULL, false, false,
               CASE WHEN r.kind = 'customer_order' THEN COALESCE(r.quantity, 0) ELSE 0 END,
               CASE WHEN r.kind = 'customer_order' THEN 1 ELSE 0 END, CASE WHEN r.kind = 'note' THEN 1 ELSE 0 END, false, NULL, NULL
          FROM public.purchase_request r
         WHERE r.branch_id = ANY (v_branches) AND r.deleted_at IS NULL AND r.status = 'open'
      ) f
     GROUP BY f.branch_id, f.product_id
    HAVING pg_catalog.bool_or(f.wanted)
  ), aimed AS (
    -- Até onde o estoque deve chegar: o maior dos quatro valores. Quem está no mínimo ou no faceamento entra.
    SELECT f.*, f.stock + f.incoming AS available, GREATEST(f.minimum, f.maximum, f.financing, f.facing) AS target,
           GREATEST(f.minimum, f.facing) AS entry
      FROM facts f
  ), measured AS (
    SELECT f.*,
           CASE
             WHEN f.inactive THEN 0
             -- Só entra o que vendeu no período. Vale o maior: repor o vendido ou tirar o estoque do negativo.
             WHEN v_basis = 'sales' AND f.sold <= 0 THEN 0
             WHEN v_basis = 'sales' THEN GREATEST(f.sold - (GREATEST(f.stock, 0) + f.incoming), -f.available, 0)
             WHEN v_basis = 'maximum' OR f.available <= f.entry THEN GREATEST(f.target - f.available, 0)
             ELSE 0
           END AS base_needed
      FROM aimed f
  ), due AS MATERIALIZED (
    SELECT m.*, m.base_needed + m.requested AS needed
      FROM measured m
     WHERE m.base_needed + m.requested > 0 OR m.notes > 0 OR (v_basis = 'all' AND NOT m.inactive)
  ), chosen AS MATERIALIZED (
    SELECT d.*, p.code, p.category_id, p.display_name AS name, p.fraction_quantity, a.name AS branch_name, a.sees_customers
      FROM due d
      JOIN public.product p ON p.id = d.product_id
      JOIN area a ON a.id = d.branch_id
     ORDER BY d.needed > 0 DESC, d.notes > 0 DESC, p.display_name, p.id, a.name, a.id
     LIMIT row_limit
  ), bought AS (
    SELECT c.*, last.supplier_id AS last_supplier_id, last.supplier_name AS last_supplier_name, last.supplier_code AS last_supplier_code,
           last.entry_cost AS last_cost, last.created_at AS last_purchase_at, last.pack AS last_pack
      FROM chosen c
      LEFT JOIN LATERAL (
        SELECT i.supplier_id, COALESCE(NULLIF(s.trade_name, ''), s.legal_name) AS supplier_name, it.supplier_code, pc.entry_cost, pc.created_at,
               app.effective_fraction(it.product_id, it.barcode_id, it.product_supplier_id) AS pack
          FROM public.product_cost pc
          JOIN public.purchase_invoice_item it ON it.id = pc.purchase_invoice_item_id
          JOIN public.purchase_invoice i ON i.id = it.invoice_id
          JOIN public.supplier s ON s.id = i.supplier_id
         WHERE pc.product_id = c.product_id AND pc.branch_id = c.branch_id AND pc.deleted_at IS NULL AND pc.reversal_of IS NULL
           AND NOT EXISTS (SELECT 1 FROM public.product_cost r WHERE r.reversal_of = pc.id AND r.deleted_at IS NULL)
         ORDER BY pc.created_at DESC, pc.id DESC LIMIT 1
      ) last ON true
  ), offered AS (
    -- Os fornecedores que servem para a linha: o da última compra e os que têm o código cadastrado; com
    -- filtro, só os marcados. A embalagem muda com o fornecedor, então a quantidade já vem para cada um.
    SELECT b.*, COALESCE((
             SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                      'id', o.id, 'name', o.name, 'code', o.code, 'pack', o.pack,
                      'packs', pg_catalog.ceil(b.needed / o.pack), 'suggested', pg_catalog.ceil(b.needed / o.pack) * o.pack) ORDER BY o.name, o.id)
               FROM (
                 SELECT b.last_supplier_id AS id, b.last_supplier_name AS name, b.last_supplier_code AS code, b.last_pack AS pack
                  WHERE b.last_supplier_id IS NOT NULL
                 UNION ALL
                 SELECT link.supplier_id, link.name, link.supplier_code, app.effective_fraction(b.product_id, NULL, link.id)
                   FROM (SELECT DISTINCT ON (ps.supplier_id) ps.supplier_id, ps.id, ps.supplier_code,
                                COALESCE(NULLIF(s.trade_name, ''), s.legal_name) AS name
                           FROM public.product_supplier ps
                           JOIN public.supplier s ON s.id = ps.supplier_id AND s.deleted_at IS NULL
                          WHERE ps.product_id = b.product_id AND ps.deleted_at IS NULL
                          ORDER BY ps.supplier_id, ps.updated_at DESC, ps.id DESC) link
                  WHERE link.supplier_id IS DISTINCT FROM b.last_supplier_id
               ) o
              WHERE v_suppliers IS NULL OR o.id = ANY (v_suppliers)), '[]'::jsonb) AS suppliers
      FROM bought b
  )
  SELECT pg_catalog.jsonb_build_object(
    'basis', v_basis, 'from', v_from, 'to', v_to,
    'total', (SELECT pg_catalog.count(*) FROM due),
    'products', (SELECT pg_catalog.count(DISTINCT d.product_id) FROM due d),
    'lines', COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
               'productId', o.product_id, 'branchId', o.branch_id, 'branchName', o.branch_name,
               'code', o.code, 'name', o.name, 'curve', pa.curve, 'categoryId', o.category_id,
               'manufacturer', (SELECT NULLIF(pg_catalog.btrim(COALESCE(m.name, p.own_manufacturer, '')), '')
                                  FROM public.product p
                                  LEFT JOIN public.catalog_product cp ON cp.id = p.catalog_product_id
                                  LEFT JOIN public.catalog_manufacturer m ON m.id = cp.manufacturer_id
                                 WHERE p.id = o.product_id),
               'barcode', (SELECT pb.code FROM public.product_barcode pb
                            WHERE pb.product_id = o.product_id AND pb.deleted_at IS NULL
                            ORDER BY pb.is_primary DESC, pb.is_internal, pb.created_at, pb.id LIMIT 1),
               'stock', o.stock, 'incoming', o.incoming, 'ordered', o.ordered,
               'drafted', (SELECT COALESCE(pg_catalog.sum(oi.quantity), 0)
                             FROM public.purchase_order_item oi
                             JOIN public.purchase_order po ON po.id = oi.order_id AND po.deleted_at IS NULL AND po.status = 'draft'
                            WHERE oi.product_id = o.product_id AND oi.branch_id = o.branch_id AND oi.deleted_at IS NULL),
               -- Vazio para quem não vê as vendas da filial.
               'sold', CASE WHEN o.branch_id = ANY (v_sales_branches) THEN o.sold END,
               'minimum', o.minimum, 'maximum', o.maximum, 'financing', o.financing, 'facing', o.facing, 'locked', o.locked,
               -- A coluna que decidiu a quantidade, para a tela destacar; no empate, a primeira desta ordem.
               'decidedBy', CASE
                 WHEN o.base_needed <= 0 THEN NULL
                 WHEN v_basis = 'sales' THEN CASE WHEN o.sold - (GREATEST(o.stock, 0) + o.incoming) >= -o.available THEN 'sold' ELSE 'stock' END
                 WHEN o.target = 0 THEN 'stock'
                 WHEN o.target = o.maximum THEN 'maximum'
                 WHEN o.target = o.facing THEN 'facing'
                 ELSE 'financing' END,
               'baseNeeded', o.base_needed, 'requested', o.requested, 'customerOrders', o.customer_orders, 'notes', o.notes,
               'requests', COALESCE((
                 SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                          'id', r.id, 'kind', r.kind, 'quantity', r.quantity, 'customerName', CASE WHEN o.sees_customers THEN cu.name END,
                          'note', r.note, 'requestedBy', u.name, 'createdAt', r.created_at) ORDER BY r.kind, r.created_at, r.id)
                   FROM public.purchase_request r
                   LEFT JOIN public.customer cu ON cu.id = r.customer_id
                   LEFT JOIN public.user_account u ON u.id = r.requested_by
                  WHERE o.customer_orders + o.notes > 0
                    AND r.product_id = o.product_id AND r.branch_id = o.branch_id AND r.deleted_at IS NULL AND r.status = 'open'), '[]'::jsonb),
               'needed', o.needed,
               -- Sem fornecedor escolhido: a embalagem do produto.
               'pack', o.fraction_quantity, 'packs', pg_catalog.ceil(o.needed / o.fraction_quantity),
               'suggested', pg_catalog.ceil(o.needed / o.fraction_quantity) * o.fraction_quantity,
               'suppliers', o.suppliers,
               -- O da última compra quando serve; com filtro, senão o primeiro por nome.
               'supplierId', CASE
                 WHEN o.last_supplier_id IS NOT NULL AND (v_suppliers IS NULL OR o.last_supplier_id = ANY (v_suppliers)) THEN o.last_supplier_id
                 WHEN v_suppliers IS NOT NULL THEN (o.suppliers -> 0 ->> 'id')::uuid END,
               'lastSupplierName', o.last_supplier_name, 'lastCost', o.last_cost, 'lastPurchaseAt', o.last_purchase_at,
               'surplus', COALESCE((
                 SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('branchId', x.branch_id, 'branchName', x.branch_name, 'quantity', x.surplus)
                                             ORDER BY x.surplus DESC, x.branch_name)
                   FROM (SELECT ob.id AS branch_id, ob.name AS branch_name,
                                (SELECT COALESCE(pg_catalog.sum(sb.quantity), 0) FROM public.stock_balance sb
                                  WHERE sb.branch_id = ob.id AND sb.product_id = o.product_id AND sb.deleted_at IS NULL)
                                - GREATEST(ol.maximum, ol.financing, ol.facing) AS surplus
                           FROM public.product_stock_level ol
                           JOIN public.branch ob ON ob.id = ol.branch_id AND ob.deleted_at IS NULL
                          WHERE ol.product_id = o.product_id AND ol.branch_id <> o.branch_id AND ol.deleted_at IS NULL
                            AND ol.maximum IS NOT NULL AND ol.economic_group_id = group_id AND ol.branch_id = ANY (v_stock_branches)
                        ) x WHERE x.surplus > 0), '[]'::jsonb)
             ) ORDER BY o.name, o.product_id, o.branch_name, o.branch_id)
        FROM offered o
        LEFT JOIN public.product_abc pa ON pa.branch_id = o.branch_id AND pa.product_id = o.product_id AND pa.deleted_at IS NULL
    ), '[]'::jsonb)
  ) INTO result;
  RETURN result;
END;
$$;

REVOKE ALL ON ALL FUNCTIONS IN SCHEMA app FROM PUBLIC;
GRANT EXECUTE ON FUNCTION
  app.set_stock_shelf(uuid, jsonb),
  app.product_stock_levels(uuid),
  app.product_abc_products(uuid, text, text),
  app.purchase_suggestion_list(jsonb)
TO farmaerp_app;
