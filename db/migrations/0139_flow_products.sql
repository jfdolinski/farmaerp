-- Up Migration

-- Lista de produtos da filial para o Flow (contrato, seção 6): o Flow monta a loja online e a venda
-- pelo aplicativo com ela. Rota de leitura, autenticada como o webhook (assinatura com a chave da
-- filial); só a rotina do Flow chama estas funções.
--   * Vai: produto ativo na filial, sem o bloqueio de venda online, com preço, que não é controlado
--     (Portaria 344 e antimicrobianos: sem venda remota) nem o produto da taxa de entrega.
--   * Preço da filial (exceção da filial ou o da rede), estoque somado dos lotes da filial e o PMC
--     da filial como preço "de" quando é maior que o preço.
--   * Nada de custo, margem ou fornecedor.
--   * Ordem pelo código do produto, em páginas: depois do código p_after, até p_limit produtos.

-- Filial existe (e não foi excluída) e a chave do Flow cifrada dela (vazia sem chave).
CREATE FUNCTION app.flow_branch_key(p_branch_id uuid, OUT known boolean, OUT sealed bytea)
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  PERFORM app.require_flow_worker();
  known := EXISTS (SELECT 1 FROM public.branch b WHERE b.id = p_branch_id AND b.deleted_at IS NULL);
  sealed := CASE WHEN known THEN
    (SELECT k.encrypted_key FROM public.branch_flow_key k WHERE k.branch_id = p_branch_id AND k.deleted_at IS NULL)
  END;
END;
$$;

CREATE FUNCTION app.flow_products(p_branch_id uuid, p_after bigint, p_limit integer)
RETURNS TABLE (
  code bigint, barcode text, name text, price text, list_price text, unit text, category text,
  stock text, manufacturer text, active_ingredient text
)
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  b public.branch;
  group_id uuid;
  fee_product uuid;
BEGIN
  PERFORM app.require_flow_worker();
  IF p_limit IS NULL OR p_limit < 1 OR p_limit > 1001 OR p_after < 0 THEN
    RAISE EXCEPTION 'Alguns dados informados são inválidos.'
      USING ERRCODE = 'FA005', DETAIL = pg_catalog.format('flow_products: limit %s, after %s.', p_limit, p_after);
  END IF;
  SELECT * INTO b FROM public.branch WHERE id = p_branch_id AND deleted_at IS NULL;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.' USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('branch %s.', p_branch_id);
  END IF;
  SELECT c.economic_group_id INTO group_id FROM public.company c WHERE c.id = b.company_id;
  SELECT s.fee_product_id INTO fee_product FROM public.delivery_setting s
   WHERE s.economic_group_id = group_id AND s.deleted_at IS NULL;

  RETURN QUERY
  SELECT q.code, q.barcode, q.name, q.price::text,
         CASE WHEN q.pmc > q.price THEN q.pmc::text END,
         q.unit, q.category, pg_catalog.trim_scale(q.stock)::text, q.manufacturer, q.active_ingredient
    FROM (
      SELECT p.code, pb.code AS barcode, p.display_name AS name,
             app.effective_price(p.id, b.id) AS price,
             app.effective_pmc(p.id, b.state, b.pmc_region) AS pmc,
             p.unit,
             COALESCE(c2.name, c1.name, c0.name) AS category,
             app.branch_stock_quantity(p.id, b.id) AS stock,
             COALESCE(m.name, p.own_manufacturer) AS manufacturer,
             cp.active_ingredient
        FROM public.product p
        JOIN public.product_branch_status s
          ON s.product_id = p.id AND s.branch_id = b.id AND s.deleted_at IS NULL AND s.status = 'active'
        LEFT JOIN public.catalog_product cp ON cp.id = p.catalog_product_id
        LEFT JOIN public.catalog_manufacturer m ON m.id = cp.manufacturer_id
        LEFT JOIN public.product_barcode pb ON pb.product_id = p.id AND pb.is_primary AND pb.deleted_at IS NULL
        LEFT JOIN public.product_category c0 ON c0.id = p.category_id AND c0.deleted_at IS NULL
        LEFT JOIN public.product_category c1 ON c1.id = c0.parent_id AND c1.deleted_at IS NULL
        LEFT JOIN public.product_category c2 ON c2.id = c1.parent_id AND c2.deleted_at IS NULL
       WHERE p.economic_group_id = group_id
         AND p.deleted_at IS NULL
         AND NOT p.online_sale_blocked
         AND cp.controlled_class IS NULL
         AND p.id IS DISTINCT FROM fee_product
         AND p.code > COALESCE(p_after, 0)
       ORDER BY p.code
    ) AS q
   WHERE q.price IS NOT NULL
   ORDER BY q.code
   LIMIT p_limit;
END;
$$;

REVOKE ALL ON FUNCTION app.flow_branch_key(uuid), app.flow_products(uuid, bigint, integer) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.flow_branch_key(uuid), app.flow_products(uuid, bigint, integer) TO farmaerp_app;

-- A conferência da assinatura (webhook e lista de produtos) usa flow_branch_key.
DROP FUNCTION app.flow_webhook_key(uuid);
