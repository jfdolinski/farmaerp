-- Up Migration

-- Desempenho da entrada de mercadoria (análise de 26/12/2026): preços da nota.
--
-- app.purchase_price_rows repetia, em cada item, a lista inteira dos produtos da família de preço.
-- Numa nota de 300 itens da mesma família eram 90 mil produtos na resposta (17 MB, 9 s, acima do
-- limite de 10 s da retaguarda), e "duplicar cadastro" na entrada põe a cópia na família da origem.
-- Agora cada linha traz só a identificação da família (id, nome e a chave família:filial) e os
-- produtos de cada família vêm uma vez só, em "families", na aba Preços da nota e em Preços pendentes.
-- Aplicar o preço na família lê os produtos dela direto do cadastro, não mais da linha.

-- Produtos de uma família de preço vistos de uma filial (preço de hoje e PMC são da filial e da UF dela).
CREATE FUNCTION app.purchase_price_family(p_family_id uuid, p_branch_id uuid) RETURNS jsonb
LANGUAGE sql STABLE
SET search_path = ''
AS $$
  SELECT COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
           'product_id', o.id, 'product_code', o.code, 'product_name', o.display_name,
           'current_price', app.effective_price_at(o.id, b.id, pg_catalog.now()),
           'network_price', app.network_price(o.id), 'exceptions', app.price_exceptions(o.id),
           'has_pmc', app.effective_pmc(o.id, b.state, b.pmc_region) IS NOT NULL)
         ORDER BY o.display_name, o.id), '[]'::jsonb)
    FROM public.product o
    JOIN public.branch b ON b.id = p_branch_id
   WHERE o.price_family_id = p_family_id AND o.deleted_at IS NULL
$$;

