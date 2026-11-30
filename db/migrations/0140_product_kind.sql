-- Up Migration

-- Tipo do produto (T1):
--   * resale (revenda): como sempre.
--   * internal_use (consumo interno) e gift (brinde): entram pela nota de compra com custo e contas a
--     pagar, sem estoque e sem sugestão de preço.
--   * fixed_asset (imobilizado): entra pela nota e soma estoque, sem sugestão de preço.
--   * service (serviço): não controla estoque e não entra por nota de compra.
-- Só revenda e serviço são vendidos no caixa; venda de outro tipo que chegar do caixa vira alerta.
-- O tipo trava na primeira movimentação (estoque, custo de entrada ou venda).

ALTER TABLE product
  ADD COLUMN kind text NOT NULL DEFAULT 'resale'
    CONSTRAINT product_kind_check CHECK (kind IN ('resale', 'internal_use', 'gift', 'fixed_asset', 'service'));
CREATE OR REPLACE VIEW v_product WITH (security_invoker = true) AS SELECT * FROM product WHERE deleted_at IS NULL;

-- Tipos que têm estoque.
CREATE FUNCTION app.kind_has_stock(p_kind text) RETURNS boolean
LANGUAGE sql IMMUTABLE
SET search_path = ''
AS $$ SELECT p_kind IN ('resale', 'fixed_asset') $$;

-- O produto já teve movimentação (estoque, custo de entrada, venda ou venda importada)?
CREATE FUNCTION app.product_kind_locked(p_product_id uuid) RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT EXISTS (SELECT 1 FROM public.stock_movement m WHERE m.product_id = p_product_id)
      OR EXISTS (SELECT 1 FROM public.product_cost c WHERE c.product_id = p_product_id)
      OR EXISTS (SELECT 1 FROM public.sale_item i WHERE i.product_id = p_product_id)
      OR EXISTS (SELECT 1 FROM public.imported_sale_item i WHERE i.product_id = p_product_id)
$$;

CREATE FUNCTION app.guard_product_kind_change() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF NEW.kind IS DISTINCT FROM OLD.kind AND app.product_kind_locked(NEW.id) THEN
    RAISE EXCEPTION 'O tipo deste produto não pode mais mudar.'
      USING ERRCODE = 'FA690', DETAIL = pg_catalog.format('product %s: %s para %s.', NEW.id, OLD.kind, NEW.kind);
  END IF;
  RETURN NEW;
END;
$$;
CREATE TRIGGER guard_product_kind_change BEFORE UPDATE OF kind ON product
  FOR EACH ROW EXECUTE FUNCTION app.guard_product_kind_change();

-- Estoque só para os tipos com estoque. Nos outros, o que vem de documento (nota, venda, devolução,
-- importação, devolução ao fornecedor e os estornos) não movimenta nada; o lançamento à mão
-- (ajuste, perda, transferência, inventário) é recusado.
CREATE FUNCTION app.guard_stock_kind() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_kind text := (SELECT p.kind FROM public.product p WHERE p.id = NEW.product_id);
BEGIN
  IF v_kind IS NULL OR app.kind_has_stock(v_kind) THEN
    RETURN NEW;
  END IF;
  IF NEW.movement_type IN ('invoice', 'sale', 'return', 'import', 'supplier_return') OR NEW.reversal_of IS NOT NULL THEN
    RETURN NULL;
  END IF;
  RAISE EXCEPTION 'Este tipo de produto não tem estoque.'
    USING ERRCODE = 'FA691', DETAIL = pg_catalog.format('product %s (%s), %s.', NEW.product_id, v_kind, NEW.movement_type);
END;
$$;
CREATE TRIGGER guard_stock_kind BEFORE INSERT ON stock_movement
  FOR EACH ROW EXECUTE FUNCTION app.guard_stock_kind();

