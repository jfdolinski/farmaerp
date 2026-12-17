-- Etiquetas (entrega 2): emissão. A retaguarda puxa os produtos por um filtro (preços alterados,
-- descontos cadastrados, preços agendados, nota de entrada ou busca avulsa), a pessoa escolhe o
-- modelo e imprime pelo navegador. O banco devolve cada produto já com os valores dos campos da
-- etiqueta na filial escolhida e registra cada emissão.
-- Quem emite: products.view na filial.

-- Emissão de etiquetas: quem, quando, com qual modelo e quais produtos (com o preço que saiu).
CREATE TABLE label_print (
  id uuid PRIMARY KEY DEFAULT uuidv7(),
  economic_group_id uuid NOT NULL REFERENCES economic_group (id),
  branch_id uuid NOT NULL REFERENCES branch (id),
  template_id uuid NOT NULL REFERENCES label_template (id),
  user_id uuid NOT NULL REFERENCES user_account (id),
  label_count integer NOT NULL CONSTRAINT label_print_label_count_check CHECK (label_count BETWEEN 1 AND 20000),
  -- [{product_id, quantity, price, discount_price}]
  items jsonb NOT NULL CONSTRAINT label_print_items_check CHECK (
    jsonb_typeof(items) = 'array' AND jsonb_array_length(items) BETWEEN 1 AND 2000),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz,
  version bigint NOT NULL DEFAULT 1,
  updated_by uuid,
  trace_id uuid
);
CREATE INDEX label_print_branch_idx ON label_print (branch_id, created_at DESC);
CREATE INDEX label_print_template_id_idx ON label_print (template_id);
CREATE INDEX label_print_user_id_idx ON label_print (user_id);
CALL app.apply_table_standard('public.label_print');
CREATE TRIGGER block_immutable_columns BEFORE UPDATE ON label_print
  FOR EACH ROW EXECUTE FUNCTION app.block_immutable_columns(
    'economic_group_id', 'branch_id', 'template_id', 'user_id', 'label_count', 'items', 'created_at');
CREATE POLICY label_print_select ON label_print FOR SELECT TO farmaerp_app
  USING (economic_group_id = (SELECT app.current_user_group())
         AND branch_id = ANY ((SELECT app.permitted_branch_ids('products.view'))::uuid[]));
CREATE VIEW v_label_print WITH (security_invoker = true) AS SELECT * FROM label_print WHERE deleted_at IS NULL;

-- Melhor desconto do produto na filial em um momento: o de menor preço final por unidade entre os
-- descontos por produto, promoção, leve X pague Y e por quantidade (os mesmos que a ficha do
-- produto mostra). Nulo quando não há desconto ou o produto não tem preço.
--   price: preço da unidade com o desconto; percent: quanto isso representa sobre o preço cheio;
--   min_quantity: a partir de quantas unidades vale (leve X: X; por quantidade: a quantidade mínima).
CREATE FUNCTION app.label_discount(p_product_id uuid, p_branch_id uuid, p_price numeric, p_at timestamptz) RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT pg_catalog.jsonb_build_object(
           'name', x.name, 'price', x.final, 'percent', pg_catalog.round((1 - x.final / p_price) * 100, 2),
           'min_quantity', x.min_quantity, 'valid_until', x.valid_until)
    FROM (
      SELECT d ->> 'name' AS name,
             pg_catalog.round(CASE
               WHEN d ->> 'kind' = 'buy_x_pay_y' THEN p_price * (d ->> 'pay_quantity')::numeric / (d ->> 'buy_quantity')::numeric
               WHEN d ->> 'promo_price' IS NOT NULL THEN (d ->> 'promo_price')::numeric
               ELSE p_price * (1 - COALESCE((d ->> 'percent')::numeric, 0) / 100)
             END, 2) AS final,
             CASE WHEN d ->> 'kind' = 'buy_x_pay_y' THEN (d ->> 'buy_quantity')::integer
                  ELSE GREATEST(COALESCE((d ->> 'min_quantity')::integer, 1), 1) END AS min_quantity,
             -- O desconto vale até o instante anterior ao fim: a etiqueta mostra o último dia (Brasília).
             ((d ->> 'valid_to')::timestamptz - interval '1 second') AT TIME ZONE 'America/Sao_Paulo' AS valid_until_at,
             pg_catalog.to_char(((d ->> 'valid_to')::timestamptz - interval '1 second') AT TIME ZONE 'America/Sao_Paulo', 'YYYY-MM-DD') AS valid_until
        FROM pg_catalog.jsonb_array_elements(app.product_promotions_at(p_product_id, p_branch_id, p_at)) AS d
    ) x
   WHERE p_price > 0 AND x.final > 0 AND x.final < p_price
   ORDER BY x.final, x.min_quantity, x.valid_until_at NULLS LAST, x.name
   LIMIT 1
