-- Up Migration

-- Produto vendido por peso (pedido de 28/12): o preço e o estoque são por quilo e o PDV pede o peso no
-- lançamento (digitado por enquanto; depois pela etiqueta pré-pesada ou pela balança).
-- 1. o cadastro ganha "Vendido por peso", só para a unidade KG;
-- 2. "Leve X, pague Y" e o progressivo contam unidades: não valem para ele;
-- 3. o PDV recebe a marca, a subcategoria e a imagem do Catálogo, para a tela de escolha;
-- 4. no autoatendimento, um responsável confirma o peso (permissão nova, que nenhum perfil recebe).

ALTER TABLE product
  ADD COLUMN sold_by_weight boolean NOT NULL DEFAULT false,
  ADD CONSTRAINT product_sold_by_weight_check CHECK (NOT sold_by_weight OR unit = 'KG');
CREATE INDEX product_sold_by_weight_idx ON product (economic_group_id, category_id) WHERE sold_by_weight AND deleted_at IS NULL;

-- A view com SELECT * congela as colunas: recria para mostrar a nova.
CREATE OR REPLACE VIEW v_product WITH (security_invoker = true) AS
  SELECT * FROM product WHERE deleted_at IS NULL;

-- Igual à 0327, com a unidade do vendido por peso.
CREATE OR REPLACE FUNCTION app.validate_product() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF NEW.deleted_at IS NOT NULL THEN
    RETURN NEW;
  END IF;

  IF NEW.sold_by_weight AND NEW.unit IS DISTINCT FROM 'KG' THEN
    RAISE EXCEPTION 'Só produto em quilograma (KG) pode ser vendido por peso.'
      USING ERRCODE = 'FA445', DETAIL = pg_catalog.format('Unidade %s.', NEW.unit);
  END IF;

  IF NEW.category_id IS NOT NULL AND NOT EXISTS (
    SELECT 1 FROM public.product_category c
     WHERE c.id = NEW.category_id AND c.level = 3
       AND c.economic_group_id = NEW.economic_group_id AND c.deleted_at IS NULL
  ) THEN
    RAISE EXCEPTION 'Selecione uma subcategoria ativa.'
      USING ERRCODE = 'FA605', DETAIL = pg_catalog.format('product_category %s.', NEW.category_id);
  END IF;

  IF NEW.catalog_product_id IS NOT NULL
     AND (TG_OP = 'INSERT' OR NEW.catalog_product_id IS DISTINCT FROM OLD.catalog_product_id)
     AND NOT EXISTS (
       SELECT 1 FROM public.catalog_product cp
        WHERE cp.id = NEW.catalog_product_id AND cp.deleted_at IS NULL
     ) THEN
    RAISE EXCEPTION 'Um dos itens informados não foi encontrado.'
      USING ERRCODE = 'FA004', DETAIL = pg_catalog.format('catalog_product %s.', NEW.catalog_product_id);
  END IF;

  PERFORM app.assert_product_group(NEW.commission_group_id, 'commission', NEW.economic_group_id);
  PERFORM app.assert_product_group(NEW.pricing_group_id, 'pricing', NEW.economic_group_id);
  PERFORM app.assert_product_group(NEW.price_family_id, 'price_family', NEW.economic_group_id);
  PERFORM app.assert_product_group(NEW.purchase_group_id, 'purchase', NEW.economic_group_id);
  RETURN NEW;
END;
$$;

-- Cadastro, alteração, cópia pela nota, clone e planilha: iguais à 0327, com o vendido por peso.
CREATE OR REPLACE FUNCTION app.create_product(p_data jsonb)
 RETURNS uuid
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  group_id uuid := app.require_products_manage();
  catalog_id uuid := (p_data ->> 'catalogProductId')::uuid;
  primary_code text := pg_catalog.btrim(p_data ->> 'barcode');
  lookup jsonb := p_data -> 'catalogLookup';
  new_id uuid;
BEGIN
  PERFORM pg_catalog.set_config('app.catalog_source', COALESCE(p_data ->> 'catalogSource', ''), true);
  PERFORM pg_catalog.set_config('app.catalog_lookup',
    CASE WHEN pg_catalog.jsonb_typeof(lookup) = 'object'
              AND NULLIF(pg_catalog.btrim(lookup ->> 'query'), '') IS NOT NULL
              AND pg_catalog.jsonb_typeof(lookup -> 'resultCount') = 'number'
         THEN lookup::text ELSE '' END, true);
  INSERT INTO public.product (
    economic_group_id, catalog_product_id, display_name, own_manufacturer, category_id,
    commission_group_id, pricing_group_id, price_family_id, uses_pmc, online_sale_blocked,
    fraction_quantity, unit, kind, purchase_group_id, sold_by_weight
  ) VALUES (
    group_id, catalog_id, pg_catalog.btrim(p_data ->> 'displayName'),
    CASE WHEN catalog_id IS NULL THEN NULLIF(pg_catalog.btrim(p_data ->> 'ownManufacturer'), '') END,
    (p_data ->> 'categoryId')::uuid, (p_data ->> 'commissionGroupId')::uuid,
    (p_data ->> 'pricingGroupId')::uuid, (p_data ->> 'priceFamilyId')::uuid,
    COALESCE((p_data ->> 'usesPmc')::boolean, false),
    COALESCE((p_data ->> 'onlineSaleBlocked')::boolean, false),
    COALESCE((p_data ->> 'fractionQuantity')::numeric, 1),
    app.product_unit_from(p_data, NULL),
    COALESCE(NULLIF(p_data ->> 'kind', ''), 'resale'), (p_data ->> 'purchaseGroupId')::uuid,
    COALESCE((p_data ->> 'soldByWeight')::boolean, false)
  ) RETURNING id INTO new_id;
  PERFORM pg_catalog.set_config('app.catalog_source', '', true);
  PERFORM pg_catalog.set_config('app.catalog_lookup', '', true);

  -- Sem código de barras e com barcodeFromCode (importação de planilha): código interno montado com
  -- o código do produto novo, com um sufixo se já existir.
  IF NULLIF(primary_code, '') IS NULL AND COALESCE((p_data ->> 'barcodeFromCode')::boolean, false) THEN
    SELECT p.code::text INTO primary_code FROM public.product p WHERE p.id = new_id;
    FOR suffix IN 1 .. 99 LOOP
      EXIT WHEN NOT EXISTS (
        SELECT 1 FROM public.product_barcode pb
         WHERE pb.economic_group_id = group_id AND pb.code = app.normalize_barcode(primary_code) AND pb.deleted_at IS NULL);
      SELECT p.code::text || pg_catalog.lpad(suffix::text, 2, '0') INTO primary_code FROM public.product p WHERE p.id = new_id;
    END LOOP;
    p_data := p_data || pg_catalog.jsonb_build_object('barcodeIsInternal', true);
  END IF;
  IF NULLIF(primary_code, '') IS NULL THEN
    RAISE EXCEPTION 'O produto precisa ter um código de barras principal.'
      USING ERRCODE = 'FA603', DETAIL = 'create_product sem código.';
  END IF;

  PERFORM app.insert_product_barcode(
    group_id, new_id, primary_code, (p_data ->> 'barcodeIsInternal')::boolean, true,
    true, true, NULL, NULL
  );

  IF catalog_id IS NOT NULL THEN
    INSERT INTO public.product_barcode (economic_group_id, product_id, code)
    SELECT group_id, new_id, cb.code
      FROM public.catalog_product_barcode cb
     WHERE cb.catalog_product_id = catalog_id AND cb.deleted_at IS NULL
    ON CONFLICT (economic_group_id, code) WHERE deleted_at IS NULL DO NOTHING;
  END IF;
  RETURN new_id;
END;
$function$;

CREATE OR REPLACE FUNCTION app.update_product(p_product_id uuid, p_data jsonb) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  group_id uuid := app.require_products_manage();
  catalog_id uuid := (p_data ->> 'catalogProductId')::uuid;
BEGIN
  PERFORM pg_catalog.set_config('app.catalog_source', COALESCE(p_data ->> 'catalogSource', ''), true);
  UPDATE public.product p
     SET catalog_product_id = catalog_id,
         display_name = pg_catalog.btrim(p_data ->> 'displayName'),
         own_manufacturer = CASE WHEN catalog_id IS NULL
                                 THEN NULLIF(pg_catalog.btrim(p_data ->> 'ownManufacturer'), '') END,
         category_id = (p_data ->> 'categoryId')::uuid,
         commission_group_id = (p_data ->> 'commissionGroupId')::uuid,
         pricing_group_id = (p_data ->> 'pricingGroupId')::uuid,
         price_family_id = (p_data ->> 'priceFamilyId')::uuid,
         purchase_group_id = CASE WHEN p_data ? 'purchaseGroupId'
                                  THEN (p_data ->> 'purchaseGroupId')::uuid ELSE p.purchase_group_id END,
         uses_pmc = COALESCE((p_data ->> 'usesPmc')::boolean, false),
         online_sale_blocked = COALESCE((p_data ->> 'onlineSaleBlocked')::boolean, false),
         fraction_quantity = COALESCE((p_data ->> 'fractionQuantity')::numeric, 1),
         unit = app.product_unit_from(p_data, p.unit),
         -- Quem não manda a marca não a apaga.
         sold_by_weight = CASE WHEN p_data ? 'soldByWeight'
                               THEN COALESCE((p_data ->> 'soldByWeight')::boolean, false) ELSE p.sold_by_weight END,
         kind = COALESCE(NULLIF(p_data ->> 'kind', ''), p.kind)
   WHERE p.id = p_product_id AND p.economic_group_id = group_id AND p.deleted_at IS NULL;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.'
      USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('product %s.', p_product_id);
  END IF;
  PERFORM pg_catalog.set_config('app.catalog_source', '', true);