-- Inventário: o produto sem estoque não entra na contagem.
CREATE FUNCTION app.guard_count_kind() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_kind text := (SELECT p.kind FROM public.product p WHERE p.id = NEW.product_id);
BEGIN
  IF v_kind IS NOT NULL AND NOT app.kind_has_stock(v_kind) THEN
    RAISE EXCEPTION 'Este tipo de produto não tem estoque.'
      USING ERRCODE = 'FA691', DETAIL = pg_catalog.format('product %s (%s) no inventário.', NEW.product_id, v_kind);
  END IF;
  RETURN NEW;
END;
$$;
CREATE TRIGGER guard_count_kind BEFORE INSERT OR UPDATE OF product_id ON stock_count_item
  FOR EACH ROW EXECUTE FUNCTION app.guard_count_kind();

-- Serviço não entra por nota de compra: o item da nota não liga a um serviço. Na importação (a
-- ligação automática pelo código de barras ou do fornecedor) o item fica sem produto; na ligação à
-- mão, recusa.
CREATE FUNCTION app.guard_purchase_item_kind() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF NEW.product_id IS NOT NULL AND (SELECT p.kind FROM public.product p WHERE p.id = NEW.product_id) = 'service' THEN
    -- Ligação automática (pelo código de barras ou do fornecedor): o item continua como estava.
    IF NEW.match_source IN ('supplier_code', 'barcode') THEN
      NEW.product_id := OLD.product_id;
      NEW.product_supplier_id := OLD.product_supplier_id;
      NEW.barcode_id := OLD.barcode_id;
      NEW.match_source := OLD.match_source;
      RETURN NEW;
    END IF;
    RAISE EXCEPTION 'Serviço não entra por nota de compra.'
      USING ERRCODE = 'FA692', DETAIL = pg_catalog.format('purchase_invoice_item %s, product %s.', NEW.id, NEW.product_id);
  END IF;
  RETURN NEW;
END;
$$;
CREATE TRIGGER guard_purchase_item_kind BEFORE INSERT OR UPDATE OF product_id ON purchase_invoice_item
  FOR EACH ROW EXECUTE FUNCTION app.guard_purchase_item_kind();

-- Venda no caixa: consumo interno, brinde e imobilizado não são vendidos; se a venda chegar (caixa
-- antigo ou fora do ar), ela fica e o item ganha um alerta. Sem estoque, a venda não movimenta e não
-- fica negativa.
ALTER TABLE sale_alert DROP CONSTRAINT sale_alert_kind_check;
ALTER TABLE sale_alert ADD CONSTRAINT sale_alert_kind_check CHECK (kind IN (
  'price_divergence', 'discount_above_rule', 'discount_above_limit', 'operator_permission',
  'negative_stock', 'product_status', 'agreement_link', 'offline_zero_stock',
  'controlled_missing', 'controlled_release', 'controlled_pending', 'prescription_expired', 'prescription_type',
  'seller_permission', 'quote_status', 'return_permission', 'return_credit', 'auto_discount',
  'credit_limit', 'credit_blocked', 'credit_overdue', 'credit_schedule', 'credit_dependent', 'credit_release',
  'cashback_use', 'agreement_limit', 'pbm', 'product_kind'
));

CREATE FUNCTION app.alert_sale_item_kind() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_kind text := (SELECT p.kind FROM public.product p WHERE p.id = NEW.product_id);
  v_sale public.sale;
BEGIN
  IF v_kind IN ('internal_use', 'gift', 'fixed_asset') THEN
    SELECT * INTO v_sale FROM public.sale s WHERE s.id = NEW.sale_id;
    INSERT INTO public.sale_alert (economic_group_id, branch_id, sale_id, sale_item_id, kind, detail)
    VALUES (v_sale.economic_group_id, v_sale.branch_id, v_sale.id, NEW.id, 'product_kind', pg_catalog.jsonb_build_object('kind', v_kind));
  END IF;
  RETURN NULL;
END;
$$;
CREATE TRIGGER alert_sale_item_kind AFTER INSERT ON sale_item
  FOR EACH ROW EXECUTE FUNCTION app.alert_sale_item_kind();



