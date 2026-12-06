-- Up Migration

-- Pesquisa de produto com agrupamento e estoque; nome do produto no fornecedor; NCM pela nota.
--   * A pesquisa da retaguarda devolve o departamento, a categoria e a subcategoria, a família de
--     preço, o grupo de preço e o grupo de comissão, e o estoque somado das filiais que a pessoa
--     vê (vazio para quem não tem permissão de ver estoque).
--   * O código do produto no fornecedor guarda o nome do produto no fornecedor (xProd da nota de
--     compra). Cada nota nova atualiza; os códigos que já existem são preenchidos agora com a nota
--     mais recente.
--   * Nota lançada: o produto sem NCM (nem do Catálogo nem próprio) recebe o NCM do item da nota.
--     NCM que já existe nunca é trocado. Os produtos que já estão sem NCM recebem agora o da última
--     nota lançada.

-- Pesquisa de produto ---------------------------------------------------------------------------

DROP FUNCTION app.search_products(text, integer, boolean, text);
CREATE FUNCTION app.search_products(p_query text, p_limit integer DEFAULT 50, p_show_inactive boolean DEFAULT false, p_kind text DEFAULT NULL)
RETURNS TABLE (
  id uuid, code bigint, display_name text, catalog_product_id uuid, active_ingredient text,
  manufacturer text, primary_barcode text, online_sale_blocked boolean, all_inactive boolean, kind text,
  department text, category text, subcategory text, price_family text, pricing_group text, commission_group text,
  stock numeric
)
LANGUAGE sql STABLE
SET search_path = ''
AS $$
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
         ), 0) END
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
     AND (
       input.raw = ''
       OR (p.search_text || ' ' || COALESCE(cp.search_text, '')) LIKE ALL (input.patterns)
       OR p.code::text = input.raw
       OR EXISTS (
         SELECT 1 FROM public.product_barcode exact
          WHERE exact.product_id = p.id AND exact.code = input.raw AND exact.deleted_at IS NULL
       )
     )
   ORDER BY p.display_name, p.id
   LIMIT LEAST(GREATEST(COALESCE(p_limit, 50), 1), 200)
$$;
GRANT EXECUTE ON FUNCTION app.search_products(text, integer, boolean, text) TO farmaerp_app;

-- Nome do produto no fornecedor -----------------------------------------------------------------

ALTER TABLE product_supplier ADD COLUMN supplier_description text
  CONSTRAINT product_supplier_description_check CHECK (btrim(supplier_description) <> '' AND length(supplier_description) <= 120);

-- A visão passa a trazer a coluna nova (no fim, sem mexer nas de antes).
CREATE OR REPLACE VIEW v_product_supplier WITH (security_invoker = true) AS
  SELECT * FROM product_supplier WHERE deleted_at IS NULL;

-- O nome mais recente do código nas notas de compra do fornecedor.
CREATE FUNCTION app.latest_supplier_description(p_supplier_id uuid, p_supplier_code text) RETURNS text
LANGUAGE sql STABLE
SET search_path = ''
AS $$
  SELECT i.description
    FROM public.purchase_invoice_item i
    JOIN public.purchase_invoice n ON n.id = i.invoice_id
   WHERE n.supplier_id = p_supplier_id AND i.supplier_code = p_supplier_code
     AND i.deleted_at IS NULL AND n.deleted_at IS NULL AND n.status <> 'cancelled'
   ORDER BY n.issued_at DESC, i.id DESC
   LIMIT 1
$$;

-- A relação que ainda pode ser alterada: produto e fornecedor ativos (a validação da tabela recusa
-- qualquer escrita na relação com um deles encerrado).
CREATE FUNCTION app.product_supplier_active(p_row public.product_supplier) RETURNS boolean
LANGUAGE sql STABLE
SET search_path = ''
AS $$
  SELECT EXISTS (SELECT 1 FROM public.product p WHERE p.id = p_row.product_id AND p.deleted_at IS NULL)
     AND EXISTS (SELECT 1 FROM public.supplier s WHERE s.id = p_row.supplier_id AND s.deleted_at IS NULL)
$$;

-- Código novo do fornecedor já nasce com o nome que as notas trazem.
CREATE FUNCTION app.fill_product_supplier_description() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF NEW.supplier_description IS NULL THEN
    NEW.supplier_description := app.latest_supplier_description(NEW.supplier_id, NEW.supplier_code);
  END IF;
  RETURN NEW;
END;
$$;
CREATE TRIGGER fill_supplier_description BEFORE INSERT ON product_supplier
  FOR EACH ROW EXECUTE FUNCTION app.fill_product_supplier_description();

