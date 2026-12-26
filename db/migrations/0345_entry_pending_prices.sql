-- Up Migration

-- Desempenho da entrada de mercadoria, entrega 3 (medição de 26/12/2026 com 12 mil notas de um ano).

-- 1) Preços pendentes: a consulta montava as linhas de preço de TODAS as notas lançadas dos últimos
--    180 dias (6 mil notas: 2,4 s) para depois ficar com a nota mais recente de cada produto. Agora
--    acha primeiro, só com as tabelas, a nota mais recente de cada produto que mudou de custo, e monta
--    as linhas só desses produtos nessas notas. O resultado é o mesmo.

-- As linhas de preço de uma nota; com p_product_ids, só as desses produtos.
CREATE FUNCTION app.purchase_price_rows(p_invoice_id uuid, p_product_ids uuid[])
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
         AND (p_product_ids IS NULL OR it.product_id = ANY (p_product_ids))
         -- Só o que mudou de custo (produto com PMC também aparece, com o PMC ao lado).
         AND pg_catalog.round(pc.entry_cost, 4) IS DISTINCT FROM pg_catalog.round(pc.previous_cost, 4)
    ) rows
$$;

CREATE OR REPLACE FUNCTION app.purchase_price_rows(p_invoice_id uuid) RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT app.purchase_price_rows(p_invoice_id, NULL)
$$;

CREATE OR REPLACE FUNCTION app.pending_purchase_prices() RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  WITH latest AS (
    -- A nota mais recente de cada produto, entre as que trazem linha de preço para ele (as mesmas
    -- condições de app.purchase_price_rows: revenda, custo não estornado e diferente do anterior).
    SELECT DISTINCT ON (it.product_id) it.product_id, i.id AS invoice_id
      FROM public.purchase_invoice i
      JOIN public.purchase_invoice_item it ON it.invoice_id = i.id AND it.deleted_at IS NULL
      JOIN public.product p ON p.id = it.product_id AND p.kind = 'resale'
      JOIN public.product_cost pc ON pc.purchase_invoice_item_id = it.id AND pc.reversal_of IS NULL AND pc.deleted_at IS NULL
           AND NOT EXISTS (SELECT 1 FROM public.product_cost r WHERE r.reversal_of = pc.id AND r.deleted_at IS NULL)
     WHERE i.economic_group_id = (SELECT app.current_user_group()) AND i.deleted_at IS NULL AND i.status = 'posted'
       AND i.issued_at >= pg_catalog.now() - interval '180 days'
       AND (i.branch_id = ANY ((SELECT app.permitted_branch_ids('purchases.view'))::uuid[])
            OR i.branch_id = ANY ((SELECT app.permitted_branch_ids('purchases.manage'))::uuid[]))
       AND NOT EXISTS (SELECT 1 FROM public.purchase_price_update u WHERE u.invoice_id = i.id AND u.deleted_at IS NULL)
       AND pg_catalog.round(pc.entry_cost, 4) IS DISTINCT FROM pg_catalog.round(pc.previous_cost, 4)
     ORDER BY it.product_id, i.issued_at DESC, i.id DESC
  ), wanted AS (
    SELECT l.invoice_id, pg_catalog.array_agg(l.product_id) AS product_ids FROM latest l GROUP BY l.invoice_id
  ), pending AS (
    SELECT COALESCE(pg_catalog.jsonb_agg(found.item ORDER BY found.issued_at DESC, found.item ->> 'product_name'), '[]'::jsonb) AS items
      FROM (
        -- O mesmo produto em dois itens da nota: fica uma linha, como antes.
        SELECT DISTINCT ON (r ->> 'product_id')
               r || pg_catalog.jsonb_build_object(
                 'invoice_id', i.id, 'invoice_number', i.number, 'invoice_series', i.series, 'issued_at', i.issued_at,
                 'supplier_name', i.emitter_name, 'branch_id', b.id, 'branch_name', b.name) AS item,
               i.issued_at
          FROM wanted w
          JOIN public.purchase_invoice i ON i.id = w.invoice_id
          JOIN public.branch b ON b.id = i.branch_id
          CROSS JOIN LATERAL pg_catalog.jsonb_array_elements(app.purchase_price_rows(i.id, w.product_ids)) r
         ORDER BY r ->> 'product_id'
      ) found
     -- A nota mais recente decide: já aplicado ou descartado nela, a pendência antiga não volta.
     WHERE COALESCE(found.item #>> '{decision,status}', 'failed') IN ('scheduled', 'failed')
  )
  SELECT pg_catalog.jsonb_build_object(
    'can_apply', app.has_permission('products.price', NULL),
    'today', (pg_catalog.now() AT TIME ZONE 'America/Sao_Paulo')::date,
    'items', pending.items,
    'families', app.purchase_price_families(pending.items))
    FROM pending
$$;

-- 2) Conferência das plaquinhas: marcar as que faltaram cruzava cada plaquinha com a lista de estados
--    inteira (o planejador espera 10 linhas da função e escolhe laço aninhado): 5 mil faltando entre
--    10 mil eram 50 milhões de comparações e 12 s, no limite do tempo da tela. Os estados viram uma
--    lista de ids antes da alteração.
CREATE OR REPLACE FUNCTION app.confirm_quote_card_check(p_branch_id uuid, p_numbers integer[], p_missing uuid[]) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  checked integer;
  lost integer;
  v_lost uuid[];
BEGIN
  PERFORM app.require_branch_permission('sales.quote_cards', p_branch_id);
  PERFORM app.require_quote_card_numbers(p_numbers);
  v_lost := ARRAY(
    SELECT s.card_id FROM app.quote_card_states(p_branch_id) s
     WHERE s.state IN ('available', 'not_returned') AND s.card_id = ANY (COALESCE(p_missing, '{}'::uuid[])));
  UPDATE public.quote_card qc
     SET condition = 'lost', condition_note = 'Não estava na conferência.', active = false, updated_by = app.current_user_id()
   WHERE qc.id = ANY (v_lost) AND qc.deleted_at IS NULL AND NOT (qc.number = ANY (p_numbers));
  GET DIAGNOSTICS lost = ROW_COUNT;
  UPDATE public.quote_card qc
     SET condition = CASE WHEN qc.condition = 'lost' THEN 'ok' ELSE qc.condition END,
         condition_note = CASE WHEN qc.condition = 'lost' THEN NULL ELSE qc.condition_note END,
         active = qc.active OR qc.condition = 'lost',
         seen_at = pg_catalog.now(),
         updated_by = app.current_user_id()
   WHERE qc.branch_id = p_branch_id AND qc.deleted_at IS NULL AND qc.number = ANY (p_numbers);
  GET DIAGNOSTICS checked = ROW_COUNT;
  RETURN pg_catalog.jsonb_build_object('checked', checked, 'lost', lost);
END;
$$;

REVOKE ALL ON ALL FUNCTIONS IN SCHEMA app FROM PUBLIC;