-- Cadastro: o tipo vem no cadastro novo (revenda, se faltar) e na alteração (o atual, se faltar).
CREATE OR REPLACE FUNCTION app.create_product(p_data jsonb) RETURNS uuid
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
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
    fraction_quantity, unit, kind
  ) VALUES (
    group_id, catalog_id, pg_catalog.btrim(p_data ->> 'displayName'),
    CASE WHEN catalog_id IS NULL THEN NULLIF(pg_catalog.btrim(p_data ->> 'ownManufacturer'), '') END,
    (p_data ->> 'categoryId')::uuid, (p_data ->> 'commissionGroupId')::uuid,
    (p_data ->> 'pricingGroupId')::uuid, (p_data ->> 'priceFamilyId')::uuid,
    COALESCE((p_data ->> 'usesPmc')::boolean, false),
    COALESCE((p_data ->> 'onlineSaleBlocked')::boolean, false),
    COALESCE((p_data ->> 'fractionQuantity')::numeric, 1),
    app.product_unit_from(p_data, NULL),
    COALESCE(NULLIF(p_data ->> 'kind', ''), 'resale')
  ) RETURNING id INTO new_id;
  PERFORM pg_catalog.set_config('app.catalog_source', '', true);
  PERFORM pg_catalog.set_config('app.catalog_lookup', '', true);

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
$$;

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

-- Lançamento da nota: consumo interno e brinde ficam com o custo (e as contas a pagar), sem estoque
-- nem lote; o PMC da nota só vale para revenda; serviço não entra.
CREATE OR REPLACE FUNCTION app.post_purchase_invoice(p_invoice_id uuid) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  target public.purchase_invoice := app.lock_purchase_invoice(p_invoice_id);
  branch_row public.branch;
  item public.purchase_invoice_item;
  checked record;
  batch public.purchase_invoice_item_batch;
  stock_before numeric;
  new_average numeric;
  movement_reason text;
  remaining numeric;
  batches_left integer;
  batch_quantity numeric;
  stock_batch_id uuid;
  batch_ms text;
  v_kind text;