-- Item de nota que chega (ou é corrigido) atualiza o nome do código no fornecedor, se a nota for a
-- mais recente com esse código.
CREATE FUNCTION app.sync_supplier_description() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_supplier uuid;
  v_name text;
BEGIN
  SELECT n.supplier_id INTO v_supplier FROM public.purchase_invoice n WHERE n.id = NEW.invoice_id;
  v_name := app.latest_supplier_description(v_supplier, NEW.supplier_code);
  UPDATE public.product_supplier ps SET supplier_description = v_name
   WHERE ps.supplier_id = v_supplier AND ps.supplier_code = NEW.supplier_code AND ps.deleted_at IS NULL
     AND v_name IS NOT NULL AND ps.supplier_description IS DISTINCT FROM v_name
     AND app.product_supplier_active(ps);
  RETURN NULL;
END;
$$;
CREATE TRIGGER sync_supplier_description AFTER INSERT OR UPDATE OF description, supplier_code ON purchase_invoice_item
  FOR EACH ROW EXECUTE FUNCTION app.sync_supplier_description();

-- Os códigos que já existem: o nome da nota mais recente.
UPDATE product_supplier ps SET supplier_description = app.latest_supplier_description(ps.supplier_id, ps.supplier_code)
 WHERE ps.deleted_at IS NULL AND ps.supplier_description IS NULL AND app.product_supplier_active(ps)
   AND app.latest_supplier_description(ps.supplier_id, ps.supplier_code) IS NOT NULL;

-- NCM pela nota de compra -----------------------------------------------------------------------

-- NCM do item que serve: 8 dígitos e não zerado.
CREATE FUNCTION app.usable_ncm(p_ncm text) RETURNS text
LANGUAGE sql IMMUTABLE
SET search_path = ''
AS $$
  SELECT CASE WHEN p_ncm ~ '^[0-9]{8}$' AND p_ncm <> '00000000' THEN p_ncm END
$$;

-- Grava o NCM no produto que ainda não tem nenhum (nem do Catálogo nem próprio). Se o cadastro do
-- produto não passa na validação (subcategoria ou grupo encerrado), ele fica como está: a nota é
-- lançada do mesmo jeito e o NCM entra quando o cadastro for acertado e vier outra nota.
CREATE FUNCTION app.fill_product_ncm(p_product_id uuid, p_ncm text) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  UPDATE public.product p SET own_ncm = p_ncm
   WHERE p.id = p_product_id AND p.deleted_at IS NULL AND p.own_ncm IS NULL
     AND NOT EXISTS (
       SELECT 1 FROM public.catalog_product cp WHERE cp.id = p.catalog_product_id AND cp.ncm IS NOT NULL
     );
EXCEPTION WHEN OTHERS THEN
  RAISE LOG 'NCM da nota não gravado no produto %: %', p_product_id, SQLSTATE;
END;
$$;

-- Nota lançada: o produto sem NCM recebe o do item (o do primeiro item, se aparecer mais de uma vez).
CREATE FUNCTION app.fill_product_ncm_from_invoice() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  PERFORM app.fill_product_ncm(item.product_id, item.ncm)
    FROM (
      SELECT DISTINCT ON (i.product_id) i.product_id, app.usable_ncm(i.ncm) AS ncm
        FROM public.purchase_invoice_item i
       WHERE i.invoice_id = NEW.id AND i.deleted_at IS NULL AND i.product_id IS NOT NULL
         AND app.usable_ncm(i.ncm) IS NOT NULL
       ORDER BY i.product_id, i.item_number
    ) AS item;
  RETURN NULL;
END;
$$;
CREATE TRIGGER fill_product_ncm AFTER UPDATE OF status ON purchase_invoice
  FOR EACH ROW WHEN (NEW.status = 'posted' AND OLD.status IS DISTINCT FROM 'posted')
  EXECUTE FUNCTION app.fill_product_ncm_from_invoice();

-- Os produtos que já estão sem NCM: o da última nota lançada.
SELECT app.fill_product_ncm(item.product_id, item.ncm)
  FROM (
    SELECT DISTINCT ON (i.product_id) i.product_id, app.usable_ncm(i.ncm) AS ncm
      FROM purchase_invoice_item i
      JOIN purchase_invoice n ON n.id = i.invoice_id
     WHERE n.status = 'posted' AND n.deleted_at IS NULL AND i.deleted_at IS NULL AND i.product_id IS NOT NULL
       AND app.usable_ncm(i.ncm) IS NOT NULL
     ORDER BY i.product_id, n.issued_at DESC, i.item_number
  ) AS item;

REVOKE ALL ON ALL FUNCTIONS IN SCHEMA app FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.search_products(text, integer, boolean, text) TO farmaerp_app;
