-- Up Migration

-- Grupo de compra: mais um agrupamento do produto, com um usuário responsável obrigatório. Um grupo por
-- produto, para a rede toda. O responsável é informação e filtro: não restringe quem compra.

ALTER TABLE product_group DROP CONSTRAINT product_group_kind_check;
ALTER TABLE product_group ADD CONSTRAINT product_group_kind_check CHECK (kind IN ('commission', 'pricing', 'price_family', 'purchase'));
ALTER TABLE product_group ADD COLUMN responsible_user_id uuid REFERENCES user_account (id);
ALTER TABLE product_group ADD CONSTRAINT product_group_responsible_check CHECK ((kind = 'purchase') = (responsible_user_id IS NOT NULL));
CREATE INDEX product_group_responsible_user_id_idx ON product_group (responsible_user_id) WHERE responsible_user_id IS NOT NULL;
CREATE OR REPLACE VIEW v_product_group WITH (security_invoker = true) AS SELECT * FROM product_group WHERE deleted_at IS NULL;

ALTER TABLE product ADD COLUMN purchase_group_id uuid REFERENCES product_group (id);
CREATE INDEX product_purchase_group_id_idx ON product (purchase_group_id);
CREATE OR REPLACE VIEW v_product WITH (security_invoker = true) AS SELECT * FROM product WHERE deleted_at IS NULL;

ALTER TABLE registry_merge DROP CONSTRAINT registry_merge_kind_check;
ALTER TABLE registry_merge ADD CONSTRAINT registry_merge_kind_check CHECK (kind IN (
  'department', 'category', 'subcategory', 'commission', 'pricing', 'price_family', 'purchase', 'customer_group', 'manufacturer'));

-- Cria (sem id) ou altera o grupo de compra. O responsável é um usuário ativo da rede; o usuário de apoio
-- da plataforma não serve.
CREATE FUNCTION app.save_purchase_group(p_id uuid, p_name text, p_responsible uuid) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  group_id uuid := app.require_products_manage();
  saved uuid;
BEGIN
  IF NOT EXISTS (SELECT 1 FROM public.user_account u
                  WHERE u.id = p_responsible AND u.economic_group_id = group_id AND u.is_active
                    AND u.deleted_at IS NULL AND u.platform_user_id IS NULL) THEN
    RAISE EXCEPTION 'Escolha o responsável pelo grupo de compra.'
      USING ERRCODE = 'FA413', DETAIL = 'Responsável vazio, inativo ou de outra rede.';
  END IF;
  IF p_id IS NULL THEN
    INSERT INTO public.product_group (economic_group_id, kind, name, responsible_user_id)
    VALUES (group_id, 'purchase', pg_catalog.btrim(p_name), p_responsible)
    RETURNING id INTO saved;
    RETURN saved;
  END IF;
  UPDATE public.product_group g SET name = pg_catalog.btrim(p_name), responsible_user_id = p_responsible
   WHERE g.id = p_id AND g.economic_group_id = group_id AND g.kind = 'purchase' AND g.deleted_at IS NULL
  RETURNING g.id INTO saved;
  IF saved IS NULL THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.'
      USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('product_group de compra %s.', p_id);
  END IF;
  RETURN saved;
END;
$$;

-- O responsável de cada grupo de compra e, para quem cadastra, quem pode ser escolhido. Só o nome: quem
-- cadastra produtos pode não ver os usuários.
CREATE FUNCTION app.purchase_group_people() RETURNS jsonb
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT pg_catalog.jsonb_build_object(
    'responsibles', COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('groupId', g.id, 'userId', u.id, 'name', u.name,
                                  'active', u.is_active AND u.deleted_at IS NULL) ORDER BY g.name, g.id)
        FROM public.product_group g JOIN public.user_account u ON u.id = g.responsible_user_id
       WHERE g.economic_group_id = app.current_user_group() AND g.kind = 'purchase' AND g.deleted_at IS NULL
         AND (app.has_permission_anywhere('products.view') OR app.has_permission_anywhere('products.manage'))), '[]'::jsonb),
    'people', COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('id', u.id, 'name', u.name) ORDER BY u.name, u.id)
        FROM public.user_account u
       WHERE u.economic_group_id = app.permission_group('products.manage') AND u.is_active AND u.deleted_at IS NULL
         AND u.platform_user_id IS NULL), '[]'::jsonb))
$$;

-- Grupo em uso não é excluído: agora também o de compra.
CREATE OR REPLACE FUNCTION app.protect_product_group() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF OLD.deleted_at IS NULL AND NEW.deleted_at IS NOT NULL AND EXISTS (
    SELECT 1 FROM public.product p
     WHERE p.deleted_at IS NULL
       AND NEW.id IN (p.commission_group_id, p.pricing_group_id, p.price_family_id, p.purchase_group_id)
  ) THEN
    RAISE EXCEPTION 'Este registro ainda tem itens ativos vinculados.'
      USING ERRCODE = 'FA105', DETAIL = pg_catalog.format('product_group %s.', NEW.id);
  END IF;
  RETURN NEW;
END;
$$;

-- O grupo de compra do produto é do tipo certo, ativo e da mesma rede.
CREATE OR REPLACE FUNCTION app.validate_product() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF NEW.deleted_at IS NOT NULL THEN
    RETURN NEW;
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

-- Cadastro do produto com o grupo de compra.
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
    fraction_quantity, unit, kind, purchase_group_id
  ) VALUES (
    group_id, catalog_id, pg_catalog.btrim(p_data ->> 'displayName'),
    CASE WHEN catalog_id IS NULL THEN NULLIF(pg_catalog.btrim(p_data ->> 'ownManufacturer'), '') END,
    (p_data ->> 'categoryId')::uuid, (p_data ->> 'commissionGroupId')::uuid,
    (p_data ->> 'pricingGroupId')::uuid, (p_data ->> 'priceFamilyId')::uuid,
    COALESCE((p_data ->> 'usesPmc')::boolean, false),
    COALESCE((p_data ->> 'onlineSaleBlocked')::boolean, false),
    COALESCE((p_data ->> 'fractionQuantity')::numeric, 1),
    app.product_unit_from(p_data, NULL),
    COALESCE(NULLIF(p_data ->> 'kind', ''), 'resale'), (p_data ->> 'purchaseGroupId')::uuid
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

-- Quem não manda o grupo de compra não o apaga.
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
         kind = COALESCE(NULLIF(p_data ->> 'kind', ''), p.kind)
   WHERE p.id = p_product_id AND p.economic_group_id = group_id AND p.deleted_at IS NULL;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.'
      USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('product %s.', p_product_id);
  END IF;
  PERFORM pg_catalog.set_config('app.catalog_source', '', true);
END;
$$;

-- A cópia pela nota de compra leva o grupo de compra do original.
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
    'unit', source.unit
  ));
  PERFORM app.link_purchase_item(p_item_id, new_id, 'duplicate');
  RETURN new_id;