BEGIN
  PERFORM app.require_purchase_permission('purchases.post', target.branch_id);
  IF target.status <> 'review' THEN
    RAISE EXCEPTION 'Esta nota não pode ser lançada.'
      USING ERRCODE = 'FA938', DETAIL = pg_catalog.format('purchase_invoice %s em %s.', target.id, target.status);
  END IF;
  SELECT * INTO branch_row FROM public.branch b WHERE b.id = target.branch_id;
  movement_reason := pg_catalog.format('Nota %s série %s de %s', target.number, target.series, target.emitter_name);

  FOR item IN
    SELECT * FROM public.purchase_invoice_item it
     WHERE it.invoice_id = target.id AND it.deleted_at IS NULL
     ORDER BY it.item_number
  LOOP
    IF item.product_id IS NULL THEN
      RAISE EXCEPTION 'Há itens da nota sem produto ligado.'
        USING ERRCODE = 'FA934', DETAIL = pg_catalog.format('Item %s da nota %s.', item.item_number, target.id);
    END IF;
    SELECT p.kind INTO v_kind FROM public.product p WHERE p.id = item.product_id;
    IF v_kind = 'service' THEN
      RAISE EXCEPTION 'Serviço não entra por nota de compra.'
        USING ERRCODE = 'FA692', DETAIL = pg_catalog.format('Item %s da nota %s.', item.item_number, target.id);
    END IF;
    PERFORM app.lock_product_cost(item.product_id, target.branch_id);
    SELECT * INTO checked FROM app.purchase_item_check(item.id);
    IF checked.out_cost_status = 'invalid' THEN
      RAISE EXCEPTION 'Os dados da nota são inválidos.'
        USING ERRCODE = 'FA931', DETAIL = pg_catalog.format('Item %s sem quantidade no estoque.', item.item_number);
    ELSIF checked.out_cost_status = 'locked' THEN
      RAISE EXCEPTION 'O custo de um item passou da tolerância e precisa ser liberado.'
        USING ERRCODE = 'FA935', DETAIL = pg_catalog.format('Item %s da nota %s.', item.item_number, target.id);
    ELSIF checked.out_batch_status IN ('missing', 'mismatch') AND app.kind_has_stock(v_kind) THEN
      RAISE EXCEPTION 'Os lotes do item estão incompletos ou inválidos.'
        USING ERRCODE = 'FA936', DETAIL = pg_catalog.format('Item %s em %s.', item.item_number, checked.out_batch_status);
    ELSIF checked.out_batch_status = 'expired' AND app.kind_has_stock(v_kind) THEN
      RAISE EXCEPTION 'Um lote da nota já está vencido.'
        USING ERRCODE = 'FA937', DETAIL = pg_catalog.format('Item %s da nota %s.', item.item_number, target.id);
    END IF;

    -- Item que não chegou (contado zero): não entra no estoque nem no custo.
    CONTINUE WHEN checked.out_stock_quantity = 0;

    -- Custo médio: média móvel sobre o saldo da filial. Sem custo ou sem saldo, vale o da entrada.
    stock_before := CASE WHEN app.kind_has_stock(v_kind) THEN app.branch_stock_quantity(item.product_id, target.branch_id) ELSE 0 END;
    new_average := CASE
      WHEN checked.out_average_cost IS NULL OR stock_before <= 0 THEN checked.out_unit_cost
      ELSE pg_catalog.round(
        (stock_before * checked.out_average_cost + checked.out_stock_quantity * checked.out_unit_cost)
        / (stock_before + checked.out_stock_quantity), 6)
    END;
    INSERT INTO public.product_cost (
      economic_group_id, branch_id, product_id, average_cost, previous_cost, stock_before, entry_quantity, entry_cost,
      purchase_invoice_item_id
    ) VALUES (
      target.economic_group_id, target.branch_id, item.product_id, new_average, checked.out_average_cost, stock_before,
      checked.out_stock_quantity, checked.out_unit_cost, item.id
    );

    IF NOT app.kind_has_stock(v_kind) THEN
      NULL; -- Consumo interno e brinde: o custo fica, o estoque não muda.
    ELSIF checked.out_batch_required THEN
      -- Cada lote na unidade do estoque; o último fica com a sobra do arredondamento.
      remaining := checked.out_stock_quantity;
      SELECT pg_catalog.count(*) INTO batches_left FROM public.purchase_invoice_item_batch b
       WHERE b.item_id = item.id AND b.deleted_at IS NULL;
      FOR batch IN
        SELECT * FROM public.purchase_invoice_item_batch b
         WHERE b.item_id = item.id AND b.deleted_at IS NULL
         ORDER BY b.expires_on, b.batch_number, b.id
      LOOP
        batches_left := batches_left - 1;
        batch_quantity := CASE WHEN batches_left = 0 THEN remaining
                               ELSE pg_catalog.round(batch.quantity * checked.out_fraction, 3) END;
        remaining := remaining - batch_quantity;
        -- O MS da nota só vale para lote novo: um lote que já existe fica com o MS que tem.
        batch_ms := CASE WHEN item.anvisa_code ~ '^[0-9]{13}$' THEN item.anvisa_code END;
        IF EXISTS (
          SELECT 1 FROM public.product_batch pb
           WHERE pb.branch_id = target.branch_id AND pb.product_id = item.product_id
             AND pg_catalog.upper(pb.batch_number) = batch.batch_number AND pb.deleted_at IS NULL
        ) THEN
          batch_ms := NULL;
        END IF;
        stock_batch_id := app.batch_for_entry(
          target.economic_group_id, target.branch_id, item.product_id, batch.batch_number, batch.expires_on, batch_ms
        );
        INSERT INTO public.stock_movement (
          economic_group_id, branch_id, product_id, batch_id, movement_type, quantity, reason, purchase_invoice_item_id
        ) VALUES (
          target.economic_group_id, target.branch_id, item.product_id, stock_batch_id, 'invoice', batch_quantity,
          movement_reason, item.id
        );
      END LOOP;
    ELSE
      INSERT INTO public.stock_movement (
        economic_group_id, branch_id, product_id, movement_type, quantity, reason, purchase_invoice_item_id
      ) VALUES (
        target.economic_group_id, target.branch_id, item.product_id, 'invoice', checked.out_stock_quantity,
        movement_reason, item.id
      );
    END IF;

    -- PMC da nota para o estado e a região da filial. Igual ao vigente não gera linha.
    IF v_kind = 'resale' AND item.pmc > 0 AND branch_row.state IS NOT NULL
       AND item.pmc IS DISTINCT FROM app.effective_pmc(item.product_id, branch_row.state, branch_row.pmc_region) THEN
      INSERT INTO public.product_pmc (economic_group_id, product_id, state, pmc_region, value, source)
      VALUES (target.economic_group_id, item.product_id, branch_row.state, branch_row.pmc_region, item.pmc, 'invoice');
    END IF;
  END LOOP;

  UPDATE public.purchase_invoice SET status = 'posted' WHERE id = target.id;
  INSERT INTO public.purchase_invoice_event (economic_group_id, branch_id, invoice_id, kind, user_id)
  VALUES (target.economic_group_id, target.branch_id, target.id, 'posted', app.current_user_id());
