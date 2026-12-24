-- Up Migration

-- Intervalo de alteração de preço (pedido de 24/12): na estrutura de produtos, o departamento, a categoria
-- e a subcategoria podem ter um intervalo em reais (ex.: de -2,50 a 0,10). Na entrada de mercadoria, o
-- produto cuja diferença entre o preço sugerido e o preço da rede cai nele (limites incluídos) sai da
-- atualização de preços e fica com o preço de hoje. O custo é gravado do mesmo jeito.
ALTER TABLE product_category
  ADD COLUMN price_change_min numeric(12, 2),
  ADD COLUMN price_change_max numeric(12, 2),
  ADD CONSTRAINT product_category_price_range_check CHECK (
    (price_change_min IS NULL) = (price_change_max IS NULL)
    AND (price_change_min IS NULL OR price_change_min <= price_change_max));
CREATE OR REPLACE VIEW v_product_category WITH (security_invoker = true) AS SELECT * FROM product_category WHERE deleted_at IS NULL;

-- Intervalo que vale para a categoria do produto: o do nível mais específico preenchido. Uso interno.
CREATE FUNCTION app.category_price_range(p_category_id uuid)
RETURNS TABLE (price_min numeric, price_max numeric, category_name text)
LANGUAGE sql STABLE
SET search_path = ''
AS $$
  SELECT c.price_change_min, c.price_change_max, c.name
    FROM public.product_category sub
    LEFT JOIN public.product_category mid ON mid.id = sub.parent_id
    JOIN public.product_category c ON c.id IN (sub.id, mid.id, mid.parent_id)
   WHERE sub.id = p_category_id AND c.deleted_at IS NULL AND c.price_change_min IS NOT NULL
   ORDER BY c.level DESC LIMIT 1
$$;

-- Grava (ou tira, com os dois vazios) o intervalo de um nível da estrutura.
CREATE FUNCTION app.set_category_price_range(p_id uuid, p_min numeric, p_max numeric) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  group_id uuid := app.require_products_manage();
BEGIN
  IF (p_min IS NULL) <> (p_max IS NULL) OR p_min > p_max OR pg_catalog.abs(p_min) > 9999999 OR pg_catalog.abs(p_max) > 9999999 THEN
    RAISE EXCEPTION 'O intervalo de preço é inválido.' USING ERRCODE = 'FA414', DETAIL = pg_catalog.format('De %s a %s.', p_min, p_max);
  END IF;
  UPDATE public.product_category c SET price_change_min = p_min, price_change_max = p_max
   WHERE c.id = p_id AND c.economic_group_id = group_id AND c.deleted_at IS NULL;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.'
      USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('product_category %s.', p_id);
  END IF;
END;
$$;

-- Linhas da atualização de preços: a função da 0270 com o intervalo e se o produto está dentro dele.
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
               -- Dentro do intervalo da estrutura, sem decisão: a tela deixa o produto fora da lista e o preço fica.
               'price_range', CASE WHEN rg.price_min IS NULL THEN NULL ELSE pg_catalog.jsonb_build_object(
                 'min', rg.price_min, 'max', rg.price_max, 'category', rg.category_name) END,
               'in_range', COALESCE(
                 app.price_for_margin(pc.entry_cost, m.margin_used) - app.network_price(p.id) BETWEEN rg.price_min AND rg.price_max
                 AND NOT EXISTS (SELECT 1 FROM public.purchase_price_decision d
                                  WHERE d.invoice_id = i.id AND d.product_id = p.id AND d.deleted_at IS NULL), false),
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
        LEFT JOIN LATERAL app.category_price_range(p.category_id) rg ON true
       WHERE i.id = p_invoice_id AND i.status = 'posted' AND p.kind = 'resale'
         -- Só o que mudou de custo (produto com PMC também aparece, com o PMC ao lado).
         AND pg_catalog.round(pc.entry_cost, 4) IS DISTINCT FROM pg_catalog.round(pc.previous_cost, 4)
    ) rows