END;
$$;

-- O clone também.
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
    cloned_from_id, purchase_group_id
  ) VALUES (
    v_group, pg_catalog.btrim(COALESCE(p_data ->> 'displayName', '')), v_source.own_manufacturer, v_source.category_id,
    v_source.commission_group_id, v_source.pricing_group_id, v_source.price_family_id, v_source.uses_pmc,
    v_source.online_sale_blocked, v_source.fraction_quantity, v_source.own_ncm, v_source.own_cest, v_source.own_nbs,
    v_source.tax_origin, v_source.unit, v_source.kind, v_source.id, v_source.purchase_group_id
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

-- Manutenção de produtos: mostra, ordena e grava o grupo de compra.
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
           'fraction_quantity', p.fraction_quantity, 'uses_pmc', p.uses_pmc,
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

-- A ordem pelo grupo de compra.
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

-- Grava só o que veio.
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
         fraction_quantity = CASE WHEN p_data ? 'fractionQuantity' THEN v_fraction ELSE p.fraction_quantity END,
         online_sale_blocked = CASE WHEN p_data ? 'onlineSaleBlocked'
                                    THEN (p_data ->> 'onlineSaleBlocked')::boolean ELSE p.online_sale_blocked END
   WHERE p.id = target.id AND p.economic_group_id = group_id;
END;
$$;

-- O campo aceito pela planilha.
CREATE OR REPLACE FUNCTION app.save_product_sheet(p_items jsonb, p_reason text) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_max CONSTANT integer := 500;
  -- Na ordem de gravar: o preço é conferido contra o PMC, então vem depois do "respeita PMC".
  v_steps CONSTANT jsonb := '[
    {"step": "fields", "keys": ["displayName", "ownManufacturer", "categoryId", "priceFamilyId", "pricingGroupId",
                                "commissionGroupId", "purchaseGroupId", "kind", "unit", "fractionQuantity", "onlineSaleBlocked"]},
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

-- Mesclar cadastros: o grupo de compra entra como os outros grupos; o responsável é o de quem fica.
CREATE OR REPLACE FUNCTION app.registry_merge_options(p_kind text) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  group_id uuid := app.require_registry_merge();
  v_level smallint := app.registry_merge_level(p_kind);
BEGIN
  IF v_level IS NOT NULL THEN
    RETURN COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
               'id', c.id, 'name', c.name,
               'path', pg_catalog.concat_ws(' › ', g.name, pa.name, c.name),
               'uses', (SELECT pg_catalog.count(*) FROM public.product p WHERE p.category_id = c.id AND p.deleted_at IS NULL))
             ORDER BY pg_catalog.lower(pg_catalog.concat_ws(' › ', g.name, pa.name, c.name)))
        FROM public.product_category c
        LEFT JOIN public.product_category pa ON pa.id = c.parent_id
        LEFT JOIN public.product_category g ON g.id = pa.parent_id
       WHERE c.economic_group_id = group_id AND c.level = v_level AND c.deleted_at IS NULL), '[]'::jsonb);
  ELSIF p_kind IN ('commission', 'pricing', 'price_family', 'purchase') THEN
    RETURN COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
               'id', g.id, 'name', g.name, 'path', g.name,
               'uses', (SELECT pg_catalog.count(*) FROM public.product p WHERE p.deleted_at IS NULL
                         AND g.id = CASE p_kind WHEN 'commission' THEN p.commission_group_id
                                                WHEN 'pricing' THEN p.pricing_group_id WHEN 'purchase' THEN p.purchase_group_id ELSE p.price_family_id END))
             ORDER BY pg_catalog.lower(g.name))
        FROM public.product_group g
       WHERE g.economic_group_id = group_id AND g.kind = p_kind AND g.deleted_at IS NULL), '[]'::jsonb);
  ELSIF p_kind = 'customer_group' THEN
    RETURN COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
               'id', g.id, 'name', g.name, 'path', g.name,
               'uses', (SELECT pg_catalog.count(*) FROM public.customer c WHERE c.customer_group_id = g.id AND c.deleted_at IS NULL))
             ORDER BY pg_catalog.lower(g.name))
        FROM public.customer_group g
       WHERE g.economic_group_id = group_id AND g.deleted_at IS NULL), '[]'::jsonb);
  ELSIF p_kind = 'manufacturer' THEN
    -- Fabricante próprio: o nome é a chave (sem diferença de maiúsculas e espaços nas pontas).
    RETURN COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('id', m.name, 'name', m.name, 'path', m.name, 'uses', m.uses)
             ORDER BY pg_catalog.lower(m.name))
        FROM (SELECT pg_catalog.min(pg_catalog.btrim(p.own_manufacturer)) AS name, pg_catalog.count(*) AS uses
                FROM public.product p
               WHERE p.economic_group_id = group_id AND p.deleted_at IS NULL AND p.catalog_product_id IS NULL
                 AND pg_catalog.btrim(COALESCE(p.own_manufacturer, '')) <> ''
               GROUP BY pg_catalog.lower(pg_catalog.btrim(p.own_manufacturer))) m), '[]'::jsonb);
  END IF;
  RAISE EXCEPTION 'Escolha o que fica e ao menos um cadastro do mesmo tipo para juntar a ele.'
    USING ERRCODE = 'FA300', DETAIL = pg_catalog.format('Tipo %s.', p_kind);
END;
$$;

-- O tipo novo na conferência da mesclagem.
CREATE OR REPLACE FUNCTION app.registry_merge_check(p_kind text, p_keep text, p_remove text[], p_lock boolean) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  group_id uuid := app.require_registry_merge();
  v_level smallint := app.registry_merge_level(p_kind);
  keep_id uuid;
  remove_ids uuid[];
  kept text;
  merged jsonb;
  found integer;