END;
$$;

-- Sugestão de preço depois da nota: só revenda.
CREATE OR REPLACE FUNCTION app.purchase_price_update(p_invoice_id uuid) RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  v_invoice public.purchase_invoice;
  v_branch public.branch;
  v_done public.purchase_price_update;
BEGIN
  SELECT * INTO v_invoice FROM public.purchase_invoice i
   WHERE i.id = p_invoice_id AND i.deleted_at IS NULL AND i.economic_group_id = app.current_user_group();
  IF v_invoice.id IS NULL OR NOT (app.has_permission('purchases.view', v_invoice.branch_id)
                                  OR app.has_permission('purchases.manage', v_invoice.branch_id)) THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.' USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('purchase_invoice %s.', p_invoice_id);
  END IF;
  SELECT * INTO v_branch FROM public.branch b WHERE b.id = v_invoice.branch_id;
  SELECT * INTO v_done FROM public.purchase_price_update u WHERE u.invoice_id = v_invoice.id AND u.deleted_at IS NULL;
  RETURN pg_catalog.jsonb_build_object(
    'posted', v_invoice.status = 'posted',
    'done', CASE WHEN v_done.id IS NULL THEN NULL ELSE pg_catalog.jsonb_build_object(
      'applied', v_done.applied, 'at', v_done.created_at, 'by', (SELECT u.name FROM public.user_account u WHERE u.id = v_done.user_id)) END,
    'can_apply', v_invoice.status = 'posted' AND v_done.id IS NULL AND app.has_permission('products.price', v_invoice.branch_id),
    'items', COALESCE((
      SELECT pg_catalog.jsonb_agg(row_data ORDER BY (row_data ->> 'item_number')::int)
        FROM (
          SELECT pg_catalog.jsonb_build_object(
                   'item_number', it.item_number, 'product_id', p.id, 'product_code', p.code, 'product_name', p.display_name,
                   'entry_cost', pg_catalog.round(pc.entry_cost, 4), 'previous_cost', pg_catalog.round(pc.previous_cost, 4),
                   'current_price', cur.price, 'margin_percent', m.margin_used, 'margin_source', m.source,
                   'suggested_price', app.price_for_margin(pc.entry_cost, m.margin_used),
                   'family', CASE WHEN p.price_family_id IS NULL THEN NULL ELSE pg_catalog.jsonb_build_object(
                     'id', g.id, 'name', g.name,
                     'products', COALESCE((
                       SELECT pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object(
                                'product_id', o.id, 'product_code', o.code, 'product_name', o.display_name,
                                'current_price', app.effective_price_at(o.id, v_branch.id, pg_catalog.now()),
                                'has_pmc', app.effective_pmc(o.id, v_branch.state, v_branch.pmc_region) IS NOT NULL)
                              ORDER BY o.display_name, o.id)
                         FROM public.product o
                        WHERE o.price_family_id = p.price_family_id AND o.id <> p.id AND o.deleted_at IS NULL
                     ), '[]'::jsonb)) END
                 ) AS row_data
            FROM public.purchase_invoice_item it
            JOIN public.product p ON p.id = it.product_id
            JOIN public.product_cost pc ON pc.purchase_invoice_item_id = it.id AND pc.reversal_of IS NULL AND pc.deleted_at IS NULL
                 AND NOT EXISTS (SELECT 1 FROM public.product_cost r WHERE r.reversal_of = pc.id AND r.deleted_at IS NULL)
            LEFT JOIN public.product_group g ON g.id = p.price_family_id
            CROSS JOIN LATERAL (SELECT app.effective_price_at(p.id, v_branch.id, pg_catalog.now()) AS price) cur
            CROSS JOIN LATERAL (
              SELECT COALESCE(ep.margin_percent,
                              CASE WHEN cur.price > 0 AND pc.previous_cost IS NOT NULL AND pc.previous_cost < cur.price
                                   THEN pg_catalog.round((cur.price - pc.previous_cost) * 100 / cur.price, 2) END) AS margin_used,
                     CASE WHEN ep.margin_percent IS NOT NULL THEN 'product'
                          WHEN cur.price > 0 AND pc.previous_cost IS NOT NULL AND pc.previous_cost < cur.price THEN 'current' END AS source
                FROM app.effective_pricing(p.id, v_branch.id) ep
            ) m
           WHERE it.invoice_id = v_invoice.id AND it.deleted_at IS NULL AND p.kind = 'resale'
             -- Só o que mudou de custo; produto com PMC fica de fora.
             AND pg_catalog.round(pc.entry_cost, 4) IS DISTINCT FROM pg_catalog.round(pc.previous_cost, 4)
             AND app.effective_pmc(p.id, v_branch.state, v_branch.pmc_region) IS NULL
        ) rows
    ), '[]'::jsonb));
