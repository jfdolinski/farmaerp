-- Consulta de preços: tela de autoatendimento que lê o código de barras e mostra o preço vigente
-- para uma venda à vista e sem cliente, na filial. O cálculo é o mesmo dos descontos automáticos
-- da venda (app.auto_discounts), para o preço da consulta bater com o do caixa.
-- A permissão nova serve para um usuário só de consulta (o aparelho fica logado na loja) e não é
-- dada a nenhum perfil: quem já vê produtos ou vende também consulta.

INSERT INTO permission (code, module, name) VALUES
  ('prices.lookup', 'Vendas', 'Consultar preços pelo código de barras (tela de consulta)');

CREATE FUNCTION app.price_lookup(p_branch_id uuid, p_code text) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_product record;
  v_price numeric;
  v_final numeric;
BEGIN
  IF p_branch_id IS NULL OR NOT (
       app.has_permission('prices.lookup', p_branch_id) OR app.has_permission('products.view', p_branch_id)
       OR app.has_permission('sales.sell', p_branch_id)
     ) OR NOT EXISTS (
       SELECT 1 FROM public.branch b JOIN public.company c ON c.id = b.company_id
        WHERE b.id = p_branch_id AND b.deleted_at IS NULL AND c.economic_group_id = app.current_user_group()
     ) THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.'
      USING ERRCODE = 'FA002', DETAIL = 'Consulta de preços sem permissão na filial.';
  END IF;

  SELECT p.id, p.display_name,
         COALESCE(m.name, NULLIF(pg_catalog.btrim(p.own_manufacturer), '')) AS manufacturer,
         (SELECT b.code FROM public.product_barcode b
           WHERE b.product_id = p.id AND b.deleted_at IS NULL
           ORDER BY (b.code = app.normalize_barcode(pg_catalog.btrim(p_code))) DESC, b.is_primary DESC, b.code
           LIMIT 1) AS barcode
    INTO v_product
    FROM public.product p
    LEFT JOIN public.catalog_product cp ON cp.id = p.catalog_product_id
    LEFT JOIN public.catalog_manufacturer m ON m.id = cp.manufacturer_id
   WHERE p.id = app.find_product_id(p_code) AND p.deleted_at IS NULL;
  IF NOT FOUND THEN
    RETURN pg_catalog.jsonb_build_object('found', false);
  END IF;

  v_price := app.effective_price(v_product.id, p_branch_id);
  IF v_price IS NULL OR v_price <= 0 THEN
    RETURN pg_catalog.jsonb_build_object(
      'found', true, 'name', v_product.display_name, 'manufacturer', v_product.manufacturer, 'barcode', v_product.barcode,
      'price', NULL, 'list_price', NULL);
  END IF;

  -- Uma unidade, pagamento em dinheiro, sem cliente, convênio ou cupom.
  -- total_cents é o total de desconto da linha.
  SELECT v_price - (line ->> 'total_cents')::numeric / 100
    INTO v_final
    FROM pg_catalog.jsonb_array_elements(app.auto_discounts(
           p_branch_id,
           pg_catalog.jsonb_build_array(pg_catalog.jsonb_build_object(
             'line', 1, 'product_id', v_product.id, 'quantity', 1, 'unit_price', v_price)),
           pg_catalog.jsonb_build_object('payment_methods', pg_catalog.jsonb_build_array('cash'))
         )) AS line
   LIMIT 1;
  v_final := COALESCE(v_final, v_price);
  IF v_final <= 0 OR v_final > v_price THEN
    v_final := v_price;
  END IF;

  RETURN pg_catalog.jsonb_build_object(
    'found', true, 'name', v_product.display_name, 'manufacturer', v_product.manufacturer, 'barcode', v_product.barcode,
    'price', v_final, 'list_price', v_price);
END;
$$;
REVOKE ALL ON FUNCTION app.price_lookup(uuid, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.price_lookup(uuid, text) TO farmaerp_app;
