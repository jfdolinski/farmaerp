-- Up Migration

-- PMC e preço fábrica do Catálogo divididos pelo fator do código de barras principal (pedido de 29/12/2026).
--   * O valor do Catálogo é o da embalagem do código de barras principal; o preço de venda é o da unidade do
--     estoque. O fator é o fracionamento desse código (ou o do produto, quando o código não tem um próprio).
--   * O valor baixado continua guardado inteiro: a divisão é feita na leitura, e mudar o fator já muda o valor.
--   * Com PMC no Catálogo, o da nota de entrada não passa mais por cima. Sem ele, o da nota vale por unidade do
--     estoque. O PMC digitado depois continua valendo, como foi digitado.

CREATE FUNCTION app.primary_barcode_factor(p_product_id uuid) RETURNS numeric
LANGUAGE sql STABLE
SET search_path = ''
AS $$
  SELECT COALESCE(
    (SELECT b.fraction_quantity FROM public.product_barcode b
      WHERE b.product_id = p_product_id AND b.is_primary AND b.deleted_at IS NULL),
    (SELECT p.fraction_quantity FROM public.product p WHERE p.id = p_product_id),
    1)
$$;

CREATE FUNCTION app.catalog_unit_price(p_product_id uuid, p_value numeric) RETURNS numeric
LANGUAGE sql STABLE
SET search_path = ''
AS $$
  SELECT CASE WHEN p_value IS NOT NULL
              THEN GREATEST(pg_catalog.round(p_value / app.primary_barcode_factor(p_product_id), 2), 0.01) END
$$;

CREATE FUNCTION app.has_catalog_pmc(p_product_id uuid, p_state text, p_region text) RETURNS boolean
LANGUAGE sql STABLE
SET search_path = ''
AS $$
  SELECT EXISTS (
    SELECT 1 FROM public.catalog_product_pmc cm
      JOIN public.product p ON p.catalog_product_id = cm.catalog_product_id
     WHERE p.id = p_product_id AND cm.state = p_state AND cm.deleted_at IS NULL
       AND (cm.pmc_region IS NOT DISTINCT FROM p_region OR cm.pmc_region IS NULL))
$$;

CREATE OR REPLACE FUNCTION app.effective_pmc(p_product_id uuid, p_state text, p_region text) RETURNS numeric
LANGUAGE sql STABLE
SET search_path = ''
AS $$
  SELECT CASE WHEN current_pmc.from_catalog THEN app.catalog_unit_price(p_product_id, current_pmc.value) ELSE current_pmc.value END
    FROM (
      SELECT candidates.value, candidates.from_catalog
        FROM (
          SELECT pm.value, pm.pmc_region, pm.created_at, pm.id, false AS from_catalog
            FROM public.product_pmc pm
           WHERE pm.product_id = p_product_id AND pm.state = p_state AND pm.deleted_at IS NULL
             AND (pm.source <> 'invoice' OR NOT app.has_catalog_pmc(p_product_id, p_state, p_region))
          UNION ALL
          SELECT cm.value, cm.pmc_region, cm.created_at, cm.id, true
            FROM public.catalog_product_pmc cm
            JOIN public.product p ON p.catalog_product_id = cm.catalog_product_id
           WHERE p.id = p_product_id AND cm.state = p_state AND cm.deleted_at IS NULL
        ) AS candidates
       WHERE candidates.pmc_region IS NOT DISTINCT FROM p_region OR candidates.pmc_region IS NULL
       ORDER BY (candidates.pmc_region IS NOT DISTINCT FROM p_region) DESC,
                candidates.created_at DESC, candidates.id DESC
       LIMIT 1
    ) AS current_pmc
$$;

CREATE OR REPLACE FUNCTION app.effective_factory_price(p_product_id uuid, p_state text, p_region text) RETURNS numeric
LANGUAGE sql STABLE
SET search_path = ''
AS $$
  SELECT app.catalog_unit_price(p.id, cm.factory_price)
    FROM public.catalog_product_pmc cm
    JOIN public.product p ON p.catalog_product_id = cm.catalog_product_id
   WHERE p.id = p_product_id AND cm.state = p_state AND cm.deleted_at IS NULL
     AND (cm.pmc_region IS NOT DISTINCT FROM p_region OR cm.pmc_region IS NULL)
   ORDER BY (cm.pmc_region IS NOT DISTINCT FROM p_region) DESC, cm.created_at DESC, cm.id DESC
   LIMIT 1