BEGIN
  IF p_keep IS NULL OR p_remove IS NULL OR pg_catalog.cardinality(p_remove) = 0 OR pg_catalog.cardinality(p_remove) > 200
     OR p_kind IS NULL OR p_kind NOT IN ('department', 'category', 'subcategory', 'commission', 'pricing', 'price_family', 'purchase',
                                         'customer_group', 'manufacturer') THEN
    RAISE EXCEPTION 'Escolha o que fica e ao menos um cadastro do mesmo tipo para juntar a ele.'
      USING ERRCODE = 'FA300', DETAIL = 'Escolha vazia ou tipo desconhecido.';
  END IF;

  IF p_kind = 'manufacturer' THEN
    IF EXISTS (SELECT 1 FROM pg_catalog.unnest(p_remove) r(name)
                WHERE pg_catalog.btrim(COALESCE(r.name, '')) = '' OR pg_catalog.lower(pg_catalog.btrim(r.name)) = pg_catalog.lower(pg_catalog.btrim(p_keep)))
       OR pg_catalog.btrim(p_keep) = '' OR pg_catalog.char_length(p_keep) > 120 THEN
      RAISE EXCEPTION 'Escolha o que fica e ao menos um cadastro do mesmo tipo para juntar a ele.'
        USING ERRCODE = 'FA300', DETAIL = 'Fabricante repetido ou vazio.';
    END IF;
    IF p_lock THEN
      PERFORM 1 FROM public.product p
        WHERE p.economic_group_id = group_id AND p.catalog_product_id IS NULL AND p.deleted_at IS NULL
          AND pg_catalog.lower(pg_catalog.btrim(p.own_manufacturer)) IN (
            SELECT pg_catalog.lower(pg_catalog.btrim(r)) FROM pg_catalog.unnest(p_remove) r)
        ORDER BY p.id FOR UPDATE;
    END IF;
    RETURN pg_catalog.jsonb_build_object(
      'kept', pg_catalog.btrim(p_keep),
      'merged', (SELECT pg_catalog.jsonb_agg(DISTINCT pg_catalog.jsonb_build_object('id', pg_catalog.btrim(r), 'name', pg_catalog.btrim(r)))
                   FROM pg_catalog.unnest(p_remove) r));
  END IF;

  BEGIN
    keep_id := p_keep::uuid;
    remove_ids := ARRAY(SELECT DISTINCT r::uuid FROM pg_catalog.unnest(p_remove) r);
  EXCEPTION WHEN invalid_text_representation THEN
    RAISE EXCEPTION 'Escolha o que fica e ao menos um cadastro do mesmo tipo para juntar a ele.'
      USING ERRCODE = 'FA300', DETAIL = 'Identificador inválido.';
  END;
  IF keep_id = ANY (remove_ids) OR pg_catalog.array_position(remove_ids, NULL) IS NOT NULL THEN
    RAISE EXCEPTION 'Escolha o que fica e ao menos um cadastro do mesmo tipo para juntar a ele.'
      USING ERRCODE = 'FA300', DETAIL = 'O que fica também está na lista dos que saem.';
  END IF;

  IF v_level IS NOT NULL THEN
    IF p_lock THEN
      PERFORM 1 FROM public.product_category c WHERE c.id = keep_id OR c.id = ANY (remove_ids) ORDER BY c.id FOR UPDATE;
    END IF;
    SELECT pg_catalog.count(*) INTO found FROM public.product_category c
     WHERE (c.id = keep_id OR c.id = ANY (remove_ids)) AND c.economic_group_id = group_id
       AND c.level = v_level AND c.deleted_at IS NULL;
    SELECT c.name INTO kept FROM public.product_category c WHERE c.id = keep_id;
    SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('id', c.id, 'name', c.name) ORDER BY c.id) INTO merged
      FROM public.product_category c WHERE c.id = ANY (remove_ids);
  ELSIF p_kind = 'customer_group' THEN
    IF p_lock THEN
      PERFORM 1 FROM public.customer_group g WHERE g.id = keep_id OR g.id = ANY (remove_ids) ORDER BY g.id FOR UPDATE;
    END IF;
    SELECT pg_catalog.count(*) INTO found FROM public.customer_group g
     WHERE (g.id = keep_id OR g.id = ANY (remove_ids)) AND g.economic_group_id = group_id AND g.deleted_at IS NULL;
    SELECT g.name INTO kept FROM public.customer_group g WHERE g.id = keep_id;
    SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('id', g.id, 'name', g.name) ORDER BY g.id) INTO merged
      FROM public.customer_group g WHERE g.id = ANY (remove_ids);
  ELSE
    IF p_lock THEN
      PERFORM 1 FROM public.product_group g WHERE g.id = keep_id OR g.id = ANY (remove_ids) ORDER BY g.id FOR UPDATE;
    END IF;
    SELECT pg_catalog.count(*) INTO found FROM public.product_group g
     WHERE (g.id = keep_id OR g.id = ANY (remove_ids)) AND g.economic_group_id = group_id
       AND g.kind = p_kind AND g.deleted_at IS NULL;
    SELECT g.name INTO kept FROM public.product_group g WHERE g.id = keep_id;
    SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('id', g.id, 'name', g.name) ORDER BY g.id) INTO merged
      FROM public.product_group g WHERE g.id = ANY (remove_ids);
  END IF;
  IF found <> pg_catalog.cardinality(remove_ids) + 1 THEN
    RAISE EXCEPTION 'Escolha o que fica e ao menos um cadastro do mesmo tipo para juntar a ele.'
      USING ERRCODE = 'FA300', DETAIL = pg_catalog.format('%s de %s encontrados do tipo %s.', found, pg_catalog.cardinality(remove_ids) + 1, p_kind);
  END IF;
  RETURN pg_catalog.jsonb_build_object('kept', kept, 'merged', merged);
END;
$$;

-- E na prévia.
CREATE OR REPLACE FUNCTION app.registry_merge_preview(p_kind text, p_keep text, p_remove text[]) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  names jsonb := app.registry_merge_check(p_kind, p_keep, p_remove, false);
  ids uuid[];
  tree uuid[];
BEGIN
  IF p_kind = 'manufacturer' THEN
    RETURN names || pg_catalog.jsonb_build_object(
      'products', (SELECT pg_catalog.count(*) FROM public.product p
                    WHERE p.economic_group_id = app.current_user_group() AND p.catalog_product_id IS NULL AND p.deleted_at IS NULL
                      AND pg_catalog.lower(pg_catalog.btrim(p.own_manufacturer)) IN (
                        SELECT pg_catalog.lower(pg_catalog.btrim(r)) FROM pg_catalog.unnest(p_remove) r)),
      'customers', 0, 'rules', 0, 'discounts', 0, 'children', 0);
  END IF;
  ids := ARRAY(SELECT DISTINCT r::uuid FROM pg_catalog.unnest(p_remove) r);
  IF app.registry_merge_level(p_kind) IS NOT NULL THEN
    -- As que saem e todas as filhas delas.
    WITH RECURSIVE t AS (
      SELECT c.id FROM public.product_category c WHERE c.id = ANY (ids)
      UNION ALL
      SELECT c.id FROM public.product_category c JOIN t ON c.parent_id = t.id WHERE c.deleted_at IS NULL
    ) SELECT pg_catalog.array_agg(t.id) INTO tree FROM t;
    RETURN names || pg_catalog.jsonb_build_object(
      'products', (SELECT pg_catalog.count(*) FROM public.product p WHERE p.category_id = ANY (tree) AND p.deleted_at IS NULL),
      'customers', 0,
      'rules', (SELECT pg_catalog.count(*) FROM public.product_rule r WHERE r.category_id = ANY (tree) AND r.deleted_at IS NULL AND (r.valid_to IS NULL OR r.valid_to > pg_catalog.now())),
      'discounts', (SELECT pg_catalog.count(*) FROM public.discount_rule r WHERE r.category_id = ANY (tree) AND r.deleted_at IS NULL AND (r.valid_to IS NULL OR r.valid_to > pg_catalog.now())),
      'children', pg_catalog.cardinality(tree) - pg_catalog.cardinality(ids));
  ELSIF p_kind = 'customer_group' THEN
    RETURN names || pg_catalog.jsonb_build_object(
      'products', 0,
      'customers', (SELECT pg_catalog.count(*) FROM public.customer c WHERE c.customer_group_id = ANY (ids) AND c.deleted_at IS NULL),
      'rules', 0,
      'discounts', (SELECT pg_catalog.count(*) FROM public.discount_rule r WHERE r.customer_group_id = ANY (ids) AND r.deleted_at IS NULL AND (r.valid_to IS NULL OR r.valid_to > pg_catalog.now())),
      'children', 0);
  END IF;
  RETURN names || pg_catalog.jsonb_build_object(
    'products', (SELECT pg_catalog.count(*) FROM public.product p WHERE p.deleted_at IS NULL
                  AND CASE p_kind WHEN 'commission' THEN p.commission_group_id
                                  WHEN 'pricing' THEN p.pricing_group_id WHEN 'purchase' THEN p.purchase_group_id ELSE p.price_family_id END = ANY (ids)),
    'customers', 0,
    'rules', (SELECT pg_catalog.count(*) FROM public.product_rule r WHERE r.product_group_id = ANY (ids) AND r.deleted_at IS NULL AND (r.valid_to IS NULL OR r.valid_to > pg_catalog.now())),
    'discounts', (SELECT pg_catalog.count(*) FROM public.discount_rule r WHERE r.product_group_id = ANY (ids) AND r.deleted_at IS NULL AND (r.valid_to IS NULL OR r.valid_to > pg_catalog.now())),
    'children', 0);