END;
$$;

CREATE OR REPLACE FUNCTION app.duplicate_product_for_item(p_item_id uuid, p_source_product_id uuid, p_data jsonb) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  item public.purchase_invoice_item;
  source public.product;
  new_id uuid;
BEGIN
  SELECT * INTO item FROM public.purchase_invoice_item it
   WHERE it.id = p_item_id AND it.economic_group_id = app.current_user_group() AND it.deleted_at IS NULL;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.'
      USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('purchase_invoice_item %s.', p_item_id);
  END IF;
  PERFORM app.invoice_for_review(item.invoice_id);
  SELECT * INTO source FROM public.product p
   WHERE p.id = p_source_product_id AND p.economic_group_id = item.economic_group_id AND p.deleted_at IS NULL;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Um dos itens informados não foi encontrado.'
      USING ERRCODE = 'FA004', DETAIL = pg_catalog.format('product %s.', p_source_product_id);
  END IF;
  -- O vínculo com o Catálogo é único por produto: a cópia nasce sem ele.
  new_id := app.create_product(pg_catalog.jsonb_build_object(
    'displayName', COALESCE(app.clean_text(p_data ->> 'displayName'), item.description),
    'barcode', COALESCE(app.clean_text(p_data ->> 'barcode'), item.barcode),
    'barcodeIsInternal', COALESCE((p_data ->> 'barcodeIsInternal')::boolean, false),
    'categoryId', source.category_id,
    'commissionGroupId', source.commission_group_id,
    'pricingGroupId', source.pricing_group_id,
    'priceFamilyId', source.price_family_id,
    'purchaseGroupId', source.purchase_group_id,
    'usesPmc', source.uses_pmc,
    'onlineSaleBlocked', source.online_sale_blocked,
    'ownManufacturer', source.own_manufacturer,
    'unit', source.unit,
    'soldByWeight', source.sold_by_weight
  ));
  PERFORM app.link_purchase_item(p_item_id, new_id, 'duplicate');
  RETURN new_id;
END;
$$;

CREATE OR REPLACE FUNCTION app.clone_product(p_product_id uuid, p_data jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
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
    cloned_from_id, purchase_group_id, sold_by_weight
  ) VALUES (
    v_group, pg_catalog.btrim(COALESCE(p_data ->> 'displayName', '')), v_source.own_manufacturer, v_source.category_id,
    v_source.commission_group_id, v_source.pricing_group_id, v_source.price_family_id, v_source.uses_pmc,
    v_source.online_sale_blocked, v_source.fraction_quantity, v_source.own_ncm, v_source.own_cest, v_source.own_nbs,
    v_source.tax_origin, v_source.unit, v_source.kind, v_source.id, v_source.purchase_group_id,
    v_source.sold_by_weight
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
       WHERE b.economic_group_id = v_group AND b.code = app.normalize_barcode(v_barcode) AND b.deleted_at IS NULL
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

  -- Regras do próprio produto (limites, como o desconto máximo), em vigor ou agendadas. Os descontos
  -- não vêm: desconto é decisão de cada produto, e o clone nasce sem nenhum.
  v_has_rules := EXISTS (SELECT 1 FROM public.product_rule r
                          WHERE r.product_id = v_source.id AND r.level = 'product' AND r.deleted_at IS NULL
                            AND (r.valid_to IS NULL OR r.valid_to > pg_catalog.now()));
  IF v_can_rules THEN
    INSERT INTO public.product_rule (
      economic_group_id, rule_type_id, level, product_id, branch_id, value, priority, valid_from, valid_to, reason
    )
    SELECT v_group, r.rule_type_id, 'product', v_new.id, r.branch_id, r.value, r.priority, r.valid_from, r.valid_to,
           COALESCE(r.reason, v_reason)
      FROM public.product_rule r
     WHERE r.product_id = v_source.id AND r.level = 'product' AND r.deleted_at IS NULL
       AND (r.valid_to IS NULL OR r.valid_to > pg_catalog.now());
  END IF;

  RETURN pg_catalog.jsonb_build_object(
    'id', v_new.id, 'code', v_new.code, 'barcode', app.normalize_barcode(v_barcode), 'barcodeInternal', v_internal,
    'pricesSkipped', v_has_prices AND NOT v_can_price,
    'rulesSkipped', v_has_rules AND NOT v_can_rules);
END;
$function$;

CREATE OR REPLACE FUNCTION app.product_sheet_rows(p_ids uuid[]) RETURNS jsonb
LANGUAGE sql STABLE
SET search_path = ''
AS $$
  SELECT COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
           'id', p.id, 'version', p.version, 'code', p.code, 'name', p.display_name,
           -- Vinculado ao Catálogo: o fabricante é o de lá.
           'manufacturer', COALESCE(m.name, p.own_manufacturer), 'linked', p.catalog_product_id IS NOT NULL,
           'category_id', p.category_id, 'price_family_id', p.price_family_id,
           'pricing_group_id', p.pricing_group_id, 'commission_group_id', p.commission_group_id,
           'purchase_group_id', p.purchase_group_id,
           'kind', p.kind, 'kind_locked', app.product_kind_locked(p.id), 'unit', p.unit,
           'fraction_quantity', p.fraction_quantity, 'sold_by_weight', p.sold_by_weight, 'uses_pmc', p.uses_pmc,
           'online_sale_blocked', p.online_sale_blocked,
           'own_ncm', p.own_ncm, 'own_cest', p.own_cest, 'tax_origin', p.tax_origin,
           -- O que o Catálogo informa e vale no lugar do próprio (a origem é o contrário).
           'catalog_ncm', cp.ncm, 'catalog_cest', cp.cest, 'catalog_tax_origin', cp.tax_origin,
           'barcode', codes.main, 'barcode_count', codes.total,
           'price', (
             SELECT pp.price FROM public.product_price pp
              WHERE pp.product_id = p.id AND pp.branch_id IS NULL AND pp.deleted_at IS NULL
              ORDER BY pp.created_at DESC, pp.id DESC LIMIT 1
           ),
           'status', (
             SELECT n.status FROM public.product_network_status n
              WHERE n.product_id = p.id AND n.deleted_at IS NULL
           ),
           -- Vazio para quem não vê estoque.
           'stock', CASE WHEN stock_access.allowed THEN COALESCE((
             SELECT pg_catalog.sum(sb.quantity) FROM public.stock_balance sb
              WHERE sb.product_id = p.id AND sb.deleted_at IS NULL
           ), 0) END
         ) ORDER BY asked.position), '[]'::jsonb)
    FROM pg_catalog.unnest(p_ids) WITH ORDINALITY AS asked(id, position)
   CROSS JOIN (SELECT app.has_permission_anywhere('stock.view') AS allowed) AS stock_access
    JOIN public.product p ON p.id = asked.id AND p.deleted_at IS NULL
    LEFT JOIN public.catalog_product cp ON cp.id = p.catalog_product_id
    LEFT JOIN public.catalog_manufacturer m ON m.id = cp.manufacturer_id
    LEFT JOIN LATERAL (
      SELECT pg_catalog.max(b.code) FILTER (WHERE b.is_primary) AS main, pg_catalog.count(*) AS total
        FROM public.product_barcode b
       WHERE b.product_id = p.id AND b.deleted_at IS NULL
    ) AS codes ON true
$$;

CREATE OR REPLACE FUNCTION app.product_sheet(p_filters jsonb, p_sort text, p_desc boolean, p_offset integer, p_limit integer) RETURNS jsonb
LANGUAGE plpgsql STABLE
SET search_path = ''
AS $$
DECLARE
  v_raw CONSTANT text := pg_catalog.btrim(COALESCE(p_filters ->> 'q', ''));
  v_patterns CONSTANT text[] := app.search_patterns(p_filters ->> 'q');
  v_by_manufacturer CONSTANT boolean := COALESCE(p_filters ? 'manufacturer', false);
  v_manufacturer CONSTANT text := app.normalize_search(pg_catalog.btrim(COALESCE(p_filters ->> 'manufacturer', '')));
  v_by_department CONSTANT boolean := COALESCE(p_filters ? 'department', false);
  v_department CONSTANT uuid := (p_filters ->> 'department')::uuid;
  v_kind CONSTANT text := p_filters ->> 'kind';
  v_status CONSTANT text := p_filters ->> 'status';
  v_curve CONSTANT text := p_filters ->> 'curve';
  -- O dia é o de Brasília, e o último dia do período entra inteiro.
  v_created_from CONSTANT timestamptz := (p_filters ->> 'created_from')::date::timestamp AT TIME ZONE 'America/Sao_Paulo';
  v_created_to CONSTANT timestamptz := ((p_filters ->> 'created_to')::date + 1)::timestamp AT TIME ZONE 'America/Sao_Paulo';
  v_updated_from CONSTANT timestamptz := (p_filters ->> 'updated_from')::date::timestamp AT TIME ZONE 'America/Sao_Paulo';
  v_updated_to CONSTANT timestamptz := ((p_filters ->> 'updated_to')::date + 1)::timestamp AT TIME ZONE 'America/Sao_Paulo';
  v_branch CONSTANT uuid := (p_filters ->> 'branch')::uuid;
  v_sees_stock CONSTANT boolean := CASE WHEN v_branch IS NULL THEN app.has_permission_anywhere('stock.view')
                                        ELSE app.has_permission('stock.view', v_branch) END;
  v_by_sales CONSTANT boolean := COALESCE(p_filters ->> 'sold_from', p_filters ->> 'sold_to') IS NOT NULL;
  v_unsold CONSTANT boolean := COALESCE((p_filters ->> 'unsold')::boolean, false);
  v_desc CONSTANT boolean := COALESCE(p_desc, false);
  v_offset CONSTANT integer := GREATEST(COALESCE(p_offset, 0), 0);
  v_limit CONSTANT integer := LEAST(GREATEST(COALESCE(p_limit, 200), 1), 500);
  v_by_barcode uuid;
  v_ids uuid[];
  v_total bigint;
  v_sold jsonb;
  v_items jsonb;
