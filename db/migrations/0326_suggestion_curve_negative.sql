-- Up Migration

-- Sugestão de compra: filtro pela curva ABC da filial e opção de desconsiderar o estoque negativo.

-- A lista da 0323 com os dois filtros novos.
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
  -- A curva é da filial: vale para a linha, não para o produto. 'none' são os sem curva.
  v_curves text[];
  v_ignore_negative boolean := COALESCE((p_filters ->> 'ignoreNegative')::boolean, false);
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

  IF pg_catalog.jsonb_typeof(p_filters -> 'curves') = 'array' AND pg_catalog.jsonb_array_length(p_filters -> 'curves') > 0 THEN
    v_curves := ARRAY(SELECT c.value FROM pg_catalog.jsonb_array_elements_text(p_filters -> 'curves') AS c(value));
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
    -- Com a opção marcada, o estoque negativo conta como zero em qualquer base.
    SELECT f.*, CASE WHEN v_ignore_negative THEN GREATEST(f.stock, 0) ELSE f.stock END + f.incoming AS available, GREATEST(f.minimum, f.maximum, f.financing, f.facing) AS target,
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
     WHERE (m.base_needed + m.requested > 0 OR m.notes > 0 OR (v_basis = 'all' AND NOT m.inactive))
       AND (v_curves IS NULL OR COALESCE((SELECT pa.curve FROM public.product_abc pa
                                           WHERE pa.branch_id = m.branch_id AND pa.product_id = m.product_id AND pa.deleted_at IS NULL), 'none') = ANY (v_curves))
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
    'basis', v_basis, 'from', v_from, 'to', v_to, 'ignoreNegative', v_ignore_negative,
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

-- As caixas da 0322 com a curva de cada filial nas combinações.
CREATE OR REPLACE FUNCTION app.purchase_suggestion_options() RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  group_id uuid := app.current_user_group();
  v_branches uuid[] := app.permitted_branch_ids('purchases.suggest');
  result jsonb;
