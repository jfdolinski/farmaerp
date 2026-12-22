-- Up Migration

-- Vínculo com o Catálogo ao abrir o produto e o motivo quando não vincula (pedido de 21/12/2026).
-- O 0307 só vincula ao salvar ou trocar o código principal; o produto que já existia esperava a
-- rotina do dia e a tela não dizia por que ele não estava vinculado. Agora a tela do produto sem
-- Catálogo, depois da busca automática pelo código principal (que guarda o item achado), chama
-- app.catalog_link_open: vincula na hora, com as regras de sempre (0283/0307), ou devolve o motivo.

-- Motivo, para o produto do grupo de quem usa (ou NULL se o produto não é do grupo):
--   linked      já está vinculado;
--   no_key      o cliente não tem chave do Catálogo em nenhuma filial;
--   unlinked    alguém tirou o vínculo de propósito (decide de novo à mão);
--   no_barcode  sem código de barras principal;
--   internal    o principal é código interno da loja;
--   not_ean13   o principal não tem 13 dígitos;
--   not_stored  nenhum item guardado com o código (não está no Catálogo, ou o Catálogo não respondeu);
--   several     o código está em mais de um item ativo;
--   pending     o único item com o código está pendente no Catálogo;
--   removed     o único item com o código saiu do Catálogo;
--   used        o item já está em outro produto do cliente (productId, productCode, productName);
--   ready       pode vincular agora (itemId).
CREATE FUNCTION app.catalog_link_reason(p_product_id uuid) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path TO ''
AS $$
DECLARE
  target public.product;
  barcode public.product_barcode;
  active uuid[];
  inactive public.catalog_product;
  other public.product;
BEGIN
  SELECT * INTO target FROM public.product p
   WHERE p.id = p_product_id AND p.deleted_at IS NULL AND p.economic_group_id = app.current_user_group();
  IF target.id IS NULL THEN
    RETURN NULL;
  END IF;
  IF target.catalog_product_id IS NOT NULL THEN
    RETURN jsonb_build_object('reason', 'linked');
  END IF;
  IF NOT EXISTS (
    SELECT 1 FROM public.company c
      JOIN public.branch b ON b.company_id = c.id AND b.deleted_at IS NULL
      JOIN public.branch_catalog_key k ON k.branch_id = b.id AND k.deleted_at IS NULL
     WHERE c.economic_group_id = target.economic_group_id AND c.deleted_at IS NULL) THEN
    RETURN jsonb_build_object('reason', 'no_key');
  END IF;
  IF EXISTS (
    SELECT 1 FROM public.product_catalog_event e
     WHERE e.product_id = target.id AND e.kind = 'unlinked' AND e.deleted_at IS NULL) THEN
    RETURN jsonb_build_object('reason', 'unlinked');
  END IF;
  SELECT * INTO barcode FROM public.product_barcode pb
   WHERE pb.product_id = target.id AND pb.is_primary AND pb.deleted_at IS NULL
   LIMIT 1;
  IF barcode.id IS NULL THEN
    RETURN jsonb_build_object('reason', 'no_barcode');
  END IF;
  IF barcode.is_internal THEN
    RETURN jsonb_build_object('reason', 'internal', 'code', barcode.code);
  END IF;
  IF barcode.code !~ '^[0-9]{13}$' THEN
    RETURN jsonb_build_object('reason', 'not_ean13', 'code', barcode.code);
  END IF;
  -- Os mesmos itens que app.catalog_link_target considera (ativos), e depois os que não servem.
  SELECT pg_catalog.array_agg(DISTINCT cp.id) INTO active
    FROM public.catalog_product_barcode cb
    JOIN public.catalog_product cp ON cp.id = cb.catalog_product_id AND cp.deleted_at IS NULL
     AND cp.copy_kind IS NULL AND cp.source_key LIKE 'catalogo:%'
     AND NOT cp.external_pending AND cp.external_removed_at IS NULL
   WHERE app.normalize_barcode(cb.code) = barcode.code AND cb.deleted_at IS NULL;
  IF active IS NULL THEN
    SELECT cp.* INTO inactive
      FROM public.catalog_product_barcode cb
      JOIN public.catalog_product cp ON cp.id = cb.catalog_product_id AND cp.deleted_at IS NULL
       AND cp.copy_kind IS NULL AND cp.source_key LIKE 'catalogo:%'
     WHERE app.normalize_barcode(cb.code) = barcode.code AND cb.deleted_at IS NULL
     ORDER BY cp.external_pending DESC
     LIMIT 1;
    IF inactive.id IS NULL THEN
      RETURN jsonb_build_object('reason', 'not_stored', 'code', barcode.code);
    END IF;
    RETURN jsonb_build_object('reason', CASE WHEN inactive.external_pending THEN 'pending' ELSE 'removed' END,
                              'code', barcode.code, 'itemId', inactive.id);
  END IF;
  IF pg_catalog.cardinality(active) > 1 THEN
    RETURN jsonb_build_object('reason', 'several', 'code', barcode.code);
  END IF;
  SELECT * INTO other FROM public.product p
   WHERE p.economic_group_id = target.economic_group_id AND p.catalog_product_id = active[1] AND p.deleted_at IS NULL
   ORDER BY p.code
   LIMIT 1;
  IF other.id IS NOT NULL THEN
    RETURN jsonb_build_object('reason', 'used', 'code', barcode.code, 'itemId', active[1],
                              'productId', other.id, 'productCode', other.code, 'productName', other.display_name);
  END IF;
  RETURN jsonb_build_object('reason', 'ready', 'code', barcode.code, 'itemId', active[1]);
END;
$$;

-- Tela do produto: vincula agora se pode (fica na auditoria "pelo código de barras", com quem abriu
-- a tela) e devolve o resultado: {"reason": "linked_now"}, o motivo de app.catalog_link_reason ou
-- {"reason": "refused"} quando a tabela recusou o vínculo. Só quem cadastra produtos.
CREATE FUNCTION app.catalog_link_open(p_product_id uuid) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER SET search_path TO ''
AS $$
DECLARE
  result jsonb;
BEGIN
  PERFORM app.require_products_manage();
  result := app.catalog_link_reason(p_product_id);
  IF result IS NULL THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.' USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('product %s.', p_product_id);
  END IF;
  IF result->>'reason' <> 'ready' THEN
    RETURN result;
  END IF;
  IF app.catalog_link_now(p_product_id) THEN
    RETURN jsonb_build_object('reason', 'linked_now', 'itemId', result->'itemId');
  END IF;
  RETURN jsonb_build_object('reason', 'refused', 'code', result->'code', 'itemId', result->'itemId');
END;
$$;

REVOKE ALL ON FUNCTION app.catalog_link_reason(uuid), app.catalog_link_open(uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.catalog_link_open(uuid) TO farmaerp_app;

-- Down Migration

DROP FUNCTION app.catalog_link_open(uuid);
DROP FUNCTION app.catalog_link_reason(uuid);