BEGIN
  -- Sem ver vendas, "não vendeu" traria tudo: melhor recusar do que enganar.
  IF v_by_sales AND NOT (CASE WHEN v_branch IS NULL THEN app.has_permission_anywhere('sales.view')
                              ELSE app.has_permission('sales.view', v_branch) END) THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.'
      USING ERRCODE = 'FA002', DETAIL = 'Filtro de vendas na planilha sem sales.view.';
  END IF;
  IF v_raw <> '' THEN
    SELECT b.product_id INTO v_by_barcode FROM public.product_barcode b
     WHERE b.code = app.normalize_barcode(v_raw) AND b.deleted_at IS NULL;
  END IF;

  WITH sales AS MATERIALIZED (
    SELECT s.product_id, s.quantity
      FROM app.product_sheet_sales(v_branch, (p_filters ->> 'sold_from')::date, (p_filters ->> 'sold_to')::date) s
     WHERE v_by_sales
  ), found AS MATERIALIZED (
    SELECT p.id, p.display_name, COALESCE(sales.quantity, 0) AS sold,
           CASE p_sort
             WHEN 'manufacturer' THEN COALESCE(m.name, p.own_manufacturer)
             WHEN 'category' THEN pg_catalog.concat_ws(' ', top.name, up.name, c.name)
             -- Tipo e status na ordem do nome que a tela mostra.
             WHEN 'status' THEN CASE n.status WHEN 'active' THEN '1' WHEN 'blocked' THEN '2' WHEN 'inactive' THEN '3' WHEN 'on_order' THEN '4' END
             WHEN 'kind' THEN CASE p.kind WHEN 'gift' THEN '1' WHEN 'internal_use' THEN '2' WHEN 'fixed_asset' THEN '3'
                                          WHEN 'resale' THEN '4' WHEN 'service' THEN '5' END
             WHEN 'unit' THEN p.unit
             WHEN 'barcode' THEN (
               SELECT b.code FROM public.product_barcode b
                WHERE b.product_id = p.id AND b.is_primary AND b.deleted_at IS NULL
             )
             WHEN 'price_family' THEN (SELECT g.name FROM public.product_group g WHERE g.id = p.price_family_id)
             WHEN 'pricing_group' THEN (SELECT g.name FROM public.product_group g WHERE g.id = p.pricing_group_id)
             WHEN 'commission_group' THEN (SELECT g.name FROM public.product_group g WHERE g.id = p.commission_group_id)
             WHEN 'purchase_group' THEN (SELECT g.name FROM public.product_group g WHERE g.id = p.purchase_group_id)
             -- O que a célula mostra: no NCM e no CEST vale o do Catálogo; na origem, o do produto.
             WHEN 'ncm' THEN COALESCE(cp.ncm, p.own_ncm)
             WHEN 'cest' THEN COALESCE(cp.cest, p.own_cest)
           END AS text_key,
           CASE p_sort
             WHEN 'code' THEN p.code::numeric
             WHEN 'price' THEN (
               SELECT pp.price FROM public.product_price pp
                WHERE pp.product_id = p.id AND pp.branch_id IS NULL AND pp.deleted_at IS NULL
                ORDER BY pp.created_at DESC, pp.id DESC LIMIT 1
             )
             -- Quem não vê estoque não descobre a ordem dele.
             WHEN 'stock' THEN CASE WHEN v_sees_stock THEN COALESCE((
               SELECT pg_catalog.sum(sb.quantity) FROM public.stock_balance sb
                WHERE sb.product_id = p.id AND sb.deleted_at IS NULL AND (v_branch IS NULL OR sb.branch_id = v_branch)
             ), 0) END
             WHEN 'sold' THEN COALESCE(sales.quantity, 0)
             WHEN 'fraction' THEN p.fraction_quantity
             WHEN 'weight' THEN p.sold_by_weight::integer
             WHEN 'pmc' THEN p.uses_pmc::integer
             WHEN 'online' THEN p.online_sale_blocked::integer
             WHEN 'origin' THEN COALESCE(p.tax_origin, cp.tax_origin)
           END AS number_key
      FROM public.product p
      LEFT JOIN public.catalog_product cp ON cp.id = p.catalog_product_id
      LEFT JOIN public.catalog_manufacturer m ON m.id = cp.manufacturer_id
      LEFT JOIN public.product_network_status n ON n.product_id = p.id AND n.deleted_at IS NULL
      -- A categoria do produto pode ser de qualquer nível: sobe até o departamento.
      LEFT JOIN public.product_category c ON c.id = p.category_id
      LEFT JOIN public.product_category up ON up.id = c.parent_id
      LEFT JOIN public.product_category top ON top.id = up.parent_id
      LEFT JOIN sales ON sales.product_id = p.id
     WHERE p.deleted_at IS NULL
       AND (NOT v_by_sales OR (COALESCE(sales.quantity, 0) > 0) <> v_unsold)
       AND (NOT v_by_manufacturer
            OR app.normalize_search(pg_catalog.btrim(COALESCE(m.name, p.own_manufacturer, ''))) = v_manufacturer)
       AND (NOT v_by_department
            OR (v_department IS NULL AND p.category_id IS NULL)
            OR v_department IN (c.id, up.id, top.id))
       AND (v_kind IS NULL OR p.kind = v_kind)
       AND (v_status IS NULL OR n.status = v_status)
       AND (v_created_from IS NULL OR p.created_at >= v_created_from)
       AND (v_created_to IS NULL OR p.created_at < v_created_to)
       AND (v_updated_from IS NULL OR p.updated_at >= v_updated_from)
       AND (v_updated_to IS NULL OR p.updated_at < v_updated_to)
       -- A curva na filial escolhida ou em alguma que a pessoa vê, como na lista de produtos.
       AND (v_curve IS NULL
            OR (v_curve = 'none' AND NOT EXISTS (
              SELECT 1 FROM public.product_abc a WHERE a.product_id = p.id AND a.deleted_at IS NULL AND a.curve IS NOT NULL
                                                   AND (v_branch IS NULL OR a.branch_id = v_branch)
            ))
            OR EXISTS (
              SELECT 1 FROM public.product_abc a WHERE a.product_id = p.id AND a.deleted_at IS NULL AND a.curve = v_curve
                                                   AND (v_branch IS NULL OR a.branch_id = v_branch)
            ))
       -- A mesma busca da lista de produtos.
       AND (v_raw = ''
            OR (p.search_text || ' ' || COALESCE(cp.search_text, '')) LIKE ALL (v_patterns)
            OR p.code::text = v_raw
            OR p.id = v_by_barcode)
  ), page AS (
    SELECT f.id, f.sold, pg_catalog.row_number() OVER () AS position
      FROM (
        SELECT found.id, found.sold FROM found
         ORDER BY CASE WHEN NOT v_desc THEN found.text_key END,
                  CASE WHEN v_desc THEN found.text_key END DESC NULLS LAST,
                  CASE WHEN NOT v_desc THEN found.number_key END,
                  CASE WHEN v_desc THEN found.number_key END DESC NULLS LAST,
                  -- Só na ordem pelo nome o sentido vale para ele; nas outras, o nome desempata.
                  CASE WHEN v_desc AND COALESCE(p_sort, 'name') = 'name' THEN found.display_name END DESC NULLS LAST,
                  found.display_name, found.id
         OFFSET v_offset LIMIT v_limit
      ) f
  )
  SELECT (SELECT pg_catalog.count(*) FROM found),
         (SELECT pg_catalog.array_agg(page.id ORDER BY page.position) FROM page),
         (SELECT pg_catalog.jsonb_object_agg(page.id, page.sold) FROM page)
    INTO v_total, v_ids, v_sold;

  v_items := app.product_sheet_rows(COALESCE(v_ids, '{}'));
  -- O que depende dos filtros entra por cima da linha: o vendido no período e o estoque da filial.
  IF v_by_sales OR v_branch IS NOT NULL THEN
    SELECT COALESCE(pg_catalog.jsonb_agg(
             line.value
             || CASE WHEN v_by_sales THEN pg_catalog.jsonb_build_object('sold', v_sold -> (line.value ->> 'id')) ELSE '{}'::jsonb END
             || CASE WHEN v_branch IS NULL THEN '{}'::jsonb ELSE pg_catalog.jsonb_build_object('stock',
                  CASE WHEN v_sees_stock THEN COALESCE((
                    SELECT pg_catalog.sum(sb.quantity) FROM public.stock_balance sb
                     WHERE sb.product_id = (line.value ->> 'id')::uuid AND sb.branch_id = v_branch AND sb.deleted_at IS NULL
                  ), 0) END) END
             ORDER BY line.position), '[]'::jsonb)
      INTO v_items
      FROM pg_catalog.jsonb_array_elements(v_items) WITH ORDINALITY AS line(value, position);
  END IF;

  RETURN pg_catalog.jsonb_build_object(
    'total', v_total, 'offset', v_offset, 'items', v_items
  );
