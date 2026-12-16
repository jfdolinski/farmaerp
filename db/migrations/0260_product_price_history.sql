-- Up Migration

-- Histórico de preços do produto numa lista só, uma linha por mudança: preço de venda (da rede e
-- das exceções da filial), margem e custo de referência, PMC (próprio e do Catálogo), custo da
-- compra e custo médio (a cada entrada de nota e estorno). Cada linha traz o valor de antes e o de
-- depois, a origem ou o motivo e quem fez.
-- Quem vê o produto vê preço, margem e PMC das filiais permitidas; custo da compra e custo médio só
-- de quem vê compras na filial, como na aba Estoque.
CREATE FUNCTION app.product_price_history(p_product_id uuid, p_since timestamptz)
RETURNS TABLE (
  occurred_at timestamptz, kind text, place text, before_value numeric, after_value numeric, origin text, author text
)
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_product public.product;
  v_allowed uuid[] := app.allowed_branch_ids();
BEGIN
  SELECT * INTO v_product FROM public.product p
   WHERE p.id = p_product_id AND p.deleted_at IS NULL AND p.economic_group_id = app.current_user_group();
  IF v_product.id IS NULL OR NOT (app.has_permission_anywhere('products.view') OR app.has_permission_anywhere('products.manage')) THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.' USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('product %s.', p_product_id);
  END IF;
  RETURN QUERY
  WITH price AS (
    -- Preço da rede (sem filial) e exceção da filial; preço vazio é a exceção encerrada.
    SELECT pp.created_at, pp.id, pp.branch_id, pp.price, pp.reason, pp.updated_by,
           pg_catalog.lag(pp.price) OVER (PARTITION BY pp.branch_id ORDER BY pp.created_at, pp.id) AS before
      FROM public.product_price pp
     WHERE pp.product_id = v_product.id AND pp.deleted_at IS NULL
  ),
  pricing AS (
    SELECT pr.created_at, pr.id, pr.branch_id, pr.margin_percent, pr.reference_cost, pr.reason, pr.user_id,
           pg_catalog.lag(pr.margin_percent) OVER w AS margin_before,
           pg_catalog.lag(pr.reference_cost) OVER w AS cost_before
      FROM public.product_pricing pr
     WHERE pr.product_id = v_product.id AND pr.deleted_at IS NULL
    WINDOW w AS (PARTITION BY pr.branch_id ORDER BY pr.created_at, pr.id)
  ),
  pmc AS (
    SELECT x.created_at, x.id, x.state, x.pmc_region, x.value, x.source, x.updated_by,
           pg_catalog.lag(x.value) OVER (PARTITION BY x.state, x.pmc_region ORDER BY x.created_at, x.id) AS before
      FROM (
        SELECT pm.created_at, pm.id, pm.state, pm.pmc_region, pm.value, pm.source, pm.updated_by
          FROM public.product_pmc pm
         WHERE pm.product_id = v_product.id AND pm.deleted_at IS NULL
        UNION ALL
        SELECT cm.created_at, cm.id, cm.state, cm.pmc_region, cm.value, 'catalog', NULL
          FROM public.catalog_product_pmc cm
         WHERE cm.catalog_product_id = v_product.catalog_product_id AND cm.deleted_at IS NULL
      ) x
  ),
  cost AS (
    -- Só as filiais em que a pessoa vê compras. O custo muda por quatro caminhos: entrada da nota
    -- de compra, nota importada (estoque de outro sistema), estorno de uma delas e devolução ao
    -- fornecedor. Entrada é o que não é estorno nem devolução.
    SELECT pc.created_at, pc.id, pc.branch_id, pc.average_cost, pc.previous_cost, pc.entry_cost,
           pc.reversal_of IS NULL AND pc.purchase_return_item_id IS NULL AS is_entry,
           pc.reversal_of IS NOT NULL AS is_reversal,
           pc.purchase_return_item_id IS NOT NULL AS is_return,
           pc.imported_stock_item_id IS NOT NULL AS is_imported,
           COALESCE(i.number::text, n.number::text) AS note_number,
           COALESCE(i.emitter_name, n.party_name) AS note_party
      FROM public.product_cost pc
      LEFT JOIN public.purchase_invoice_item it ON it.id = pc.purchase_invoice_item_id
      LEFT JOIN public.purchase_invoice i ON i.id = it.invoice_id
      LEFT JOIN public.imported_stock_note_item ni ON ni.id = pc.imported_stock_item_id
      LEFT JOIN public.imported_stock_note n ON n.id = ni.note_id
     WHERE pc.product_id = v_product.id AND pc.deleted_at IS NULL
       AND pc.branch_id = ANY (v_allowed)
       AND (app.has_permission('purchases.view', pc.branch_id) OR app.has_permission('purchases.manage', pc.branch_id))
  ),
  purchase AS (
    -- Custo da compra: só as entradas, cada uma com o custo da entrada anterior na filial.
    SELECT c.*, pg_catalog.lag(c.entry_cost) OVER (PARTITION BY c.branch_id ORDER BY c.created_at, c.id) AS entry_before
      FROM cost c
     WHERE c.is_entry
  )
  SELECT e.occurred_at, e.kind, e.place, e.before_value, e.after_value, e.origin, e.author
    FROM (
      SELECT p.created_at AS occurred_at, p.id AS row_id, 'price'::text AS kind, COALESCE(b.name, 'Rede') AS place,
             p.before AS before_value, p.price AS after_value,
             CASE WHEN p.price IS NULL THEN COALESCE('Exceção encerrada: ' || p.reason, 'Exceção encerrada') ELSE p.reason END AS origin,
             u.name AS author
        FROM price p
        LEFT JOIN public.branch b ON b.id = p.branch_id
        LEFT JOIN public.user_account u ON u.id = p.updated_by
       WHERE p.branch_id IS NULL OR p.branch_id = ANY (v_allowed)
      UNION ALL
      SELECT r.created_at, r.id, 'margin', COALESCE(b.name, 'Rede'), r.margin_before, r.margin_percent, r.reason, u.name
        FROM pricing r
        LEFT JOIN public.branch b ON b.id = r.branch_id
        LEFT JOIN public.user_account u ON u.id = r.user_id
       WHERE (r.branch_id IS NULL OR r.branch_id = ANY (v_allowed))
         AND r.margin_percent IS DISTINCT FROM r.margin_before
      UNION ALL
      SELECT r.created_at, r.id, 'reference_cost', COALESCE(b.name, 'Rede'), r.cost_before, r.reference_cost, r.reason, u.name
        FROM pricing r
        LEFT JOIN public.branch b ON b.id = r.branch_id
        LEFT JOIN public.user_account u ON u.id = r.user_id
       WHERE (r.branch_id IS NULL OR r.branch_id = ANY (v_allowed))
         AND r.reference_cost IS DISTINCT FROM r.cost_before
      UNION ALL
      SELECT m.created_at, m.id, 'pmc', m.state || CASE WHEN m.pmc_region IS NULL THEN '' ELSE ' (' || m.pmc_region || ')' END,
             m.before, m.value,
             CASE m.source WHEN 'catalog' THEN 'Catálogo' WHEN 'invoice' THEN 'Nota de entrada' ELSE 'Digitado' END, u.name
        FROM pmc m
        LEFT JOIN public.user_account u ON u.id = m.updated_by
      UNION ALL
      SELECT c.created_at, c.id, 'purchase_cost', b.name, c.entry_before, c.entry_cost,
             CASE WHEN c.is_imported THEN 'Nota importada ' ELSE 'Nota ' END || COALESCE(c.note_number, '')
               || COALESCE(' — ' || c.note_party, ''), NULL
        FROM purchase c
        JOIN public.branch b ON b.id = c.branch_id
      UNION ALL
      SELECT c.created_at, c.id, 'average_cost', b.name, c.previous_cost, c.average_cost,
             CASE WHEN c.is_return THEN 'Devolução ao fornecedor da nota '
                  WHEN c.is_reversal THEN 'Estorno da nota '
                  WHEN c.is_imported THEN 'Nota importada '
                  ELSE 'Entrada da nota ' END || COALESCE(c.note_number, ''), NULL
        FROM cost c
        JOIN public.branch b ON b.id = c.branch_id
    ) e
   WHERE p_since IS NULL OR e.occurred_at >= p_since
   -- Mesma hora (mesma transação): o id, que cresce com o tempo, desempata.
   ORDER BY e.occurred_at DESC, e.row_id DESC, e.kind
   LIMIT 500;
END;
$$;

REVOKE ALL ON FUNCTION app.product_price_history(uuid, timestamptz) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.product_price_history(uuid, timestamptz) TO farmaerp_app;