-- As famílias que aparecem numa lista de linhas de preço: chave "família:filial" → produtos (todos,
-- inclusive o da própria linha; a tela tira o da linha).
CREATE FUNCTION app.purchase_price_families(p_items jsonb) RETURNS jsonb
LANGUAGE sql STABLE
SET search_path = ''
AS $$
  SELECT COALESCE(pg_catalog.jsonb_object_agg(k.key, app.purchase_price_family(
           pg_catalog.split_part(k.key, ':', 1)::uuid, pg_catalog.split_part(k.key, ':', 2)::uuid)), '{}'::jsonb)
    FROM (SELECT DISTINCT r #>> '{family,key}' AS key
            FROM pg_catalog.jsonb_array_elements(p_items) r
           WHERE r #>> '{family,key}' IS NOT NULL) k
$$;

CREATE OR REPLACE FUNCTION app.purchase_price_rows(p_invoice_id uuid)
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
               -- Dentro do intervalo da estrutura, sem decisão: a tela deixa o produto fora da lista e o preço fica.
               'price_range', CASE WHEN rg.price_min IS NULL THEN NULL ELSE pg_catalog.jsonb_build_object(
                 'min', rg.price_min, 'max', rg.price_max, 'category', rg.category_name) END,
               'in_range', COALESCE(
                 app.price_for_margin(pc.entry_cost, m.margin_used) - app.network_price(p.id) BETWEEN rg.price_min AND rg.price_max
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
        LEFT JOIN LATERAL app.category_price_range(p.category_id) rg ON true
       WHERE i.id = p_invoice_id AND i.status = 'posted' AND p.kind = 'resale'
         -- Só o que mudou de custo (produto com PMC também aparece, com o PMC ao lado).
         AND pg_catalog.round(pc.entry_cost, 4) IS DISTINCT FROM pg_catalog.round(pc.previous_cost, 4)
    ) rows
$$;

CREATE OR REPLACE FUNCTION app.apply_purchase_price_row(p_invoice purchase_invoice, p_row jsonb, p_price numeric, p_margin numeric, p_family boolean, p_close boolean)
 RETURNS integer
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path = ''
AS $$
DECLARE
  v_reason text := pg_catalog.format('Entrada NF-e %s série %s', p_invoice.number, p_invoice.series);
  v_cost numeric := (p_row ->> 'entry_cost')::numeric;
  v_target record;
  v_exception record;
  v_applied integer := 0;
BEGIN
  -- O produto da nota e, quando pedido, os da família de preço (menos os que têm PMC).
  FOR v_target IN
    SELECT (p_row ->> 'product_id')::uuid AS product_id, v_reason AS reason, true AS main
    UNION ALL
    SELECT o.id, v_reason || ' (família de preço)', false
      FROM public.product o
      JOIN public.branch b ON b.id = p_invoice.branch_id
     WHERE p_family AND o.price_family_id = (p_row #>> '{family,id}')::uuid
       AND o.id <> (p_row ->> 'product_id')::uuid AND o.deleted_at IS NULL
       AND app.effective_pmc(o.id, b.state, b.pmc_region) IS NULL
  LOOP
    IF v_target.main OR app.network_price(v_target.product_id) IS DISTINCT FROM p_price THEN
      PERFORM app.set_product_price(v_target.product_id, NULL, p_price, v_target.reason);
      v_applied := v_applied + 1;
    END IF;
    IF p_close THEN
      FOR v_exception IN
        SELECT (e ->> 'branch_id')::uuid AS branch_id FROM pg_catalog.jsonb_array_elements(app.price_exceptions(v_target.product_id)) e
      LOOP
        PERFORM app.set_product_price(v_target.product_id, v_exception.branch_id, NULL, v_target.reason || ': preço específico encerrado');
      END LOOP;
    END IF;
  END LOOP;
  -- Custo e margem do cadastro na filial: o custo da entrada e a margem escolhida (ou a que o preço dá).
  INSERT INTO public.product_pricing (economic_group_id, product_id, branch_id, margin_percent, reference_cost, reason, user_id)
  VALUES (p_invoice.economic_group_id, (p_row ->> 'product_id')::uuid, p_invoice.branch_id,
          COALESCE(p_margin, CASE WHEN p_price > v_cost THEN pg_catalog.round((p_price - v_cost) * 100 / p_price, 2) ELSE 0 END),
          v_cost, v_reason, app.current_user_id());
  RETURN v_applied;
END;
$$;

CREATE OR REPLACE FUNCTION app.purchase_price_update(p_invoice_id uuid)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path = ''
AS $$
DECLARE
  v_invoice public.purchase_invoice;
  v_done public.purchase_price_update;
  v_rows jsonb;
  v_items jsonb;
BEGIN
  SELECT * INTO v_invoice FROM public.purchase_invoice i
   WHERE i.id = p_invoice_id AND i.deleted_at IS NULL AND i.economic_group_id = app.current_user_group();
  IF v_invoice.id IS NULL OR NOT (app.has_permission('purchases.view', v_invoice.branch_id)
                                  OR app.has_permission('purchases.manage', v_invoice.branch_id)) THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.' USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('purchase_invoice %s.', p_invoice_id);
  END IF;
  SELECT * INTO v_done FROM public.purchase_price_update u WHERE u.invoice_id = v_invoice.id AND u.deleted_at IS NULL;
  -- Nota fechada no modelo antigo: nada mais em aberto.
  v_rows := CASE WHEN v_done.id IS NULL THEN app.purchase_price_rows(v_invoice.id) ELSE '[]'::jsonb END;
  v_items := COALESCE((
    SELECT pg_catalog.jsonb_agg(r ORDER BY (r ->> 'item_number')::int)
      FROM pg_catalog.jsonb_array_elements(v_rows) r
     WHERE COALESCE(r #>> '{decision,status}', 'failed') IN ('scheduled', 'failed')
  ), '[]'::jsonb);
  RETURN pg_catalog.jsonb_build_object(
    'posted', v_invoice.status = 'posted',
    'done', CASE WHEN v_done.id IS NULL THEN NULL ELSE pg_catalog.jsonb_build_object(
      'applied', v_done.applied, 'at', v_done.created_at, 'by', (SELECT u.name FROM public.user_account u WHERE u.id = v_done.user_id)) END,
    -- O preço que a nota atualiza é o da rede: precisa da permissão de preço em todas as filiais.
    'can_apply', v_invoice.status = 'posted' AND v_done.id IS NULL AND app.has_permission('products.price', NULL),
    'today', (pg_catalog.now() AT TIME ZONE 'America/Sao_Paulo')::date,
    'applied', (SELECT pg_catalog.count(*) FROM pg_catalog.jsonb_array_elements(v_rows) r WHERE r #>> '{decision,status}' = 'applied'),
    'discarded', (SELECT pg_catalog.count(*) FROM pg_catalog.jsonb_array_elements(v_rows) r WHERE r #>> '{decision,status}' = 'discarded'),
    'items', v_items,
    'families', app.purchase_price_families(v_items));
END;
$$;

CREATE OR REPLACE FUNCTION app.pending_purchase_prices() RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  WITH pending AS (
    SELECT COALESCE(pg_catalog.jsonb_agg(latest.item ORDER BY latest.issued_at DESC, latest.item ->> 'product_name'), '[]'::jsonb) AS items
    FROM (
      SELECT DISTINCT ON (r ->> 'product_id')
             r || pg_catalog.jsonb_build_object(
               'invoice_id', i.id, 'invoice_number', i.number, 'invoice_series', i.series, 'issued_at', i.issued_at,
               'supplier_name', i.emitter_name, 'branch_id', b.id, 'branch_name', b.name) AS item,
             i.issued_at
        FROM public.purchase_invoice i
        JOIN public.branch b ON b.id = i.branch_id
        CROSS JOIN LATERAL pg_catalog.jsonb_array_elements(app.purchase_price_rows(i.id)) r
       WHERE i.economic_group_id = app.current_user_group() AND i.deleted_at IS NULL AND i.status = 'posted'
         AND i.issued_at >= pg_catalog.now() - interval '180 days'
         AND (app.has_permission('purchases.view', i.branch_id) OR app.has_permission('purchases.manage', i.branch_id))
         AND NOT EXISTS (SELECT 1 FROM public.purchase_price_update u WHERE u.invoice_id = i.id AND u.deleted_at IS NULL)
       ORDER BY r ->> 'product_id', i.issued_at DESC, i.id DESC
    ) latest
   -- A nota mais recente decide: já aplicado ou descartado nela, a pendência antiga não volta.
   WHERE COALESCE(latest.item #>> '{decision,status}', 'failed') IN ('scheduled', 'failed')
  )
  SELECT pg_catalog.jsonb_build_object(
    'can_apply', app.has_permission('products.price', NULL),
    'today', (pg_catalog.now() AT TIME ZONE 'America/Sao_Paulo')::date,
    'items', pending.items,
    'families', app.purchase_price_families(pending.items))
    FROM pending
$$;

REVOKE ALL ON ALL FUNCTIONS IN SCHEMA app FROM PUBLIC;