END;
$$;

CREATE OR REPLACE FUNCTION app.update_product_fields(p_product_id uuid, p_data jsonb) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  group_id uuid := app.require_products_manage();
  target public.product := app.lock_product(p_product_id);
  v_fraction numeric := (p_data ->> 'fractionQuantity')::numeric;
BEGIN
  IF p_data ? 'ownManufacturer' AND target.catalog_product_id IS NOT NULL THEN
    RAISE EXCEPTION 'O fabricante deste produto vem do Catálogo.'
      USING ERRCODE = 'FA392', DETAIL = pg_catalog.format('product %s.', target.id);
  END IF;
  -- Mais casas do que a coluna guarda seria arredondado em silêncio.
  IF pg_catalog.length(p_data ->> 'displayName') > 200 OR pg_catalog.length(p_data ->> 'ownManufacturer') > 200
     OR v_fraction <> pg_catalog.round(v_fraction, 3) OR v_fraction > 9999999 THEN
    RAISE EXCEPTION 'Os dados do produto são inválidos.'
      USING ERRCODE = 'FA609', DETAIL = 'Texto longo demais ou fracionamento fora do limite.';
  END IF;
  UPDATE public.product p
     SET display_name = CASE WHEN p_data ? 'displayName'
                             THEN pg_catalog.btrim(COALESCE(p_data ->> 'displayName', '')) ELSE p.display_name END,
         own_manufacturer = CASE WHEN p_data ? 'ownManufacturer'
                                 THEN NULLIF(pg_catalog.btrim(p_data ->> 'ownManufacturer'), '') ELSE p.own_manufacturer END,
         category_id = CASE WHEN p_data ? 'categoryId' THEN (p_data ->> 'categoryId')::uuid ELSE p.category_id END,
         price_family_id = CASE WHEN p_data ? 'priceFamilyId' THEN (p_data ->> 'priceFamilyId')::uuid ELSE p.price_family_id END,
         pricing_group_id = CASE WHEN p_data ? 'pricingGroupId' THEN (p_data ->> 'pricingGroupId')::uuid ELSE p.pricing_group_id END,
         commission_group_id = CASE WHEN p_data ? 'commissionGroupId'
                                    THEN (p_data ->> 'commissionGroupId')::uuid ELSE p.commission_group_id END,
         purchase_group_id = CASE WHEN p_data ? 'purchaseGroupId'
                                  THEN (p_data ->> 'purchaseGroupId')::uuid ELSE p.purchase_group_id END,
         kind = CASE WHEN p_data ? 'kind' THEN COALESCE(p_data ->> 'kind', '') ELSE p.kind END,
         unit = CASE WHEN p_data ? 'unit'
                     THEN pg_catalog.upper(pg_catalog.btrim(COALESCE(p_data ->> 'unit', ''))) ELSE p.unit END,
         sold_by_weight = CASE WHEN p_data ? 'soldByWeight'
                               THEN (p_data ->> 'soldByWeight')::boolean ELSE p.sold_by_weight END,
         fraction_quantity = CASE WHEN p_data ? 'fractionQuantity' THEN v_fraction ELSE p.fraction_quantity END,
         online_sale_blocked = CASE WHEN p_data ? 'onlineSaleBlocked'
                                    THEN (p_data ->> 'onlineSaleBlocked')::boolean ELSE p.online_sale_blocked END
   WHERE p.id = target.id AND p.economic_group_id = group_id;
END;
$$;

CREATE OR REPLACE FUNCTION app.save_product_sheet(p_items jsonb, p_reason text) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_max CONSTANT integer := 500;
  -- Na ordem de gravar: o preço é conferido contra o PMC, então vem depois do "respeita PMC".
  v_steps CONSTANT jsonb := '[
    {"step": "fields", "keys": ["displayName", "ownManufacturer", "categoryId", "priceFamilyId", "pricingGroupId",
                                "commissionGroupId", "purchaseGroupId", "kind", "unit", "fractionQuantity",
                                "soldByWeight", "onlineSaleBlocked"]},
    {"step": "pmc", "keys": ["usesPmc"]},
    {"step": "tax", "keys": ["ownNcm", "ownCest", "taxOrigin"]},
    {"step": "price", "keys": ["price"]},
    {"step": "status", "keys": ["status"]}
  ]';
  v_group uuid := app.current_user_group();
  v_count integer;
  v_ids uuid[];
  v_item record;
  v_step record;
  v_product public.product;
  v_part jsonb;
  v_error jsonb;
  v_key text;
  v_found boolean;
  v_current text;
  v_shown text;
  v_errors jsonb := '[]'::jsonb;
