-- Up Migration

-- Atualização de preços da entrada: o produto sem margem para sugerir preço ficava sempre na lista, com
-- 0% de variação, porque sem sugestão não havia diferença para comparar com o intervalo. Sem diferença
-- entre o preço sugerido e o da rede não há o que decidir: ele vai para a linha recolhida.

CREATE OR REPLACE FUNCTION app.purchase_price_rows(p_invoice_id uuid, p_product_ids uuid[])
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path = ''
AS $$
  SELECT COALESCE(pg_catalog.jsonb_agg(row_data ORDER BY (row_data ->> 'item_number')::int), '[]'::jsonb)
    FROM (
      SELECT pg_catalog.jsonb_build_object(
               'item_number', it.item_number, 'product_id', p.id, 'product_code', p.code, 'product_name', p.display_name,
               'entry_cost', pg_catalog.round(pc.entry_cost, 4), 'previous_cost', pg_catalog.round(pc.previous_cost, 4),
               'current_price', cur.price, 'network_price', pr.network,
               'exceptions', app.price_exceptions(p.id), 'margin_percent', m.margin_used, 'margin_source', m.source,
               'suggested_price', pr.suggested,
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
               -- Sem decisão e sem nada a mudar: a tela recolhe o produto e o preço de hoje fica. É o que está
               -- dentro do intervalo da estrutura ou o que não tem diferença (sem margem para sugerir, ou com a
               -- sugestão igual ao preço), com ou sem intervalo; vendido pelo custo ou abaixo, continua à vista.
               'price_range', CASE WHEN rg.price_min IS NULL THEN NULL ELSE pg_catalog.jsonb_build_object(
                 'min', rg.price_min, 'max', rg.price_max, 'category', rg.category_name) END,
               'in_range', COALESCE(
                 CASE WHEN COALESCE(pr.suggested, pr.network) = pr.network THEN pr.network > pc.entry_cost
                      ELSE pr.suggested - pr.network BETWEEN rg.price_min AND rg.price_max END
                 AND NOT EXISTS (SELECT 1 FROM public.purchase_price_decision d
                                  WHERE d.invoice_id = i.id AND d.product_id = p.id AND d.deleted_at IS NULL), false),
               -- Só a identificação da família: os produtos dela vêm uma vez só, em app.purchase_price_family
               -- (repetidos em cada linha, o tamanho da resposta crescia com o quadrado da família).
               'family', CASE WHEN p.price_family_id IS NULL THEN NULL ELSE pg_catalog.jsonb_build_object(
                 'id', g.id, 'name', g.name, 'key', g.id::text || ':' || b.id::text) END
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
        CROSS JOIN LATERAL (
          SELECT app.price_for_margin(pc.entry_cost, m.margin_used) AS suggested, app.network_price(p.id) AS network
        ) pr
        LEFT JOIN LATERAL app.category_price_range(p.category_id) rg ON true
       WHERE i.id = p_invoice_id AND i.status = 'posted' AND p.kind = 'resale'
         AND (p_product_ids IS NULL OR it.product_id = ANY (p_product_ids))
         -- Só o que mudou de custo (produto com PMC também aparece, com o PMC ao lado).
         AND pg_catalog.round(pc.entry_cost, 4) IS DISTINCT FROM pg_catalog.round(pc.previous_cost, 4)
    ) rows
$$;

REVOKE ALL ON ALL FUNCTIONS IN SCHEMA app FROM PUBLIC;