END;
$$;

-- Lista de produtos para o Flow: só revenda.
CREATE OR REPLACE FUNCTION app.flow_products(p_branch_id uuid, p_after bigint, p_limit integer)
RETURNS TABLE (
  code bigint, barcode text, name text, price text, list_price text, unit text, category text,
  stock text, manufacturer text, active_ingredient text
)
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  b public.branch;
  group_id uuid;
  fee_product uuid;
BEGIN
  PERFORM app.require_flow_worker();
  IF p_limit IS NULL OR p_limit < 1 OR p_limit > 1001 OR p_after < 0 THEN
    RAISE EXCEPTION 'Alguns dados informados são inválidos.'
      USING ERRCODE = 'FA005', DETAIL = pg_catalog.format('flow_products: limit %s, after %s.', p_limit, p_after);
  END IF;
  SELECT * INTO b FROM public.branch WHERE id = p_branch_id AND deleted_at IS NULL;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'O recurso solicitado não foi encontrado.' USING ERRCODE = 'FA006', DETAIL = pg_catalog.format('branch %s.', p_branch_id);
  END IF;
  SELECT c.economic_group_id INTO group_id FROM public.company c WHERE c.id = b.company_id;
  SELECT s.fee_product_id INTO fee_product FROM public.delivery_setting s
   WHERE s.economic_group_id = group_id AND s.deleted_at IS NULL;

  RETURN QUERY
  SELECT q.code, q.barcode, q.name, q.price::text,
         CASE WHEN q.pmc > q.price THEN q.pmc::text END,
         q.unit, q.category, pg_catalog.trim_scale(q.stock)::text, q.manufacturer, q.active_ingredient
    FROM (
      SELECT p.code, pb.code AS barcode, p.display_name AS name,
             app.effective_price(p.id, b.id) AS price,
             app.effective_pmc(p.id, b.state, b.pmc_region) AS pmc,
             p.unit,
             COALESCE(c2.name, c1.name, c0.name) AS category,
             app.branch_stock_quantity(p.id, b.id) AS stock,
             COALESCE(m.name, p.own_manufacturer) AS manufacturer,
             cp.active_ingredient
        FROM public.product p
        JOIN public.product_branch_status s
          ON s.product_id = p.id AND s.branch_id = b.id AND s.deleted_at IS NULL AND s.status = 'active'
        LEFT JOIN public.catalog_product cp ON cp.id = p.catalog_product_id
        LEFT JOIN public.catalog_manufacturer m ON m.id = cp.manufacturer_id
        LEFT JOIN public.product_barcode pb ON pb.product_id = p.id AND pb.is_primary AND pb.deleted_at IS NULL
        LEFT JOIN public.product_category c0 ON c0.id = p.category_id AND c0.deleted_at IS NULL
        LEFT JOIN public.product_category c1 ON c1.id = c0.parent_id AND c1.deleted_at IS NULL
        LEFT JOIN public.product_category c2 ON c2.id = c1.parent_id AND c2.deleted_at IS NULL
       WHERE p.economic_group_id = group_id
         AND p.deleted_at IS NULL
         AND NOT p.online_sale_blocked
         AND p.kind = 'resale'
         AND cp.controlled_class IS NULL
         AND p.id IS DISTINCT FROM fee_product
         AND p.code > COALESCE(p_after, 0)
       ORDER BY p.code
    ) AS q
   WHERE q.price IS NOT NULL
   ORDER BY q.code
   LIMIT p_limit;
