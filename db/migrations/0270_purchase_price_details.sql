-- Up Migration

-- Telas de preço (atualização de preços da entrada, Preços pendentes e aba Preços do produto):
-- 1. a linha da entrada traz o que veio na nota (nome no XML, código de barras, código no fornecedor
--    e o fracionamento usado na entrada) e as promoções do produto válidas na data da entrada;
-- 2. a opção "Respeita PMC" do produto passa a ser mudada também nas telas de preço, sem passar pelo
--    cadastro inteiro.

-- Promoções do produto (regras de desconto da tela Descontos) válidas na filial num momento. Conta só
-- o que pega o produto pelo alvo da regra (produto, família, fabricante, categoria ou grupo), do jeito
-- que o motor de descontos compara (app.product_discount_subject); ficam de fora o padrão da loja e os
-- tipos que dependem da venda (forma de pagamento, cliente, convênio, aniversário, total e cupom).
-- Regra encerrada depois daquele momento ainda valia nele. Uso interno: quem chama confere a permissão.
CREATE FUNCTION app.product_promotions_at(p_product_id uuid, p_branch_id uuid, p_at timestamptz) RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
           'id', r.id, 'name', r.name, 'kind', r.kind, 'percent', r.percent, 'promo_price', r.promo_price,
           'buy_quantity', r.buy_quantity, 'pay_quantity', r.pay_quantity, 'min_quantity', r.min_quantity,
           'valid_from', r.valid_from, 'valid_to', r.valid_to, 'branch_only', r.branch_id IS NOT NULL)
         ORDER BY r.valid_to NULLS LAST, r.name, r.id), '[]'::jsonb)
    FROM public.discount_rule r
    JOIN public.branch b ON b.id = p_branch_id
    JOIN public.company c ON c.id = b.company_id AND c.economic_group_id = r.economic_group_id
    CROSS JOIN LATERAL (SELECT app.product_discount_subject(p_product_id) AS s) subject
   WHERE (r.branch_id IS NULL OR r.branch_id = p_branch_id)
     AND r.kind IN ('product', 'promotion', 'buy_x_pay_y', 'quantity')
     AND r.level <> 'store_default'
     AND r.valid_from <= p_at AND (r.valid_to IS NULL OR r.valid_to > p_at)
     AND (r.deleted_at IS NULL OR r.deleted_at > p_at)
     AND COALESCE(r.product_id, r.product_group_id, r.manufacturer_id, r.category_id)::text
         = subject.s ->> CASE r.level WHEN 'product' THEN 'id' ELSE r.level || '_id' END
$$;
REVOKE ALL ON FUNCTION app.product_promotions_at(uuid, uuid, timestamptz) FROM PUBLIC;