BEGIN
  IF v_group IS NULL THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.'
      USING ERRCODE = 'FA002', DETAIL = 'Planilha de produtos sem usuário.';
  END IF;
  IF pg_catalog.jsonb_typeof(p_items) IS DISTINCT FROM 'array' OR p_items = '[]'::jsonb THEN
    RAISE EXCEPTION 'Alguns dados informados são inválidos.'
      USING ERRCODE = 'FA005', DETAIL = 'Planilha de produtos sem itens.';
  END IF;
  v_count := pg_catalog.jsonb_array_length(p_items);
  IF v_count > v_max THEN
    RAISE EXCEPTION 'A planilha tem produtos demais para salvar de uma vez.'
      USING ERRCODE = 'FA391', DETAIL = pg_catalog.format('%s de %s produtos.', v_count, v_max);
  END IF;
  SELECT pg_catalog.array_agg(DISTINCT (item ->> 'id')::uuid) INTO v_ids
    FROM pg_catalog.jsonb_array_elements(p_items) AS item;
  IF pg_catalog.array_length(v_ids, 1) IS DISTINCT FROM v_count
     OR pg_catalog.array_position(v_ids, NULL) IS NOT NULL
     OR EXISTS (
       SELECT 1 FROM pg_catalog.jsonb_array_elements(p_items) AS item
        WHERE pg_catalog.jsonb_typeof(item -> 'changes') IS DISTINCT FROM 'object'
           OR item -> 'changes' = '{}'::jsonb
           OR (item ->> 'version') IS NULL
           -- Preço e status precisam do valor que a tela mostrava (pode ser vazio, mas tem de vir).
           OR (item -> 'changes' ? 'price' AND NOT COALESCE(item -> 'was' ? 'price', false))
           OR (item -> 'changes' ? 'status' AND NOT COALESCE(item -> 'was' ? 'status', false))
           OR EXISTS (
             SELECT 1 FROM pg_catalog.jsonb_object_keys(item -> 'changes') AS sent(key)
              WHERE NOT EXISTS (
                SELECT 1 FROM pg_catalog.jsonb_array_elements(v_steps) AS step WHERE step -> 'keys' ? sent.key
              )
           )
     ) THEN
    RAISE EXCEPTION 'Alguns dados informados são inválidos.'
      USING ERRCODE = 'FA005', DETAIL = 'Planilha de produtos com item repetido, sem versão ou com campo desconhecido.';
  END IF;
  -- O status exige o motivo; é um só para a planilha toda, então o aviso também.
  IF pg_catalog.btrim(COALESCE(p_reason, '')) = '' AND EXISTS (
    SELECT 1 FROM pg_catalog.jsonb_array_elements(p_items) AS item WHERE item -> 'changes' ? 'status'
  ) THEN
    RAISE EXCEPTION 'Informe o motivo desta ação.'
      USING ERRCODE = 'FA302', DETAIL = 'Status da rede na planilha sem motivo.';
  END IF;

  -- Tudo o que este bloco grava se desfaz junto quando a lista de erros não termina vazia.
  BEGIN
    -- A ordem fixa das travas evita bloqueio mútuo entre duas planilhas.
    PERFORM 1 FROM public.product p
      WHERE p.id = ANY (v_ids) AND p.economic_group_id = v_group AND p.deleted_at IS NULL
      ORDER BY p.id
      FOR UPDATE;
    -- Conferido só no fim da transação, o erro não diria de qual produto é.
    SET CONSTRAINTS public.assert_primary_barcode IMMEDIATE;

    FOR v_item IN
      SELECT (item ->> 'id')::uuid AS id, item -> 'version' AS version, item -> 'changes' AS changes, item -> 'was' AS was
        FROM pg_catalog.jsonb_array_elements(p_items) AS item
       ORDER BY 1
    LOOP
      SELECT * INTO v_product FROM public.product p
       WHERE p.id = v_item.id AND p.economic_group_id = v_group AND p.deleted_at IS NULL;
      IF NOT FOUND THEN
        v_errors := v_errors || pg_catalog.jsonb_build_object('product_id', v_item.id, 'field', NULL, 'code', 'FA006');
        CONTINUE;
      END IF;
      -- Cada gravação abaixo aumenta a versão: a conferência é uma só, antes delas.
      IF v_product.version::text <> (v_item.version #>> '{}') THEN
        v_errors := v_errors || pg_catalog.jsonb_build_object('product_id', v_item.id, 'field', NULL, 'code', 'FA390');
      END IF;

      FOR v_step IN
        SELECT step.value ->> 'step' AS name, step.value -> 'keys' AS keys
          FROM pg_catalog.jsonb_array_elements(v_steps) WITH ORDINALITY AS step(value, position)
         ORDER BY step.position
      LOOP
        SELECT pg_catalog.jsonb_object_agg(change.key, change.value) INTO v_part
          FROM pg_catalog.jsonb_each(v_item.changes) AS change
         WHERE v_step.keys ? change.key;
        CONTINUE WHEN v_part IS NULL;

        IF v_step.name IN ('price', 'status') THEN
          IF v_step.name = 'price' THEN
            v_current := app.network_price(v_item.id)::text;
            v_shown := (v_item.was ->> 'price')::numeric(12, 2)::text;
          ELSE
            v_shown := v_item.was ->> 'status';
            SELECT n.status INTO v_current FROM public.product_network_status n
             WHERE n.product_id = v_item.id AND n.deleted_at IS NULL;
          END IF;
          IF v_current IS DISTINCT FROM v_shown THEN
            v_errors := v_errors || pg_catalog.jsonb_build_object(
              'product_id', v_item.id, 'field', v_step.name, 'code', 'FA390');
            CONTINUE;
          END IF;
          -- Preço igual ao da rede não vira outra linha no histórico.
          CONTINUE WHEN v_step.name = 'price' AND app.network_price(v_item.id) = (v_part ->> 'price')::numeric;
        END IF;

        v_error := app.try_product_sheet_step(v_item.id, v_step.name, v_part, p_reason);
        CONTINUE WHEN v_error IS NULL;

        -- A regra para no primeiro erro: campo a campo, a resposta traz todos, cada um no seu lugar.
        v_found := false;
        FOR v_key IN SELECT pg_catalog.jsonb_object_keys(v_part) LOOP
          v_error := COALESCE(app.try_product_sheet_step(
            v_item.id, v_step.name, pg_catalog.jsonb_build_object(v_key, v_part -> v_key), p_reason
          ), 'null'::jsonb);
          CONTINUE WHEN v_error = 'null'::jsonb;
          v_found := true;
          v_errors := v_errors || (v_error || pg_catalog.jsonb_build_object('product_id', v_item.id, 'field', v_key));
        END LOOP;
        IF NOT v_found THEN
          -- Só a combinação dos campos falha: o erro é da linha.
          v_error := app.try_product_sheet_step(v_item.id, v_step.name, v_part, p_reason);
          v_errors := v_errors || (COALESCE(v_error, '{"code": "FA609"}'::jsonb)
            || pg_catalog.jsonb_build_object('product_id', v_item.id, 'field', NULL));
        END IF;
      END LOOP;
    END LOOP;

    IF v_errors <> '[]'::jsonb THEN
      RAISE SQLSTATE 'SH001' USING MESSAGE = 'Planilha de produtos com erros.';
    END IF;
    SET CONSTRAINTS public.assert_primary_barcode DEFERRED;
  EXCEPTION WHEN SQLSTATE 'SH001' THEN
    RETURN pg_catalog.jsonb_build_object('saved', 0, 'errors', v_errors);
  END;
  RETURN pg_catalog.jsonb_build_object('saved', v_count, 'errors', v_errors);
END;
$$;

-- Onde o produto está para o motor de descontos: igual à 0043, com a marca (só quando é por peso).
CREATE OR REPLACE FUNCTION app.product_discount_subject(p_product_id uuid) RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT pg_catalog.jsonb_build_object(
    'id', p.id, 'price_family_id', p.price_family_id, 'manufacturer_id', cp.manufacturer_id,
    'subcategory_id', sub.id, 'category_id', cat.id, 'department_id', dep.id,
    'pricing_group_id', p.pricing_group_id, 'commission_group_id', p.commission_group_id
  ) || CASE WHEN p.sold_by_weight THEN '{"sold_by_weight": true}'::jsonb ELSE '{}'::jsonb END
    FROM public.product p
    LEFT JOIN public.catalog_product cp ON cp.id = p.catalog_product_id
    LEFT JOIN public.product_category sub ON sub.id = p.category_id
    LEFT JOIN public.product_category cat ON cat.id = sub.parent_id
    LEFT JOIN public.product_category dep ON dep.id = cat.parent_id
   WHERE p.id = p_product_id
$$;

-- Igual à 0195: por peso não há unidades para contar ("Leve X, pague Y" e progressivo). O PDV faz a
-- mesma conta (packages/discount-cases).
CREATE OR REPLACE FUNCTION app.discount_calculation(p_rules jsonb, p_lines jsonb, p_context jsonb) RETURNS jsonb
LANGUAGE plpgsql IMMUTABLE
SET search_path = ''
AS $$
DECLARE
  line jsonb;
  rule jsonb;
  product jsonb;
  at timestamptz := (p_context ->> 'at')::timestamptz;
  today date := (p_context ->> 'today')::date;
  methods jsonb := COALESCE(p_context -> 'payment_methods', '[]'::jsonb);
  customer jsonb := p_context -> 'customer';
  coupon text := pg_catalog.upper(pg_catalog.btrim(COALESCE(p_context ->> 'coupon', '')));
  cart_cents bigint := 0;
  gross_cents bigint;
  price_cents bigint;
  units bigint;
  amount bigint;
  target text;
  applies boolean;
  best jsonb;
  best_amount bigint;
  cumulative jsonb;
  cumulative_sum bigint;
  chosen jsonb;
  remaining bigint;
  applied jsonb;
  total bigint;
  result jsonb := '[]'::jsonb;
BEGIN
  FOR line IN SELECT value FROM pg_catalog.jsonb_array_elements(COALESCE(p_lines, '[]'::jsonb)) LOOP
    cart_cents := cart_cents + pg_catalog.round((line ->> 'unit_price')::numeric * (line ->> 'quantity')::numeric * 100)::bigint;
  END LOOP;

  FOR line IN SELECT value FROM pg_catalog.jsonb_array_elements(COALESCE(p_lines, '[]'::jsonb)) LOOP
    product := line -> 'product';
    gross_cents := pg_catalog.round((line ->> 'unit_price')::numeric * (line ->> 'quantity')::numeric * 100)::bigint;
    price_cents := pg_catalog.round((line ->> 'unit_price')::numeric * 100)::bigint;
    units := CASE WHEN (product ->> 'sold_by_weight')::boolean THEN 0
                  ELSE pg_catalog.floor((line ->> 'quantity')::numeric)::bigint END;
    best := NULL;
    best_amount := 0;
    cumulative := '[]'::jsonb;
    cumulative_sum := 0;
    FOR rule IN SELECT value FROM pg_catalog.jsonb_array_elements(COALESCE(p_rules, '[]'::jsonb)) ORDER BY value ->> 'id' LOOP
      IF (rule ->> 'valid_from')::timestamptz > at
         OR (rule ->> 'valid_to' IS NOT NULL AND (rule ->> 'valid_to')::timestamptz <= at)
         OR (rule ->> 'branch_id' IS NOT NULL AND rule ->> 'branch_id' IS DISTINCT FROM p_context ->> 'branch_id') THEN
        CONTINUE;
      END IF;
      target := rule ->> 'target_id';
      applies := CASE rule ->> 'level'
        WHEN 'product' THEN target = product ->> 'id'
        WHEN 'price_family' THEN target = product ->> 'price_family_id'
        WHEN 'manufacturer' THEN target = product ->> 'manufacturer_id'
        WHEN 'subcategory' THEN target = product ->> 'subcategory_id'
        WHEN 'category' THEN target = product ->> 'category_id'
        WHEN 'department' THEN target = product ->> 'department_id'
        WHEN 'pricing_group' THEN target = product ->> 'pricing_group_id'
        WHEN 'commission_group' THEN target = product ->> 'commission_group_id'
        WHEN 'store_default' THEN true
        ELSE false
      END;
      IF applies IS NOT TRUE THEN
        CONTINUE;
      END IF;
      applies := CASE rule ->> 'kind'
        WHEN 'payment_method' THEN pg_catalog.jsonb_array_length(methods) > 0
          AND NOT EXISTS (SELECT 1 FROM pg_catalog.jsonb_array_elements_text(methods) m WHERE m.value <> rule ->> 'payment_method')
        WHEN 'customer_group' THEN customer IS NOT NULL AND customer ->> 'group_id' = rule ->> 'customer_group_id'
        WHEN 'agreement' THEN COALESCE(p_context -> 'agreement_ids', '[]'::jsonb) ? (rule ->> 'agreement_id')
        WHEN 'birthday' THEN customer IS NOT NULL AND customer ->> 'birth_date' IS NOT NULL
          AND pg_catalog.date_part('month', (customer ->> 'birth_date')::date) = pg_catalog.date_part('month', today)
        WHEN 'cart_total' THEN cart_cents >= pg_catalog.round((rule ->> 'min_total')::numeric * 100)
        WHEN 'coupon' THEN coupon <> '' AND coupon = rule ->> 'coupon'
        ELSE true
      END;
      IF applies IS NOT TRUE THEN
        CONTINUE;
      END IF;
      amount := CASE
        WHEN rule ->> 'promo_price' IS NOT NULL THEN
          GREATEST(0, pg_catalog.round(
            (price_cents - pg_catalog.round((rule ->> 'promo_price')::numeric * 100)) * (line ->> 'quantity')::numeric
          )::bigint)
        WHEN rule ->> 'kind' = 'buy_x_pay_y' THEN
          (units / (rule ->> 'buy_quantity')::bigint) * ((rule ->> 'buy_quantity')::bigint - (rule ->> 'pay_quantity')::bigint) * price_cents
        WHEN rule ->> 'kind' = 'quantity' THEN
          pg_catalog.round(price_cents * GREATEST(0, units - ((rule ->> 'min_quantity')::bigint - 1)) * (rule ->> 'percent')::numeric / 100)::bigint
        ELSE pg_catalog.round(gross_cents * (rule ->> 'percent')::numeric / 100)::bigint
      END;
      amount := LEAST(amount, gross_cents);
      IF amount <= 0 THEN
        CONTINUE;
      END IF;
      IF rule ->> 'stacking' = 'exclusive' THEN
        IF amount > best_amount THEN
          best := rule;
          best_amount := amount;
        END IF;
      ELSE
        cumulative := cumulative || pg_catalog.jsonb_build_array(rule || pg_catalog.jsonb_build_object('amount_cents', amount));
        cumulative_sum := cumulative_sum + amount;
      END IF;
    END LOOP;

    applied := '[]'::jsonb;
    total := 0;
    IF best IS NOT NULL AND best_amount > cumulative_sum THEN
      applied := pg_catalog.jsonb_build_array(pg_catalog.jsonb_build_object(
        'rule_id', best ->> 'id', 'name', best ->> 'name', 'kind', best ->> 'kind', 'amount_cents', best_amount));
      total := best_amount;
    ELSE
      remaining := gross_cents;
      FOR chosen IN SELECT value FROM pg_catalog.jsonb_array_elements(cumulative) LOOP
        amount := LEAST((chosen ->> 'amount_cents')::bigint, remaining);
        EXIT WHEN amount <= 0;
        applied := applied || pg_catalog.jsonb_build_array(pg_catalog.jsonb_build_object(
          'rule_id', chosen ->> 'id', 'name', chosen ->> 'name', 'kind', chosen ->> 'kind', 'amount_cents', amount));
        remaining := remaining - amount;
        total := total + amount;
      END LOOP;
    END IF;
    result := result || pg_catalog.jsonb_build_array(pg_catalog.jsonb_build_object(
      'line', (line ->> 'line')::integer, 'total_cents', total, 'applied', applied));
  END LOOP;
  RETURN result;
END;
$$;

-- Promoções nas telas de preço (0270) e nas etiquetas (0276): sem os descontos que não valem por peso.
CREATE OR REPLACE FUNCTION app.product_promotions_at(p_product_id uuid, p_branch_id uuid, p_at timestamptz) RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  -- Uma vez por produto: na consulta, o Postgres repetia a função a cada regra e a cada uso.
  WITH subject AS MATERIALIZED (SELECT app.product_discount_subject(p_product_id) AS s)
  SELECT COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
           'id', r.id, 'name', r.name, 'kind', r.kind, 'percent', r.percent, 'promo_price', r.promo_price,
           'buy_quantity', r.buy_quantity, 'pay_quantity', r.pay_quantity, 'min_quantity', r.min_quantity,
           'valid_from', r.valid_from, 'valid_to', r.valid_to, 'branch_only', r.branch_id IS NOT NULL)
         ORDER BY r.valid_to NULLS LAST, r.name, r.id), '[]'::jsonb)
    FROM public.discount_rule r
    JOIN public.branch b ON b.id = p_branch_id
    JOIN public.company c ON c.id = b.company_id AND c.economic_group_id = r.economic_group_id
    CROSS JOIN subject
   WHERE (r.branch_id IS NULL OR r.branch_id = p_branch_id)
     AND r.kind IN ('product', 'promotion', 'buy_x_pay_y', 'quantity')
     AND (r.kind NOT IN ('buy_x_pay_y', 'quantity') OR subject.s -> 'sold_by_weight' IS NULL)
     AND r.level <> 'store_default'
     AND r.valid_from <= p_at AND (r.valid_to IS NULL OR r.valid_to > p_at)
     AND (r.deleted_at IS NULL OR r.deleted_at > p_at)
     AND COALESCE(r.product_id, r.product_group_id, r.manufacturer_id, r.category_id)::text
         = subject.s ->> CASE r.level WHEN 'product' THEN 'id' ELSE r.level || '_id' END