END;
$$;

-- Busca de produtos da retaguarda: mostra o tipo e filtra por ele.
DROP FUNCTION app.search_products(text, integer, boolean);
CREATE FUNCTION app.search_products(p_query text, p_limit integer DEFAULT 50, p_show_inactive boolean DEFAULT false, p_kind text DEFAULT NULL)
RETURNS TABLE (
  id uuid, code bigint, display_name text, catalog_product_id uuid, active_ingredient text,
  manufacturer text, primary_barcode text, online_sale_blocked boolean, all_inactive boolean, kind text
)
LANGUAGE sql STABLE
SET search_path = ''
AS $$
  WITH input AS (
    SELECT app.search_patterns(p_query) AS patterns, pg_catalog.btrim(COALESCE(p_query, '')) AS raw
  )
  SELECT p.id, p.code, p.display_name, p.catalog_product_id, cp.active_ingredient,
         COALESCE(m.name, p.own_manufacturer), b.code, p.online_sale_blocked, visibility.all_inactive, p.kind
    FROM public.product p
   CROSS JOIN input
   CROSS JOIN LATERAL (
     -- bool_and é vazio sem linhas: quem não enxerga nenhuma filial continua vendo o produto.
     SELECT COALESCE(pg_catalog.bool_and(s.status = 'inactive'), false) AS all_inactive
       FROM public.product_branch_status s
      WHERE s.product_id = p.id AND s.deleted_at IS NULL
   ) AS visibility
    LEFT JOIN public.catalog_product cp ON cp.id = p.catalog_product_id
    LEFT JOIN public.catalog_manufacturer m ON m.id = cp.manufacturer_id
    LEFT JOIN public.product_barcode b ON b.product_id = p.id AND b.is_primary AND b.deleted_at IS NULL
   WHERE p.deleted_at IS NULL
     AND (COALESCE(p_show_inactive, false) OR NOT visibility.all_inactive)
     AND (p_kind IS NULL OR p.kind = p_kind)
     AND (
       input.raw = ''
       OR (p.search_text || ' ' || COALESCE(cp.search_text, '')) LIKE ALL (input.patterns)
       OR p.code::text = input.raw
       OR EXISTS (
         SELECT 1 FROM public.product_barcode exact
          WHERE exact.product_id = p.id AND exact.code = input.raw AND exact.deleted_at IS NULL
       )
     )
   ORDER BY p.display_name, p.id
   LIMIT LEAST(GREATEST(COALESCE(p_limit, 50), 1), 200)
$$;

REVOKE ALL ON FUNCTION app.kind_has_stock(text), app.product_kind_locked(uuid), app.guard_product_kind_change(),
  app.guard_stock_kind(), app.guard_count_kind(), app.guard_purchase_item_kind(), app.alert_sale_item_kind(),
  app.search_products(text, integer, boolean, text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.product_kind_locked(uuid), app.search_products(text, integer, boolean, text) TO farmaerp_app;