$$;

CREATE OR REPLACE FUNCTION app.product_price_history(p_product_id uuid, p_since timestamptz)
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
    -- Preço de todas as filiais (sem filial) e o próprio da filial. Preço vazio é o fim do próprio: a
    -- filial passa ao de todas daquela hora, e é ele que aparece.
    SELECT pp.created_at, pp.id, pp.branch_id, COALESCE(pp.price, everyone.price) AS price, pp.reason, pp.updated_by,
           COALESCE(pg_catalog.lag(pp.price) OVER (PARTITION BY pp.branch_id ORDER BY pp.created_at, pp.id), everyone.price) AS before
      FROM public.product_price pp
      LEFT JOIN LATERAL (
        SELECT x.price FROM public.product_price x
         WHERE pp.branch_id IS NOT NULL AND x.product_id = pp.product_id AND x.branch_id IS NULL AND x.deleted_at IS NULL
           AND (x.created_at, x.id) < (pp.created_at, pp.id)
         ORDER BY x.created_at DESC, x.id DESC LIMIT 1) everyone ON true
     WHERE pp.product_id = v_product.id AND pp.deleted_at IS NULL
  ),
  pricing AS (
    SELECT pr.created_at, pr.id, pr.branch_id, COALESCE(pr.margin_percent, everyone.margin_percent) AS margin_percent,
           COALESCE(pr.reference_cost, everyone.reference_cost) AS reference_cost, pr.reason, pr.user_id,
           COALESCE(pg_catalog.lag(pr.margin_percent) OVER w, everyone.margin_percent) AS margin_before,
           COALESCE(pg_catalog.lag(pr.reference_cost) OVER w, everyone.reference_cost) AS cost_before
      FROM public.product_pricing pr
      LEFT JOIN LATERAL (
        SELECT x.margin_percent, x.reference_cost FROM public.product_pricing x
         WHERE pr.branch_id IS NOT NULL AND x.product_id = pr.product_id AND x.branch_id IS NULL AND x.deleted_at IS NULL
           AND (x.created_at, x.id) < (pr.created_at, pr.id)
         ORDER BY x.created_at DESC, x.id DESC LIMIT 1) everyone ON true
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
        SELECT cm.created_at, cm.id, cm.state, cm.pmc_region, app.catalog_unit_price(v_product.id, cm.value), 'catalog', NULL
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
      SELECT p.created_at AS occurred_at, p.id AS row_id, 'price'::text AS kind, COALESCE(b.name, 'Todas as filiais') AS place,
             p.before AS before_value, p.price AS after_value,
             p.reason AS origin,
             u.name AS author
        FROM price p
        LEFT JOIN public.branch b ON b.id = p.branch_id
        LEFT JOIN public.user_account u ON u.id = p.updated_by
       WHERE p.branch_id IS NULL OR (p.branch_id = ANY (v_allowed) AND p.price IS DISTINCT FROM p.before)
      UNION ALL
      SELECT r.created_at, r.id, 'margin', COALESCE(b.name, 'Todas as filiais'), r.margin_before, r.margin_percent, r.reason, u.name
        FROM pricing r
        LEFT JOIN public.branch b ON b.id = r.branch_id
        LEFT JOIN public.user_account u ON u.id = r.user_id
       WHERE (r.branch_id IS NULL OR r.branch_id = ANY (v_allowed))
         AND r.margin_percent IS DISTINCT FROM r.margin_before
      UNION ALL
      SELECT r.created_at, r.id, 'reference_cost', COALESCE(b.name, 'Todas as filiais'), r.cost_before, r.reference_cost, r.reason, u.name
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

CREATE OR REPLACE FUNCTION app.post_purchase_invoice(p_invoice_id uuid)
 RETURNS void
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $$
DECLARE
  v_pmc numeric;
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
  v_op record;
  v_stock boolean;
  v_entry_cost numeric;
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
    -- Operação do item (cadastro de operações): decide estoque e custo. Sem operação, vale como compra.
    SELECT * INTO v_op FROM app.purchase_item_flags(item);
    v_stock := app.kind_has_stock(v_kind) AND v_op.moves_stock;
    PERFORM app.lock_product_cost(item.product_id, target.branch_id);
    SELECT * INTO checked FROM app.purchase_item_check(item.id);
    IF checked.out_cost_status = 'invalid' THEN
      RAISE EXCEPTION 'Os dados da nota são inválidos.'
        USING ERRCODE = 'FA931', DETAIL = pg_catalog.format('Item %s sem quantidade no estoque.', item.item_number);
    ELSIF checked.out_cost_status = 'locked' AND v_op.updates_cost THEN
      RAISE EXCEPTION 'O custo de um item passou da tolerância e precisa ser liberado.'
        USING ERRCODE = 'FA935', DETAIL = pg_catalog.format('Item %s da nota %s.', item.item_number, target.id);
    ELSIF checked.out_batch_status IN ('missing', 'mismatch') AND v_stock THEN
      RAISE EXCEPTION 'Os lotes do item estão incompletos ou inválidos.'
        USING ERRCODE = 'FA936', DETAIL = pg_catalog.format('Item %s em %s.', item.item_number, checked.out_batch_status);
    ELSIF checked.out_batch_status = 'expired' AND v_stock THEN
      RAISE EXCEPTION 'Um lote da nota já está vencido.'
        USING ERRCODE = 'FA937', DETAIL = pg_catalog.format('Item %s da nota %s.', item.item_number, target.id);
    END IF;

    -- Item que não chegou (contado zero): não entra no estoque nem no custo.
    CONTINUE WHEN checked.out_stock_quantity = 0;

    -- Operação que não atualiza o custo: a entrada fica registrada pelo custo médio que o produto já tem,
    -- e a média não muda (nem na ida, nem no estorno). Produto sem custo nenhum fica com o da nota.
    v_entry_cost := CASE WHEN v_op.updates_cost OR checked.out_average_cost IS NULL THEN checked.out_unit_cost
                         ELSE checked.out_average_cost END;
    -- Custo médio: média móvel sobre o saldo da filial. Sem custo ou sem saldo, vale o da entrada.
    stock_before := CASE WHEN v_stock THEN app.branch_stock_quantity(item.product_id, target.branch_id) ELSE 0 END;
    new_average := CASE
      WHEN checked.out_average_cost IS NULL OR stock_before <= 0 THEN v_entry_cost
      ELSE pg_catalog.round(
        (stock_before * checked.out_average_cost + checked.out_stock_quantity * v_entry_cost)
        / (stock_before + checked.out_stock_quantity), 6)
    END;
    INSERT INTO public.product_cost (
      economic_group_id, branch_id, product_id, average_cost, previous_cost, stock_before, entry_quantity, entry_cost,
      purchase_invoice_item_id
    ) VALUES (
      target.economic_group_id, target.branch_id, item.product_id, new_average, checked.out_average_cost, stock_before,
      checked.out_stock_quantity, v_entry_cost, item.id
    );
    -- A operação usada fica gravada no item: mudar o cadastro depois não muda a nota lançada.
    IF v_op.operation_id IS NOT NULL AND item.operation_id IS DISTINCT FROM v_op.operation_id THEN
      UPDATE public.purchase_invoice_item it SET operation_id = v_op.operation_id WHERE it.id = item.id;
    END IF;

    IF NOT v_stock THEN
      NULL; -- Consumo interno, brinde e operação que não movimenta estoque: o estoque não muda.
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

    -- PMC da nota para o estado e a região da filial, por unidade do estoque (o da nota é da embalagem
    -- comprada). Com PMC no Catálogo, vale o dele. Igual ao vigente não gera linha.
    v_pmc := GREATEST(pg_catalog.round(item.pmc / COALESCE(checked.out_fraction, 1), 2), 0.01);
    IF v_kind = 'resale' AND item.pmc > 0 AND branch_row.state IS NOT NULL
       AND NOT app.has_catalog_pmc(item.product_id, branch_row.state, branch_row.pmc_region)
       AND v_pmc IS DISTINCT FROM app.effective_pmc(item.product_id, branch_row.state, branch_row.pmc_region) THEN
      INSERT INTO public.product_pmc (economic_group_id, product_id, state, pmc_region, value, source)
      VALUES (target.economic_group_id, item.product_id, branch_row.state, branch_row.pmc_region, v_pmc, 'invoice');
    END IF;
  END LOOP;

  UPDATE public.purchase_invoice SET status = 'posted' WHERE id = target.id;
  INSERT INTO public.purchase_invoice_event (economic_group_id, branch_id, invoice_id, kind, user_id)
  VALUES (target.economic_group_id, target.branch_id, target.id, 'posted', app.current_user_id());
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
  -- O fator próprio do código principal vem junto: é ele que divide o PMC e o preço fábrica do Catálogo.
  PERFORM app.insert_product_barcode(v_group, v_new.id, v_barcode, v_internal, true, true, true,
    (SELECT b.fraction_quantity FROM public.product_barcode b
      WHERE b.product_id = v_source.id AND b.is_primary AND b.deleted_at IS NULL), NULL);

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

-- O fator muda o PMC que vai para o Flow ("preço de"): a mudança dele também conta como alteração do produto.
ALTER TABLE product_label_event DROP CONSTRAINT product_label_event_field_check;
ALTER TABLE product_label_event ADD CONSTRAINT product_label_event_field_check
  CHECK (field IN ('name', 'unit', 'barcode', 'fraction'));

CREATE OR REPLACE FUNCTION app.log_product_label_change() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF NEW.display_name IS DISTINCT FROM OLD.display_name THEN
    INSERT INTO public.product_label_event (economic_group_id, product_id, field) VALUES (NEW.economic_group_id, NEW.id, 'name');
  END IF;
  IF NEW.unit IS DISTINCT FROM OLD.unit THEN
    INSERT INTO public.product_label_event (economic_group_id, product_id, field) VALUES (NEW.economic_group_id, NEW.id, 'unit');
  END IF;
  IF NEW.fraction_quantity IS DISTINCT FROM OLD.fraction_quantity THEN
    INSERT INTO public.product_label_event (economic_group_id, product_id, field) VALUES (NEW.economic_group_id, NEW.id, 'fraction');
  END IF;
  RETURN NULL;
END;
$$;
DROP TRIGGER log_label_change ON product;
CREATE TRIGGER log_label_change AFTER UPDATE OF display_name, unit, fraction_quantity ON product
  FOR EACH ROW EXECUTE FUNCTION app.log_product_label_change();

CREATE OR REPLACE FUNCTION app.log_product_barcode_label_change() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  was_primary boolean := TG_OP = 'UPDATE' AND OLD.is_primary AND OLD.deleted_at IS NULL;
  now_primary boolean := NEW.is_primary AND NEW.deleted_at IS NULL;
BEGIN
  IF now_primary IS DISTINCT FROM was_primary THEN
    INSERT INTO public.product_label_event (economic_group_id, product_id, field) VALUES (NEW.economic_group_id, NEW.product_id, 'barcode');
  ELSIF now_primary AND NEW.fraction_quantity IS DISTINCT FROM OLD.fraction_quantity THEN
    INSERT INTO public.product_label_event (economic_group_id, product_id, field) VALUES (NEW.economic_group_id, NEW.product_id, 'fraction');
  END IF;
  RETURN NULL;
END;
$$;
DROP TRIGGER log_label_change ON product_barcode;
CREATE TRIGGER log_label_change AFTER INSERT OR UPDATE OF is_primary, deleted_at, fraction_quantity ON product_barcode
  FOR EACH ROW EXECUTE FUNCTION app.log_product_barcode_label_change();

-- Os que mudam de valor agora: o Flow busca de novo.
INSERT INTO product_label_event (economic_group_id, product_id, field)
SELECT p.economic_group_id, p.id, 'fraction'
  FROM product p
 WHERE p.deleted_at IS NULL AND app.primary_barcode_factor(p.id) <> 1
   AND EXISTS (SELECT 1 FROM catalog_product_pmc cm WHERE cm.catalog_product_id = p.catalog_product_id AND cm.deleted_at IS NULL);

REVOKE ALL ON ALL FUNCTIONS IN SCHEMA app FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.primary_barcode_factor(uuid), app.catalog_unit_price(uuid, numeric),
  app.has_catalog_pmc(uuid, text, text) TO farmaerp_app;