$$;

CREATE OR REPLACE FUNCTION app.label_products(p_branch_id uuid, p_filter jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_group uuid := app.current_user_group();
  f jsonb := COALESCE(p_filter, '{}'::jsonb);
  v_source text := f ->> 'source';
  v_now timestamptz := pg_catalog.now();
  v_since timestamptz;
  v_from timestamptz;
  v_to timestamptz;
  v_query text;
  v_digits text;
  v_picked jsonb;
  v_items jsonb;
BEGIN
  IF p_branch_id IS NULL OR v_group IS NULL OR NOT app.has_permission('products.view', p_branch_id) THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.' USING ERRCODE = 'FA002', DETAIL = 'Etiquetas sem products.view na filial.';
  END IF;
  IF pg_catalog.jsonb_typeof(f) <> 'object' OR v_source IS NULL
     OR v_source NOT IN ('price_changed', 'discount', 'scheduled', 'invoice', 'search', 'ids') THEN
    RAISE EXCEPTION 'O filtro das etiquetas é inválido.' USING ERRCODE = 'FA356', DETAIL = 'Origem dos produtos.';
  END IF;
  BEGIN
    v_since := COALESCE((f ->> 'since')::timestamptz, v_now - interval '7 days');
    v_from := (f ->> 'from')::timestamptz;
    v_to := (f ->> 'to')::timestamptz;
  EXCEPTION WHEN others THEN
    RAISE EXCEPTION 'O filtro das etiquetas é inválido.' USING ERRCODE = 'FA356', DETAIL = 'Data do filtro.';
  END;

  -- v_picked: [{id, at, price, note}] — o produto, o momento em que os valores valem, o preço que
  -- substitui o vigente (só no agendado) e uma observação para a tela.
  IF v_source = 'price_changed' THEN
    SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('id', x.product_id, 'changed_at', x.changed_at) ORDER BY x.changed_at DESC)
      INTO v_picked
      FROM (SELECT pp.product_id, pg_catalog.max(pp.created_at) AS changed_at
              FROM public.product_price pp
             WHERE pp.economic_group_id = v_group AND pp.deleted_at IS NULL AND pp.created_at >= v_since
               AND (pp.branch_id IS NULL OR pp.branch_id = p_branch_id)
             GROUP BY pp.product_id
             ORDER BY 2 DESC
             LIMIT 1001) x;
  ELSIF v_source = 'discount' THEN
    IF COALESCE(f ->> 'mode', 'current') NOT IN ('current', 'starting')
       OR (f ->> 'mode' = 'starting' AND (v_from IS NULL OR v_to IS NULL OR v_to < v_from)) THEN
      RAISE EXCEPTION 'O filtro das etiquetas é inválido.' USING ERRCODE = 'FA356', DETAIL = 'Período dos descontos.';
    END IF;
    -- O desconto pode estar no produto ou num conjunto (família de preço, fabricante, categoria, grupos).
    SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('id', x.product_id, 'at', x.at) ORDER BY x.at DESC, x.product_id)
      INTO v_picked
      FROM (SELECT p.id AS product_id, GREATEST(pg_catalog.min(r.valid_from), v_now) AS at
              FROM public.discount_rule r
              JOIN public.product p ON p.economic_group_id = r.economic_group_id AND p.deleted_at IS NULL
              LEFT JOIN public.catalog_product cp ON cp.id = p.catalog_product_id
              LEFT JOIN public.product_category sub ON sub.id = p.category_id
              LEFT JOIN public.product_category cat ON cat.id = sub.parent_id
              LEFT JOIN public.product_category dep ON dep.id = cat.parent_id
             WHERE r.economic_group_id = v_group AND r.deleted_at IS NULL
               AND r.kind IN ('product', 'promotion', 'buy_x_pay_y', 'quantity')
               AND (NOT p.sold_by_weight OR r.kind NOT IN ('buy_x_pay_y', 'quantity'))
               AND (r.branch_id IS NULL OR r.branch_id = p_branch_id)
               AND CASE r.level
                     WHEN 'product' THEN r.product_id = p.id
                     WHEN 'price_family' THEN r.product_group_id = p.price_family_id
                     WHEN 'pricing_group' THEN r.product_group_id = p.pricing_group_id
                     WHEN 'commission_group' THEN r.product_group_id = p.commission_group_id
                     WHEN 'manufacturer' THEN r.manufacturer_id = cp.manufacturer_id
                     WHEN 'subcategory' THEN r.category_id = sub.id
                     WHEN 'category' THEN r.category_id = cat.id
                     WHEN 'department' THEN r.category_id = dep.id
                     ELSE false
                   END
               AND CASE WHEN f ->> 'mode' = 'starting' THEN r.valid_from >= v_from AND r.valid_from <= v_to
                        ELSE r.valid_from <= v_now AND (r.valid_to IS NULL OR r.valid_to > v_now) END
             GROUP BY p.id
             ORDER BY 2 DESC, 1
             LIMIT 1001) x;
  ELSIF v_source = 'scheduled' THEN
    SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('id', x.product_id, 'price', x.price, 'scheduled_for', x.scheduled_for)
                                ORDER BY x.scheduled_for, x.product_id)
      INTO v_picked
      FROM (SELECT DISTINCT ON (d.product_id) d.product_id, d.price, d.scheduled_for
              FROM public.purchase_price_decision d
             WHERE d.economic_group_id = v_group AND d.branch_id = p_branch_id AND d.deleted_at IS NULL
               AND d.status = 'scheduled' AND d.price IS NOT NULL
             ORDER BY d.product_id, d.scheduled_for, d.created_at DESC
             LIMIT 1001) x;
  ELSIF v_source = 'invoice' THEN
    IF COALESCE(f ->> 'invoiceId', '') !~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' THEN
      RAISE EXCEPTION 'O filtro das etiquetas é inválido.' USING ERRCODE = 'FA356', DETAIL = 'Nota de entrada.';
    END IF;
    SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('id', x.product_id, 'quantity', x.quantity) ORDER BY x.item_number)
      INTO v_picked
      FROM (SELECT it.product_id, pg_catalog.min(it.item_number) AS item_number,
                   pg_catalog.sum(it.quantity * COALESCE(it.posted_fraction, 1)) AS quantity
              FROM public.purchase_invoice_item it
              JOIN public.purchase_invoice i ON i.id = it.invoice_id AND i.deleted_at IS NULL AND i.status = 'posted'
             WHERE it.invoice_id = (f ->> 'invoiceId')::uuid AND i.branch_id = p_branch_id AND it.deleted_at IS NULL
               AND it.product_id IS NOT NULL
             GROUP BY it.product_id
             LIMIT 1001) x;
  ELSIF v_source = 'search' THEN
    v_query := app.normalize_search(pg_catalog.left(COALESCE(f ->> 'query', ''), 100));
    v_digits := pg_catalog.regexp_replace(COALESCE(f ->> 'query', ''), '\D', '', 'g');
    IF pg_catalog.length(COALESCE(v_query, '')) < 2 AND v_digits = '' THEN
      RAISE EXCEPTION 'O filtro das etiquetas é inválido.' USING ERRCODE = 'FA356', DETAIL = 'Busca curta demais.';
    END IF;
    SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('id', x.id) ORDER BY x.display_name, x.id)
      INTO v_picked
      FROM (SELECT p.id, p.display_name
              FROM public.product p
              LEFT JOIN public.catalog_product cp ON cp.id = p.catalog_product_id
             WHERE p.economic_group_id = v_group AND p.deleted_at IS NULL
               AND ((pg_catalog.length(v_query) >= 2 AND (p.search_text || ' ' || COALESCE(cp.search_text, '')) LIKE '%' || pg_catalog.replace(pg_catalog.replace(v_query, '%', ''), '_', '') || '%')
                    OR (v_digits <> '' AND pg_catalog.length(v_digits) <= 15 AND p.code = v_digits::bigint)
                    OR (pg_catalog.length(v_digits) >= 8 AND EXISTS (
                          SELECT 1 FROM public.product_barcode e
                           WHERE e.product_id = p.id AND e.deleted_at IS NULL AND e.code = app.normalize_barcode(v_digits))))
             ORDER BY p.display_name, p.id
             LIMIT 1001) x;
  ELSE
    IF pg_catalog.jsonb_typeof(f -> 'ids') IS DISTINCT FROM 'array' OR pg_catalog.jsonb_array_length(f -> 'ids') > 1000
       OR EXISTS (SELECT 1 FROM pg_catalog.jsonb_array_elements(f -> 'ids') e
                   WHERE pg_catalog.jsonb_typeof(e) <> 'string'
                      OR (e #>> '{}') !~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$') THEN
      RAISE EXCEPTION 'O filtro das etiquetas é inválido.' USING ERRCODE = 'FA356', DETAIL = 'Lista de produtos.';
    END IF;
    SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('id', e #>> '{}')) INTO v_picked
      FROM pg_catalog.jsonb_array_elements(f -> 'ids') e;
  END IF;
  v_picked := COALESCE(v_picked, '[]'::jsonb);

  SELECT COALESCE(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
           'product_id', y.id, 'code', y.code, 'name', y.display_name, 'barcode', y.barcode,
           'changed_at', y.changed_at, 'scheduled_for', y.scheduled_for, 'invoice_quantity', y.invoice_quantity,
           'current_price', y.current_price, 'discount_name', y.discount ->> 'name',
           'data', pg_catalog.jsonb_build_object(
             'product.name', y.display_name, 'product.code', y.code::text, 'product.barcode', y.barcode,
             'product.manufacturer', y.manufacturer, 'product.group', y.grouping, 'product.ncm', y.ncm, 'product.unit', y.unit,
             'product.price', y.price, 'discount.price', (y.discount ->> 'price')::numeric,
             'discount.percent', (y.discount ->> 'percent')::numeric, 'discount.min_quantity', (y.discount ->> 'min_quantity')::integer,
             'discount.valid_until', y.discount ->> 'valid_until')) ORDER BY y.position), '[]'::jsonb)
    INTO v_items
    FROM (
      SELECT x.*, app.label_discount(x.id, p_branch_id, x.price, x.at) AS discount
        FROM (
          SELECT p.id, p.code, p.display_name, p.unit, bc.code AS barcode, k.position,
                 COALESCE(m.name, p.own_manufacturer) AS manufacturer, COALESCE(cp.ncm, p.own_ncm) AS ncm,
                 COALESCE(tree.subcategory, tree.category, tree.department) AS grouping,
                 app.effective_price(p.id, p_branch_id) AS current_price,
                 COALESCE((k.item ->> 'price')::numeric, app.effective_price(p.id, p_branch_id)) AS price,
                 COALESCE((k.item ->> 'at')::timestamptz, v_now) AS at,
                 (k.item ->> 'changed_at')::timestamptz AS changed_at, (k.item ->> 'scheduled_for')::date AS scheduled_for,
                 (k.item ->> 'quantity')::numeric AS invoice_quantity
            FROM pg_catalog.jsonb_array_elements(v_picked) WITH ORDINALITY AS k(item, position)
            JOIN public.product p ON p.id = (k.item ->> 'id')::uuid AND p.economic_group_id = v_group AND p.deleted_at IS NULL
            LEFT JOIN public.catalog_product cp ON cp.id = p.catalog_product_id
            LEFT JOIN public.catalog_manufacturer m ON m.id = cp.manufacturer_id
            LEFT JOIN public.product_barcode bc ON bc.product_id = p.id AND bc.is_primary AND bc.deleted_at IS NULL
            LEFT JOIN LATERAL (
              SELECT CASE c.level WHEN 1 THEN c.name WHEN 2 THEN up.name ELSE top.name END AS department,
                     CASE c.level WHEN 2 THEN c.name WHEN 3 THEN up.name END AS category,
                     CASE c.level WHEN 3 THEN c.name END AS subcategory
                FROM public.product_category c
                LEFT JOIN public.product_category up ON up.id = c.parent_id
                LEFT JOIN public.product_category top ON top.id = up.parent_id
               WHERE c.id = p.category_id
            ) AS tree ON true
           WHERE k.position <= 1000
        ) x
    ) y;
  RETURN pg_catalog.jsonb_build_object('items', v_items, 'truncated', pg_catalog.jsonb_array_length(v_picked) > 1000);
END;
$function$;


-- Descida do produto: igual à 0238; o vendido por peso leva a subcategoria e a imagem principal.
CREATE OR REPLACE FUNCTION app.pdv_product_data(p_branch_id uuid, p_ids uuid[])
 RETURNS TABLE(id uuid, data jsonb)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  SELECT ids.id,
         CASE WHEN app.pdv_product_in_scope(ids.id, p_branch_id) THEN pg_catalog.jsonb_build_object(
           'code', p.code,
           'name', p.display_name,
           'unit', p.unit,
           -- Tipo do produto: o caixa só vende revenda e serviço, e o serviço fica fora da nota.
           'kind', p.kind,
           'manufacturer', COALESCE(m.name, p.own_manufacturer),
           'active_ingredient', cp.active_ingredient,
           'controlled_class', cp.controlled_class,
           'ms_registration', cp.ms_registration,
           -- Sem o Catálogo, vale o NCM próprio (vindo da importação das notas); o CEST vem da regra
           -- do NCM no estado da filial.
           'ncm', COALESCE(cp.ncm, p.own_ncm),
           'cest', tax.e ->> 'cest',
           'status', s.status,
           'price', app.effective_price(p.id, p_branch_id),
           'fraction_quantity', p.fraction_quantity,
           'batch_required', app.batch_required(p.id, p_branch_id),
           -- Hierarquia do motor de regras, para o PDV aplicar os descontos automáticos.
           'discount_subject', app.product_discount_subject(p.id),
           -- Desconto máximo em vigor (motor de regras) e até quando vale; vazio é sem regra.
           'max_discount', (SELECT r.value FROM app.resolve_product_rule('max_discount', p.id, p_branch_id) r LIMIT 1),
           'max_discount_until', (SELECT r.valid_to FROM app.resolve_product_rule('max_discount', p.id, p_branch_id) r LIMIT 1),
           'cashback', (SELECT r.value FROM app.resolve_product_rule('cashback', p.id, p_branch_id) r LIMIT 1),
           -- Custo médio da filial (o último do histórico); vazio quando o produto nunca entrou por nota.
           -- O caixa só mostra para quem vê compras.
           'average_cost', (SELECT pc.average_cost FROM public.product_cost pc
                             WHERE pc.product_id = p.id AND pc.branch_id = p_branch_id AND pc.deleted_at IS NULL
                             ORDER BY pc.created_at DESC, pc.id DESC LIMIT 1),
           -- Curva ABC do produto na filial do terminal (A, B, C ou D; vazio é sem curva).
           'abc_curve', (SELECT a.curve FROM public.product_abc a
                          WHERE a.product_id = p.id AND a.branch_id = p_branch_id AND a.deleted_at IS NULL),
           'barcodes', COALESCE((
             SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                      'id', pb.id, 'code', pb.code, 'is_primary', pb.is_primary,
                      'fraction_quantity', pb.fraction_quantity) ORDER BY pb.code)
               FROM public.product_barcode pb
              WHERE pb.product_id = p.id AND pb.deleted_at IS NULL AND pb.scan_enabled
           ), '[]'::jsonb),
           -- Tributação pelo NCM no estado da filial; sem ela, a própria do cliente (importação).
           'taxes', CASE WHEN tax.e ? 'entry' THEN pg_catalog.jsonb_build_array(tax.e -> 'entry') ELSE '[]'::jsonb END
         ) || CASE WHEN p.sold_by_weight THEN pg_catalog.jsonb_build_object(
           'sold_by_weight', true,
           'subcategory', (SELECT c.name FROM public.product_category c WHERE c.id = p.category_id AND c.deleted_at IS NULL),
           'image_id', (SELECT i.id FROM public.catalog_product_image i
                         WHERE i.catalog_product_id = p.catalog_product_id AND i.is_main AND i.deleted_at IS NULL)
         ) ELSE '{}'::jsonb END END
    FROM pg_catalog.unnest(p_ids) AS ids(id)
    LEFT JOIN public.product p ON p.id = ids.id
    LEFT JOIN public.product_branch_status s ON s.product_id = p.id AND s.branch_id = p_branch_id AND s.deleted_at IS NULL
    LEFT JOIN public.catalog_product cp ON cp.id = p.catalog_product_id
    LEFT JOIN public.catalog_manufacturer m ON m.id = cp.manufacturer_id
    LEFT JOIN LATERAL (SELECT app.product_tax_entry(p.id, p_branch_id) AS e) AS tax ON p.id IS NOT NULL