END;
$$;

-- E na mesclagem.
CREATE OR REPLACE FUNCTION app.merge_registries(p_kind text, p_keep text, p_remove text[]) RETURNS jsonb
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  group_id uuid := app.require_registry_merge();
  me uuid := app.current_user_id();
  names jsonb := app.registry_merge_check(p_kind, p_keep, p_remove, true);
  counts jsonb := app.registry_merge_preview(p_kind, p_keep, p_remove) - 'kept' - 'merged';
  keep_id uuid;
  source uuid;
  sub integer[];
  column_name text;
BEGIN
  IF p_kind = 'manufacturer' THEN
    UPDATE public.product p SET own_manufacturer = pg_catalog.btrim(p_keep), updated_by = me
     WHERE p.economic_group_id = group_id AND p.catalog_product_id IS NULL
       AND pg_catalog.lower(pg_catalog.btrim(p.own_manufacturer)) IN (
         SELECT pg_catalog.lower(pg_catalog.btrim(r)) FROM pg_catalog.unnest(p_remove) r);
  ELSE
    keep_id := p_keep::uuid;
    FOR source IN SELECT DISTINCT r::uuid FROM pg_catalog.unnest(p_remove) r ORDER BY 1 LOOP
      IF app.registry_merge_level(p_kind) IS NOT NULL THEN
        PERFORM app.registry_merge_category(source, keep_id, me);
      ELSIF p_kind = 'customer_group' THEN
        UPDATE public.customer SET customer_group_id = keep_id, updated_by = me WHERE customer_group_id = source;
        sub := app.registry_merge_rules('customer_group_id', source, keep_id, me);
        UPDATE public.customer_group SET deleted_at = pg_catalog.now(), updated_by = me WHERE id = source;
      ELSE
        column_name := CASE p_kind WHEN 'commission' THEN 'commission_group_id'
                                   WHEN 'pricing' THEN 'pricing_group_id' WHEN 'purchase' THEN 'purchase_group_id' ELSE 'price_family_id' END;
        EXECUTE pg_catalog.format('UPDATE public.product SET %1$I = $1, updated_by = $2 WHERE %1$I = $3', column_name)
          USING keep_id, me, source;
        sub := app.registry_merge_rules('product_group_id', source, keep_id, me);
        UPDATE public.product_group SET deleted_at = pg_catalog.now(), updated_by = me WHERE id = source;
      END IF;
    END LOOP;
  END IF;

  INSERT INTO public.registry_merge (economic_group_id, kind, kept_id, kept_name, merged, counts, merged_by, updated_by)
  VALUES (group_id, p_kind, keep_id, names ->> 'kept', COALESCE(names -> 'merged', '[]'::jsonb), counts, me, me);
  RETURN names || counts;
END;
$$;

-- Sugestão de compra: filtro e coluna do grupo de compra.
CREATE OR REPLACE FUNCTION app.purchase_suggestion_list(p_filters jsonb) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  row_limit CONSTANT integer := 1000;
  group_id uuid := app.current_user_group();
  v_branches uuid[] := app.jsonb_uuids(p_filters -> 'branches');
  v_basis text := COALESCE(p_filters ->> 'basis', 'minimum');
  v_today date := (pg_catalog.now() AT TIME ZONE 'America/Sao_Paulo')::date;
  v_to date := COALESCE((p_filters ->> 'to')::date, v_today);
  v_from date := COALESCE((p_filters ->> 'from')::date, v_to - 29);
  v_categories uuid[] := app.jsonb_uuids(p_filters -> 'categories');
  v_commission uuid[] := app.jsonb_uuids(p_filters -> 'commissionGroups');
  v_pricing uuid[] := app.jsonb_uuids(p_filters -> 'pricingGroups');
  v_families uuid[] := app.jsonb_uuids(p_filters -> 'priceFamilies');
  v_purchase uuid[] := app.jsonb_uuids(p_filters -> 'purchaseGroups');
  v_suppliers uuid[] := app.jsonb_uuids(p_filters -> 'suppliers');
  v_manufacturers text[];
  -- A curva é da filial: vale para a linha, não para o produto. 'none' são os sem curva.
  v_curves text[];
  v_ignore_negative boolean := COALESCE((p_filters ->> 'ignoreNegative')::boolean, false);
  v_raw text := pg_catalog.btrim(COALESCE(p_filters ->> 'q', ''));
  v_patterns text[] := app.search_patterns(p_filters ->> 'q');
  v_sales_branches uuid[];
  v_stock_branches uuid[];
  result jsonb;