$$;

-- Notas de entrada lançadas da filial nos últimos 60 dias, para puxar os produtos de uma delas.
CREATE FUNCTION app.label_invoices(p_branch_id uuid) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF p_branch_id IS NULL OR NOT app.has_permission('products.view', p_branch_id) THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.' USING ERRCODE = 'FA002', DETAIL = 'Etiquetas sem products.view na filial.';
  END IF;
  RETURN COALESCE((
    SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
             'id', x.id, 'number', x.number, 'emitter_name', x.emitter_name, 'issued_at', x.issued_at) ORDER BY x.issued_at DESC, x.id DESC)
      FROM (SELECT i.id, i.number, i.emitter_name, i.issued_at
              FROM public.purchase_invoice i
             WHERE i.branch_id = p_branch_id AND i.deleted_at IS NULL AND i.status = 'posted'
               AND i.issued_at > pg_catalog.now() - interval '60 days'
             ORDER BY i.issued_at DESC, i.id DESC
             LIMIT 100) x), '[]'::jsonb);
END;
$$;

-- Produtos para a etiqueta, na filial. p_filter.source escolhe de onde vêm:
--   price_changed  preço de venda alterado (rede ou filial) desde `since` (padrão: 7 dias)
--   discount       com desconto cadastrado (no produto ou num conjunto dele): vigente agora (`mode` current, o padrão) ou que começa
--                  entre `from` e `to` (`mode` starting)
--   scheduled      com preço agendado pela conferência de preços da nota (a etiqueta sai com o preço novo)
--   invoice        itens de uma nota de entrada lançada (`invoiceId`)
--   search         busca avulsa por nome, código ou código de barras (`query`)
--   ids            a lista `ids` (para atualizar os valores na hora de imprimir)
-- Devolve {items: [...], truncated}: no máximo 1000 produtos, com os campos da etiqueta em `data`.
CREATE FUNCTION app.label_products(p_branch_id uuid, p_filter jsonb) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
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
                           WHERE e.product_id = p.id AND e.deleted_at IS NULL AND e.code = v_digits)))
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

  SELECT COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
           'product_id', y.id, 'code', y.code, 'name', y.display_name, 'barcode', y.barcode,
           'changed_at', y.changed_at, 'scheduled_for', y.scheduled_for, 'invoice_quantity', y.invoice_quantity,
           'current_price', y.current_price, 'discount_name', y.discount ->> 'name',
           'data', pg_catalog.jsonb_build_object(
             'product.name', y.display_name, 'product.code', y.code::text, 'product.barcode', y.barcode,
             'product.manufacturer', y.manufacturer, 'product.group', y.grouping, 'product.ncm', y.ncm, 'product.unit', y.unit,
             'product.price', y.price, 'discount.price', (y.discount ->> 'price')::numeric,
             'discount.percent', (y.discount ->> 'percent')::numeric, 'discount.min_quantity', (y.discount ->> 'min_quantity')::integer,
             'discount.valid_until', y.discount ->> 'valid_until')) ORDER BY y.position), '[]'::jsonb)
    INTO v_items
    FROM (
      SELECT x.*, app.label_discount(x.id, p_branch_id, x.price, x.at) AS discount
        FROM (
          SELECT p.id, p.code, p.display_name, p.unit, bc.code AS barcode, k.position,
                 COALESCE(m.name, p.own_manufacturer) AS manufacturer, COALESCE(cp.ncm, p.own_ncm) AS ncm,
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
        ) x
    ) y;
  RETURN pg_catalog.jsonb_build_object('items', v_items, 'truncated', pg_catalog.jsonb_array_length(v_picked) > 1000);
END;
$$;

-- Registra uma emissão. p_items: [{productId, quantity}]; o preço e o preço com desconto que
-- saíram na etiqueta são lidos aqui, na hora, para o histórico.
CREATE FUNCTION app.record_label_print(p_branch_id uuid, p_template_id uuid, p_items jsonb) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_group uuid := app.current_user_group();
  v_items jsonb;
  v_count bigint;
  v_id uuid;
