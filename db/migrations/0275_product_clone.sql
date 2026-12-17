-- Up Migration

-- Clonar o cadastro de um produto (pedido de 17/12). O produto novo nasce com todo o cadastro do de
-- origem, menos o que identifica o item ou é história:
--   * Copia: descrição (a nova, digitada na tela), fabricante, estrutura (subcategoria, grupos de
--     comissão e de precificação, família de preço), unidade, tipo, fracionamento, respeita PMC,
--     venda online, NCM/CEST/NBS/origem próprios, tributação própria (das notas), o controle por lote
--     de cada filial e os dados do Catálogo como cópia própria (desvinculada: tributação, imagens, PMC
--     do Catálogo, controle 344/98, fabricante), sem o número do MS.
--   * Copia, com permissão de preço (products.price na rede): o preço da rede, as exceções das
--     filiais, o PMC digitado e a margem (a vigente de cada um, sem o histórico). Sem a permissão, o
--     clone sai sem nenhum deles (tudo ou nada: uma filial pulada cairia no preço da rede sem aviso).
--   * Copia, com permissão de regras (rules.manage na rede): as regras e os descontos do próprio
--     produto que estão em vigor ou agendados (menos o cupom, cujo código é único). Sem a permissão,
--     sai sem eles.
--   * Não copia: códigos de barras (nem os do Catálogo), códigos e vínculos de fornecedor, número do MS,
--     código do sistema anterior, estoque, lotes, movimentações, custos (o custo de referência começa
--     vazio), curva ABC, mínimo e máximo, vendas, metas, PBM e histórico de preços e de status.
-- Como todo produto precisa de um código de barras principal, o clone recebe o que a tela informar
-- ou, sem ele, um código interno com o código do produto novo (cadastre o código de barras depois).
-- A origem fica no produto (cloned_from_id) e o clone entra na auditoria do produto novo.

ALTER TABLE product ADD COLUMN cloned_from_id uuid REFERENCES product (id);
CREATE INDEX product_cloned_from_id_idx ON product (cloned_from_id);
CREATE OR REPLACE VIEW v_product WITH (security_invoker = true) AS SELECT * FROM product WHERE deleted_at IS NULL;

ALTER TABLE product_catalog_event DROP CONSTRAINT product_catalog_event_kind_check;
ALTER TABLE product_catalog_event ADD CONSTRAINT product_catalog_event_kind_check CHECK (kind IN (
  'search', 'lookup', 'linked', 'changed', 'unlinked', 'refreshed', 'blocked', 'unblocked', 'detached', 'cloned'
));

/*
 * p_data: displayName (obrigatória), barcode e barcodeIsInternal (opcionais). Devolve o produto novo,
 * o código principal dele e o que ficou de fora por falta de permissão.
 */
CREATE FUNCTION app.clone_product(p_product_id uuid, p_data jsonb) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_group uuid := app.require_products_manage();
  v_source public.product;
  v_item public.catalog_product;
  v_new public.product;
  v_copy uuid;
  v_barcode text := NULLIF(pg_catalog.btrim(p_data ->> 'barcode'), '');
  v_internal boolean := COALESCE((p_data ->> 'barcodeIsInternal')::boolean, false);
  v_suffix integer := 0;
  v_reason text;
  v_can_price boolean := app.has_permission('products.price');
  v_can_rules boolean := app.has_permission('rules.manage');
  v_has_prices boolean;
  v_has_rules boolean;
