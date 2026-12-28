-- Up Migration
-- Filiais com preço próprio: parte dos preços do produto. Antes percorria todas as filiais do banco,
-- de todos os clientes, para cada produto, e a tela de preços da entrada ficava mais lenta a cada
-- cliente novo (nota de 300 itens passava do tempo limite).
CREATE OR REPLACE FUNCTION app.price_exceptions(p_product_id uuid) RETURNS jsonb
LANGUAGE sql STABLE
SET search_path = ''
AS $$
  WITH last AS MATERIALIZED (
    -- O último preço de cada filial; sem valor, ela voltou a seguir o de todas.
    SELECT DISTINCT ON (pp.branch_id) pp.branch_id, pp.price
      FROM public.product_price pp
     WHERE pp.product_id = p_product_id AND pp.branch_id IS NOT NULL AND pp.deleted_at IS NULL
     ORDER BY pp.branch_id, pp.created_at DESC, pp.id DESC
  )
  SELECT COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
           'branch_id', b.id, 'branch_name', b.name, 'price', last.price) ORDER BY b.name, b.id), '[]'::jsonb)
    FROM last
    JOIN public.branch b ON b.id = last.branch_id
   WHERE b.deleted_at IS NULL AND last.price IS NOT NULL
     AND last.price IS DISTINCT FROM (SELECT app.network_price(p_product_id))
$$;

REVOKE ALL ON ALL FUNCTIONS IN SCHEMA app FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.price_exceptions(uuid) TO farmaerp_app;