$function$;

-- A imagem chega depois do produto (é baixada do Catálogo aos poucos) e a subcategoria pode mudar de
-- nome: os produtos por peso ligados a elas descem de novo.
CREATE FUNCTION app.track_weight_product_image() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  PERFORM app.mark_sync_change('product', p.id, p.economic_group_id, NULL)
     FROM public.product p
    WHERE p.catalog_product_id = NEW.catalog_product_id AND p.sold_by_weight AND p.deleted_at IS NULL;
  RETURN NULL;
END;
$$;
CREATE TRIGGER track_weight_product AFTER INSERT OR UPDATE OF is_main, deleted_at ON catalog_product_image
  FOR EACH ROW EXECUTE FUNCTION app.track_weight_product_image();

CREATE FUNCTION app.track_weight_product_category() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  PERFORM app.mark_sync_change('product', p.id, p.economic_group_id, NULL)
     FROM public.product p
    WHERE p.category_id = NEW.id AND p.sold_by_weight AND p.deleted_at IS NULL;
  RETURN NULL;
END;
$$;
CREATE TRIGGER track_weight_product AFTER UPDATE OF name, deleted_at ON product_category
  FOR EACH ROW WHEN (NEW.name IS DISTINCT FROM OLD.name OR NEW.deleted_at IS DISTINCT FROM OLD.deleted_at)
  EXECUTE FUNCTION app.track_weight_product_category();