BEGIN
  SELECT * INTO v_source FROM public.product p
   WHERE p.id = p_product_id AND p.economic_group_id = v_group AND p.deleted_at IS NULL;
  IF v_source.id IS NULL THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.'
      USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('clone_product: product %s.', p_product_id);
  END IF;
  v_reason := pg_catalog.format('Clonado do produto %s', v_source.code);

  INSERT INTO public.product (
    economic_group_id, display_name, own_manufacturer, category_id, commission_group_id, pricing_group_id,
    price_family_id, uses_pmc, online_sale_blocked, fraction_quantity, own_ncm, own_cest, own_nbs, tax_origin, unit, kind,
    cloned_from_id
  ) VALUES (
    v_group, pg_catalog.btrim(COALESCE(p_data ->> 'displayName', '')), v_source.own_manufacturer, v_source.category_id,
    v_source.commission_group_id, v_source.pricing_group_id, v_source.price_family_id, v_source.uses_pmc,
    v_source.online_sale_blocked, v_source.fraction_quantity, v_source.own_ncm, v_source.own_cest, v_source.own_nbs,
    v_source.tax_origin, v_source.unit, v_source.kind, v_source.id
  ) RETURNING * INTO v_new;

  -- Catálogo: cópia própria do item, desvinculada (o item é um só por produto), sem o MS.
  SELECT * INTO v_item FROM public.catalog_product cp WHERE cp.id = v_source.catalog_product_id AND cp.deleted_at IS NULL;
  IF v_item.id IS NOT NULL THEN
    v_copy := app.catalog_copy_item(v_item.id, v_new.id, 'detached', NULL);
    UPDATE public.catalog_product SET ms_registration = NULL WHERE id = v_copy;
    -- PMC do Catálogo: a cópia nasce com todas as linhas na mesma hora, e aí a mais nova de cada
    -- estado e região deixaria de ser a que vale. Fica só a que vale na origem.
    UPDATE public.catalog_product_pmc SET deleted_at = pg_catalog.now()
     WHERE catalog_product_id = v_copy AND deleted_at IS NULL;
    INSERT INTO public.catalog_product_pmc (catalog_product_id, state, pmc_region, value, factory_price)
    SELECT DISTINCT ON (cm.state, cm.pmc_region) v_copy, cm.state, cm.pmc_region, cm.value, cm.factory_price
      FROM public.catalog_product_pmc cm
     WHERE cm.catalog_product_id = v_item.id AND cm.deleted_at IS NULL
     ORDER BY cm.state, cm.pmc_region, cm.created_at DESC, cm.id DESC;
    PERFORM app.product_catalog_switch(v_new.id, v_copy);
  END IF;
  INSERT INTO public.product_catalog_event (
    economic_group_id, product_id, kind, source, catalog_product_id, previous_catalog_product_id, user_id
  ) VALUES (v_group, v_new.id, 'cloned', 'manual', v_copy, v_item.id, app.current_user_id());

  -- Código principal: o informado ou um interno com o código do produto novo.
  IF v_barcode IS NULL THEN
    v_internal := true;
    v_barcode := v_new.code::text;
    WHILE EXISTS (
      SELECT 1 FROM public.product_barcode b
       WHERE b.economic_group_id = v_group AND b.code = v_barcode AND b.deleted_at IS NULL
    ) LOOP
      v_suffix := v_suffix + 1;
      v_barcode := v_new.code::text || pg_catalog.lpad(v_suffix::text, 2, '0');
    END LOOP;
  END IF;
  PERFORM app.insert_product_barcode(v_group, v_new.id, v_barcode, v_internal, true, true, true, NULL, NULL);

  -- Controle por lote de cada filial (as linhas nascem com o produto).
  UPDATE public.product_branch_status s
     SET tracks_batches = o.tracks_batches
    FROM public.product_branch_status o
   WHERE s.product_id = v_new.id AND s.deleted_at IS NULL
     AND o.product_id = v_source.id AND o.branch_id = s.branch_id AND o.deleted_at IS NULL
     AND o.tracks_batches IS DISTINCT FROM s.tracks_batches;

  -- Tributação própria (das notas importadas).
  INSERT INTO public.product_tax_rule (
    economic_group_id, product_id, tax_regime, state, cfop, origin, icms_cst, icms_csosn, icms_rate, pis_cst, pis_rate,
    cofins_cst, cofins_rate, benefit_code, source_emitted_at
  )
  SELECT v_group, v_new.id, t.tax_regime, t.state, t.cfop, t.origin, t.icms_cst, t.icms_csosn, t.icms_rate, t.pis_cst,
         t.pis_rate, t.cofins_cst, t.cofins_rate, t.benefit_code, t.source_emitted_at
    FROM public.product_tax_rule t
   WHERE t.product_id = v_source.id AND t.deleted_at IS NULL;

  -- Preços: o vigente de cada lugar (rede e filiais), sem o histórico.
  v_has_prices := EXISTS (SELECT 1 FROM public.product_price x WHERE x.product_id = v_source.id AND x.deleted_at IS NULL)
               OR EXISTS (SELECT 1 FROM public.product_pmc x WHERE x.product_id = v_source.id AND x.deleted_at IS NULL)
               OR EXISTS (SELECT 1 FROM public.product_pricing x
                           WHERE x.product_id = v_source.id AND x.deleted_at IS NULL AND x.margin_percent IS NOT NULL);
  IF v_can_price THEN
    INSERT INTO public.product_price (economic_group_id, product_id, branch_id, price, reason)
    SELECT v_group, v_new.id, cur.branch_id, cur.price, v_reason
      FROM (
        SELECT DISTINCT ON (pp.branch_id) pp.branch_id, pp.price
          FROM public.product_price pp
         WHERE pp.product_id = v_source.id AND pp.deleted_at IS NULL
         ORDER BY pp.branch_id, pp.created_at DESC, pp.id DESC
      ) cur
     WHERE cur.price IS NOT NULL
     ORDER BY cur.branch_id NULLS FIRST;

    -- PMC da loja: só onde ele vale na origem (mais novo que o do Catálogo no mesmo estado e região);
    -- no clone ele nasce depois da cópia do Catálogo e continua valendo.
    INSERT INTO public.product_pmc (economic_group_id, product_id, state, pmc_region, value, source)
    SELECT v_group, v_new.id, cur.state, cur.pmc_region, cur.value, cur.source
      FROM (
        SELECT DISTINCT ON (pm.state, pm.pmc_region) pm.state, pm.pmc_region, pm.value, pm.source, pm.created_at, pm.id
          FROM public.product_pmc pm
         WHERE pm.product_id = v_source.id AND pm.deleted_at IS NULL
         ORDER BY pm.state, pm.pmc_region, pm.created_at DESC, pm.id DESC
      ) cur
     WHERE NOT EXISTS (
       SELECT 1 FROM public.catalog_product_pmc cm
        WHERE cm.catalog_product_id = v_item.id AND cm.deleted_at IS NULL
          AND cm.state = cur.state AND cm.pmc_region IS NOT DISTINCT FROM cur.pmc_region
          AND (cm.created_at, cm.id) > (cur.created_at, cur.id)
     );

    -- A margem, sem o custo de referência (o clone ainda não tem custo).
    INSERT INTO public.product_pricing (economic_group_id, product_id, branch_id, margin_percent, reason, user_id)
    SELECT v_group, v_new.id, cur.branch_id, cur.margin_percent, v_reason, app.current_user_id()
      FROM (
        SELECT DISTINCT ON (pr.branch_id) pr.branch_id, pr.margin_percent
          FROM public.product_pricing pr
         WHERE pr.product_id = v_source.id AND pr.deleted_at IS NULL
         ORDER BY pr.branch_id, pr.created_at DESC, pr.id DESC
      ) cur
     WHERE cur.margin_percent IS NOT NULL;
  END IF;

  -- Regras e descontos do próprio produto, em vigor ou agendados.
  v_has_rules := EXISTS (SELECT 1 FROM public.product_rule r
                          WHERE r.product_id = v_source.id AND r.level = 'product' AND r.deleted_at IS NULL
                            AND (r.valid_to IS NULL OR r.valid_to > pg_catalog.now()))
              OR EXISTS (SELECT 1 FROM public.discount_rule d
                          WHERE d.product_id = v_source.id AND d.level = 'product' AND d.deleted_at IS NULL AND d.kind <> 'coupon'
                            AND (d.valid_to IS NULL OR d.valid_to > pg_catalog.now()));
  IF v_can_rules THEN
    INSERT INTO public.product_rule (
      economic_group_id, rule_type_id, level, product_id, branch_id, value, priority, valid_from, valid_to, reason
    )
    SELECT v_group, r.rule_type_id, 'product', v_new.id, r.branch_id, r.value, r.priority, r.valid_from, r.valid_to,
           COALESCE(r.reason, v_reason)
      FROM public.product_rule r
     WHERE r.product_id = v_source.id AND r.level = 'product' AND r.deleted_at IS NULL
       AND (r.valid_to IS NULL OR r.valid_to > pg_catalog.now());

    INSERT INTO public.discount_rule (
      economic_group_id, branch_id, name, kind, level, product_id, percent, buy_quantity, pay_quantity, min_quantity,
      payment_method, customer_group_id, agreement_id, min_total, coupon, stacking, valid_from, valid_to, reason, promo_price
    )
    SELECT v_group, d.branch_id, d.name, d.kind, 'product', v_new.id, d.percent, d.buy_quantity, d.pay_quantity,
           d.min_quantity, d.payment_method, d.customer_group_id, d.agreement_id, d.min_total, d.coupon, d.stacking,
           d.valid_from, d.valid_to, COALESCE(d.reason, v_reason), d.promo_price
      FROM public.discount_rule d
     WHERE d.product_id = v_source.id AND d.level = 'product' AND d.deleted_at IS NULL AND d.kind <> 'coupon'
       AND (d.valid_to IS NULL OR d.valid_to > pg_catalog.now());
  END IF;

  RETURN pg_catalog.jsonb_build_object(
    'id', v_new.id, 'code', v_new.code, 'barcode', v_barcode, 'barcodeInternal', v_internal,
    'pricesSkipped', v_has_prices AND NOT v_can_price,
    'rulesSkipped', v_has_rules AND NOT v_can_rules);
END;
$$;

REVOKE ALL ON FUNCTION app.clone_product(uuid, jsonb) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.clone_product(uuid, jsonb) TO farmaerp_app;
