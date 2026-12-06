-- Preços da concorrência, consultados na hora no Catálogo (nada fica guardado aqui).
--   Quem tem products.competitor_prices vê, nas informações do produto do PDV, no cadastro do produto
--   e nos preços depois da entrada de mercadoria, as vendas da concorrência que o Catálogo guarda.
--   O banco diz quais itens procurar (o número do item no Catálogo, para os vinculados, e os códigos
--   de barras), com qual chave (a da filial) e a cidade da filial, que vem primeiro na lista.
--   A permissão nova não é dada a nenhum perfil: quem recebe é configurado em Perfis.

INSERT INTO permission (code, module, name) VALUES
  ('products.competitor_prices', 'Produtos', 'Ver os preços da concorrência (vindos do Catálogo)');

-- Itens a procurar no Catálogo, na ordem pedida: o número do item (vinculado, bloqueado ou desvinculado
-- de um item do Catálogo) e até 20 códigos de barras (os da loja ficam de fora; o principal primeiro).
CREATE FUNCTION app.competitor_price_items(p_group_id uuid, p_product_ids uuid[]) RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
           'product_id', p.id,
           'external_id', pg_catalog.substr(COALESCE(cp.copy_of, CASE WHEN cp.source_key LIKE 'catalogo:%' THEN cp.source_key END), 10),
           'barcodes', COALESCE((
             SELECT pg_catalog.jsonb_agg(b.code ORDER BY b.is_primary DESC, b.created_at, b.id)
               FROM (SELECT pb.code, pb.is_primary, pb.created_at, pb.id FROM public.product_barcode pb
                      WHERE pb.product_id = p.id AND pb.deleted_at IS NULL AND NOT pb.is_internal
                      ORDER BY pb.is_primary DESC, pb.created_at, pb.id LIMIT 20) b), '[]'::jsonb))
           ORDER BY wanted.position), '[]'::jsonb)
    FROM pg_catalog.unnest(p_product_ids) WITH ORDINALITY AS wanted(product_id, position)
    JOIN public.product p ON p.id = wanted.product_id AND p.deleted_at IS NULL AND p.economic_group_id = p_group_id
    LEFT JOIN public.catalog_product cp ON cp.id = p.catalog_product_id AND cp.deleted_at IS NULL
$$;

/*
 * Retaguarda: o que procurar para até 200 produtos, com a chave da filial principal do usuário (a mesma
 * da busca do cadastro). A cidade é a da filial informada (a da nota), se o usuário trabalha nela; senão,
 * a da filial da chave. Sem chave em nenhuma filial do usuário: nenhuma linha.
 */
CREATE FUNCTION app.competitor_price_lookup(p_product_ids uuid[], p_branch_id uuid DEFAULT NULL)
RETURNS TABLE (key_branch_id uuid, encrypted_key bytea, city text, state text, items jsonb)
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  key_row record;
  place_id uuid;
BEGIN
  IF NOT app.has_permission_anywhere('products.competitor_prices') THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.'
      USING ERRCODE = 'FA002', DETAIL = 'Preços da concorrência sem products.competitor_prices.';
  END IF;
  IF p_product_ids IS NULL OR pg_catalog.cardinality(p_product_ids) NOT BETWEEN 1 AND 200 THEN
    RAISE EXCEPTION 'Alguns dados informados são inválidos.' USING ERRCODE = 'FA005', DETAIL = 'Preços da concorrência: de 1 a 200 produtos.';
  END IF;
  SELECT * INTO key_row FROM app.user_catalog_key();
  IF NOT FOUND THEN
    RETURN;
  END IF;
  place_id := CASE WHEN p_branch_id = ANY (app.allowed_branch_ids()) THEN p_branch_id ELSE key_row.branch_id END;
  RETURN QUERY
    SELECT key_row.branch_id, key_row.encrypted_key, b.city::text, b.state::text,
           app.competitor_price_items(app.current_user_group(), p_product_ids)
      FROM public.branch b WHERE b.id = place_id;
END;
$$;

/*
 * PDV (online): o operador com products.competitor_prices na filial do terminal vê os preços da
 * concorrência de um produto. A chave é a da filial do terminal; sem ela, a de outra filial do mesmo
 * grupo (os dados do Catálogo são os mesmos). A cidade é a da filial do terminal.
 */
CREATE FUNCTION app.pdv_competitor_price_lookup(p_operator_id uuid, p_product_id uuid)
RETURNS TABLE (key_branch_id uuid, encrypted_key bytea, city text, state text, items jsonb)
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  terminal_row public.terminal := app.require_active_terminal();
  group_id uuid;
  key_row record;
BEGIN
  SELECT c.economic_group_id INTO group_id
    FROM public.branch b JOIN public.company c ON c.id = b.company_id WHERE b.id = terminal_row.branch_id;
  IF p_operator_id IS NULL OR NOT EXISTS (
       SELECT 1 FROM public.user_account u
        WHERE u.id = p_operator_id AND u.economic_group_id = group_id AND u.deleted_at IS NULL AND u.is_active
     ) OR NOT app.user_has_permission(p_operator_id, 'products.competitor_prices', terminal_row.branch_id) THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.'
      USING ERRCODE = 'FA002', DETAIL = 'Preços da concorrência no PDV sem products.competitor_prices.';
  END IF;
  SELECT k.branch_id, k.encrypted_key INTO key_row
    FROM public.branch_catalog_key k
    JOIN public.branch b ON b.id = k.branch_id AND b.deleted_at IS NULL
    JOIN public.company c ON c.id = b.company_id AND c.economic_group_id = group_id
   WHERE k.deleted_at IS NULL
   ORDER BY k.branch_id = terminal_row.branch_id DESC, b.created_at, b.id
   LIMIT 1;
  IF NOT FOUND THEN
    RETURN;
  END IF;
  RETURN QUERY
    SELECT key_row.branch_id, key_row.encrypted_key, b.city::text, b.state::text,
           app.competitor_price_items(group_id, ARRAY[p_product_id])
      FROM public.branch b WHERE b.id = terminal_row.branch_id;
END;
$$;

REVOKE ALL ON FUNCTION app.competitor_price_items(uuid, uuid[]), app.competitor_price_lookup(uuid[], uuid),
  app.pdv_competitor_price_lookup(uuid, uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.competitor_price_lookup(uuid[], uuid), app.pdv_competitor_price_lookup(uuid, uuid) TO farmaerp_app;