BEGIN
  IF v_branches IS NULL OR group_id IS NULL
     OR EXISTS (SELECT 1 FROM pg_catalog.unnest(v_branches) AS b(id)
                 WHERE app.branch_group(b.id) IS DISTINCT FROM group_id OR NOT app.has_permission('purchases.suggest', b.id)) THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.'
      USING ERRCODE = 'FA002', DETAIL = 'Sugestão de compra sem purchases.suggest em alguma das filiais.';
  END IF;
  v_sales_branches := ARRAY(SELECT DISTINCT b.id FROM pg_catalog.unnest(v_branches) AS b(id) WHERE app.has_permission('sales.view', b.id));
  -- Comprar pelo vendido sem ver as vendas sugeriria zero para tudo: melhor recusar do que enganar.
  IF v_basis = 'sales' AND EXISTS (SELECT 1 FROM pg_catalog.unnest(v_branches) AS b(id) WHERE b.id <> ALL (v_sales_branches)) THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.'
      USING ERRCODE = 'FA002', DETAIL = 'Sugestão de compra pelas vendas sem sales.view em alguma das filiais.';
  END IF;
  v_stock_branches := app.permitted_branch_ids('products.view');
  IF pg_catalog.jsonb_typeof(p_filters -> 'manufacturers') = 'array' AND pg_catalog.jsonb_array_length(p_filters -> 'manufacturers') > 0 THEN
    v_manufacturers := ARRAY(SELECT app.normalize_search(pg_catalog.btrim(m.value))
                               FROM pg_catalog.jsonb_array_elements_text(p_filters -> 'manufacturers') AS m(value));
  END IF;

  IF pg_catalog.jsonb_typeof(p_filters -> 'curves') = 'array' AND pg_catalog.jsonb_array_length(p_filters -> 'curves') > 0 THEN
    v_curves := ARRAY(SELECT c.value FROM pg_catalog.jsonb_array_elements_text(p_filters -> 'curves') AS c(value));
  END IF;

  WITH area AS MATERIALIZED (
    SELECT b.id, b.name, app.sees_request_customers(b.id) AS sees_customers
      FROM public.branch b WHERE b.id = ANY (v_branches)
  ), scope AS MATERIALIZED (
    SELECT p.id
      FROM public.product p
      LEFT JOIN public.catalog_product cp ON cp.id = p.catalog_product_id
      LEFT JOIN public.catalog_manufacturer m ON m.id = cp.manufacturer_id
     WHERE p.economic_group_id = group_id AND p.deleted_at IS NULL AND app.kind_has_stock(p.kind)
       AND (v_categories IS NULL OR p.category_id = ANY (v_categories))
       AND (v_commission IS NULL OR p.commission_group_id = ANY (v_commission))
       AND (v_pricing IS NULL OR p.pricing_group_id = ANY (v_pricing))
       AND (v_families IS NULL OR p.price_family_id = ANY (v_families))
       AND (v_purchase IS NULL OR p.purchase_group_id = ANY (v_purchase))
       AND (v_manufacturers IS NULL
            OR app.normalize_search(pg_catalog.btrim(COALESCE(m.name, p.own_manufacturer, ''))) = ANY (v_manufacturers))
       -- Só quem tem o código do fornecedor cadastrado; vários códigos não repetem o produto.
       AND (v_suppliers IS NULL OR EXISTS (SELECT 1 FROM public.product_supplier ps
                                            WHERE ps.product_id = p.id AND ps.supplier_id = ANY (v_suppliers) AND ps.deleted_at IS NULL))
       AND (v_raw = ''
            OR (p.search_text || ' ' || COALESCE(cp.search_text, '')) LIKE ALL (v_patterns)
            OR p.code::text = v_raw
            OR EXISTS (SELECT 1 FROM public.product_barcode pb
                        WHERE pb.product_id = p.id AND pb.deleted_at IS NULL AND pb.code = app.normalize_barcode(v_raw)))
  ), facts AS (
    -- Tudo empilhado e somado por filial e produto: uma passada só, sem depender de estatística em dia.
    SELECT f.branch_id, f.product_id, pg_catalog.sum(f.stock) AS stock, pg_catalog.sum(f.incoming) AS incoming,
           pg_catalog.sum(f.ordered) AS ordered, pg_catalog.sum(f.sold) AS sold, COALESCE(pg_catalog.max(f.minimum), 0) AS minimum,
           COALESCE(pg_catalog.max(f.maximum), 0) AS maximum, COALESCE(pg_catalog.max(f.financing), 0) AS financing,
           COALESCE(pg_catalog.max(f.facing), 0) AS facing, pg_catalog.bool_or(f.locked) AS locked, pg_catalog.bool_or(f.inactive) AS inactive,
           pg_catalog.sum(f.requested) AS requested, pg_catalog.sum(f.customer_orders) AS customer_orders, pg_catalog.sum(f.notes) AS notes
      FROM (
        SELECT a.id AS branch_id, s.id AS product_id, 0::numeric AS stock, 0::numeric AS incoming, 0::numeric AS ordered, 0::numeric AS sold,
               NULL::numeric AS minimum, NULL::numeric AS maximum, false AS locked, false AS inactive,
               0::numeric AS requested, 0 AS customer_orders, 0 AS notes, true AS wanted,
               NULL::numeric AS financing, NULL::numeric AS facing
          FROM scope s CROSS JOIN area a
        UNION ALL
        SELECT sb.branch_id, sb.product_id, sb.quantity, 0, 0, 0, NULL, NULL, false, false, 0, 0, 0, false, NULL, NULL
          FROM public.stock_balance sb WHERE sb.branch_id = ANY (v_branches) AND sb.deleted_at IS NULL
        UNION ALL
        SELECT w.branch_id, w.product_id, 0, w.incoming, w.ordered, 0, NULL, NULL, false, false, 0, 0, 0, false, NULL, NULL
          FROM app.purchase_incoming_by_product(v_branches) w
        UNION ALL
        SELECT v.id, q.product_id, 0, 0, 0, q.quantity, NULL, NULL, false, false, 0, 0, 0, false, NULL, NULL
          FROM (SELECT DISTINCT u.id FROM pg_catalog.unnest(v_sales_branches) AS u(id)) v
         CROSS JOIN LATERAL app.product_abc_quantities(v.id, v_from, v_to) q
        UNION ALL
        SELECT l.branch_id, l.product_id, 0, 0, 0, 0, l.minimum, l.maximum, COALESCE(l.locked, false), false, 0, 0, 0, false,
               l.financing, l.facing
          FROM public.product_stock_level l
         WHERE l.branch_id = ANY (v_branches) AND l.deleted_at IS NULL
        UNION ALL
        SELECT st.branch_id, st.product_id, 0, 0, 0, 0, NULL, NULL, false, true, 0, 0, 0, false, NULL, NULL
          FROM public.product_branch_status st
         WHERE st.branch_id = ANY (v_branches) AND st.deleted_at IS NULL AND st.status <> 'active'
        UNION ALL
        SELECT r.branch_id, r.product_id, 0, 0, 0, 0, NULL, NULL, false, false,
               CASE WHEN r.kind = 'customer_order' THEN COALESCE(r.quantity, 0) ELSE 0 END,
               CASE WHEN r.kind = 'customer_order' THEN 1 ELSE 0 END, CASE WHEN r.kind = 'note' THEN 1 ELSE 0 END, false, NULL, NULL
          FROM public.purchase_request r
         WHERE r.branch_id = ANY (v_branches) AND r.deleted_at IS NULL AND r.status = 'open'
      ) f
     GROUP BY f.branch_id, f.product_id
    HAVING pg_catalog.bool_or(f.wanted)
  ), aimed AS (
    -- Até onde o estoque deve chegar: o maior dos quatro valores. Quem está no mínimo ou no faceamento entra.
    -- Com a opção marcada, o estoque negativo conta como zero em qualquer base.
    SELECT f.*, CASE WHEN v_ignore_negative THEN GREATEST(f.stock, 0) ELSE f.stock END + f.incoming AS available, GREATEST(f.minimum, f.maximum, f.financing, f.facing) AS target,
           GREATEST(f.minimum, f.facing) AS entry
      FROM facts f
  ), measured AS (
    SELECT f.*,
           CASE
             WHEN f.inactive THEN 0
             -- Só entra o que vendeu no período. Vale o maior: repor o vendido ou tirar o estoque do negativo.
             WHEN v_basis = 'sales' AND f.sold <= 0 THEN 0
             WHEN v_basis = 'sales' THEN GREATEST(f.sold - (GREATEST(f.stock, 0) + f.incoming), -f.available, 0)
             WHEN v_basis = 'maximum' OR f.available <= f.entry THEN GREATEST(f.target - f.available, 0)
             ELSE 0
           END AS base_needed
      FROM aimed f
  ), due AS MATERIALIZED (
    SELECT m.*, m.base_needed + m.requested AS needed
      FROM measured m
     WHERE (m.base_needed + m.requested > 0 OR m.notes > 0 OR (v_basis = 'all' AND NOT m.inactive))
       AND (v_curves IS NULL OR COALESCE((SELECT pa.curve FROM public.product_abc pa
                                           WHERE pa.branch_id = m.branch_id AND pa.product_id = m.product_id AND pa.deleted_at IS NULL), 'none') = ANY (v_curves))
  ), chosen AS MATERIALIZED (
    SELECT d.*, p.code, p.category_id, p.purchase_group_id, p.display_name AS name, p.fraction_quantity, a.name AS branch_name, a.sees_customers
      FROM due d
      JOIN public.product p ON p.id = d.product_id
      JOIN area a ON a.id = d.branch_id
     ORDER BY d.needed > 0 DESC, d.notes > 0 DESC, p.display_name, p.id, a.name, a.id
     LIMIT row_limit
  ), bought AS (
    SELECT c.*, last.supplier_id AS last_supplier_id, last.supplier_name AS last_supplier_name, last.supplier_code AS last_supplier_code,
           last.entry_cost AS last_cost, last.created_at AS last_purchase_at, last.pack AS last_pack
      FROM chosen c
      LEFT JOIN LATERAL (
        SELECT i.supplier_id, COALESCE(NULLIF(s.trade_name, ''), s.legal_name) AS supplier_name, it.supplier_code, pc.entry_cost, pc.created_at,
               app.effective_fraction(it.product_id, it.barcode_id, it.product_supplier_id) AS pack
          FROM public.product_cost pc
          JOIN public.purchase_invoice_item it ON it.id = pc.purchase_invoice_item_id
          JOIN public.purchase_invoice i ON i.id = it.invoice_id
          JOIN public.supplier s ON s.id = i.supplier_id
         WHERE pc.product_id = c.product_id AND pc.branch_id = c.branch_id AND pc.deleted_at IS NULL AND pc.reversal_of IS NULL
           AND NOT EXISTS (SELECT 1 FROM public.product_cost r WHERE r.reversal_of = pc.id AND r.deleted_at IS NULL)
         ORDER BY pc.created_at DESC, pc.id DESC LIMIT 1
      ) last ON true
  ), offered AS (
    -- Os fornecedores que servem para a linha: o da última compra e os que têm o código cadastrado; com
    -- filtro, só os marcados. A embalagem muda com o fornecedor, então a quantidade já vem para cada um.
    SELECT b.*, COALESCE((
             SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                      'id', o.id, 'name', o.name, 'code', o.code, 'pack', o.pack,
                      'packs', pg_catalog.ceil(b.needed / o.pack), 'suggested', pg_catalog.ceil(b.needed / o.pack) * o.pack) ORDER BY o.name, o.id)
               FROM (
                 SELECT b.last_supplier_id AS id, b.last_supplier_name AS name, b.last_supplier_code AS code, b.last_pack AS pack
                  WHERE b.last_supplier_id IS NOT NULL
                 UNION ALL
                 SELECT link.supplier_id, link.name, link.supplier_code, app.effective_fraction(b.product_id, NULL, link.id)
                   FROM (SELECT DISTINCT ON (ps.supplier_id) ps.supplier_id, ps.id, ps.supplier_code,
                                COALESCE(NULLIF(s.trade_name, ''), s.legal_name) AS name
                           FROM public.product_supplier ps
                           JOIN public.supplier s ON s.id = ps.supplier_id AND s.deleted_at IS NULL
                          WHERE ps.product_id = b.product_id AND ps.deleted_at IS NULL
                          ORDER BY ps.supplier_id, ps.updated_at DESC, ps.id DESC) link
                  WHERE link.supplier_id IS DISTINCT FROM b.last_supplier_id
               ) o
              WHERE v_suppliers IS NULL OR o.id = ANY (v_suppliers)), '[]'::jsonb) AS suppliers
      FROM bought b
  )
  SELECT pg_catalog.jsonb_build_object(
    'basis', v_basis, 'from', v_from, 'to', v_to, 'ignoreNegative', v_ignore_negative,
    'total', (SELECT pg_catalog.count(*) FROM due),
    'products', (SELECT pg_catalog.count(DISTINCT d.product_id) FROM due d),
    'lines', COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
               'productId', o.product_id, 'branchId', o.branch_id, 'branchName', o.branch_name,
               'code', o.code, 'name', o.name, 'curve', pa.curve, 'categoryId', o.category_id, 'purchaseGroupId', o.purchase_group_id,
               'manufacturer', (SELECT NULLIF(pg_catalog.btrim(COALESCE(m.name, p.own_manufacturer, '')), '')
                                  FROM public.product p
                                  LEFT JOIN public.catalog_product cp ON cp.id = p.catalog_product_id
                                  LEFT JOIN public.catalog_manufacturer m ON m.id = cp.manufacturer_id
                                 WHERE p.id = o.product_id),
               'barcode', (SELECT pb.code FROM public.product_barcode pb
                            WHERE pb.product_id = o.product_id AND pb.deleted_at IS NULL
                            ORDER BY pb.is_primary DESC, pb.is_internal, pb.created_at, pb.id LIMIT 1),
               'stock', o.stock, 'incoming', o.incoming, 'ordered', o.ordered,
               'drafted', (SELECT COALESCE(pg_catalog.sum(oi.quantity), 0)
                             FROM public.purchase_order_item oi
                             JOIN public.purchase_order po ON po.id = oi.order_id AND po.deleted_at IS NULL AND po.status = 'draft'
                            WHERE oi.product_id = o.product_id AND oi.branch_id = o.branch_id AND oi.deleted_at IS NULL),
               -- Vazio para quem não vê as vendas da filial.
               'sold', CASE WHEN o.branch_id = ANY (v_sales_branches) THEN o.sold END,
               'minimum', o.minimum, 'maximum', o.maximum, 'financing', o.financing, 'facing', o.facing, 'locked', o.locked,
               -- A coluna que decidiu a quantidade, para a tela destacar; no empate, a primeira desta ordem.
               'decidedBy', CASE
                 WHEN o.base_needed <= 0 THEN NULL
                 WHEN v_basis = 'sales' THEN CASE WHEN o.sold - (GREATEST(o.stock, 0) + o.incoming) >= -o.available THEN 'sold' ELSE 'stock' END
                 WHEN o.target = 0 THEN 'stock'
                 WHEN o.target = o.maximum THEN 'maximum'
                 WHEN o.target = o.facing THEN 'facing'
                 ELSE 'financing' END,
               'baseNeeded', o.base_needed, 'requested', o.requested, 'customerOrders', o.customer_orders, 'notes', o.notes,
               'requests', COALESCE((
                 SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                          'id', r.id, 'kind', r.kind, 'quantity', r.quantity, 'customerName', CASE WHEN o.sees_customers THEN cu.name END,
                          'note', r.note, 'requestedBy', u.name, 'createdAt', r.created_at) ORDER BY r.kind, r.created_at, r.id)
                   FROM public.purchase_request r
                   LEFT JOIN public.customer cu ON cu.id = r.customer_id
                   LEFT JOIN public.user_account u ON u.id = r.requested_by
                  WHERE o.customer_orders + o.notes > 0
                    AND r.product_id = o.product_id AND r.branch_id = o.branch_id AND r.deleted_at IS NULL AND r.status = 'open'), '[]'::jsonb),
               'needed', o.needed,
               -- Sem fornecedor escolhido: a embalagem do produto.
               'pack', o.fraction_quantity, 'packs', pg_catalog.ceil(o.needed / o.fraction_quantity),
               'suggested', pg_catalog.ceil(o.needed / o.fraction_quantity) * o.fraction_quantity,
               'suppliers', o.suppliers,
               -- O da última compra quando serve; com filtro, senão o primeiro por nome.
               'supplierId', CASE
                 WHEN o.last_supplier_id IS NOT NULL AND (v_suppliers IS NULL OR o.last_supplier_id = ANY (v_suppliers)) THEN o.last_supplier_id
                 WHEN v_suppliers IS NOT NULL THEN (o.suppliers -> 0 ->> 'id')::uuid END,
               'lastSupplierName', o.last_supplier_name, 'lastCost', o.last_cost, 'lastPurchaseAt', o.last_purchase_at,
               'surplus', COALESCE((
                 SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('branchId', x.branch_id, 'branchName', x.branch_name, 'quantity', x.surplus)
                                             ORDER BY x.surplus DESC, x.branch_name)
                   FROM (SELECT ob.id AS branch_id, ob.name AS branch_name,
                                (SELECT COALESCE(pg_catalog.sum(sb.quantity), 0) FROM public.stock_balance sb
                                  WHERE sb.branch_id = ob.id AND sb.product_id = o.product_id AND sb.deleted_at IS NULL)
                                - GREATEST(ol.maximum, ol.financing, ol.facing) AS surplus
                           FROM public.product_stock_level ol
                           JOIN public.branch ob ON ob.id = ol.branch_id AND ob.deleted_at IS NULL
                          WHERE ol.product_id = o.product_id AND ol.branch_id <> o.branch_id AND ol.deleted_at IS NULL
                            AND ol.maximum IS NOT NULL AND ol.economic_group_id = group_id AND ol.branch_id = ANY (v_stock_branches)
                        ) x WHERE x.surplus > 0), '[]'::jsonb)
             ) ORDER BY o.name, o.product_id, o.branch_name, o.branch_id)
        FROM offered o
        LEFT JOIN public.product_abc pa ON pa.branch_id = o.branch_id AND pa.product_id = o.product_id AND pa.deleted_at IS NULL
    ), '[]'::jsonb)
  ) INTO result;
  RETURN result;
