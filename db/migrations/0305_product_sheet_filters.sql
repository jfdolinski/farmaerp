-- Up Migration

-- Planilha de manutenção de produtos (0304): filtros por curva ABC e pelos períodos do cadastro e da última
-- atualização, com as mesmas regras da lista de produtos (app.search_products), e ordem por todas as colunas.
-- O filtro "department" já aceitava qualquer nível da árvore: com a categoria ou a subcategoria, traz só ela.
-- Filtros (o que não vier não filtra; vazio [null] acha o que está sem preencher):
--   q, manufacturer (nome, sem acento nem caixa), department (id de departamento, categoria ou subcategoria),
--   kind, status (o da rede), curve (A a D, ou none: sem curva), created_from, created_to, updated_from, updated_to,
--   branch (id: a curva, o estoque e as vendas passam a ser só dela; preço e status continuam os da rede),
--   sold_from, sold_to (vendido no período; sem a data final, até hoje) e unsold (true: o que não vendeu nele).

-- Quantidade vendida por produto no período, nas filiais cujas vendas a pessoa vê (ou só na informada).
-- A mesma conta da curva ABC: PDV e importadas, sem as canceladas e menos as devoluções.
CREATE FUNCTION app.product_sheet_sales(p_branch_id uuid, p_from date, p_to date) RETURNS TABLE (product_id uuid, quantity numeric)
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT q.product_id, pg_catalog.sum(q.quantity)
    FROM pg_catalog.unnest(app.permitted_branch_ids('sales.view')) AS seen(branch_id)
   CROSS JOIN LATERAL app.product_abc_quantities(
     seen.branch_id, COALESCE(p_from, '1900-01-01'::date),
     COALESCE(p_to, (pg_catalog.now() AT TIME ZONE 'America/Sao_Paulo')::date)
   ) AS q
   WHERE p_branch_id IS NULL OR seen.branch_id = p_branch_id
   GROUP BY q.product_id
$$;

CREATE OR REPLACE FUNCTION app.product_sheet(p_filters jsonb, p_sort text, p_desc boolean, p_offset integer, p_limit integer) RETURNS jsonb
LANGUAGE plpgsql STABLE
SET search_path = ''
AS $$
DECLARE
  v_raw CONSTANT text := pg_catalog.btrim(COALESCE(p_filters ->> 'q', ''));
  v_patterns CONSTANT text[] := app.search_patterns(p_filters ->> 'q');
  v_by_manufacturer CONSTANT boolean := COALESCE(p_filters ? 'manufacturer', false);
  v_manufacturer CONSTANT text := app.normalize_search(pg_catalog.btrim(COALESCE(p_filters ->> 'manufacturer', '')));
  v_by_department CONSTANT boolean := COALESCE(p_filters ? 'department', false);
  v_department CONSTANT uuid := (p_filters ->> 'department')::uuid;
  v_kind CONSTANT text := p_filters ->> 'kind';
  v_status CONSTANT text := p_filters ->> 'status';
  v_curve CONSTANT text := p_filters ->> 'curve';
  -- O dia é o de Brasília, e o último dia do período entra inteiro.
  v_created_from CONSTANT timestamptz := (p_filters ->> 'created_from')::date::timestamp AT TIME ZONE 'America/Sao_Paulo';
  v_created_to CONSTANT timestamptz := ((p_filters ->> 'created_to')::date + 1)::timestamp AT TIME ZONE 'America/Sao_Paulo';
  v_updated_from CONSTANT timestamptz := (p_filters ->> 'updated_from')::date::timestamp AT TIME ZONE 'America/Sao_Paulo';
  v_updated_to CONSTANT timestamptz := ((p_filters ->> 'updated_to')::date + 1)::timestamp AT TIME ZONE 'America/Sao_Paulo';
  v_branch CONSTANT uuid := (p_filters ->> 'branch')::uuid;
  v_sees_stock CONSTANT boolean := CASE WHEN v_branch IS NULL THEN app.has_permission_anywhere('stock.view')
                                        ELSE app.has_permission('stock.view', v_branch) END;
  v_by_sales CONSTANT boolean := COALESCE(p_filters ->> 'sold_from', p_filters ->> 'sold_to') IS NOT NULL;
  v_unsold CONSTANT boolean := COALESCE((p_filters ->> 'unsold')::boolean, false);
  v_desc CONSTANT boolean := COALESCE(p_desc, false);
  v_offset CONSTANT integer := GREATEST(COALESCE(p_offset, 0), 0);
  v_limit CONSTANT integer := LEAST(GREATEST(COALESCE(p_limit, 200), 1), 500);
  v_by_barcode uuid;
  v_ids uuid[];
  v_total bigint;
  v_sold jsonb;
  v_items jsonb;