-- A imagem para o PDV guardar: só a de produto por peso da rede do terminal. Vazio: não existe mais.
CREATE FUNCTION app.pdv_product_image(p_image_id uuid) RETURNS TABLE (content bytea)
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_terminal public.terminal := app.require_active_terminal();
BEGIN
  RETURN QUERY
    SELECT i.full_webp
      FROM public.catalog_product_image i
     WHERE i.id = p_image_id AND i.deleted_at IS NULL
       AND EXISTS (
         SELECT 1
           FROM public.product p
           JOIN public.company c ON c.economic_group_id = p.economic_group_id
           JOIN public.branch b ON b.company_id = c.id
          WHERE b.id = v_terminal.branch_id AND p.catalog_product_id = i.catalog_product_id
            AND p.sold_by_weight AND p.deleted_at IS NULL);
END;
$$;

-- Peso confirmado por um responsável no autoatendimento: entra no mesmo registro dos itens excluídos ou
-- diminuídos (0350), com a quantidade de antes zerada.
INSERT INTO permission (code, module, name) VALUES
  ('pdv.self_service_item_weigh', 'Vendas', 'Confirmar o peso digitado no autoatendimento');

ALTER TABLE pdv_item_change
  DROP CONSTRAINT pdv_item_change_action_check,
  DROP CONSTRAINT pdv_item_change_quantity_check,
  ADD CONSTRAINT pdv_item_change_action_check CHECK (action IN ('remove', 'reduce', 'weigh')),
  ADD CONSTRAINT pdv_item_change_quantity_check CHECK (
    (action = 'remove' AND previous_quantity > quantity AND quantity = 0)
    OR (action = 'reduce' AND previous_quantity > quantity AND quantity > 0)
    OR (action = 'weigh' AND screen = 'self_service' AND previous_quantity >= 0 AND quantity > previous_quantity));

CREATE OR REPLACE FUNCTION app.sync_apply_item_change(p_terminal public.terminal, p_group_id uuid, p_payload jsonb)
RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  uuid_any constant text := '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$';
  v_id uuid;
  v_person uuid;
  v_authorizer uuid;
  v_product uuid;
  v_before numeric;
  v_after numeric;
  v_permission text;
BEGIN
  IF pg_catalog.jsonb_typeof(p_payload) IS DISTINCT FROM 'object'
     OR COALESCE(p_payload ->> 'id', '') !~ '^[0-9a-f]{8}-[0-9a-f]{4}-7[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$'
     OR COALESCE(p_payload ->> 'user_id', '') !~ uuid_any
     OR COALESCE(p_payload ->> 'product_id', '') !~ uuid_any
     OR (p_payload ->> 'authorized_by') !~ uuid_any
     OR p_payload ->> 'authorized_by' = p_payload ->> 'user_id'
     OR COALESCE(p_payload ->> 'screen', '') NOT IN ('cashier', 'self_service')
     OR COALESCE(p_payload ->> 'action', '') NOT IN ('remove', 'reduce', 'weigh')
     OR pg_catalog.jsonb_typeof(p_payload -> 'previous_quantity') IS DISTINCT FROM 'number'
     OR (p_payload ->> 'previous_quantity') !~ '^\d{1,11}(\.\d{1,3})?$'
     OR pg_catalog.jsonb_typeof(p_payload -> 'quantity') IS DISTINCT FROM 'number'
     OR (p_payload ->> 'quantity') !~ '^\d{1,11}(\.\d{1,3})?$'
     OR pg_catalog.jsonb_typeof(p_payload -> 'amount') IS DISTINCT FROM 'number'
     OR (p_payload ->> 'amount') !~ '^\d{1,13}(\.\d{1,2})?$'
     OR COALESCE(p_payload ->> 'changed_at', '') !~ '^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(\.\d+)?Z$' THEN
    RAISE EXCEPTION 'A venda enviada pelo terminal está inconsistente.'
      USING ERRCODE = 'FA962', DETAIL = 'Item excluído ou diminuído fora do formato.';
  END IF;
  v_id := (p_payload ->> 'id')::uuid;
  v_person := (p_payload ->> 'user_id')::uuid;
  v_authorizer := (p_payload ->> 'authorized_by')::uuid;
  v_product := (p_payload ->> 'product_id')::uuid;
  v_before := (p_payload ->> 'previous_quantity')::numeric;
  v_after := (p_payload ->> 'quantity')::numeric;
  IF NOT (CASE p_payload ->> 'action'
            WHEN 'remove' THEN v_after = 0 AND v_before > 0
            WHEN 'reduce' THEN v_after > 0 AND v_before > v_after
            -- Peso confirmado: só no autoatendimento, e só para lançar ou aumentar.
            ELSE p_payload ->> 'screen' = 'self_service' AND v_after > v_before END) THEN
    RAISE EXCEPTION 'A venda enviada pelo terminal está inconsistente.'
      USING ERRCODE = 'FA962', DETAIL = 'Quantidade do item excluído ou diminuído não confere.';
  END IF;
  IF EXISTS (SELECT 1 FROM public.pdv_item_change c WHERE c.id = v_id) THEN
    RAISE EXCEPTION 'Esta venda ou turno já foi recebido com outro registro.'
      USING ERRCODE = 'FA963', DETAIL = pg_catalog.format('pdv_item_change %s.', v_id);
  END IF;
  IF NOT EXISTS (SELECT 1 FROM public.user_account u WHERE u.id = v_person AND u.economic_group_id = p_group_id)
     OR (v_authorizer IS NOT NULL AND NOT EXISTS (
       SELECT 1 FROM public.user_account u WHERE u.id = v_authorizer AND u.economic_group_id = p_group_id))
     OR NOT EXISTS (SELECT 1 FROM public.product p WHERE p.id = v_product AND p.economic_group_id = p_group_id) THEN
    RAISE EXCEPTION 'Um dos itens informados não foi encontrado.'
      USING ERRCODE = 'FA004', DETAIL = 'Pessoa ou produto do item alterado fora do grupo.';
  END IF;
  v_permission := CASE p_payload ->> 'screen' WHEN 'cashier' THEN 'pdv.sale_item_' ELSE 'pdv.self_service_item_' END || (p_payload ->> 'action');
  INSERT INTO public.pdv_item_change (
    id, economic_group_id, branch_id, terminal_id, screen, action, product_id, previous_quantity, quantity, amount,
    user_id, authorized_by, changed_at, alert
  ) VALUES (
    v_id, p_group_id, p_terminal.branch_id, p_terminal.id, p_payload ->> 'screen', p_payload ->> 'action', v_product, v_before, v_after,
    (p_payload ->> 'amount')::numeric, v_person, v_authorizer, (p_payload ->> 'changed_at')::timestamptz,
    CASE WHEN NOT app.user_has_permission(COALESCE(v_authorizer, v_person), v_permission, p_terminal.branch_id)
      THEN 'release_permission' END
  );
END;
$$;

REVOKE ALL ON ALL FUNCTIONS IN SCHEMA app FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.pdv_product_image(uuid) TO farmaerp_app;
