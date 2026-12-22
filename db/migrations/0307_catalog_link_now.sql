-- Up Migration

-- Vínculo com o Catálogo na hora (pedido de 21/12/2026): o produto é ligado ao Catálogo assim que
-- ganha o código de barras principal (cadastro, clone, importações, troca do principal), com as
-- mesmas regras da rotina diária (0283): código principal de 13 dígitos, não interno, produto nunca
-- desvinculado de propósito, cliente com chave do Catálogo, um item só com o código, ativo, não
-- pendente e não usado por outro produto do cliente. Os outros códigos de barras não contam.
--  * O banco tenta com os itens já guardados aqui (sem chamada ao Catálogo), dentro do mesmo
--    salvamento; o que der errado no vínculo não desfaz o salvamento.
--  * A API, depois de salvar um produto da tela, consulta o código principal no Catálogo (que guarda
--    o item achado) e tenta de novo. Importações não consultam: ficam com o que está guardado e, o
--    resto, com a rotina diária.

-- O produto pode ser vinculado sozinho: cliente com chave e ninguém tirou o vínculo de propósito.
CREATE FUNCTION app.catalog_link_allowed(p_product_id uuid) RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER SET search_path TO ''
AS $$
  SELECT EXISTS (
           SELECT 1 FROM public.product p
             JOIN public.company c ON c.economic_group_id = p.economic_group_id AND c.deleted_at IS NULL
             JOIN public.branch b ON b.company_id = c.id AND b.deleted_at IS NULL
             JOIN public.branch_catalog_key k ON k.branch_id = b.id AND k.deleted_at IS NULL
            WHERE p.id = p_product_id)
     AND NOT EXISTS (
           SELECT 1 FROM public.product_catalog_event e
            WHERE e.product_id = p_product_id AND e.kind = 'unlinked' AND e.deleted_at IS NULL)
$$;

-- Item do Catálogo que o produto ganharia agora pelo código principal; vazio se não há um só.
CREATE FUNCTION app.catalog_link_target(p_product_id uuid) RETURNS uuid
LANGUAGE sql STABLE SECURITY DEFINER SET search_path TO ''
AS $$
  SELECT CASE WHEN pg_catalog.count(DISTINCT cp.id) = 1 THEN pg_catalog.min(cp.id::text)::uuid END
    FROM public.product p
    JOIN public.product_barcode pb ON pb.product_id = p.id AND pb.is_primary AND NOT pb.is_internal AND pb.deleted_at IS NULL
    JOIN public.catalog_product_barcode cb ON app.normalize_barcode(cb.code) = pb.code AND cb.deleted_at IS NULL
    JOIN public.catalog_product cp ON cp.id = cb.catalog_product_id AND cp.deleted_at IS NULL
     AND cp.copy_kind IS NULL AND cp.source_key LIKE 'catalogo:%'
     AND NOT cp.external_pending AND cp.external_removed_at IS NULL
   WHERE p.id = p_product_id AND p.deleted_at IS NULL AND p.catalog_product_id IS NULL
     AND pb.code ~ '^[0-9]{13}$'
     AND app.catalog_link_allowed(p.id)
     AND NOT EXISTS (
       SELECT 1 FROM public.product other
        WHERE other.economic_group_id = p.economic_group_id AND other.catalog_product_id = cp.id AND other.deleted_at IS NULL)
$$;

-- Vincula o produto agora, se houver o item certo. Fica no histórico do produto como vínculo pelo
-- código de barras. Nunca falha: um vínculo recusado espera a mão ou a rotina.
CREATE FUNCTION app.catalog_link_now(p_product_id uuid) RETURNS boolean
LANGUAGE plpgsql SECURITY DEFINER SET search_path TO ''
AS $$
DECLARE
  target uuid := app.catalog_link_target(p_product_id);
  previous text := COALESCE(pg_catalog.current_setting('app.catalog_source', true), '');
  linked boolean := false;
BEGIN
  IF target IS NULL THEN
    RETURN false;
  END IF;
  BEGIN
    PERFORM pg_catalog.set_config('app.catalog_source', 'barcode', true);
    UPDATE public.product SET catalog_product_id = target
     WHERE id = p_product_id AND catalog_product_id IS NULL AND deleted_at IS NULL;
    linked := FOUND;
  EXCEPTION WHEN OTHERS THEN
    linked := false;
  END;
  PERFORM pg_catalog.set_config('app.catalog_source', previous, true);
  RETURN linked;
END;
$$;

-- Código principal que a API pode consultar no Catálogo para este produto (do grupo de quem está
-- usando): só de produto sem Catálogo que a rotina vincularia. Vazio: não consulta nada.
CREATE FUNCTION app.catalog_link_code(p_product_id uuid) RETURNS text
LANGUAGE sql STABLE SECURITY DEFINER SET search_path TO ''
AS $$
  SELECT pb.code
    FROM public.product p
    JOIN public.product_barcode pb ON pb.product_id = p.id AND pb.is_primary AND NOT pb.is_internal AND pb.deleted_at IS NULL
   WHERE p.id = p_product_id AND p.deleted_at IS NULL AND p.catalog_product_id IS NULL
     AND p.economic_group_id = app.current_user_group()
     AND pb.code ~ '^[0-9]{13}$'
     AND app.catalog_link_allowed(p.id)
$$;

-- Depois da consulta da API: vincula se o item já está guardado. Só produto do grupo de quem usa.
CREATE FUNCTION app.catalog_link_product(p_product_id uuid) RETURNS boolean
LANGUAGE plpgsql SECURITY DEFINER SET search_path TO ''
AS $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM public.product p WHERE p.id = p_product_id AND p.economic_group_id = app.current_user_group()) THEN
    RETURN false;
  END IF;
  RETURN app.catalog_link_now(p_product_id);
END;
$$;

-- Código principal novo (cadastro, clone, importação ou troca): tenta na hora com o que está guardado.
CREATE FUNCTION app.link_catalog_on_primary_barcode() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path TO ''
AS $$
BEGIN
  IF NEW.is_primary AND NOT NEW.is_internal AND NEW.deleted_at IS NULL THEN
    PERFORM app.catalog_link_now(NEW.product_id);
  END IF;
  RETURN NULL;
END;
$$;
CREATE TRIGGER link_catalog_on_primary AFTER INSERT OR UPDATE OF code, is_primary, is_internal, deleted_at ON product_barcode
  FOR EACH ROW EXECUTE FUNCTION app.link_catalog_on_primary_barcode();

REVOKE ALL ON FUNCTION app.catalog_link_target(uuid), app.catalog_link_allowed(uuid), app.catalog_link_now(uuid),
  app.catalog_link_code(uuid), app.catalog_link_product(uuid), app.link_catalog_on_primary_barcode() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.catalog_link_code(uuid), app.catalog_link_product(uuid) TO farmaerp_app;