BEGIN
  IF p_branch_id IS NULL OR v_group IS NULL OR NOT app.has_permission('products.view', p_branch_id) THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.' USING ERRCODE = 'FA002', DETAIL = 'Etiquetas sem products.view na filial.';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.label_template t
                  WHERE t.id = p_template_id AND t.economic_group_id = v_group AND t.deleted_at IS NULL) THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.' USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('label_template %s.', p_template_id);
  END IF;
  IF pg_catalog.jsonb_typeof(p_items) IS DISTINCT FROM 'array' OR pg_catalog.jsonb_array_length(p_items) NOT BETWEEN 1 AND 2000
     OR EXISTS (SELECT 1 FROM pg_catalog.jsonb_array_elements(p_items) e
                 WHERE pg_catalog.jsonb_typeof(e) <> 'object'
                    OR COALESCE(e ->> 'productId', '') !~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
                    OR pg_catalog.jsonb_typeof(e -> 'quantity') IS DISTINCT FROM 'number'
                    OR (e ->> 'quantity')::numeric NOT BETWEEN 1 AND 999
                    OR (e ->> 'quantity')::numeric <> pg_catalog.trunc((e ->> 'quantity')::numeric)) THEN
    RAISE EXCEPTION 'A lista de etiquetas é inválida.' USING ERRCODE = 'FA357', DETAIL = 'Produtos ou quantidades.';
  END IF;
  SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
           'product_id', p.id, 'quantity', (e ->> 'quantity')::integer, 'price', x.price,
           'discount_price', (app.label_discount(p.id, p_branch_id, x.price, pg_catalog.now()) ->> 'price')::numeric) ORDER BY k),
         pg_catalog.sum((e ->> 'quantity')::integer)
    INTO v_items, v_count
    FROM pg_catalog.jsonb_array_elements(p_items) WITH ORDINALITY AS t(e, k)
    JOIN public.product p ON p.id = (e ->> 'productId')::uuid AND p.economic_group_id = v_group AND p.deleted_at IS NULL
    CROSS JOIN LATERAL (SELECT app.effective_price(p.id, p_branch_id) AS price) x;
  IF v_items IS NULL OR pg_catalog.jsonb_array_length(v_items) <> pg_catalog.jsonb_array_length(p_items) OR v_count > 20000 THEN
    RAISE EXCEPTION 'A lista de etiquetas é inválida.' USING ERRCODE = 'FA357', DETAIL = 'Produto fora do grupo ou etiquetas demais.';
  END IF;
  INSERT INTO public.label_print (economic_group_id, branch_id, template_id, user_id, label_count, items)
  VALUES (v_group, p_branch_id, p_template_id, app.current_user_id(), v_count, v_items)
  RETURNING id INTO v_id;
  RETURN v_id;
END;
$$;

-- Últimas emissões das filiais que a pessoa vê, para o histórico.
CREATE FUNCTION app.label_prints(p_branch_id uuid DEFAULT NULL) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_group uuid := app.current_user_group();
  v_branches uuid[] := app.permitted_branch_ids('products.view');
BEGIN
  IF v_group IS NULL OR COALESCE(pg_catalog.cardinality(v_branches), 0) = 0 THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.' USING ERRCODE = 'FA002', DETAIL = 'Histórico de etiquetas sem products.view.';
  END IF;
  RETURN COALESCE((
    SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
             'id', x.id, 'created_at', x.created_at, 'branch_name', x.branch_name, 'template_name', x.template_name,
             'user_name', x.user_name, 'label_count', x.label_count, 'product_count', x.product_count)
           ORDER BY x.created_at DESC, x.id DESC)
      FROM (SELECT lp.id, lp.created_at, b.name AS branch_name, t.name AS template_name, u.name AS user_name, lp.label_count,
                   pg_catalog.jsonb_array_length(lp.items) AS product_count
              FROM public.label_print lp
              JOIN public.branch b ON b.id = lp.branch_id
              JOIN public.label_template t ON t.id = lp.template_id
              JOIN public.user_account u ON u.id = lp.user_id
             WHERE lp.economic_group_id = v_group AND lp.deleted_at IS NULL AND lp.branch_id = ANY (v_branches)
               AND (p_branch_id IS NULL OR lp.branch_id = p_branch_id)
             ORDER BY lp.created_at DESC, lp.id DESC
             LIMIT 100) x), '[]'::jsonb);
END;
$$;

REVOKE ALL ON ALL FUNCTIONS IN SCHEMA app FROM PUBLIC;
GRANT SELECT ON label_print, v_label_print TO farmaerp_app;
GRANT EXECUTE ON FUNCTION
  app.label_invoices(uuid), app.label_products(uuid, jsonb), app.record_label_print(uuid, uuid, jsonb), app.label_prints(uuid)
  TO farmaerp_app;