-- Mesma lista de antes (as chaves antigas não mudam: aplicar, descartar e agendar leem a lista), com o
-- que veio na nota e as promoções na data da entrada (o lançamento da nota).
CREATE OR REPLACE FUNCTION app.purchase_price_rows(p_invoice_id uuid) RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT COALESCE(pg_catalog.jsonb_agg(row_data ORDER BY (row_data ->> 'item_number')::int), '[]'::jsonb)
    FROM (
      SELECT pg_catalog.jsonb_build_object(
               'item_number', it.item_number, 'product_id', p.id, 'product_code', p.code, 'product_name', p.display_name,
               'entry_cost', pg_catalog.round(pc.entry_cost, 4), 'previous_cost', pg_catalog.round(pc.previous_cost, 4),
               'current_price', cur.price, 'network_price', app.network_price(p.id),
               'exceptions', app.price_exceptions(p.id), 'margin_percent', m.margin_used, 'margin_source', m.source,
               'suggested_price', app.price_for_margin(pc.entry_cost, m.margin_used),
               'pmc', app.effective_pmc(p.id, b.state, b.pmc_region),
               'factory_price', app.effective_factory_price(p.id, b.state, b.pmc_region),
               'uses_pmc', p.uses_pmc,
               -- O que veio na nota: nome no XML, código de barras (o da nota ou, sem ele, o principal do
               -- produto), código no fornecedor e o fracionamento com que o item entrou no estoque.
               'xml_name', it.description,
               'barcode', COALESCE(it.barcode, it.tax_barcode, (
                 SELECT pb.code FROM public.product_barcode pb
                  WHERE pb.product_id = p.id AND pb.deleted_at IS NULL
                  ORDER BY pb.is_primary DESC, pb.created_at, pb.id LIMIT 1)),
               'supplier_code', it.supplier_code,
               'fraction', it.posted_fraction,
               'entered_at', entry.at,
               'promotions', app.product_promotions_at(p.id, b.id, entry.at),
               'decision', (
                 SELECT pg_catalog.jsonb_build_object(
                          'status', d.status, 'price', d.price, 'margin_percent', d.margin_percent, 'scheduled_for', d.scheduled_for,
                          'applied_at', d.applied_at, 'message', d.message, 'at', d.created_at,
                          'by', (SELECT u.name FROM public.user_account u WHERE u.id = d.user_id))
                   FROM public.purchase_price_decision d
                  WHERE d.invoice_id = i.id AND d.product_id = p.id AND d.deleted_at IS NULL),
               'family', CASE WHEN p.price_family_id IS NULL THEN NULL ELSE pg_catalog.jsonb_build_object(
                 'id', g.id, 'name', g.name,
                 'products', COALESCE((
                   SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                            'product_id', o.id, 'product_code', o.code, 'product_name', o.display_name,
                            'current_price', app.effective_price_at(o.id, b.id, pg_catalog.now()),
                            'network_price', app.network_price(o.id), 'exceptions', app.price_exceptions(o.id),
                            'has_pmc', app.effective_pmc(o.id, b.state, b.pmc_region) IS NOT NULL)
                          ORDER BY o.display_name, o.id)
                     FROM public.product o
                    WHERE o.price_family_id = p.price_family_id AND o.id <> p.id AND o.deleted_at IS NULL
                 ), '[]'::jsonb)) END
             ) AS row_data
        FROM public.purchase_invoice i
        JOIN public.branch b ON b.id = i.branch_id
        JOIN public.purchase_invoice_item it ON it.invoice_id = i.id AND it.deleted_at IS NULL
        JOIN public.product p ON p.id = it.product_id
        JOIN public.product_cost pc ON pc.purchase_invoice_item_id = it.id AND pc.reversal_of IS NULL AND pc.deleted_at IS NULL
             AND NOT EXISTS (SELECT 1 FROM public.product_cost r WHERE r.reversal_of = pc.id AND r.deleted_at IS NULL)
        LEFT JOIN public.product_group g ON g.id = p.price_family_id
        -- Data da entrada: o último lançamento da nota (a troca de fracionamento refaz o custo, não a data).
        CROSS JOIN LATERAL (
          SELECT COALESCE((SELECT pg_catalog.max(e.created_at) FROM public.purchase_invoice_event e
                            WHERE e.invoice_id = i.id AND e.kind = 'posted' AND e.deleted_at IS NULL), pc.created_at) AS at
        ) entry
        CROSS JOIN LATERAL (SELECT app.effective_price_at(p.id, b.id, pg_catalog.now()) AS price) cur
        CROSS JOIN LATERAL (
          SELECT COALESCE(ep.margin_percent,
                          CASE WHEN cur.price > 0 AND pc.previous_cost IS NOT NULL AND pc.previous_cost < cur.price
                               THEN pg_catalog.round((cur.price - pc.previous_cost) * 100 / cur.price, 2) END) AS margin_used,
                 CASE WHEN ep.margin_percent IS NOT NULL THEN 'product'
                      WHEN cur.price > 0 AND pc.previous_cost IS NOT NULL AND pc.previous_cost < cur.price THEN 'current' END AS source
            FROM app.effective_pricing(p.id, b.id) ep
        ) m
       WHERE i.id = p_invoice_id AND i.status = 'posted' AND p.kind = 'resale'
         -- Só o que mudou de custo (produto com PMC também aparece, com o PMC ao lado).
         AND pg_catalog.round(pc.entry_cost, 4) IS DISTINCT FROM pg_catalog.round(pc.previous_cost, 4)
    ) rows
$$;

-- "Respeita PMC" do produto, sem passar pelo cadastro inteiro (telas de preço). Vale para a rede: pede a
-- permissão de preço em todas as filiais, ou a de alterar o cadastro. Ligado, o preço acima do PMC da
-- filial passa a ser recusado ao salvar. Fica registrado como no cadastro (quem mudou e quando, nas
-- colunas padrão do produto). Devolve se mudou.
CREATE FUNCTION app.set_product_uses_pmc(p_product_id uuid, p_uses_pmc boolean) RETURNS boolean
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  target public.product;
BEGIN
  IF NOT (app.has_permission('products.price', NULL) OR app.has_permission('products.manage', NULL)) THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.'
      USING ERRCODE = 'FA002', DETAIL = 'set_product_uses_pmc sem products.price nem products.manage na rede.';
  END IF;
  IF p_uses_pmc IS NULL THEN
    RAISE EXCEPTION 'Alguns dados informados são inválidos.' USING ERRCODE = 'FA005', DETAIL = 'uses_pmc vazio.';
  END IF;
  target := app.lock_product(p_product_id);
  IF target.uses_pmc = p_uses_pmc THEN
    RETURN false;
  END IF;
  UPDATE public.product SET uses_pmc = p_uses_pmc WHERE id = target.id;
  RETURN true;
END;
$$;

REVOKE ALL ON FUNCTION app.set_product_uses_pmc(uuid, boolean) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.set_product_uses_pmc(uuid, boolean) TO farmaerp_app;
