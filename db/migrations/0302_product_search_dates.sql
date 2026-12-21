-- Up Migration

-- Lista de produtos: a pesquisa aceita o período do cadastro e o da última atualização, e devolve as
-- duas datas. A atualização é a dos dados do cadastro do produto (nome, tipo, agrupamento, vínculo com o
-- Catálogo...): preço, estoque e status por filial ficam em outras tabelas e não a mudam.

DROP FUNCTION app.search_products(text, integer, boolean, text, text);
CREATE FUNCTION app.search_products(p_query text, p_limit integer DEFAULT 50, p_show_inactive boolean DEFAULT false, p_kind text DEFAULT NULL::text, p_curve text DEFAULT NULL::text,
  p_created_from date DEFAULT NULL, p_created_to date DEFAULT NULL, p_updated_from date DEFAULT NULL, p_updated_to date DEFAULT NULL)
 RETURNS TABLE(id uuid, code bigint, display_name text, catalog_product_id uuid, active_ingredient text, manufacturer text, primary_barcode text, online_sale_blocked boolean, all_inactive boolean, kind text, department text, category text, subcategory text, price_family text, pricing_group text, commission_group text, stock numeric, curves jsonb, created_at timestamptz, updated_at timestamptz)
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  WITH input AS (
    SELECT app.search_patterns(p_query) AS patterns, pg_catalog.btrim(COALESCE(p_query, '')) AS raw,
           app.has_permission_anywhere('stock.view') AS sees_stock
  )
  SELECT p.id, p.code, p.display_name, p.catalog_product_id, cp.active_ingredient,
         COALESCE(m.name, p.own_manufacturer), b.code, p.online_sale_blocked, visibility.all_inactive, p.kind,
         tree.department, tree.category, tree.subcategory,
         (SELECT g.name FROM public.product_group g WHERE g.id = p.price_family_id),
         (SELECT g.name FROM public.product_group g WHERE g.id = p.pricing_group_id),
         (SELECT g.name FROM public.product_group g WHERE g.id = p.commission_group_id),
         -- O saldo respeita as filiais que a pessoa vê (a política da tabela de saldos).
         CASE WHEN input.sees_stock THEN COALESCE((
           SELECT pg_catalog.sum(sb.quantity) FROM public.stock_balance sb
            WHERE sb.product_id = p.id AND sb.deleted_at IS NULL
         ), 0) END,
         -- A curva ABC em cada filial que a pessoa vê (a política da tabela da curva).
         COALESCE((
           SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('branch', br.name, 'curve', a.curve) ORDER BY br.name, br.id)
             FROM public.product_abc a
             JOIN public.branch br ON br.id = a.branch_id
            WHERE a.product_id = p.id AND a.deleted_at IS NULL AND a.curve IS NOT NULL
         ), '[]'::jsonb),
         p.created_at, p.updated_at
    FROM public.product p
   CROSS JOIN input
   CROSS JOIN LATERAL (
     -- bool_and é vazio sem linhas: quem não enxerga nenhuma filial continua vendo o produto.
     SELECT COALESCE(pg_catalog.bool_and(s.status = 'inactive'), false) AS all_inactive
       FROM public.product_branch_status s
      WHERE s.product_id = p.id AND s.deleted_at IS NULL
   ) AS visibility
   -- A categoria do produto pode ser de qualquer nível: sobe até o departamento.
   LEFT JOIN LATERAL (
     SELECT CASE c.level WHEN 1 THEN c.name WHEN 2 THEN up.name ELSE top.name END AS department,
            CASE c.level WHEN 2 THEN c.name WHEN 3 THEN up.name END AS category,
            CASE c.level WHEN 3 THEN c.name END AS subcategory
       FROM public.product_category c
       LEFT JOIN public.product_category up ON up.id = c.parent_id
       LEFT JOIN public.product_category top ON top.id = up.parent_id
      WHERE c.id = p.category_id
   ) AS tree ON true
    LEFT JOIN public.catalog_product cp ON cp.id = p.catalog_product_id
    LEFT JOIN public.catalog_manufacturer m ON m.id = cp.manufacturer_id
    LEFT JOIN public.product_barcode b ON b.product_id = p.id AND b.is_primary AND b.deleted_at IS NULL
   WHERE p.deleted_at IS NULL
     AND (COALESCE(p_show_inactive, false) OR NOT visibility.all_inactive)
     AND (p_kind IS NULL OR p.kind = p_kind)
     -- O dia é o de Brasília, e o último dia do período entra inteiro.
     AND (p_created_from IS NULL OR p.created_at >= p_created_from::timestamp AT TIME ZONE 'America/Sao_Paulo')
     AND (p_created_to IS NULL OR p.created_at < (p_created_to + 1)::timestamp AT TIME ZONE 'America/Sao_Paulo')
     AND (p_updated_from IS NULL OR p.updated_at >= p_updated_from::timestamp AT TIME ZONE 'America/Sao_Paulo')
     AND (p_updated_to IS NULL OR p.updated_at < (p_updated_to + 1)::timestamp AT TIME ZONE 'America/Sao_Paulo')
     AND (
       p_curve IS NULL
       OR (p_curve = 'none' AND NOT EXISTS (
         SELECT 1 FROM public.product_abc a
          WHERE a.product_id = p.id AND a.deleted_at IS NULL AND a.curve IS NOT NULL
       ))
       OR EXISTS (
         SELECT 1 FROM public.product_abc a
          WHERE a.product_id = p.id AND a.deleted_at IS NULL AND a.curve = p_curve
       )
     )
     AND (
       input.raw = ''
       OR (p.search_text || ' ' || COALESCE(cp.search_text, '')) LIKE ALL (input.patterns)
       OR p.code::text = input.raw
       OR EXISTS (
         SELECT 1 FROM public.product_barcode exact
          WHERE exact.product_id = p.id AND exact.code = app.normalize_barcode(input.raw) AND exact.deleted_at IS NULL
       )
     )
   ORDER BY p.display_name, p.id
   LIMIT LEAST(GREATEST(COALESCE(p_limit, 50), 1), 200)
$function$;

REVOKE ALL ON ALL FUNCTIONS IN SCHEMA app FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.search_products(text, integer, boolean, text, text, date, date, date, date) TO farmaerp_app;