$$;
-- Mesclagem: a função da 0329 levando também o intervalo.
CREATE OR REPLACE FUNCTION app.registry_merge_category(p_source uuid, p_target uuid, p_user uuid) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  target public.product_category;
  child public.product_category;
  twin uuid;
BEGIN
  SELECT * INTO target FROM public.product_category WHERE id = p_target;

  FOR child IN
    SELECT * FROM public.product_category c WHERE c.parent_id = p_source AND c.deleted_at IS NULL ORDER BY c.id
  LOOP
    SELECT c.id INTO twin FROM public.product_category c
     WHERE c.parent_id = p_target AND c.deleted_at IS NULL AND pg_catalog.lower(c.name) = pg_catalog.lower(child.name);
    IF twin IS NULL THEN
      INSERT INTO public.product_category (economic_group_id, parent_id, level, name, updated_by)
      VALUES (target.economic_group_id, p_target, child.level, child.name, p_user)
      RETURNING id INTO twin;
      -- A subcategoria nova nasce com os dias padrão; aqui valem os da que sai, copiados logo adiante.
      UPDATE public.stock_coverage_rule SET deleted_at = pg_catalog.now(), updated_by = p_user
       WHERE category_id = twin AND deleted_at IS NULL;
    END IF;
    PERFORM app.registry_merge_category(child.id, twin, p_user);
    twin := NULL;
  END LOOP;

  -- Todos os produtos, também os excluídos, para os relatórios antigos acharem a categoria que ficou.
  UPDATE public.product SET category_id = p_target, updated_by = p_user WHERE category_id = p_source;
  PERFORM app.registry_merge_rules('category_id', p_source, p_target, p_user);

  -- Curva ABC e cobertura de estoque por categoria: a da que fica vale; sem ela, vai a da que sai.
  INSERT INTO public.product_abc_category_rule (economic_group_id, branch_id, category_id, a_min, b_min, c_min, d_min, updated_by)
  SELECT r.economic_group_id, r.branch_id, p_target, r.a_min, r.b_min, r.c_min, r.d_min, p_user
    FROM public.product_abc_category_rule r
   WHERE r.category_id = p_source AND r.deleted_at IS NULL
     AND NOT EXISTS (SELECT 1 FROM public.product_abc_category_rule t
                      WHERE t.category_id = p_target AND t.branch_id = r.branch_id AND t.deleted_at IS NULL);
  UPDATE public.product_abc_category_rule SET deleted_at = pg_catalog.now(), updated_by = p_user
   WHERE category_id = p_source AND deleted_at IS NULL;

  INSERT INTO public.stock_coverage_rule (economic_group_id, branch_id, category_id, a_min_days, a_max_days, b_min_days,
    b_max_days, c_min_days, c_max_days, d_min_days, d_max_days, updated_by)
  SELECT r.economic_group_id, r.branch_id, p_target, r.a_min_days, r.a_max_days, r.b_min_days, r.b_max_days,
         r.c_min_days, r.c_max_days, r.d_min_days, r.d_max_days, p_user
    FROM public.stock_coverage_rule r
   WHERE r.category_id = p_source AND r.deleted_at IS NULL
     AND NOT EXISTS (SELECT 1 FROM public.stock_coverage_rule t
                      WHERE t.category_id = p_target AND t.branch_id IS NOT DISTINCT FROM r.branch_id AND t.deleted_at IS NULL);
  UPDATE public.stock_coverage_rule SET deleted_at = pg_catalog.now(), updated_by = p_user
   WHERE category_id = p_source AND deleted_at IS NULL;

  -- Intervalo de preço: o da que fica vale; sem ele, vai o da que sai.
  UPDATE public.product_category t SET price_change_min = s.price_change_min, price_change_max = s.price_change_max, updated_by = p_user
    FROM public.product_category s
   WHERE t.id = p_target AND s.id = p_source AND t.price_change_min IS NULL AND s.price_change_min IS NOT NULL;

  UPDATE public.product_category SET deleted_at = pg_catalog.now(), updated_by = p_user WHERE id = p_source;
END;
$$;
REVOKE ALL ON ALL FUNCTIONS IN SCHEMA app FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.set_category_price_range(uuid, numeric, numeric) TO farmaerp_app;