END;
$$;

-- A caixa do grupo de compra, com o responsável, e o grupo nas combinações.
CREATE OR REPLACE FUNCTION app.purchase_suggestion_options() RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  group_id uuid := app.current_user_group();
  v_branches uuid[] := app.permitted_branch_ids('purchases.suggest');
  result jsonb;
BEGIN
  IF group_id IS NULL OR pg_catalog.cardinality(v_branches) = 0 THEN
    RAISE EXCEPTION 'Você não tem permissão para esta operação.'
      USING ERRCODE = 'FA002', DETAIL = 'Filtros da sugestão de compra sem purchases.suggest.';
  END IF;

  WITH item AS MATERIALIZED (
    SELECT p.id, p.category_id, p.commission_group_id, p.pricing_group_id, p.price_family_id, p.purchase_group_id,
           pg_catalog.btrim(COALESCE(m.name, p.own_manufacturer, '')) AS manufacturer,
           app.normalize_search(pg_catalog.btrim(COALESCE(m.name, p.own_manufacturer, ''))) AS manufacturer_key
      FROM public.product p
      LEFT JOIN public.catalog_product cp ON cp.id = p.catalog_product_id
      LEFT JOIN public.catalog_manufacturer m ON m.id = cp.manufacturer_id
     WHERE p.economic_group_id = group_id AND p.deleted_at IS NULL AND app.kind_has_stock(p.kind)
  ), sorted_category AS (
    -- A posição de cada opção na lista dela: as combinações apontam para ela e a resposta fica pequena.
    SELECT c.*, (pg_catalog.row_number() OVER (ORDER BY c.name, c.id) - 1)::integer AS pos
      FROM (SELECT c.id, c.name, up.id AS up_id, up.name AS up_name, top.id AS top_id, top.name AS top_name, pg_catalog.count(*) AS products
              FROM item i
              JOIN public.product_category c ON c.id = i.category_id AND c.deleted_at IS NULL
              LEFT JOIN public.product_category up ON up.id = c.parent_id
              LEFT JOIN public.product_category top ON top.id = up.parent_id
             GROUP BY c.id, c.name, up.id, up.name, top.id, top.name) c
  ), sorted_manufacturer AS (
    -- Fabricante é texto: a chave é o nome sem acento nem maiúscula, como na planilha de produtos.
    SELECT m.*, (pg_catalog.row_number() OVER (ORDER BY m.id) - 1)::integer AS pos
      FROM (SELECT i.manufacturer_key AS id, pg_catalog.min(i.manufacturer) AS name, pg_catalog.count(*) AS products
              FROM item i WHERE i.manufacturer_key <> '' GROUP BY 1) m
  ), grouped AS (
    SELECT g.*, (pg_catalog.row_number() OVER (PARTITION BY g.kind ORDER BY g.name, g.id) - 1)::integer AS pos
      FROM (SELECT g.id, g.kind, g.name, pg_catalog.count(*) AS products
              FROM item i
             CROSS JOIN LATERAL (VALUES (i.commission_group_id), (i.pricing_group_id), (i.price_family_id), (i.purchase_group_id)) AS used(id)
              JOIN public.product_group g ON g.id = used.id AND g.deleted_at IS NULL
             GROUP BY g.id, g.kind, g.name) g
  ), offer AS MATERIALIZED (
    SELECT DISTINCT i.id AS product_id, s.id AS supplier_id, COALESCE(NULLIF(s.trade_name, ''), s.legal_name) AS name
      FROM public.product_supplier ps
      JOIN item i ON i.id = ps.product_id
      JOIN public.supplier s ON s.id = ps.supplier_id AND s.deleted_at IS NULL
     WHERE ps.economic_group_id = group_id AND ps.deleted_at IS NULL
  ), sorted_supplier AS (
    SELECT s.*, (pg_catalog.row_number() OVER (ORDER BY s.name, s.id) - 1)::integer AS pos
      FROM (SELECT f.supplier_id AS id, f.name, pg_catalog.count(*) AS products FROM offer f GROUP BY f.supplier_id, f.name) s
  ), sold_by AS (
    SELECT f.product_id, pg_catalog.array_agg(s.pos ORDER BY s.pos) AS suppliers
      FROM offer f JOIN sorted_supplier s ON s.id = f.supplier_id GROUP BY f.product_id
  ), sorted_branch AS (
    SELECT b.id, b.name, (pg_catalog.row_number() OVER (ORDER BY b.name, b.id) - 1)::integer AS pos
      FROM public.branch b
     WHERE b.id = ANY (v_branches) AND app.branch_group(b.id) = group_id AND b.deleted_at IS NULL
  ), curve_by AS (
    -- A curva do produto em cada filial, num número só: posição da filial × 4 + (A=0, B=1, C=2, D=3).
    SELECT pa.product_id, pg_catalog.array_agg(b.pos * 4 + pg_catalog.ascii(pa.curve) - 65 ORDER BY b.pos) AS curves
      FROM public.product_abc pa JOIN sorted_branch b ON b.id = pa.branch_id
     WHERE pa.deleted_at IS NULL AND pa.curve IS NOT NULL
     GROUP BY pa.product_id
  ), combo AS (
    -- O que existe junto, com quantos produtos: com isto a tela reduz as outras caixas na hora.
    SELECT c.pos AS category, m.pos AS manufacturer, g1.pos AS commission, g2.pos AS pricing, g3.pos AS family,
           COALESCE(b.suppliers, '{}') AS suppliers, COALESCE(k.curves, '{}') AS curves, g4.pos AS purchase, pg_catalog.count(*) AS products
      FROM item i
      LEFT JOIN sorted_category c ON c.id = i.category_id
      LEFT JOIN sorted_manufacturer m ON m.id = i.manufacturer_key
      LEFT JOIN grouped g1 ON g1.id = i.commission_group_id AND g1.kind = 'commission'
      LEFT JOIN grouped g2 ON g2.id = i.pricing_group_id AND g2.kind = 'pricing'
      LEFT JOIN grouped g3 ON g3.id = i.price_family_id AND g3.kind = 'price_family'
      LEFT JOIN grouped g4 ON g4.id = i.purchase_group_id AND g4.kind = 'purchase'
      LEFT JOIN sold_by b ON b.product_id = i.id
      LEFT JOIN curve_by k ON k.product_id = i.id
     GROUP BY 1, 2, 3, 4, 5, 6, 7, 8
  )
  SELECT pg_catalog.jsonb_build_object(
    'branches', COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
               'id', b.id, 'name', b.name, 'canOrder', app.has_permission('purchases.order', b.id),
               'canSeeSales', app.has_permission('sales.view', b.id)) ORDER BY b.pos)
        FROM sorted_branch b), '[]'::jsonb),
    -- A subcategoria leva a categoria e o departamento dela: as três viram caixas.
    'categories', COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('id', c.id, 'name', c.name, 'products', c.products,
                                  'path', NULLIF(pg_catalog.concat_ws(' › ', c.top_name, c.up_name), ''),
                                  'groupId', c.up_id, 'groupName', c.up_name, 'departmentId', c.top_id, 'departmentName', c.top_name) ORDER BY c.pos)
        FROM sorted_category c), '[]'::jsonb),
    'manufacturers', COALESCE((SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('id', m.id, 'name', m.name, 'products', m.products) ORDER BY m.pos)
                                 FROM sorted_manufacturer m), '[]'::jsonb),
    'commissionGroups', COALESCE((SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('id', g.id, 'name', g.name, 'products', g.products) ORDER BY g.pos)
      FROM grouped g WHERE g.kind = 'commission'), '[]'::jsonb),
    'pricingGroups', COALESCE((SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('id', g.id, 'name', g.name, 'products', g.products) ORDER BY g.pos)
      FROM grouped g WHERE g.kind = 'pricing'), '[]'::jsonb),
    'priceFamilies', COALESCE((SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('id', g.id, 'name', g.name, 'products', g.products) ORDER BY g.pos)
      FROM grouped g WHERE g.kind = 'price_family'), '[]'::jsonb),
    -- O responsável desativado continua no grupo: a tela avisa para trocar.
    'purchaseGroups', COALESCE((
      SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('id', g.id, 'name', g.name, 'products', g.products,
                                  'responsible', u.name, 'responsibleActive', u.is_active AND u.deleted_at IS NULL) ORDER BY g.pos)
        FROM grouped g
        JOIN public.product_group pg ON pg.id = g.id
        JOIN public.user_account u ON u.id = pg.responsible_user_id
       WHERE g.kind = 'purchase'), '[]'::jsonb),
    'suppliers', COALESCE((SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('id', s.id, 'name', s.name, 'products', s.products) ORDER BY s.pos)
                             FROM sorted_supplier s), '[]'::jsonb),
    -- [produtos, subcategoria, fabricante, comissão, precificação, família, [fornecedores], [curva por filial], grupo de compra], pela posição em cada lista.
    'combos', COALESCE((SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_array(
                               x.products, x.category, x.manufacturer, x.commission, x.pricing, x.family, pg_catalog.to_jsonb(x.suppliers),
                               pg_catalog.to_jsonb(x.curves), x.purchase))
                          FROM combo x), '[]'::jsonb)
  ) INTO result;
  RETURN result;
END;
$$;

REVOKE ALL ON ALL FUNCTIONS IN SCHEMA app FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.save_purchase_group(uuid, text, uuid), app.purchase_group_people() TO farmaerp_app;
