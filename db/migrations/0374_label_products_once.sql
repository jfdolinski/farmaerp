-- Up Migration

-- Etiquetas em lote: a da 0367, que agora calcula o preço e o desconto uma vez por produto. Antes o desconto era
-- refeito para cada campo da etiqueta (nome, preço, percentual...), e mil produtos levavam de 2 a 5 segundos.

CREATE OR REPLACE FUNCTION app.label_products(p_branch_id uuid, p_filter jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_group uuid := app.current_user_group();
  f jsonb := COALESCE(p_filter, '{}'::jsonb);
  v_source text := f ->> 'source';
  v_now timestamptz := pg_catalog.now();
  v_since timestamptz;
  v_from timestamptz;
  v_to timestamptz;
  v_query text;
  v_digits text;
  v_picked jsonb;
  v_branch jsonb;
  v_items jsonb;
BEGIN
  IF p_branch_id IS NULL OR v_group IS NULL OR NOT app.has_permission('products.view', p_branch_id) THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.' USING ERRCODE = 'FA002', DETAIL = 'Etiquetas sem products.view na filial.';
  END IF;
  IF pg_catalog.jsonb_typeof(f) <> 'object' OR v_source IS NULL
     OR v_source NOT IN ('price_changed', 'discount', 'scheduled', 'invoice', 'search', 'ids') THEN
    RAISE EXCEPTION 'O filtro das etiquetas é inválido.' USING ERRCODE = 'FA356', DETAIL = 'Origem dos produtos.';
  END IF;
  BEGIN
    v_since := COALESCE((f ->> 'since')::timestamptz, v_now - interval '7 days');
    v_from := (f ->> 'from')::timestamptz;
    v_to := (f ->> 'to')::timestamptz;
  EXCEPTION WHEN others THEN
    RAISE EXCEPTION 'O filtro das etiquetas é inválido.' USING ERRCODE = 'FA356', DETAIL = 'Data do filtro.';
  END;

  -- v_picked: [{id, at, price, note}] — o produto, o momento em que os valores valem, o preço que
  -- substitui o vigente (só no agendado) e uma observação para a tela.
  IF v_source = 'price_changed' THEN
    SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('id', x.product_id, 'changed_at', x.changed_at) ORDER BY x.changed_at DESC)
      INTO v_picked
      FROM (SELECT pp.product_id, pg_catalog.max(pp.created_at) AS changed_at
              FROM public.product_price pp
             WHERE pp.economic_group_id = v_group AND pp.deleted_at IS NULL AND pp.created_at >= v_since
               AND (pp.branch_id IS NULL OR pp.branch_id = p_branch_id)
             GROUP BY pp.product_id
             ORDER BY 2 DESC
             LIMIT 1001) x;
  ELSIF v_source = 'discount' THEN
    IF COALESCE(f ->> 'mode', 'current') NOT IN ('current', 'starting')
       OR (f ->> 'mode' = 'starting' AND (v_from IS NULL OR v_to IS NULL OR v_to < v_from)) THEN
      RAISE EXCEPTION 'O filtro das etiquetas é inválido.' USING ERRCODE = 'FA356', DETAIL = 'Período dos descontos.';
    END IF;
    -- O desconto pode estar no produto ou num conjunto (família de preço, fabricante, categoria, grupos).
    SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('id', x.product_id, 'at', x.at) ORDER BY x.at DESC, x.product_id)
      INTO v_picked
      FROM (SELECT p.id AS product_id, GREATEST(pg_catalog.min(r.valid_from), v_now) AS at
              FROM public.discount_rule r
              JOIN public.product p ON p.economic_group_id = r.economic_group_id AND p.deleted_at IS NULL
              LEFT JOIN public.catalog_product cp ON cp.id = p.catalog_product_id
              LEFT JOIN public.product_category sub ON sub.id = p.category_id
              LEFT JOIN public.product_category cat ON cat.id = sub.parent_id
              LEFT JOIN public.product_category dep ON dep.id = cat.parent_id
             WHERE r.economic_group_id = v_group AND r.deleted_at IS NULL
               AND r.kind IN ('product', 'promotion', 'buy_x_pay_y', 'quantity')
               AND (NOT p.sold_by_weight OR r.kind NOT IN ('buy_x_pay_y', 'quantity'))
               AND (r.branch_id IS NULL OR r.branch_id = p_branch_id)
               AND CASE r.level
                     WHEN 'product' THEN r.product_id = p.id
                     WHEN 'price_family' THEN r.product_group_id = p.price_family_id
                     WHEN 'pricing_group' THEN r.product_group_id = p.pricing_group_id
                     WHEN 'commission_group' THEN r.product_group_id = p.commission_group_id
                     WHEN 'manufacturer' THEN r.manufacturer_id = cp.manufacturer_id
                     WHEN 'subcategory' THEN r.category_id = sub.id
                     WHEN 'category' THEN r.category_id = cat.id
                     WHEN 'department' THEN r.category_id = dep.id
                     ELSE false
                   END
               AND CASE WHEN f ->> 'mode' = 'starting' THEN r.valid_from >= v_from AND r.valid_from <= v_to
                        ELSE r.valid_from <= v_now AND (r.valid_to IS NULL OR r.valid_to > v_now) END
             GROUP BY p.id
             ORDER BY 2 DESC, 1
             LIMIT 1001) x;
  ELSIF v_source = 'scheduled' THEN
    SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('id', x.product_id, 'price', x.price, 'scheduled_for', x.scheduled_for)
                                ORDER BY x.scheduled_for, x.product_id)
      INTO v_picked
      FROM (SELECT DISTINCT ON (d.product_id) d.product_id, d.price, d.scheduled_for
              FROM public.purchase_price_decision d
             WHERE d.economic_group_id = v_group AND d.branch_id = p_branch_id AND d.deleted_at IS NULL
               AND d.status = 'scheduled' AND d.price IS NOT NULL
             ORDER BY d.product_id, d.scheduled_for, d.created_at DESC
             LIMIT 1001) x;
  ELSIF v_source = 'invoice' THEN
    IF COALESCE(f ->> 'invoiceId', '') !~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' THEN
      RAISE EXCEPTION 'O filtro das etiquetas é inválido.' USING ERRCODE = 'FA356', DETAIL = 'Nota de entrada.';
    END IF;
    SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('id', x.product_id, 'quantity', x.quantity) ORDER BY x.item_number)
      INTO v_picked
      FROM (SELECT it.product_id, pg_catalog.min(it.item_number) AS item_number,
                   pg_catalog.sum(it.quantity * COALESCE(it.posted_fraction, 1)) AS quantity
              FROM public.purchase_invoice_item it
              JOIN public.purchase_invoice i ON i.id = it.invoice_id AND i.deleted_at IS NULL AND i.status = 'posted'
             WHERE it.invoice_id = (f ->> 'invoiceId')::uuid AND i.branch_id = p_branch_id AND it.deleted_at IS NULL
               AND it.product_id IS NOT NULL
             GROUP BY it.product_id
             LIMIT 1001) x;
  ELSIF v_source = 'search' THEN
    v_query := app.normalize_search(pg_catalog.left(COALESCE(f ->> 'query', ''), 100));
    v_digits := pg_catalog.regexp_replace(COALESCE(f ->> 'query', ''), '\D', '', 'g');
    IF pg_catalog.length(COALESCE(v_query, '')) < 2 AND v_digits = '' THEN
      RAISE EXCEPTION 'O filtro das etiquetas é inválido.' USING ERRCODE = 'FA356', DETAIL = 'Busca curta demais.';
    END IF;
    SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('id', x.id) ORDER BY x.display_name, x.id)
      INTO v_picked
      FROM (SELECT p.id, p.display_name
              FROM public.product p
              LEFT JOIN public.catalog_product cp ON cp.id = p.catalog_product_id
             WHERE p.economic_group_id = v_group AND p.deleted_at IS NULL
               AND ((pg_catalog.length(v_query) >= 2 AND (p.search_text || ' ' || COALESCE(cp.search_text, '')) LIKE '%' || pg_catalog.replace(pg_catalog.replace(v_query, '%', ''), '_', '') || '%')
                    OR (v_digits <> '' AND pg_catalog.length(v_digits) <= 15 AND p.code = v_digits::bigint)
                    OR (pg_catalog.length(v_digits) >= 8 AND EXISTS (
                          SELECT 1 FROM public.product_barcode e
                           WHERE e.product_id = p.id AND e.deleted_at IS NULL AND e.code = app.normalize_barcode(v_digits))))
             ORDER BY p.display_name, p.id
             LIMIT 1001) x;
  ELSE
    IF pg_catalog.jsonb_typeof(f -> 'ids') IS DISTINCT FROM 'array' OR pg_catalog.jsonb_array_length(f -> 'ids') > 1000
       OR EXISTS (SELECT 1 FROM pg_catalog.jsonb_array_elements(f -> 'ids') e
                   WHERE pg_catalog.jsonb_typeof(e) <> 'string'
                      OR (e #>> '{}') !~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$') THEN
      RAISE EXCEPTION 'O filtro das etiquetas é inválido.' USING ERRCODE = 'FA356', DETAIL = 'Lista de produtos.';
    END IF;
    SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('id', e #>> '{}')) INTO v_picked
      FROM pg_catalog.jsonb_array_elements(f -> 'ids') e;
  END IF;
  v_picked := COALESCE(v_picked, '[]'::jsonb);
  -- O que é da filial, igual em todas as etiquetas. O WhatsApp é o número conectado (o dela ou o da filial que ela usa).
  SELECT pg_catalog.jsonb_build_object('branch.name', b.name,
           'print.date', pg_catalog.to_char(v_now AT TIME ZONE 'America/Sao_Paulo', 'YYYY-MM-DD'),
           'branch.whatsapp', (SELECT CASE WHEN w.uses_branch_id IS NULL THEN w.phone ELSE o.phone END
                                 FROM public.branch_whatsapp w
                                 LEFT JOIN public.branch_whatsapp o ON o.branch_id = w.uses_branch_id AND o.deleted_at IS NULL
                                WHERE w.branch_id = b.id AND w.deleted_at IS NULL))
    INTO v_branch
    FROM public.branch b WHERE b.id = p_branch_id;

  SELECT COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
           'product_id', y.id, 'code', y.code, 'name', y.display_name, 'barcode', y.barcode,
           'changed_at', y.changed_at, 'scheduled_for', y.scheduled_for, 'invoice_quantity', y.invoice_quantity,
           'current_price', y.current_price, 'discount_name', y.discount ->> 'name',
           'data', v_branch || pg_catalog.jsonb_build_object(
             'product.name', y.display_name, 'product.code', y.code::text, 'product.barcode', y.barcode,
             'product.manufacturer', y.manufacturer, 'product.group', y.grouping, 'product.ncm', y.ncm, 'product.unit', y.unit,
             'product.price', y.price, 'discount.price', (y.discount ->> 'price')::numeric,
             'discount.percent', (y.discount ->> 'percent')::numeric, 'discount.min_quantity', (y.discount ->> 'min_quantity')::integer,
             'discount.valid_until', y.discount ->> 'valid_until', 'product.active_ingredient', y.active_ingredient,
             'product.previous_price', CASE WHEN y.previous_price > y.price THEN y.previous_price END, 'discount.savings', (y.discount ->> 'savings')::numeric,
             'discount.total', (y.discount ->> 'total')::numeric, 'discount.pay_quantity', (y.discount ->> 'pay_quantity')::integer)) ORDER BY y.position), '[]'::jsonb)
    INTO v_items
    -- OFFSET 0: o preço e o desconto saem uma vez por produto; sem ele, o Postgres repetia as funções a cada campo.
    FROM (
      SELECT x.*, app.label_discount(x.id, p_branch_id, x.price, x.at) AS discount
        FROM (
          SELECT p.id, p.code, p.display_name, p.unit, bc.code AS barcode, k.position,
                 COALESCE(m.name, p.own_manufacturer) AS manufacturer, COALESCE(cp.ncm, p.own_ncm) AS ncm, cp.active_ingredient,
                 -- Antes do agendado, o preço de hoje; senão, o que valia antes da última mudança, se foi nos últimos 30 dias.
                 CASE WHEN k.item ->> 'price' IS NOT NULL THEN app.effective_price(p.id, p_branch_id)
                      ELSE (SELECT c.previous_price FROM app.flow_price_change(p.id, p_branch_id) c
                             WHERE c.changed_at >= v_now - interval '30 days') END AS previous_price,
                 COALESCE(tree.subcategory, tree.category, tree.department) AS grouping,
                 app.effective_price(p.id, p_branch_id) AS current_price,
                 COALESCE((k.item ->> 'price')::numeric, app.effective_price(p.id, p_branch_id)) AS price,
                 COALESCE((k.item ->> 'at')::timestamptz, v_now) AS at,
                 (k.item ->> 'changed_at')::timestamptz AS changed_at, (k.item ->> 'scheduled_for')::date AS scheduled_for,
                 (k.item ->> 'quantity')::numeric AS invoice_quantity
            FROM pg_catalog.jsonb_array_elements(v_picked) WITH ORDINALITY AS k(item, position)
            JOIN public.product p ON p.id = (k.item ->> 'id')::uuid AND p.economic_group_id = v_group AND p.deleted_at IS NULL
            LEFT JOIN public.catalog_product cp ON cp.id = p.catalog_product_id
            LEFT JOIN public.catalog_manufacturer m ON m.id = cp.manufacturer_id
            LEFT JOIN public.product_barcode bc ON bc.product_id = p.id AND bc.is_primary AND bc.deleted_at IS NULL
            LEFT JOIN LATERAL (
              SELECT CASE c.level WHEN 1 THEN c.name WHEN 2 THEN up.name ELSE top.name END AS department,
                     CASE c.level WHEN 2 THEN c.name WHEN 3 THEN up.name END AS category,
                     CASE c.level WHEN 3 THEN c.name END AS subcategory
                FROM public.product_category c
                LEFT JOIN public.product_category up ON up.id = c.parent_id
                LEFT JOIN public.product_category top ON top.id = up.parent_id
               WHERE c.id = p.category_id
            ) AS tree ON true
           WHERE k.position <= 1000
          OFFSET 0
        ) x
      OFFSET 0
    ) y;
  RETURN pg_catalog.jsonb_build_object('items', v_items, 'truncated', pg_catalog.jsonb_array_length(v_picked) > 1000);
END;
$function$;

REVOKE ALL ON ALL FUNCTIONS IN SCHEMA app FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.label_products(uuid, jsonb) TO farmaerp_app;