BEGIN
  IF group_id IS NULL OR pg_catalog.cardinality(v_branches) = 0 THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.'
      USING ERRCODE = 'FA002', DETAIL = 'Filtros da sugestão de compra sem purchases.suggest.';
  END IF;

  WITH item AS MATERIALIZED (
    SELECT p.id, p.category_id, p.commission_group_id, p.pricing_group_id, p.price_family_id,
           pg_catalog.btrim(COALESCE(m.name, p.own_manufacturer, '')) AS manufacturer,
           app.normalize_search(pg_catalog.btrim(COALESCE(m.name, p.own_manufacturer, ''))) AS manufacturer_key
      FROM public.product p
      LEFT JOIN public.catalog_product cp ON cp.id = p.catalog_product_id
      LEFT JOIN public.catalog_manufacturer m ON m.id = cp.manufacturer_id
     WHERE p.economic_group_id = group_id AND p.deleted_at IS NULL AND app.kind_has_stock(p.kind)
  ), sorted_category AS (
    -- A posição de cada opção na lista dela: as combinações apontam para ela e a resposta fica pequena.
    SELECT c.*, (pg_catalog.row_number() OVER (ORDER BY c.name, c.id) - 1)::integer AS pos
      FROM (SELECT c.id, c.name, up.id AS up_id, up.name AS up_name, top.id AS top_id, top.name AS top_name, pg_catalog.count(*) AS products
              FROM item i
              JOIN public.product_category c ON c.id = i.category_id AND c.deleted_at IS NULL
              LEFT JOIN public.product_category up ON up.id = c.parent_id
              LEFT JOIN public.product_category top ON top.id = up.parent_id
             GROUP BY c.id, c.name, up.id, up.name, top.id, top.name) c
  ), sorted_manufacturer AS (
    -- Fabricante é texto: a chave é o nome sem acento nem maiúscula, como na planilha de produtos.
    SELECT m.*, (pg_catalog.row_number() OVER (ORDER BY m.id) - 1)::integer AS pos
      FROM (SELECT i.manufacturer_key AS id, pg_catalog.min(i.manufacturer) AS name, pg_catalog.count(*) AS products
              FROM item i WHERE i.manufacturer_key <> '' GROUP BY 1) m
  ), grouped AS (
    SELECT g.*, (pg_catalog.row_number() OVER (PARTITION BY g.kind ORDER BY g.name, g.id) - 1)::integer AS pos
      FROM (SELECT g.id, g.kind, g.name, pg_catalog.count(*) AS products
              FROM item i
             CROSS JOIN LATERAL (VALUES (i.commission_group_id), (i.pricing_group_id), (i.price_family_id)) AS used(id)
              JOIN public.product_group g ON g.id = used.id AND g.deleted_at IS NULL
             GROUP BY g.id, g.kind, g.name) g
  ), offer AS MATERIALIZED (
    SELECT DISTINCT i.id AS product_id, s.id AS supplier_id, COALESCE(NULLIF(s.trade_name, ''), s.legal_name) AS name
      FROM public.product_supplier ps
      JOIN item i ON i.id = ps.product_id
      JOIN public.supplier s ON s.id = ps.supplier_id AND s.deleted_at IS NULL
     WHERE ps.economic_group_id = group_id AND ps.deleted_at IS NULL
  ), sorted_supplier AS (
    SELECT s.*, (pg_catalog.row_number() OVER (ORDER BY s.name, s.id) - 1)::integer AS pos
      FROM (SELECT f.supplier_id AS id, f.name, pg_catalog.count(*) AS products FROM offer f GROUP BY f.supplier_id, f.name) s
  ), sold_by AS (
    SELECT f.product_id, pg_catalog.array_agg(s.pos ORDER BY s.pos) AS suppliers
      FROM offer f JOIN sorted_supplier s ON s.id = f.supplier_id GROUP BY f.product_id
  ), sorted_branch AS (
    SELECT b.id, b.name, (pg_catalog.row_number() OVER (ORDER BY b.name, b.id) - 1)::integer AS pos
      FROM public.branch b
     WHERE b.id = ANY (v_branches) AND app.branch_group(b.id) = group_id AND b.deleted_at IS NULL
  ), curve_by AS (
    -- A curva do produto em cada filial, num número só: posição da filial × 4 + (A=0, B=1, C=2, D=3).
    SELECT pa.product_id, pg_catalog.array_agg(b.pos * 4 + pg_catalog.ascii(pa.curve) - 65 ORDER BY b.pos) AS curves
      FROM public.product_abc pa JOIN sorted_branch b ON b.id = pa.branch_id
     WHERE pa.deleted_at IS NULL AND pa.curve IS NOT NULL
     GROUP BY pa.product_id
  ), combo AS (
    -- O que existe junto, com quantos produtos: com isto a tela reduz as outras caixas na hora.
    SELECT c.pos AS category, m.pos AS manufacturer, g1.pos AS commission, g2.pos AS pricing, g3.pos AS family,
           COALESCE(b.suppliers, '{}') AS suppliers, COALESCE(k.curves, '{}') AS curves, pg_catalog.count(*) AS products
      FROM item i
      LEFT JOIN sorted_category c ON c.id = i.category_id
      LEFT JOIN sorted_manufacturer m ON m.id = i.manufacturer_key
      LEFT JOIN grouped g1 ON g1.id = i.commission_group_id AND g1.kind = 'commission'
      LEFT JOIN grouped g2 ON g2.id = i.pricing_group_id AND g2.kind = 'pricing'
      LEFT JOIN grouped g3 ON g3.id = i.price_family_id AND g3.kind = 'price_family'
      LEFT JOIN sold_by b ON b.product_id = i.id
      LEFT JOIN curve_by k ON k.product_id = i.id
     GROUP BY 1, 2, 3, 4, 5, 6, 7
  )
  SELECT pg_catalog.jsonb_build_object(
    'branches', COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
               'id', b.id, 'name', b.name, 'canOrder', app.has_permission('purchases.order', b.id),
               'canSeeSales', app.has_permission('sales.view', b.id)) ORDER BY b.pos)
        FROM sorted_branch b), '[]'::jsonb),
    -- A subcategoria leva a categoria e o departamento dela: as três viram caixas.
    'categories', COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('id', c.id, 'name', c.name, 'products', c.products,
                                  'path', NULLIF(pg_catalog.concat_ws(' › ', c.top_name, c.up_name), ''),
                                  'groupId', c.up_id, 'groupName', c.up_name, 'departmentId', c.top_id, 'departmentName', c.top_name) ORDER BY c.pos)
        FROM sorted_category c), '[]'::jsonb),
    'manufacturers', COALESCE((SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('id', m.id, 'name', m.name, 'products', m.products) ORDER BY m.pos)
                                 FROM sorted_manufacturer m), '[]'::jsonb),
    'commissionGroups', COALESCE((SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('id', g.id, 'name', g.name, 'products', g.products) ORDER BY g.pos)
      FROM grouped g WHERE g.kind = 'commission'), '[]'::jsonb),
    'pricingGroups', COALESCE((SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('id', g.id, 'name', g.name, 'products', g.products) ORDER BY g.pos)
      FROM grouped g WHERE g.kind = 'pricing'), '[]'::jsonb),
    'priceFamilies', COALESCE((SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('id', g.id, 'name', g.name, 'products', g.products) ORDER BY g.pos)
      FROM grouped g WHERE g.kind = 'price_family'), '[]'::jsonb),
    'suppliers', COALESCE((SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('id', s.id, 'name', s.name, 'products', s.products) ORDER BY s.pos)
                             FROM sorted_supplier s), '[]'::jsonb),
    -- [produtos, subcategoria, fabricante, comissão, precificação, família, [fornecedores], [curva por filial]], pela posição em cada lista.
    'combos', COALESCE((SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_array(
                               x.products, x.category, x.manufacturer, x.commission, x.pricing, x.family, pg_catalog.to_jsonb(x.suppliers),
                               pg_catalog.to_jsonb(x.curves)))
                          FROM combo x), '[]'::jsonb)
  ) INTO result;
  RETURN result;
END;
$$;

REVOKE ALL ON ALL FUNCTIONS IN SCHEMA app FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.purchase_suggestion_list(jsonb) TO farmaerp_app;
GRANT EXECUTE ON FUNCTION app.purchase_suggestion_options() TO farmaerp_app;