BEGIN
  -- Sem ver vendas, "não vendeu" traria tudo: melhor recusar do que enganar.
  IF v_by_sales AND NOT (CASE WHEN v_branch IS NULL THEN app.has_permission_anywhere('sales.view')
                              ELSE app.has_permission('sales.view', v_branch) END) THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.'
      USING ERRCODE = 'FA002', DETAIL = 'Filtro de vendas na planilha sem sales.view.';
  END IF;
  IF v_raw <> '' THEN
    SELECT b.product_id INTO v_by_barcode FROM public.product_barcode b
     WHERE b.code = app.normalize_barcode(v_raw) AND b.deleted_at IS NULL;
  END IF;

  WITH sales AS MATERIALIZED (
    SELECT s.product_id, s.quantity
      FROM app.product_sheet_sales(v_branch, (p_filters ->> 'sold_from')::date, (p_filters ->> 'sold_to')::date) s
     WHERE v_by_sales
  ), found AS MATERIALIZED (
    SELECT p.id, p.display_name, COALESCE(sales.quantity, 0) AS sold,
           CASE p_sort
             WHEN 'manufacturer' THEN COALESCE(m.name, p.own_manufacturer)
             WHEN 'category' THEN pg_catalog.concat_ws(' ', top.name, up.name, c.name)
             -- Tipo e status na ordem do nome que a tela mostra.
             WHEN 'status' THEN CASE n.status WHEN 'active' THEN '1' WHEN 'blocked' THEN '2' WHEN 'inactive' THEN '3' WHEN 'on_order' THEN '4' END
             WHEN 'kind' THEN CASE p.kind WHEN 'gift' THEN '1' WHEN 'internal_use' THEN '2' WHEN 'fixed_asset' THEN '3'
                                          WHEN 'resale' THEN '4' WHEN 'service' THEN '5' END
             WHEN 'unit' THEN p.unit
             WHEN 'barcode' THEN (
               SELECT b.code FROM public.product_barcode b
                WHERE b.product_id = p.id AND b.is_primary AND b.deleted_at IS NULL
             )
             WHEN 'price_family' THEN (SELECT g.name FROM public.product_group g WHERE g.id = p.price_family_id)
             WHEN 'pricing_group' THEN (SELECT g.name FROM public.product_group g WHERE g.id = p.pricing_group_id)
             WHEN 'commission_group' THEN (SELECT g.name FROM public.product_group g WHERE g.id = p.commission_group_id)
             -- O que a célula mostra: no NCM e no CEST vale o do Catálogo; na origem, o do produto.
             WHEN 'ncm' THEN COALESCE(cp.ncm, p.own_ncm)
             WHEN 'cest' THEN COALESCE(cp.cest, p.own_cest)
           END AS text_key,
           CASE p_sort
             WHEN 'code' THEN p.code::numeric
             WHEN 'price' THEN (
               SELECT pp.price FROM public.product_price pp
                WHERE pp.product_id = p.id AND pp.branch_id IS NULL AND pp.deleted_at IS NULL
                ORDER BY pp.created_at DESC, pp.id DESC LIMIT 1
             )
             -- Quem não vê estoque não descobre a ordem dele.
             WHEN 'stock' THEN CASE WHEN v_sees_stock THEN COALESCE((
               SELECT pg_catalog.sum(sb.quantity) FROM public.stock_balance sb
                WHERE sb.product_id = p.id AND sb.deleted_at IS NULL AND (v_branch IS NULL OR sb.branch_id = v_branch)
             ), 0) END
             WHEN 'sold' THEN COALESCE(sales.quantity, 0)
             WHEN 'fraction' THEN p.fraction_quantity
             WHEN 'pmc' THEN p.uses_pmc::integer
             WHEN 'online' THEN p.online_sale_blocked::integer
             WHEN 'origin' THEN COALESCE(p.tax_origin, cp.tax_origin)
           END AS number_key
      FROM public.product p
      LEFT JOIN public.catalog_product cp ON cp.id = p.catalog_product_id
      LEFT JOIN public.catalog_manufacturer m ON m.id = cp.manufacturer_id
      LEFT JOIN public.product_network_status n ON n.product_id = p.id AND n.deleted_at IS NULL
      -- A categoria do produto pode ser de qualquer nível: sobe até o departamento.
      LEFT JOIN public.product_category c ON c.id = p.category_id
      LEFT JOIN public.product_category up ON up.id = c.parent_id
      LEFT JOIN public.product_category top ON top.id = up.parent_id
      LEFT JOIN sales ON sales.product_id = p.id
     WHERE p.deleted_at IS NULL
       AND (NOT v_by_sales OR (COALESCE(sales.quantity, 0) > 0) <> v_unsold)
       AND (NOT v_by_manufacturer
            OR app.normalize_search(pg_catalog.btrim(COALESCE(m.name, p.own_manufacturer, ''))) = v_manufacturer)
       AND (NOT v_by_department
            OR (v_department IS NULL AND p.category_id IS NULL)
            OR v_department IN (c.id, up.id, top.id))
       AND (v_kind IS NULL OR p.kind = v_kind)
       AND (v_status IS NULL OR n.status = v_status)
       AND (v_created_from IS NULL OR p.created_at >= v_created_from)
       AND (v_created_to IS NULL OR p.created_at < v_created_to)
       AND (v_updated_from IS NULL OR p.updated_at >= v_updated_from)
       AND (v_updated_to IS NULL OR p.updated_at < v_updated_to)
       -- A curva na filial escolhida ou em alguma que a pessoa vê, como na lista de produtos.
       AND (v_curve IS NULL
            OR (v_curve = 'none' AND NOT EXISTS (
              SELECT 1 FROM public.product_abc a WHERE a.product_id = p.id AND a.deleted_at IS NULL AND a.curve IS NOT NULL
                                                   AND (v_branch IS NULL OR a.branch_id = v_branch)
            ))
            OR EXISTS (
              SELECT 1 FROM public.product_abc a WHERE a.product_id = p.id AND a.deleted_at IS NULL AND a.curve = v_curve
                                                   AND (v_branch IS NULL OR a.branch_id = v_branch)
            ))
       -- A mesma busca da lista de produtos.
       AND (v_raw = ''
            OR (p.search_text || ' ' || COALESCE(cp.search_text, '')) LIKE ALL (v_patterns)
            OR p.code::text = v_raw
            OR p.id = v_by_barcode)
  ), page AS (
    SELECT f.id, f.sold, pg_catalog.row_number() OVER () AS position
      FROM (
        SELECT found.id, found.sold FROM found
         ORDER BY CASE WHEN NOT v_desc THEN found.text_key END,
                  CASE WHEN v_desc THEN found.text_key END DESC NULLS LAST,
                  CASE WHEN NOT v_desc THEN found.number_key END,
                  CASE WHEN v_desc THEN found.number_key END DESC NULLS LAST,
                  -- Só na ordem pelo nome o sentido vale para ele; nas outras, o nome desempata.
                  CASE WHEN v_desc AND COALESCE(p_sort, 'name') = 'name' THEN found.display_name END DESC NULLS LAST,
                  found.display_name, found.id
         OFFSET v_offset LIMIT v_limit
      ) f
  )
  SELECT (SELECT pg_catalog.count(*) FROM found),
         (SELECT pg_catalog.array_agg(page.id ORDER BY page.position) FROM page),
         (SELECT pg_catalog.jsonb_object_agg(page.id, page.sold) FROM page)
    INTO v_total, v_ids, v_sold;

  v_items := app.product_sheet_rows(COALESCE(v_ids, '{}'));
  -- O que depende dos filtros entra por cima da linha: o vendido no período e o estoque da filial.
  IF v_by_sales OR v_branch IS NOT NULL THEN
    SELECT COALESCE(pg_catalog.jsonb_agg(
             line.value
             || CASE WHEN v_by_sales THEN pg_catalog.jsonb_build_object('sold', v_sold -> (line.value ->> 'id')) ELSE '{}'::jsonb END
             || CASE WHEN v_branch IS NULL THEN '{}'::jsonb ELSE pg_catalog.jsonb_build_object('stock',
                  CASE WHEN v_sees_stock THEN COALESCE((
                    SELECT pg_catalog.sum(sb.quantity) FROM public.stock_balance sb
                     WHERE sb.product_id = (line.value ->> 'id')::uuid AND sb.branch_id = v_branch AND sb.deleted_at IS NULL
                  ), 0) END) END
             ORDER BY line.position), '[]'::jsonb)
      INTO v_items
      FROM pg_catalog.jsonb_array_elements(v_items) WITH ORDINALITY AS line(value, position);
  END IF;

  RETURN pg_catalog.jsonb_build_object(
    'total', v_total, 'offset', v_offset, 'items', v_items
  );
END;
$$;

-- Agora também as filiais que a pessoa vê e se ela vê vendas, para os filtros.
CREATE OR REPLACE FUNCTION app.product_sheet_options() RETURNS jsonb
LANGUAGE sql STABLE
SET search_path = ''
AS $$
  SELECT pg_catalog.jsonb_build_object(
    'can', pg_catalog.jsonb_build_object(
      'manage', app.has_permission('products.manage'), 'price', app.has_permission('products.price'),
      'status', app.has_permission('products.status'), 'stock', app.has_permission_anywhere('stock.view'),
      'sales', app.has_permission_anywhere('sales.view')
    ),
    'branches', COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('id', b.id, 'name', b.name) ORDER BY b.name, b.id)
        FROM public.branch b
       WHERE b.id = ANY ((SELECT app.allowed_branch_ids())::uuid[]) AND b.deleted_at IS NULL
    ), '[]'::jsonb),
    'manufacturers', COALESCE((
      SELECT pg_catalog.jsonb_agg(names.name ORDER BY names.name)
        FROM (
          SELECT DISTINCT COALESCE(m.name, p.own_manufacturer) AS name
            FROM public.product p
            LEFT JOIN public.catalog_product cp ON cp.id = p.catalog_product_id
            LEFT JOIN public.catalog_manufacturer m ON m.id = cp.manufacturer_id
           WHERE p.deleted_at IS NULL
        ) AS names
       WHERE names.name IS NOT NULL
    ), '[]'::jsonb)
  )
$$;

REVOKE ALL ON FUNCTION app.product_sheet_sales(uuid, date, date) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.product_sheet_sales(uuid, date, date) TO farmaerp_app;
